// B025. Evaluate sensor estimates before white balance through the same Release renderer.
// Outputs are private scratch data. The decoder never writes a photo or a sidecar.
import Foundation
import ImageIO
import RedlampEngine
import RedlampEngineAPI
import RedlampServices

enum Failure: Error { case arguments, sample, output }

struct MosaicWindow {
    let x: Int
    let y: Int
    let width = 1536
    let height = 1024
    let pattern: CFAPattern

    init(_ image: DecodedImage, iso: Int) throws {
        guard case let .mosaic(cfa) = image.layout, cfa.width == 2, cfa.height == 2,
              [0, 1].contains(image.orientation), image.info.iso == Double(iso), image.blackLevels.count == 4,
              image.banding == nil, image.gainMaps.isEmpty, image.blackLevels.allSatisfy({ $0 < image.whiteLevel })
        else { throw Failure.sample }
        pattern = cfa
        switch (iso, image.info.model, image.width, image.height) {
        case (8000, "ILCE-7M5", 7028, 4688): (x, y) = (2420, 2380)
        case (5000, "ILCE-7CR", 9566, 6374): (x, y) = (4050, 2240)
        case let (6400, "ILCE-6700", w, h):
            (x, y) = ((w - 1280) / 4 * 2, (h - 800) / 4 * 2)
        default: throw Failure.sample
        }
        guard x >= 128, y >= 112, x + width - 128 <= image.width, y + height - 112 <= image.height
        else { throw Failure.sample }
    }

    /// Even margins keep the original CFA phase. Score only the 1280 x 800 B019 centre.
    func locations(_ body: (Int, Int, Int) throws -> Void) rethrows {
        for j in 0 ..< height {
            for i in 0 ..< width {
                try body(x + i - 128, y + j - 112, j * width + i)
            }
        }
    }

    func extract(_ image: DecodedImage, to root: URL) throws {
        let source = image.samples
        var values = [Float](repeating: 0, count: width * height)
        locations { column, row, i in
            let black = image.blackLevels[row % 2 * 2 + column % 2]
            values[i] = (Float(source[row * image.width + column]) - black) / (image.whiteLevel - black)
        }
        try values.withUnsafeBytes { try Data($0).write(to: root.appending(path: "source.f32")) }
        let json = JSONEncoder()
        try json.encode(pattern.colors).write(to: root.appending(path: "pattern.json"))
        try json.encode(image.noise).write(to: root.appending(path: "noise.json"))
    }

    func replacing(_ raw: DecodedImage, with file: URL) throws -> DecodedImage {
        let data = try Data(contentsOf: file)
        guard data.count == width * height * 4 else { throw Failure.output }
        var samples = raw.samples
        try data.withUnsafeBytes { buffer in
            let values = buffer.bindMemory(to: Float.self)
            try locations { column, row, i in
                guard values[i].isFinite else { throw Failure.output }
                let black = raw.blackLevels[row % 2 * 2 + column % 2]
                let value = values[i] * (raw.whiteLevel - black) + black
                samples[row * raw.width + column] = UInt16(clamping: Int(min(65535, max(0, value.rounded()))))
            }
        }
        var image = DecodedImage(
            width: raw.width, height: raw.height, layout: raw.layout, samples: samples, blackLevels: raw.blackLevels,
            whiteLevel: raw.whiteLevel, asShotMultipliers: raw.asShotMultipliers, cameraToSRGB: raw.cameraToSRGB,
            xyzToCamera: raw.xyzToCamera, orientation: raw.orientation, baselineExposure: raw.baselineExposure,
            info: raw.info,
        )
        image.noiseProfile = raw.noise
        image.lensCorrection = raw.lensCorrection
        image.colorMatrixRevision = raw.colorMatrixRevision
        image.whiteLevelRevision = raw.whiteLevelRevision
        image.earlierWhiteLevel = raw.earlierWhiteLevel
        return image
    }
}

struct Source: ImageDecoding {
    let image: DecodedImage

    func decode(_ url: URL) throws -> DecodedImage {
        guard url == image.info.url else { throw Failure.sample }
        return image
    }
}

let args = CommandLine.arguments
guard args.count == 5, let iso = Int(args[2]) else { throw Failure.arguments }
let root = URL(fileURLWithPath: args[1], isDirectory: true).appending(path: String(iso))
let url = URL(fileURLWithPath: args[3])
let mode = args[4]
let modes = ["extract", "off", "source", "iso", "autoshade", "nofield", "pmrid", "pmrid16", "guided"]
guard modes.contains(mode) else { throw Failure.arguments }
let raw = try ImageDecoder.decode(url)
let window = try MosaicWindow(raw, iso: iso)
if mode == "extract" {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try window.extract(raw, to: root)
    exit(0)
}

let direct = mode == "off" || mode == "iso"
let input = try direct ? raw : window.replacing(raw, with: root.appending(path: mode + ".f32"))
let engine = try RedlampEngine(decoder: Source(image: input), lensProfiles: .user)
let info = try await engine.open(url)
guard let suggestion = info.suggestedNoiseReduction, let wb = info.asShotWhiteBalance else { throw Failure.sample }
var edit = EditRecipe()
guard edit.processVersion == 24, edit[.sharpenAmount] == 40 else { throw Failure.sample }
edit[.temperature] = wb.temperature
edit[.tint] = wb.tint

edit.crop = CropRect(
    left: Double(window.x) / Double(input.width), top: Double(window.y) / Double(input.height),
    right: Double(window.x + 1280) / Double(input.width), bottom: Double(window.y + 800) / Double(input.height),
)
edit[.noiseLuminance] = mode == "iso" ? suggestion.luminance : (mode == "guided" ? 20 : 0)
edit[.noiseColor] = mode == "iso" ? suggestion.color : (mode == "guided" ? 25 : 0)
print(iso, mode, edit.processVersion, edit[.sharpenAmount], edit[.noiseLuminance], edit[.noiseColor])
for run in 0 ... 5 {
    let start = DispatchTime.now().uptimeNanoseconds
    let image = try await engine.renderStill(StillRequest(
        recipe: edit, colorSpace: .displayP3, bitsPerComponent: 16, purpose: .export,
    ))
    let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
    print("render", run, elapsed)
    guard image.width == 1280, image.height == 800, image.bytesPerRow == image.width * 8,
          let bytes = image.dataProvider?.data as Data? else { throw Failure.output }
    if run == 0 {
        try bytes.write(to: root.appending(path: mode + ".rgba16"))
        guard let out = CGImageDestinationCreateWithURL(
            root.appending(path: mode + ".png") as CFURL, "public.png" as CFString, 1, nil,
        ) else { throw Failure.output }
        CGImageDestinationAddImage(out, image, nil)
        guard CGImageDestinationFinalize(out) else { throw Failure.output }
    }
}
