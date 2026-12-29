// Local QA only. No image data, input filenames or metadata in the report.
import CoreGraphics
import Foundation
import ImageIO
import RedlampEngine
import RedlampEngineAPI
import RedlampServices

enum Failure: Error {
    case mismatch(String, String)
    case arguments, outputExists, invalidInput, unavailable(String), export, aspectRatio
}

let names = [
    "Adobe Standard",
    "Adobe Color",
    "Adobe Landscape",
    "Adobe Vivid",
    "Adobe Monochrome",
    "Camera ST",
    "Vintage 06",
    "Vintage 07",
    "Modern 04",
]
let width = 600, height = 400

/// A name or pixel size alone cannot distinguish two exports from the same burst.
/// Validate the source and the active Lightroom settings before rendering any output.
struct Capture: Equatable {
    let model: String
    let date: String
    let subsecond: String?

    init(_ source: CGImageSource) throws {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any]
        let tiff = properties?[kCGImagePropertyTIFFDictionary as String] as? [String: Any]
        let exif = properties?[kCGImagePropertyExifDictionary as String] as? [String: Any]
        guard let camera = tiff?[kCGImagePropertyTIFFModel as String] as? String,
              let time = exif?[kCGImagePropertyExifDateTimeOriginal as String] as? String
        else { throw Failure.invalidInput }
        model = camera
        date = time
        subsecond = exif?[kCGImagePropertyExifSubsecTimeOriginal as String] as? String
    }
}

func reference(_ source: CGImageSource, input: Capture, name: String) throws {
    let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any]
    let tiff = properties?[kCGImagePropertyTIFFDictionary as String] as? [String: Any]
    guard let software = tiff?[kCGImagePropertyTIFFSoftware as String] as? String,
          software.contains("Lightroom Classic"), try Capture(source) == input,
          let metadata = CGImageSourceCopyMetadataAtIndex(source, 0, nil)
    else { throw Failure.mismatch(name, "capture or exporter") }
    func field(_ key: String) -> String? {
        CGImageMetadataCopyStringValueWithPath(metadata, nil, "crs:\(key)" as CFString) as String?
    }
    let direct = name == "Camera ST" || name == "Adobe Standard"
    guard field("CameraProfile") == (direct ? name : "Adobe Standard"),
          field("WhiteBalance") == "As Shot", field("ProcessVersion") == "15.4",
          field("HasCrop")?.lowercased() == "false"
    else { throw Failure.mismatch(name, "base, balance, crop or process version") }
    if direct {
        guard CGImageMetadataCopyTagWithPath(metadata, nil, "crs:Look" as CFString) == nil
        else { throw Failure.mismatch(name, "unexpected Look") }
    } else {
        guard field("Look.crs:Name") == name, field("Look.crs:Amount").flatMap(Double.init) == 1
        else { throw Failure.mismatch(name, "Look name or amount") }
    }
    let gray = field("Look.crs:Parameters.crs:ConvertToGrayscale") ?? field("ConvertToGrayscale")
    guard gray?.lowercased() == (name == "Adobe Monochrome" ? "true" : "false")
    else { throw Failure.mismatch(name, "treatment") }
    for key in [
        "Exposure2012",
        "Contrast2012",
        "Shadows2012",
        "Highlights2012",
        "Whites2012",
        "Blacks2012",
        "Clarity2012",
        "Sharpness",
        "LuminanceSmoothing",
        "ColorNoiseReduction",
        "Texture",
        "Dehaze",
    ] {
        guard field(key).flatMap(Double.init) == 0 else { throw Failure.mismatch(name, key) }
    }
}

struct Registration {
    var usable = 0
    var shifted = 0
    var maximum = 0
    var sameFrame: Bool {
        usable >= 3 && shifted < 2
    }
}

