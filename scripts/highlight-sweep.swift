// B098–101. Run on copies in a private working directory. The optional detail pass
// measures the same three regions of the B091 exhibition shot at native resolution.
// --coverage compares smaller exports against the native pixels under each footprint.
import CoreGraphics
import Foundation
import ImageIO
import RedlampEngine
import RedlampEngineAPI
import RedlampServices

enum SweepError: Error {
    case input, pixels, profile
}

struct Sample {
    let width: Int
    let height: Int
    let data: [UInt16]

    init(_ image: CGImage) throws {
        width = image.width
        height = image.height
        guard image.bitsPerComponent == 16, image.colorSpace?.name == CGColorSpace.sRGB,
              let context = CGContext(
                  data: nil,
                  width: width,
                  height: height,
                  bitsPerComponent: 16,
                  bytesPerRow: width * 8,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                  bitmapInfo: CGBitmapInfo.byteOrder16Little.rawValue | CGImageAlphaInfo
                      .noneSkipLast.rawValue,
              ),
              let bytes = context.data else { throw SweepError.pixels }
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        data = Array(UnsafeBufferPointer(start: bytes.assumingMemoryBound(to: UInt16.self), count: width * height * 4))
    }

    func describe(previous: Sample?) throws -> String {
        if let previous, previous.width != width || previous.height != height {
            throw SweepError.pixels
        }
        var total: Double = 0
        var one = 0, all = 0, black = 0, reversed = 0
        for i in stride(from: 0, to: data.count, by: 4) {
            let r = data[i], g = data[i + 1], b = data[i + 2]
            if max(r, g, b) == .max {
                one += 1
            }
            if min(r, g, b) == .max {
                all += 1
            }
            if max(r, g, b) == 0 {
                black += 1
            }
            let y = luma(i)
            if let previous, previous.luma(i) - y > 1 {
                reversed += 1
            }
            total += y
        }
        return "\(width)x\(height) \(total / Double(width * height)) \(one) \(all) \(black) \(reversed)"
    }

    /// A clipped channel is spurious only if no corresponding native channel
    /// reached white. An area average can round to white on a saturated patch.
    func checkCoverage(_ native: CGImage) throws -> (outside: Int, newClips: Int) {
        guard native.width >= width, native.height >= height, native.bitsPerPixel == 64,
              native.bitsPerComponent == 16, native.byteOrderInfo == .order16Little,
              native.alphaInfo == .noneSkipLast, native.colorSpace?.name == CGColorSpace.sRGB,
              let bytes = native.dataProvider?.data, let pointer = CFDataGetBytePtr(bytes),
              CFDataGetLength(bytes) >= native.height * native.bytesPerRow else { throw SweepError.pixels }
        return withExtendedLifetime(bytes) {
            let pixels = UnsafeRawPointer(pointer).assumingMemoryBound(to: UInt16.self)
            let stride = native.bytesPerRow / 2
            var outside = 0
            var newClips = 0
            for y in 0 ..< height {
                let top = y * native.height / height
                let bottom = ((y + 1) * native.height + height - 1) / height
                for x in 0 ..< width {
                    let left = x * native.width / width
                    let right = ((x + 1) * native.width + width - 1) / width
                    for c in 0 ..< 3 {
                        var low = UInt16.max
                        var high = UInt16.min
                        for row in top ..< bottom {
                            for column in left ..< right {
                                let sample = pixels[row * stride + 4 * column + c]
                                low = min(low, sample)
                                high = max(high, sample)
                            }
                        }
                        let actual = data[(y * width + x) * 4 + c]
                        if actual == .max, high < .max {
                            newClips += 1
                        }
                        if Int(actual) < Int(low) - 257 || Int(actual) > Int(high) + 257 {
                            outside += 1
                        }
                    }
                }
            }
            return (outside, newClips)
        }
    }

    func texture() -> Double {
        var edges = 0.0
        for row in 0 ..< height {
            for column in 1 ..< width {
                let i = 4 * (row * width + column)
                edges += abs(luma(i) - luma(i - 4))
            }
        }
        return edges / Double((width - 1) * height)
    }

