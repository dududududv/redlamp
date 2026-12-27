// B018. Run with a new output folder and three RAWs, from wide to telephoto.
import Foundation
import ImageIO
import RedlampEngine
import RedlampEngineAPI
import RedlampServices
import simd

enum Failure: Error { case input, image, bypass, missingCorrection, outsideFrame }
let args = CommandLine.arguments
guard args.count == 5 else { throw Failure.input }
let directory = URL(fileURLWithPath: args[1])
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
let engine = try RedlampEngine(decoder: InProcessDecoder(), lensProfiles: .user)
let edge = 2400

func export(_ recipe: EditRecipe) async throws -> CGImage {
    try await engine.renderStill(StillRequest(
        recipe: recipe,
        maxLongEdge: edge,
        colorSpace: .displayP3,
        bitsPerComponent: 16,
        purpose: .export,
    ))
}

func pixels(_ image: CGImage) throws -> Data {
    guard let data = image.dataProvider?.data as Data?,
          image.bytesPerRow == image.width * 8 else { throw Failure.image }
    return data
}

func save(_ image: CGImage, _ name: String) throws {
    let file = directory.appendingPathComponent(name + ".png")
    guard let out = CGImageDestinationCreateWithURL(file as CFURL, "public.png" as CFString, 1, nil)
    else { throw Failure.image }
    CGImageDestinationAddImage(out, image, nil)
    guard CGImageDestinationFinalize(out) else { throw Failure.image }
    // The offline measurements read the original 16-bit P3 values without a PNG colour conversion.
    try pixels(image).write(to: directory.appendingPathComponent(name + ".rgba16"))
}

/// The central row and column give the field of view retained along each axis.
/// A radial warp does not remove the same strip along the entire edge.
func retained(_ map: GeometryMap) throws -> SIMD2<Double> {
    guard map.staysInsideImage, let left = map.imagePoint(SIMD2(0, 0.5)),
          let right = map.imagePoint(SIMD2(1, 0.5)), let top = map.imagePoint(SIMD2(0.5, 0)),
          let bottom = map.imagePoint(SIMD2(0.5, 1)) else { throw Failure.outsideFrame }
    return SIMD2(right.x - left.x, bottom.y - top.y) * 100
}

/// Exercise native photosite spacing without exporting an entire 61 MP frame for each strength.
func checkCorners(_ info: ImageInfo, lens: LensCorrection, index: Int) async throws {
    let w = 128 / Double(info.pixelSize.width)
    let h = 128 / Double(info.pixelSize.height)
    for strength in [100, 150, 200] {
        var edit = EditRecipe()
        edit[.lensProfileDistortion] = Double(strength)
        let map = GeometryMap(recipe: edit, imageSize: info.pixelSize, lens: lens)
        guard map.staysInsideImage else { throw Failure.outsideFrame }
        for corner in 0 ..< 4 {
            let x = corner % 2 == 0 ? 0 : 1 - w
            let y = corner < 2 ? 0 : 1 - h
            edit.crop = CropRect(left: x, top: y, right: x + w, bottom: y + h)
            let image = try await export(edit)
            guard image.width == 128, image.height == 128 else { throw Failure.image }
            let offset = ((corner < 2 ? 0 : 127) * 128 + (corner % 2 == 0 ? 0 : 127)) * 4
            let rgb = try pixels(image).withUnsafeBytes { bytes in
                Array(bytes.bindMemory(to: UInt16.self)[offset ..< offset + 3])
            }
            print(index, strength, corner, rgb)
            // These particular samples have no saturated corners. Inspect other scenes separately.
            if rgb.allSatisfy({ $0 == .max }) {
                throw Failure.outsideFrame
            }
        }
    }
}

for (index, path) in args.dropFirst(2).enumerated() {
    let info = try await engine.open(URL(fileURLWithPath: path))
    let edit = EditRecipe()
    guard info.isRaw, let lens = engine.lensCorrection(for: edit, of: info), lens.correctsColorFringes,
          !lens.vignetting.isEmpty else { throw Failure.missingCorrection }
    let map = GeometryMap(recipe: edit, imageSize: info.pixelSize, lens: lens)
    try print(index, info.model ?? "-", info.focalLength ?? 0, info.pixelSize, lens.source, "retained %", retained(map))
    let on = try await export(edit)
    guard on.width == edge else { throw Failure.input }
    try save(on, "\(index)-on")
    var off = edit
    off.setPanel(.lens, on: false)
    let stream = engine.frames()
    let generation = UInt64(index + 1)
    engine.render(RenderRequest(recipe: off, targetSize: PixelSize(width: 900, height: 600), generation: generation))
    var frames = stream.makeAsyncIterator()
    guard await frames.next()?.generation == generation else { throw Failure.bypass }
    guard try await pixels(export(edit)) == pixels(on) else { throw Failure.bypass }
    let before = try await export(off)
    guard try pixels(before) != pixels(on) else { throw Failure.missingCorrection }
    try save(before, "\(index)-off")
    var noGain = edit
    noGain[.lensProfileVignetting] = 0
    let geometry = try await export(noGain)
    try save(geometry, "\(index)-geometry")
    guard try pixels(geometry) != pixels(on) else { throw Failure.missingCorrection }
    try await checkCorners(info, lens: lens, index: index)
    await engine.releaseResources()
}