struct Sample {
    var rgb: [UInt8]
    var luminance: [Double]
    var edges: Double
    init(_ image: CGImage) throws {
        guard abs(Double(image.width) / Double(image.height) - 1.5) < 0.005 else { throw Failure.aspectRatio }
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        try bytes.withUnsafeMutableBytes { buffer in
            guard let ctx = CGContext(
                data: buffer.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue,
            ) else { throw Failure.invalidInput }
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        rgb = bytes
        var luma = [Double]()
        for i in stride(from: 0, to: bytes.count, by: 4) {
            luma.append(0.2126 * Double(bytes[i]) + 0.7152 * Double(bytes[i + 1]) + 0.0722 * Double(bytes[i + 2]))
        }
        luminance = luma
        var sum = 0.0
        for i in width ..< luma.count where i % width != 0 {
            sum += abs(luma[i] - luma[i - 1]) + abs(luma[i] - luma[i - width])
        }
        edges = sum / Double(2 * (width - 1) * (height - 1))
    }

    /// Signed luma-gradient correlation on a fixed grid. Inspect framing independently of
    /// the tone error. Never warp pixels or fit exposure to bring down the reported MAE.
    static func registration(_ luminance: [Double], to reference: [Double]) -> Registration {
        var usable = 0, shifted = 0, maximum = 0
        for row in 0 ..< 4 {
            for col in 0 ..< 4 {
                var points = [(Int, Double, Double)]()
                var energy = 0.0
                for y in stride(from: row * 100 + 10, to: row * 100 + 90, by: 3) {
                    for x in stride(from: col * 150 + 10, to: col * 150 + 140, by: 3) {
                        let i = y * width + x
                        let gx = reference[i + 1] - reference[i - 1]
                        let gy = reference[i + width] - reference[i - width]
                        points.append((i, gx, gy))
                        energy += gx * gx + gy * gy
                    }
                }
                guard energy > Double(points.count) * 4 else { continue }
                var best = 0.0, zero = 0.0, distance = 0
                for y in -8 ... 8 {
                    for x in -8 ... 8 {
                        var dot = 0.0, norm = 0.0
                        for (i, gx, gy) in points {
                            let j = i + y * width + x
                            let dx = luminance[j + 1] - luminance[j - 1]
                            let dy = luminance[j + width] - luminance[j - width]
                            dot += gx * dx + gy * dy
                            norm += dx * dx + dy * dy
                        }
                        let score = dot / sqrt(max(1, energy * norm))
                        if x == 0, y == 0 {
                            zero = score
                        }
                        if score > best {
                            best = score
                            distance = max(abs(x), abs(y))
                        }
                    }
                }
                guard best >= 0.55 else { continue }
                usable += 1
                if best > zero + 0.04 {
                    shifted += 1
                    maximum = max(maximum, distance)
                }
            }
        }
        return Registration(usable: usable, shifted: shifted, maximum: maximum)
    }

    /// Paired areas use the same pixels for every profile, including the shadow and light
    /// masks selected on Lightroom Standard. A missing tonal band is reported as such.
    func regions(_ ref: Sample, from base: (lr: Sample, rl: Sample)) -> [String] {
        var count = [Int](repeating: 0, count: 19)
        var sums = [SIMD4<Double>](repeating: .zero, count: 19)
        for i in luminance.indices {
            let tile = i / width / 100 * 4 + (i % width) / 150
            let tone = base.lr.luminance[i]
            let band = tone < 64 ? 16 : (tone < 192 ? 17 : 18)
            let bias = luminance[i] - ref.luminance[i]
            let baseBias = base.rl.luminance[i] - base.lr.luminance[i]
            var rgbError = 0, change = 0
            for j in 4 * i ..< 4 * i + 3 {
                let difference = Int(rgb[j]) - Int(ref.rgb[j])
                rgbError += abs(difference)
                change += abs(difference - Int(base.rl.rgb[j]) + Int(base.lr.rgb[j]))
            }
            let value = SIMD4(Double(rgbError) / 3, Double(change) / 3, bias, bias - baseBias)
            sums[tile] += value
            sums[band] += value
            count[tile] += 1
            count[band] += 1
        }
        return count.indices.map { i in
            guard count[i] > 0 else { return "-" }
            let v = sums[i] / Double(count[i])
            return String(format: "%d/%.3f/%.3f/%.3f/%.3f", count[i], v.x, v.y, v.z, v.w)
        }
    }

    /// Diagnostic for split toning. Each render supplies its own dark-pixel mask.
    var shadowRGB: String {
        var sum = SIMD3<Double>.zero
        var count = 0
        for i in stride(from: 0, to: rgb.count, by: 4) where rgb[i + 1] <= 90 {
            sum += SIMD3(Double(rgb[i]), Double(rgb[i + 1]), Double(rgb[i + 2]))
            count += 1
        }
        guard count > 0 else { return "-" }
        return (0 ..< 3).map { String(Int((sum[$0] / Double(count)).rounded())) }.joined(separator: ",")
    }

    /// Compare the change from each engine's own Standard. This separates much of
    /// the common demosaic, framing and exposure error from the profile's contribution.
    func changeError(_ ref: Sample, from base: (lr: Sample, rl: Sample)) -> Double {
        var sum = 0
        for i in rgb.indices where i % 4 != 3 {
            let rl = Int(rgb[i]) - Int(base.rl.rgb[i])
            let lr = Int(ref.rgb[i]) - Int(base.lr.rgb[i])
            sum += abs(rl - lr)
        }
        return Double(sum) / Double(3 * width * height)
    }

    func compare(_ ref: Sample) -> [Double] {
        var total = 0.0, delta = 0.0
        var histogram = [Int](repeating: 0, count: 256)
        for i in luminance.indices {
            delta += luminance[i] - ref.luminance[i]
            for j in 4 * i ..< 4 * i + 3 {
                let error = abs(Int(rgb[j]) - Int(ref.rgb[j]))
                total += Double(error)
                histogram[error] += 1
            }
        }
        let count = Double(luminance.count)
        var remaining = Int(0.95 * 3 * count)
        let p95 = histogram.firstIndex { remaining -= $0; return remaining <= 0 }!
        return [total / (3 * count), Double(p95), delta / count, edges - ref.edges]
    }
}

func save(_ image: CGImage, to url: URL) throws {
    guard !FileManager.default.fileExists(atPath: url.path) else { throw Failure.outputExists }
    guard let file = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)
    else { throw Failure.export }
    CGImageDestinationAddImage(file, image, nil)
    guard CGImageDestinationFinalize(file) else { throw Failure.export }
}

