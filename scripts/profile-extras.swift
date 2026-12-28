// B092. Compare local creative profiles on a cropped photograph, without writing edits.
import CoreGraphics
import Foundation
import RedlampEngine
import RedlampEngineAPI
import RedlampServices

let engine = try RedlampEngine(decoder: InProcessDecoder(), cameraProfiles: .user)
for input in CommandLine.arguments.dropFirst() {
    let info = try await engine.open(URL(filePath: input))
    let available = await engine.cameraProfileLooks()
    print(info.model ?? "bitmap", available.count, "partial", available.filter { !$0.leftOut.isEmpty }.count)
    for name in ["B&W 02", "Modern 03"] {
        guard let item = available.first(where: { $0.reference.name == name }), item.leftOut.isEmpty,
              item.reference.version == 3, let prior = item.priorSettingsReference ?? item.legacyReference else {
            print("missing", name, available.filter { $0.reference.name.contains("02") }.map(\.reference.name))
            throw CocoaError(.fileReadCorruptFile)
        }
        func pixels(_ reference: BaseLookReference, _ amount: Double) async throws -> Data {
            var recipe = EditRecipe()
            recipe.crop = CropRect(left: 0.12, top: 0.05, right: 0.82, bottom: 0.87)
            recipe.treatment = item.isMonochrome ? .blackAndWhite : .color
            recipe.baseLook = reference.withAmount(amount)
            let image = try await engine.renderStill(StillRequest(recipe: recipe, maxLongEdge: 720))
            return image.dataProvider!.data! as Data
        }
        for amount in [0.0, 50, 100, 200] {
            let a = try await pixels(item.reference, amount)
            let b = try await pixels(prior, amount)
            let delta = zip(a, b).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
            print(name, amount, "MAE", Double(delta) * 4 / Double(a.count * 3))
            guard (amount == 0) == (delta == 0) else { throw CocoaError(.fileReadCorruptFile) }
        }
    }
}
