import Foundation
import RedlampEngine
import RedlampEngineAPI
import RedlampRecipes

/// Evaluate one unseen RAF against its embedded rendering. No fitting or installation.
@main
struct CinemaCheck {
    static func main() async throws {
        guard CommandLine.arguments.count >= 2, let cinema = BuiltInBaseLooks.package(slot: "cinema") else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let renderer = try RecipeRenderer(engine: RedlampEngine(), library: RecipeLibrary(root: root))
        let profiler = LookProfiler(renderer: renderer)
        let raw = URL(fileURLWithPath: CommandLine.arguments[1])
        var choices: [(String, Recipe?)] = [("Neutral", nil)]
        var packages = [cinema]
        for id in CommandLine.arguments.dropFirst(2) {
            guard let package = BuiltInBaseLooks.package(id: id, version: 1)
            else { throw CocoaError(.fileReadNoSuchFile) }
            packages.append(package)
        }
        for look in packages {
            guard let table = try look.definition().table else { throw CocoaError(.fileReadCorruptFile) }
            var recipe = LookTableImport.recipe(for: table, name: look.name)
            recipe.embeddedBaseLooks = [look]
            recipe.baseLook = look.reference
            renderer.prepare(recipe)
            choices.append((look.name, recipe))
        }
        let results = try await profiler.evaluate([.init(raw: raw, scene: raw.lastPathComponent)], looks: choices)
        for result in results {
            let score = result.rendered
            guard score.samples > 0 else { throw CocoaError(.fileReadCorruptFile) }
            print(
                result.name,
                score.samples,
                "CIEDE2000 mean/p95",
                score.deltaE2000Mean,
                score.deltaE2000P95,
                "matched",
                result.exposureMatched.deltaE2000Mean,
                "EV",
                result.medianExposure,
            )
        }
    }
}
