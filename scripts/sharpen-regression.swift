// B020. Reuse B019's four RAWs in the same order. Never crop the recipe: compare the
// actual canvas viewport with that part of a full export, including any tile boundaries.
import Foundation
import ImageIO
import IOSurface
import RedlampEngine
import RedlampEngineAPI
import RedlampServices

enum Failure: Error { case arguments, sample, output }
let args = CommandLine.arguments
/// B106. --edges takes the A7CR vehicle number and night rail, in that order.
let edges = args.count == 5 && args.last == "--edges"
guard edges || args.count == 6 else { throw Failure.arguments }
let directory = URL(fileURLWithPath: args[1])
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
let engine = try RedlampEngine(decoder: InProcessDecoder(), lensProfiles: .user)
let samples = edges ? [(1250, 6240, 3970), (12800, 310, 3030)] : [
    (100, 2780, 1990),
    (800, 2530, 1770),
    (8000, 2420, 2380),
    (5000, 4050, 2240),
]
let viewport = PixelSize(width: 1280, height: 800)
let settings = edges ? ["off", "20", "40", "80", "150", "reset"] : [
    "off",
    "default",
    "detail",
    "masked",
    "balanced",
    "strong",
    "strong-balanced",
]

func save(_ frame: RenderedFrame, _ name: String) throws {
    let surface = frame.surface
    guard frame.size == viewport, IOSurfaceLock(surface, .readOnly, nil) == 0 else { throw Failure.output }
    defer { IOSurfaceUnlock(surface, .readOnly, nil) }
    var data = Data()
    for y in 0 ..< viewport.height {
        let row = IOSurfaceGetBaseAddress(surface) + y * IOSurfaceGetBytesPerRow(surface)
        data.append(row.assumingMemoryBound(to: UInt8.self), count: viewport.width * 8)
    }
    try data.write(to: directory.appendingPathComponent(name + ".f16"))
}

func export(_ recipe: EditRecipe, size: PixelSize, x: Int, y: Int, name: String, record: Bool) async throws {
    let start = ContinuousClock.now
    let image = try await engine.renderStill(StillRequest(
        recipe: recipe, colorSpace: .displayP3, bitsPerComponent: 16, purpose: .export,
    ))
    print(name, "export", start.duration(to: .now))
    guard record else { return }
    guard image.width == size.width, image.height == size.height, image.bitsPerPixel == 64,
          let provider = image.dataProvider?.data, let base = CFDataGetBytePtr(provider) else { throw Failure.output }
    var data = Data()
    for row in y ..< y + viewport.height {
        data.append(base + row * image.bytesPerRow + x * 8, count: viewport.width * 8)
    }
    try data.write(to: directory.appendingPathComponent(name + ".rgba16"))
    let rect = CGRect(x: x, y: y, width: viewport.width, height: viewport.height)
    let file = directory.appendingPathComponent(name + ".png")
    guard let crop = image.cropping(to: rect),
          let dest = CGImageDestinationCreateWithURL(file as CFURL, "public.png" as CFString, 1, nil)
    else { throw Failure.output }
    CGImageDestinationAddImage(dest, crop, nil)
    guard CGImageDestinationFinalize(dest) else { throw Failure.output }
}

var generation: UInt64 = 0
for ((iso, x, y), path) in zip(samples, args.dropFirst(2)) {
    let photo = try await engine.open(URL(fileURLWithPath: path))
    let size = switch iso {
    case 12800: PixelSize(width: 9564, height: 6376)
    case 1250, 5000: PixelSize(width: 9566, height: 6374)
    default: PixelSize(width: 7028, height: 4688)
    }
    guard photo.iso == Double(iso), photo.model == (edges || iso == 5000 ? "ILCE-7CR" : "ILCE-7M5"),
          photo.pixelSize == size, let noise = photo.suggestedNoiseReduction else { throw Failure.sample }
    var edit = EditRecipe()
    if let wb = photo.asShotWhiteBalance {
        edit[.temperature] = wb.temperature
        edit[.tint] = wb.tint
    }
    if edges, iso == 12800 {
        edit[.exposure] = 2
    }
    edit[.noiseLuminance] = noise.luminance
    edit[.noiseColor] = noise.color
    let region = ImageRect(
        x: Double(x) / Double(size.width),
        y: Double(y) / Double(size.height),
        width: Double(viewport.width) / Double(size.width),
        height: Double(viewport.height) / Double(size.height),
    )
    var iterator = engine.frames().makeAsyncIterator()
    // The first pass also warms the pipeline. Alternate matching pairs afterwards,
    // retaining the analysis a user would reuse while changing detail and masking.
    let sequence = edges ? settings : settings + Array(repeating: ["default", "balanced"], count: 6).flatMap(\.self)
    for (index, label) in sequence.enumerated() {
        let name = "\(iso)-\(label)"
        var recipe = edit
        if edges {
            recipe[.sharpenAmount] = Double(label) ?? 0
        } else if label == "off" {
            recipe[.sharpenAmount] = 0
        }
        if label == "detail" {
            recipe[.sharpenDetail] = 75
        }
        if label == "masked" {
            recipe[.sharpenMasking] = 50
        }
        if label.hasPrefix("strong") {
            recipe[.sharpenAmount] = 80
        }
        if label.hasSuffix("balanced") {
            recipe.balanceSharpening()
        }
        let record = index < settings.count
        generation += 1
        engine.render(RenderRequest(recipe: recipe, targetSize: viewport, region: region, generation: generation))
        guard let frame = await iterator.next(), frame.generation == generation else { throw Failure.output }
        print(name, "preview", frame.renderDuration)
        if record {
            try save(frame, name)
        }
        try await export(recipe, size: size, x: x, y: y, name: name, record: record)
    }
    await engine.releaseResources()
}
