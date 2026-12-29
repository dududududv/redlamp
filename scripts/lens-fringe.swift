// B108. Pass landscape RAWs with embedded lateral colour corrections. All samples
// stay in memory. Keep the green geometry and the edge positions fixed across runs.
import Foundation
import RedlampEngine
import RedlampEngineAPI
import RedlampServices
import simd

enum Failure: Error { case input, format, duplicate, reset }
struct Source: ImageDecoding {
    let raw: DecodedImage
    func decode(_: URL) throws -> DecodedImage {
        raw
    }
}

struct Image {
    let width: Int
    let height: Int
    let pixels: [UInt16]

    init(_ engine: RedlampEngine, _ edit: EditRecipe) async throws {
        let image = try await engine.renderStill(StillRequest(
            recipe: edit, maxLongEdge: 2400, colorSpace: .displayP3, bitsPerComponent: 16, purpose: .export,
        ))
        guard image.width == 2400, image.bytesPerRow == image.width * 8, image.bitsPerComponent == 16,
              let bytes = image.dataProvider?.data as Data? else { throw Failure.format }
        width = image.width
        height = image.height
        pixels = bytes.withUnsafeBytes { Array($0.bindMemory(to: UInt16.self)) }
    }

    func rgb(_ index: Int) -> SIMD3<Double> {
        let i = index * 4
        return SIMD3(Double(pixels[i]), Double(pixels[i + 1]), Double(pixels[i + 2])) / 65535
    }

    /// Require a single dominant, near-neutral step in all channels in the zero-shift image.
    func selected(_ i: Int, _ stride: Int) -> Bool {
        guard abs(Int(pixels[(i + stride) * 4 + 1]) - Int(pixels[(i - stride) * 4 + 1])) > Int(0.14 * 65535)
        else { return false }
        let a = rgb(i - 5 * stride), b = rgb(i + 5 * stride)
        let change = abs(b - a)
        guard change.min() > 0.18, change.max() < 0.87, a.max() - a.min() < 0.18,
              b.max() - b.min() < 0.18 else { return false }
        let peak = abs(rgb(i + stride).y - rgb(i).y)
        var variation = SIMD3<Double>.zero
        for j in -5 ..< 5 {
            let jump = abs(rgb(i + (j + 1) * stride) - rgb(i + j * stride))
            if jump.y > peak || (j < 0 && jump.y == peak) {
                return false
            }
            variation += jump
        }
        return (variation / change).max() < 1.38
    }

    func shifts(_ i: Int, _ stride: Int) throws -> SIMD2<Double> {
        let step = rgb(i + 5 * stride) - rgb(i - 5 * stride)
        var moment = SIMD3<Double>.zero
        for j in -5 ..< 5 {
            moment += (rgb(i + (j + 1) * stride) - rgb(i + j * stride)) * Double(j)
        }
        let center = moment / step
        let cyan = (moment.y + moment.z) / (step.y + step.z)
        let result = abs(SIMD2(center.x - cyan, center.z - center.y))
        guard result.x.isFinite, result.y.isFinite else { throw Failure.format }
        return result
    }
}

func report(_ images: [Image]) throws {
    guard let base = images.first, images.allSatisfy({ $0.height == base.height }) else { throw Failure.format }
    var regions = [String: [[SIMD2<Double>]]]()
    for y in 7 ..< base.height - 7 {
        for x in 7 ..< base.width - 7 {
            let i = y * base.width + x
            for stride in [1, base.width] where base.selected(i, stride) {
                let dx = Double(x) - Double(base.width) / 2, dy = Double(y) - Double(base.height) / 2
                let radius = hypot(dx, dy)
                let sample = try images.map { try $0.shifts(i, stride) }
                if radius < 450 {
                    regions["center", default: []].append(sample)
                }
                if radius > 800 {
                    regions["outer", default: []].append(sample)
                    let corner = (dy < 0 ? "upper" : "lower") + (dx < 0 ? "Left" : "Right")
                    regions[corner, default: []].append(sample)
                }
            }
        }
    }
    for name in ["center", "outer", "upperLeft", "upperRight", "lowerLeft", "lowerRight"] {
        guard let samples = regions[name] else { print(name, "no samples"); continue }
        print(name, samples.count, terminator: "")
        for index in images.indices {
            for channel in 0 ..< 2 {
                let sorted = samples.map { $0[index][channel] }.sorted()
                let mid = (sorted[(sorted.count - 1) / 2] + sorted[sorted.count / 2]) / 2
                print(String(format: " %.4f", mid), terminator: "")
            }
        }
        print()
    }
}

guard CommandLine.arguments.count > 1 else { throw Failure.input }
for (index, path) in CommandLine.arguments.dropFirst().enumerated() {
    let url = URL(fileURLWithPath: path)
    let raw = try ImageDecoder.decode(url)
    guard let lens = raw.lensCorrection, lens.correctsColorFringes else { throw Failure.input }
    print(index, "R-cyan B-G in pixels, zero / process 32 / process 33")
    var aligned = lens
    aligned.distortion = lens.distortion.map { SIMD3(repeating: $0.y) }
    var images = [Image]()
    for profile in [aligned, lens, nil] {
        var image = raw
        image.lensCorrection = profile
        let engine = try RedlampEngine(decoder: Source(raw: image), lensProfiles: nil)
        let info = try await engine.open(url)
        guard info.lensCorrection == profile else { throw Failure.input }
        var edit = EditRecipe()
        edit[.lensProfileVignetting] = 0
        if profile == lens {
            edit.processVersion = 32
            try await images.append(Image(engine, edit))
        }
        edit.processVersion = 33
        let result = try await Image(engine, edit)
        if profile != nil {
            images.append(result)
        }
        if profile != aligned {
            edit[.lensRemoveChromaticAberration] = 1
            let selected = try await Image(engine, edit)
            if profile == lens, selected.pixels != result.pixels {
                throw Failure.duplicate
            }
            if profile == nil {
                print("image estimate changed output", selected.pixels != result.pixels)
            }
            edit[.lensRemoveChromaticAberration] = 0
            let restored = try await Image(engine, edit)
            guard restored.pixels == result.pixels else { throw Failure.reset }
        }
        await engine.releaseResources()
    }
    try report(images)
}
