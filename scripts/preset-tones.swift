// B046. Compare single-slider XMP with directly setting the same value on an edited frame.
// With a third argument also compare the Adobe TIFFs <0 or 1>-<key>-<minus or plus>.tif.
import CoreGraphics
import Foundation
import ImageIO
import RedlampEngine
import RedlampEngineAPI
import RedlampRecipes
import RedlampServices
import UniformTypeIdentifiers

func sample(_ image: CGImage) throws -> [UInt8] {
    guard let ctx = CGContext(
        data: nil,
        width: 300,
        height: 200,
        bitsPerComponent: 8,
        bytesPerRow: 1200,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue,
    ),
        let data = ctx.data else { throw CocoaError(.fileReadCorruptFile) }
    ctx.interpolationQuality = .high
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: 300, height: 200))
    let all = data.assumingMemoryBound(to: UInt8.self)
    return (0 ..< 240_000).compactMap { $0 % 4 == 3 ? nil : all[$0] }
}

func mae(_ a: [UInt8], _ b: [UInt8]) -> Double {
    Double(zip(a, b).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }) / Double(a.count)
}

let engine = try RedlampEngine(decoder: InProcessDecoder(), cameraProfiles: .user, worker: true)
let controls: [(String, ParameterID)] = [
    ("Exposure2012", .exposure),
    ("Contrast2012", .contrast),
    ("Highlights2012", .highlights),
    ("Shadows2012", .shadows),
]
enum ToneProfile: String {
    case standard = "Adobe Standard"
    case color = "Adobe Color"
}

struct ReferenceError: Error {
    let reason: String
}

func capture(_ source: CGImageSource) throws -> (String, String) {
    let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any]
    let tiff = info?[kCGImagePropertyTIFFDictionary as String] as? [String: Any]
    let exif = info?[kCGImagePropertyExifDictionary as String] as? [String: Any]
    guard let model = tiff?[kCGImagePropertyTIFFModel as String] as? String,
          let taken = exif?[kCGImagePropertyExifDateTimeOriginal as String] as? String
    else { throw ReferenceError(reason: "Missing camera or capture time") }
    return (model, taken)
}

/// A Lightroom export with a creative Look (including Adobe Color) can
/// still declare Adobe Standard as its underlying camera profile.
func verifyAdobe(
    _ source: CGImageSource,
    raw: CGImageSource,
    edit: EditRecipe,
    profile: ToneProfile = .standard,
) throws {
    let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any]
    let tiff = info?[kCGImagePropertyTIFFDictionary as String] as? [String: Any]
    guard let software = tiff?[kCGImagePropertyTIFFSoftware as String] as? String,
          software.contains("Lightroom Classic"), let metadata = CGImageSourceCopyMetadataAtIndex(source, 0, nil)
    else { throw ReferenceError(reason: "Missing Lightroom Classic metadata") }
    guard try capture(source) == capture(raw) else { throw ReferenceError(reason: "Wrong camera or capture time") }
    func field(_ name: String) -> String? {
        CGImageMetadataCopyStringValueWithPath(metadata, nil, "crs:\(name)" as CFString) as String?
    }
    let matchesLook = switch profile {
    case .standard: CGImageMetadataCopyTagWithPath(metadata, nil, "crs:Look" as CFString) == nil
    case .color: field("Look.crs:Name") == profile.rawValue && field("Look.crs:Amount").flatMap(Double.init) == 1
    }
    guard field("CameraProfile") == "Adobe Standard", matchesLook else {
        throw ReferenceError(reason: "Wrong profile or additional Look")
    }
    guard field("ProcessVersion") == "15.4", field("WhiteBalance") == "As Shot" else {
        throw ReferenceError(reason: "Wrong process version or white balance")
    }
    let fields: [(String, ParameterID)] = controls + [
        ("Whites2012", .whites), ("Blacks2012", .blacks), ("Sharpness", .sharpenAmount),
        ("LuminanceSmoothing", .noiseLuminance), ("ColorNoiseReduction", .noiseColor),
    ]
    for (key, id) in fields {
        guard let value = field(key).flatMap(Double.init), abs(value - edit[id]) < 0.0001 else {
            throw ReferenceError(reason: "Lightroom setting does not match requested " + key)
        }
    }
}

let args = CommandLine.arguments
let profile: ToneProfile = args.count == 5 && args.last == "--adobe-color" ? .color : .standard
guard args.count == 3 || args.count == 4 || (args.count == 5 && profile == .color) else {
    throw CocoaError(.fileReadInvalidFileName)
}

let independent = args.count >= 4
let previews = ProcessInfo.processInfo.environment["REDLAMP_TONE_PREVIEWS"].map { URL(filePath: $0) }

func render(_ edit: EditRecipe) async throws -> CGImage {
    try await engine.renderStill(StillRequest(
        recipe: edit, maxLongEdge: 900, colorSpace: .sRGB, bitsPerComponent: independent ? 16 : 8, purpose: .export,
    ))
}