    func luma(_ i: Int) -> Double {
        (Double(data[i]) * 0.2126 + Double(data[i + 1]) * 0.7152 + Double(data[i + 2]) * 0.0722) / 257
    }
}

let detail = CommandLine.arguments.last == "--detail"
let coverage = CommandLine.arguments.last == "--coverage"
let args = CommandLine.arguments.dropLast(detail || coverage ? 1 : 0)
guard args.count >= 3, ["highlights", "shadows"].contains(args[1]) else { throw SweepError.input }
let field: ParameterID = args[1] == "highlights" ? .highlights : .shadows
let engine = try RedlampEngine(decoder: InProcessDecoder(), cameraProfiles: .user, worker: true)
print("index profileOrRegion process slider size meanY anyWhite white black reverseOver1" +
    (detail ? " edgeDelta" : coverage ? " edgeDelta outside newClips" : ""))
for (index, path) in args.dropFirst(2).enumerated() {
    let info = try await engine.open(URL(filePath: path))
    guard info.isRaw else { throw SweepError.input }
    print(
        "#",
        index,
        info.model ?? "?",
        "ISO",
        info.iso as Any,
        "baseline",
        info.baselineExposure as Any,
        "sensorClip",
        info.diagnostics?.measurements.clippedShare as Any,
        "WB",
        info.asShotWhiteBalance as Any,
    )
    let profiles = await engine.cameraProfileLooks()
    for name in detail || coverage ? ["Adobe Standard"] : ["Adobe Standard", "Adobe Color"] {
        guard let profile = profiles.first(where: { $0.reference.name == name }) else { throw SweepError.profile }
        var edit = EditRecipe()
        edit[.exposure] = 0.25
        edit[.contrast] = 12
        edit[.highlights] = -18
        edit[.shadows] = 22
        edit[.whites] = 8
        edit[.sharpenAmount] = 0
        edit[.noiseColor] = 0
        edit[.noiseLuminance] = 0
        var looks = [profile.reference]
        if !detail, !coverage, let prior = profile.priorToneReference {
            looks.append(prior)
        }
        for look in looks {
            edit.baseLook = look.withAmount(100)
            let baseline = coverage ? (field == .shadows ? 27 : 26) : 25
            for process in Set([baseline, EditRecipe.currentProcessVersion]).sorted() {
                edit.processVersion = process
                var previous: Sample?
                var regions: [String: Sample] = [:]
                for value in detail ? [-35, 0, 35] : [-100, -35, 0, 35, 100] {
                    edit[field] = Double(value)
                    let image = try await engine.renderStill(StillRequest(
                        recipe: edit,
                        maxLongEdge: detail ? nil : 900,
                        colorSpace: .sRGB,
                        bitsPerComponent: 16,
                        purpose: .export,
                    ))
                    if detail {
                        let scale = Double(image.width) / 900
                        for (label, x, y) in [("blue", 50.0, 500.0), ("white", 100, 50), ("mid", 400, 100)] {
                            let rect = CGRect(x: x * scale, y: y * scale, width: 50 * scale, height: 50 * scale)
                                .integral
                            guard let patch = image.cropping(to: rect) else { throw SweepError.pixels }
                            let region = try Sample(patch)
                            try print(
                                index,
                                label,
                                process,
                                value,
                                region.describe(previous: regions[label]),
                                region.texture(),
                            )
                            regions[label] = region
                        }
                        continue
                    }
                    let sample = try Sample(image)
                    var metrics = try sample.describe(previous: previous)
                    if coverage {
                        let native = try await engine.renderStill(StillRequest(
                            recipe: edit, colorSpace: .sRGB, bitsPerComponent: 16, purpose: .export,
                        ))
                        let counts = try sample.checkCoverage(native)
                        metrics += " \(sample.texture()) \(counts.outside) \(counts.newClips)"
                    }
                    print(
                        index,
                        name.replacingOccurrences(of: " ", with: "") + "-v\(look.version)",
                        process,
                        value,
                        metrics,
                    )
                    previous = sample
                }
            }
        }
    }
}
