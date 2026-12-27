// B017. Build against Release frameworks, then pass representative local RAW and JPEG paths.
// Inspect rendered pixels in memory. Never write to a photo or its sidecar.
import Foundation
import RedlampEngine
import RedlampEngineAPI
import RedlampServices

enum Failure: Error {
    case missingInputs, noPixels, incorrectFallback(Int), correctedBitmap(Int), wrongSource(Int), embeddedReplaced(Int)
}

let engine = try RedlampEngine(decoder: InProcessDecoder(), lensProfiles: .user)

func pixels(_ edit: EditRecipe) async throws -> Data {
    let image = try await engine.renderStill(StillRequest(
        recipe: edit, maxLongEdge: 768, colorSpace: .displayP3, bitsPerComponent: 16, purpose: .export,
    ))
    guard let data = image.dataProvider?.data else { throw Failure.noPixels }
    return data as Data
}

guard CommandLine.arguments.count > 1 else { throw Failure.missingInputs }
for (index, path) in CommandLine.arguments.dropFirst().enumerated() {
    let info = try await engine.open(URL(fileURLWithPath: path))
    let options = await engine.lensProfileOptions(for: info)
    let matches = options.filter { $0.matchesPhoto == true }
    let baseline = try await pixels(EditRecipe())
    var recipe = EditRecipe()
    recipe.lensProfileChoice = .init(setup: .custom, fileName: "unavailable-test-B017.lcp")
    guard try await pixels(recipe) == baseline else { throw Failure.incorrectFallback(index) }
    if !info.isRaw, info.lensCorrection != nil || !options.isEmpty {
        throw Failure.correctedBitmap(index)
    }
    print(
        index,
        info.model ?? "-",
        info.lens ?? "-",
        info.lensCorrection?.source.rawValue ?? "none",
        "matched",
        matches.count,
        "fallback OK",
    )
    for option in matches {
        recipe.lensProfileChoice = option.choice
        let actual = engine.lensCorrection(for: recipe, of: info)
        guard actual?.profileFileName == option.fileName,
              actual?.profileFolder == option.folder else { throw Failure.wrongSource(index) }
        let selected = try await pixels(recipe)
        print("  ", option.folder.rawValue, option.model, "changed", selected != baseline)
        if let embedded = info.lensCorrection, embedded.source != .profile {
            recipe.lensProfileChoice?.setup = .auto
            guard try await pixels(recipe) == baseline else { throw Failure.embeddedReplaced(index) }
        }
    }
    await engine.releaseResources()
}