do {
    if CommandLine.arguments.dropFirst().elementsEqual(["--self-test"]) {
        // Synthetic sensor structure. A change in contrast alone must not look like a crop.
        var seed: UInt64 = 17
        let field = (0 ..< width * height).map { _ -> Double in
            seed = seed &* 6_364_136_223_846_793_005 &+ 1
            return Double(seed >> 56)
        }
        let flat = [Double](repeating: 12, count: field.count)
        let offset = width * 2 + 4
        let moved = Array(field.dropFirst(offset)) + Array(field.prefix(offset))
        let result = Sample.registration(moved, to: field)
        guard Sample.registration(field.map { $0 * 0.7 + 5 }, to: field).sameFrame,
              !Sample.registration(flat, to: flat).sameFrame,
              !result.sameFrame, result.maximum == 4, result.shifted == 16
        else { throw Failure.mismatch("self-test", "registration") }
        print("Registration checks passed")
        exit(0)
    }
    guard CommandLine.arguments.count == 4 else { throw Failure.arguments }
    let input = URL(fileURLWithPath: CommandLine.arguments[1])
    let refs = URL(fileURLWithPath: CommandLine.arguments[2])
    let output = URL(fileURLWithPath: CommandLine.arguments[3])
    guard let raw = CGImageSourceCreateWithURL(input as CFURL, nil) else { throw Failure.invalidInput }
    let capture = try Capture(raw)
    let sources = try names.enumerated().map { index, name in
        let key = String(format: "sample%02d.tif", index + 1)
        guard let source = CGImageSourceCreateWithURL(refs.appending(path: key) as CFURL, nil) else {
            throw Failure.invalidInput
        }
        try reference(source, input: capture, name: name)
        return source
    }
    let references = try sources.enumerated().map { _, source in
        guard let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              image.width == 2400, image.height == 1600, image.bitsPerComponent == 16,
              image.colorSpace?.name == CGColorSpace.sRGB else { throw Failure.invalidInput }
        return try Sample(image)
    }
    for index in references.indices.dropFirst() {
        let check = Sample.registration(references[index].luminance, to: references[0].luminance)
        guard check.sameFrame else {
            throw Failure.mismatch(names[index], "TIFF framing or insufficient structure")
        }
    }
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    let engine = try RedlampEngine(decoder: InProcessDecoder(), cameraProfiles: .user)
    let info = try await engine.open(input)
    guard info.isRaw else { throw Failure.invalidInput }
    let available = await engine.cameraProfileLooks()
    var base: (lr: Sample, rl: Sample)?
    let labels = ["matched", "shifted", "maxOffset"] + (1 ... 16).map { "tile\($0)" } + ["dark", "mid", "light"]
    print(
        "profile\tMAE\tP95\tbiasY\tedgeDelta\toldMAE\toldEdgeDelta\tedgeLR\tedgeRL\tchangeMAE\toldChangeMAE\tshadowLR\tshadowRL\t" +
            labels.joined(separator: "\t"),
    )
    for (index, name) in names.enumerated() {
        let key = String(format: "sample%02d", index + 1)
        guard let profile = available.first(where: { $0.reference.name == name })
        else { throw Failure.unavailable(name) }
        let ref = references[index]
        var edit = EditRecipe()
        edit[.sharpenAmount] = 0
        edit[.noiseLuminance] = 0
        edit[.noiseColor] = 0
        edit.whiteBalanceMode = .asShot
        edit.treatment = profile.isMonochrome ? .blackAndWhite : .color
        edit.baseLook = profile.reference.withAmount(100)
        let current = try await engine.renderStill(StillRequest(
            recipe: edit,
            maxLongEdge: 2400,
            colorSpace: .sRGB,
            bitsPerComponent: 16,
            purpose: .export,
        ))
        let sample = try Sample(current)
        let metrics = sample.compare(ref)
        let standard = base ?? (lr: ref, rl: sample)
        if base == nil {
            base = standard
        }
        let framing = Sample.registration(sample.luminance, to: ref.luminance)
        if index > 0 {
            let check = Sample.registration(sample.luminance, to: standard.rl.luminance)
            guard check.sameFrame else {
                throw Failure.mismatch(name, "render framing or insufficient structure")
            }
        }
        guard framing.usable >= 3 else { throw Failure.mismatch(name, "no reliable shared structure") }
        try save(current, to: output.appending(path: key + ".png"))
        let change = sample.changeError(ref, from: standard)
        var oldChange = change
        var old = metrics
        if let legacy = profile.legacyReference {
            edit.baseLook = legacy.withAmount(100)
            let prior = try await engine.renderStill(StillRequest(
                recipe: edit,
                maxLongEdge: 2400,
                colorSpace: .sRGB,
                bitsPerComponent: 16,
                purpose: .export,
            ))
            let previous = try Sample(prior)
            old = previous.compare(ref)
            oldChange = previous.changeError(ref, from: standard)
        }
        let numbers = metrics + [old[0], old[3], ref.edges, sample.edges, change, oldChange]
        let columns = [name] + numbers.map { String(format: "%.3f", $0) } + [ref.shadowRGB, sample.shadowRGB]
        let alignment = [framing.usable, framing.shifted, framing.maximum].map(String.init)
        print((columns + alignment + sample.regions(ref, from: standard)).joined(separator: "\t"))
    }
} catch {
    let message = switch error {
    case let Failure.mismatch(name, field): "Reference mismatch for \(name) (\(field))."
    case Failure.arguments: "Expected a RAW file, a directory of nine TIFFs and a new output directory."
    case Failure.outputExists: "Output already exists. Choose an empty directory."
    case let Failure.unavailable(name): "Missing camera profile: \(name)."
    case Failure.aspectRatio: "Expected landscape 3:2 input."
    case Failure.invalidInput: "Check the RAW and the numbered 2400 x 1600, 16-bit sRGB reference TIFFs."
    default: "Could not render or save the comparison."
    }
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}
