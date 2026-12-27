// Compile against the Release products. Manifest fields: case, split, scene, private RAW path.
// Use a fresh output directory under build/. Never commit the manifest or its previews.
import Foundation
import ImageIO
import RedlampEngine
import RedlampEngineAPI
import RedlampServices

enum Failure: Error { case input, image }
let args = CommandLine.arguments
guard args.count == 3 else { throw Failure.input }
let directory = URL(fileURLWithPath: args[2])
let engine = try RedlampEngine(decoder: InProcessDecoder(), cameraProfiles: .user)
let ids: [ParameterID] = [.exposure, .highlights, .shadows, .whites, .blacks]
func proof(_ recipe: EditRecipe, _ name: String) async throws -> (Double, Double) {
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
        return (100 * Double(clipped) / Double(count), sum / Double(count) / 65535)
    }
}

print(
    "case\tsplit\tscene\texposure\thighlights\tshadows\twhites\tblacks\tclipBefore\tclipAfter\tmeanBefore\tmeanAfter\trepeat",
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
    let stable = next.allSatisfy { recipe[$0.key] == $0.value }
    let values = ids.map { recipe[$0] } + [start.0, end.0, start.1, end.1]
    print((Array(f.prefix(3)) + values.map { String(format: "%.5f", $0) } + [String(stable)]).joined(separator: "\t"))
}
