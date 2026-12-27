// B019. Input: a fresh directory and three track RAWs in increasing ISO order, then the A7CR sample.
// Keep both the full-precision measurement data and the visual proofs outside source control.
import Foundation
import ImageIO
import RedlampEngine
import RedlampEngineAPI
import RedlampServices

enum Failure: Error { case arguments, sample, output }
let args = CommandLine.arguments
guard args.count == 6 else { throw Failure.arguments }
let directory = URL(fileURLWithPath: args[1])
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
let engine = try RedlampEngine(decoder: InProcessDecoder(), lensProfiles: .user)
// Fixed sensor-scale output windows. Every setting sees the same subject and road.
let samples = [(100, 2780, 1990), (800, 2530, 1770), (8000, 2420, 2380), (5000, 4050, 2240)]
let track = [(0, 0), (0, 25), (10, 25), (20, 25), (30, 25), (40, 25), (20, 35), (30, 35), (40, 35), (50, 45)]
let exhibit = [(0, 0), (0, 25), (20, 35), (24, 40), (28, 40), (30, 35), (32, 43), (38, 43), (46, 43)]

func measure(_ recipe: EditRecipe, name: String) async throws {
    let image = try await engine.renderStill(StillRequest(
        recipe: recipe,
        colorSpace: .displayP3,
        bitsPerComponent: 16,
        purpose: .export,
    ))
    guard image.width == 1280, image.height == 800, image.bytesPerRow == image.width * 8,
          let data = image.dataProvider?.data as Data? else { throw Failure.output }
    try data.write(to: directory.appendingPathComponent(name + ".rgba16"))
    let path = directory.appendingPathComponent(name + ".png")
    guard let out = CGImageDestinationCreateWithURL(path as CFURL, "public.png" as CFString, 1, nil)
    else { throw Failure.output }
    CGImageDestinationAddImage(out, image, nil)
    guard CGImageDestinationFinalize(out) else { throw Failure.output }
}

for ((iso, x, y), path) in zip(samples, args.dropFirst(2)) {
    let photo = try await engine.open(URL(fileURLWithPath: path))
    let highResolution = iso == 5000
    let size = highResolution ? PixelSize(width: 9566, height: 6374) : PixelSize(width: 7028, height: 4688)
    guard photo.iso == Double(iso), photo.model == (highResolution ? "ILCE-7CR" : "ILCE-7M5"),
          photo.pixelSize == size, let suggestion = photo.suggestedNoiseReduction else { throw Failure.sample }
    var edit = EditRecipe()
    if let wb = photo.asShotWhiteBalance {
        edit[.temperature] = wb.temperature
        edit[.tint] = wb.tint
    }
    edit.crop = CropRect(
        left: Double(x) / Double(size.width),
        top: Double(y) / Double(size.height),
        right: Double(x + 1280) / Double(size.width),
        bottom: Double(y + 800) / Double(size.height),
    )
    print(iso, photo.focalLength ?? 0, edit[.sharpenAmount], edit.processVersion, suggestion)
    var settings = highResolution ? exhibit : track
    if iso == 8000 {
        settings += [(30, 45), (32, 45), (40, 45)]
    }
    let suggested = (Int(suggestion.luminance), Int(suggestion.color))
    if !settings.contains(where: { $0 == suggested }) {
        settings.append(suggested)
    }
    for (l, c) in settings {
        edit[.noiseLuminance] = Double(l)
        edit[.noiseColor] = Double(c)
        try await measure(edit, name: "\(iso)-\(l)-\(c)")
    }
    await engine.releaseResources()
}
