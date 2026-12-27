// B046. Compare single-slider XMP with directly setting the same value on an edited frame.
// With a third argument also compare the Adobe TIFFs <0 or 1>-<key>-<minus or plus>.tif.
import CoreGraphics
import Foundation
import ImageIO
import RedlampEngine
import RedlampEngineAPI
import RedlampRecipes
import RedlampServices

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

let engine = try RedlampEngine(decoder: InProcessDecoder(), worker: true)
let controls: [(String, ParameterID)] = [
    ("Exposure2012", .exposure),
    ("Contrast2012", .contrast),
    ("Highlights2012", .highlights),
    ("Shadows2012", .shadows),
]
let args = CommandLine.arguments
guard args.count == 3 || args.count == 4 else { throw CocoaError(.fileReadInvalidFileName) }
func render(_ edit: EditRecipe) async throws -> [UInt8] {
    try await sample(engine.renderStill(StillRequest(recipe: edit, maxLongEdge: 900, purpose: .export)))
}

print("index width key sign legacyMAE currentMAE AdobeMAE")
for i in 0 ... 1 {
    let info = try await engine.open(URL(filePath: args[i + 1]))
    var initial = EditRecipe()
    initial[.exposure] = 0.25
    initial[.contrast] = 12
    initial[.highlights] = -18
    initial[.shadows] = 22
    initial[.whites] = 8
    for (key, field) in controls {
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
            let reference = try await render(expected)
            let actual = try await render(recipe.apply(to: initial))
            recipe.importedToneFields = nil
            let legacy = try await render(recipe.apply(to: initial))
            var adobe = "NA"
            if args.count == 4 {
                let file = URL(filePath: args[3]).appending(path: "\(i)-\(key)-\(direction).tif")
                guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
                      let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
                else { throw CocoaError(.fileReadCorruptFile) }
                adobe = try String(mae(actual, sample(image)))
            }
            print(i, info.pixelSize.width, key, direction, mae(legacy, reference), mae(actual, reference), adobe)
            guard actual == reference else { throw CocoaError(.fileReadCorruptFile) }
        }
    }
}
