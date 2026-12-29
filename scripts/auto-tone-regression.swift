// Compile against the Release products. Manifest fields: case, split, scene, private RAW path.
// Use a fresh output directory under build/. Never commit the manifest or its previews.
import Foundation
import ImageIO
import RedlampEngine
import RedlampEngineAPI
import RedlampServices
import Vision

/// Keep the same region for both measurements. Values are encoded Display P3,
/// without JPEG quantisation. Opponent changes are a drift proxy, not delta E.
struct Region {
    let kind: String
    let box: CGRect

    init(_ image: CGImage) {
        let handler = VNImageRequestHandler(cgImage: image)
        let faces = VNDetectFaceRectanglesRequest()
        if (try? handler.perform([faces])) != nil {
            let valid = (faces.results ?? [])
                .filter { $0.confidence >= 0.6 && $0.boundingBox.width * $0.boundingBox.height >= 0.002 }
            if let largest = valid.max(by: {
                $0.boundingBox.width * $0.boundingBox.height < $1.boundingBox.width * $1.boundingBox.height
            }) {
                box = largest.boundingBox
                kind = "face-\(valid.count)"
                return
            }
        }
        let attention = VNGenerateAttentionBasedSaliencyImageRequest()
        if (try? handler.perform([attention])) != nil,
           let b = attention.results?.first?.salientObjects?.first?.boundingBox,
           (0.005 ... 0.75).contains(b.width * b.height) {
            box = b
            kind = "saliency"
            return
        }
        box = CGRect(x: 0, y: 0, width: 1, height: 1)
        kind = "frame"
    }

    func read(_ image: CGImage) throws -> [Double] {
        guard let data = image.dataProvider?.data as Data?, image.bitsPerComponent == 16,
              image.bytesPerRow == 8 * image.width else { throw Failure.image }
        let w = Double(image.width), h = Double(image.height)
        var sum = SIMD3<Double>.zero, weight = 0.0
        data.withUnsafeBytes { b in
            let rgb = b.bindMemory(to: UInt16.self)
            for y in 0 ..< image.height {
                let dy = (1 - (Double(y) + 0.5) / h - box.midY) * 2 / box.height
                if abs(dy) >= 1 {
                    continue
                }
                for x in 0 ..< image.width {
                    let dx = ((Double(x) + 0.5) / w - box.midX) * 2 / box.width
                    let mass = kind == "frame" ? 1 : max(0, 1 - dx * dx - dy * dy)
                    guard mass > 0 else { continue }
                    let i = (y * image.width + x) * 4
                    sum += SIMD3(Double(rgb[i]), Double(rgb[i + 1]), Double(rgb[i + 2])) * mass
                    weight += mass
                }
            }
        }
        guard weight > 0 else { throw Failure.image }
        let c = sum / (weight * 65535)
        let y = 0.229 * c.x + 0.692 * c.y + 0.079 * c.z
        return [y, (c.x - c.y) / max(0.05, y), (c.z - c.y) / max(0.05, y)]
    }
}

enum Failure: Error { case input, image }
let args = CommandLine.arguments
guard args.count == 3 else { throw Failure.input }
let directory = URL(fileURLWithPath: args[2])
let engine = try RedlampEngine(decoder: InProcessDecoder(), cameraProfiles: .user)
let ids: [ParameterID] = [.exposure, .highlights, .shadows, .whites, .blacks]
func proof(_ recipe: EditRecipe, _ name: String) async throws -> (Double, Double, CGImage) {
    let image = try await engine.renderStill(StillRequest(
        recipe: recipe,
        maxLongEdge: 768,
        colorSpace: .displayP3,
        bitsPerComponent: 16,
    ))
    let file = directory.appendingPathComponent(name + ".jpg")
    guard let out = CGImageDestinationCreateWithURL(file as CFURL, "public.jpeg" as CFString, 1, nil),
          let data = image.dataProvider?.data as Data?,
          image.bytesPerRow == image.width * 8 else { throw Failure.image }
    CGImageDestinationAddImage(out, image, [kCGImageDestinationLossyCompressionQuality: 0.96] as CFDictionary)
    guard CGImageDestinationFinalize(out) else { throw Failure.image }
    let count = image.width * image.height
    return data.withUnsafeBytes { b in
        let channels = b.bindMemory(to: UInt16.self)
        var clipped = 0, sum = 0.0
        for p in 0 ..< count {
            let i = p * 4
            if max(channels[i], channels[i + 1], channels[i + 2]) >= UInt16(0.998 * 65535) {
                clipped += 1
            }
            sum += 0.229 * Double(channels[i]) + 0.692 * Double(channels[i + 1]) + 0.079 * Double(channels[i + 2])
        }
        return (100 * Double(clipped) / Double(count), sum / Double(count) / 65535, image)
    }
}

print(
    "case\tsplit\tscene\texposure\thighlights\tshadows\twhites\tblacks\tclipBefore\tclipAfter\tmeanBefore\tmeanAfter\trepeat\tregion\tbeforeY\tafterY\tdRG\tdBG",
)
for line in try String(contentsOfFile: args[1], encoding: .utf8).split(separator: "\n") {
    let f = line.split(separator: "\t").map(String.init)
    guard f.count == 4, f[0].allSatisfy({ $0.isLetter || $0.isNumber }) else { throw Failure.input }
    _ = try await engine.open(URL(fileURLWithPath: f[3]))
    var recipe = EditRecipe()
    let start = try await proof(recipe, f[0] + "-base")
    let auto = await engine.autoTone(for: recipe)
    for (id, value) in auto {
        recipe[id] = value
    }
    let end = try await proof(recipe, f[0] + "-auto")
    let next = await engine.autoTone(for: recipe)
    let stable = !auto.isEmpty && next == auto
    let values = ids.map { recipe[$0] } + [start.0, end.0, start.1, end.1]
    let region = Region(start.2)
    let a = try region.read(start.2)
    let b = try region.read(end.2)
    let stats = [a[0], b[0], b[1] - a[1], b[2] - a[2]].map { String(format: "%.5f", $0) }
    print((Array(f.prefix(3)) + values.map { String(format: "%.5f", $0) } + [String(stable), region.kind] + stats)
        .joined(separator: "\t"))
}
