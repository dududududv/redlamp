// Local QA only. No image data, input filenames or metadata in the report.
import CoreGraphics
import Foundation
import ImageIO
import RedlampEngine
import RedlampEngineAPI
import RedlampServices

enum Failure: Error { case arguments, outputExists, invalidInput, unavailable(String), export, aspectRatio }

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
    guard CommandLine.arguments.count == 4 else { throw Failure.arguments }
    let input = URL(fileURLWithPath: CommandLine.arguments[1])
    let refs = URL(fileURLWithPath: CommandLine.arguments[2])
    let output = URL(fileURLWithPath: CommandLine.arguments[3])
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    let engine = try RedlampEngine(decoder: InProcessDecoder(), cameraProfiles: .user)
    let info = try await engine.open(input)
    guard info.isRaw else { throw Failure.invalidInput }
    let available = await engine.cameraProfileLooks()
    var base: (lr: Sample, rl: Sample)?
    print(
        "profile\tMAE\tP95\tbiasY\tedgeDelta\toldMAE\toldEdgeDelta\tedgeLR\tedgeRL\tchangeMAE\toldChangeMAE\tshadowLR\tshadowRL",
    )
    for (index, name) in names.enumerated() {
        let key = String(format: "sample%02d", index + 1)
        guard let profile = available.first(where: { $0.reference.name == name })
        else { throw Failure.unavailable(name) }
        guard let src = CGImageSourceCreateWithURL(refs.appending(path: key + ".tif") as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(
                  src,
                  0,
                  nil,
              ), image.width == 2400, image.height == 1600, image.bitsPerComponent == 16,
              image.colorSpace?.name == CGColorSpace.sRGB else { throw Failure.invalidInput }
        let ref = try Sample(image)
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
        try save(current, to: output.appending(path: key + ".png"))
        let sample = try Sample(current)
        let metrics = sample.compare(ref)
        let standard = base ?? (lr: ref, rl: sample)
        if base == nil {
            base = standard
        }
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
        print(columns.joined(separator: "\t"))
    }
} catch {
    let message = switch error {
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