/// Optional offline inspection. Only write fresh previews without camera metadata.
func preview(_ image: CGImage, _ name: String) throws {
    guard let previews else { return }
    let data = NSMutableData()
    guard let dst = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
        throw CocoaError(.fileWriteUnknown)
    }
    CGImageDestinationAddImage(dst, image, nil)
    guard CGImageDestinationFinalize(dst) else { throw CocoaError(.fileWriteUnknown) }
    try (data as Data).write(to: previews.appending(path: name + ".png"), options: .withoutOverwriting)
}

func meanY(_ a: [UInt8]) -> Double {
    var sum = 0.0
    for i in stride(from: 0, to: a.count, by: 3) {
        sum += 0.2126 * Double(a[i]) + 0.7152 * Double(a[i + 1]) + 0.0722 * Double(a[i + 2])
    }
    return sum / Double(a.count / 3)
}

/// Subtract the minus render from the plus render in each engine before
/// comparing. This cancels fixed camera / base-profile differences.
func responseError(_ x: [UInt8], _ x0: [UInt8], _ y: [UInt8], _ y0: [UInt8]) throws -> Double {
    guard y != y0, x != x0 else { throw CocoaError(.fileReadCorruptFile) }
    var error = 0
    for p in x.indices {
        error += abs((Int(x[p]) - Int(x0[p])) - (Int(y[p]) - Int(y0[p])))
    }
    return Double(error) / Double(x.count)
}

print("index width key sign legacyMAE currentMAE AdobeMAE responseMAE biasY")
for i in 0 ... 1 {
    let input = URL(filePath: args[i + 1])
    let info = try await engine.open(input)
    let raw = independent ? CGImageSourceCreateWithURL(input as CFURL, nil) : nil
    var initial = EditRecipe()
    if independent || ProcessInfo.processInfo.environment["REDLAMP_ADOBE_BASE"] == "1" {
        let profiles = await engine.cameraProfileLooks()
        guard let base = profiles.first(where: { $0.reference.name == profile.rawValue }) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        if ProcessInfo.processInfo.environment["REDLAMP_TONE_PRIOR"] == "1" {
            guard let prior = base.priorToneReference else {
                throw ReferenceError(reason: "No earlier highlight rendering for this profile")
            }
            initial.baseLook = prior.withAmount(100)
        } else {
            initial.baseLook = base.reference.withAmount(100)
        }
        initial[.sharpenAmount] = 0
        initial[.noiseColor] = 0
        initial[.noiseLuminance] = 0
    }
    initial[.exposure] = 0.25
    initial[.contrast] = 12
    initial[.highlights] = -18
    initial[.shadows] = 22
    initial[.whites] = 8
    for (key, field) in controls {
        var negative: (redlamp: [UInt8], adobe: [UInt8])?
        for sign in [-1.0, 1] {
            let direction = sign < 0 ? "minus" : "plus"
            let target = sign * (field == .exposure ? 0.75 : 35)
            let xml = """
            <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <rdf:Description xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/"
              crs:PresetType="Normal" crs:ProcessVersion="15.4" crs:\(key)="\(target)" />
            </rdf:RDF>
            """
            var recipe = try LightroomPreset.convert(Data(xml.utf8), name: "Check").recipe
            var expected = initial
            expected[field] = target
            let reference = try await sample(render(expected))
            let rendered = try await render(recipe.apply(to: initial))
            let actual = try sample(rendered)
            recipe.importedToneFields = nil
            let legacy = try await sample(render(recipe.apply(to: initial)))
            var adobe = "NA"
            var response = "NA"
            var bias = "NA"
            if independent {
                let file = URL(filePath: args[3]).appending(path: "\(i)-\(key)-\(direction).tif")
                guard let raw, let source = CGImageSourceCreateWithURL(file as CFURL, nil),
                      CGImageSourceGetType(source) as String? == "public.tiff",
                      let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
                      image.bitsPerComponent == 16, image.width == 900, abs(image.height - 600) <= 3,
                      image.colorSpace?.name == CGColorSpace.sRGB
                else { throw CocoaError(.fileReadCorruptFile) }
                try verifyAdobe(source, raw: raw, edit: expected, profile: profile)
                guard rendered.bitsPerComponent == 16, rendered.colorSpace?.name == CGColorSpace.sRGB,
                      rendered.width == image.width, abs(rendered.height - image.height) <= 3 else {
                    throw ReferenceError(reason: "Incompatible Redlamp render")
                }
                let name = file.deletingPathExtension().lastPathComponent
                try preview(image, name + "-LR")
                try preview(rendered, name + "-RL")
                let pixels = try sample(image)
                adobe = String(mae(actual, pixels))
                bias = String(meanY(actual) - meanY(pixels))
                if let negative {
                    response = try String(responseError(actual, negative.redlamp, pixels, negative.adobe))
                } else {
                    negative = (actual, pixels)
                }
            }
            print(
                i,
                info.pixelSize.width,
                key,
                direction,
                mae(legacy, reference),
                mae(actual, reference),
                adobe,
                response,
                bias,
            )
            guard actual == reference else { throw CocoaError(.fileReadCorruptFile) }
        }
    }
}
