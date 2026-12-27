// B033. Use a private scratch directory with aliases to the originals.
import Foundation
import RedlampDocument
import RedlampEngine
import RedlampEngineAPI
import RedlampLibrary
import RedlampServices
@testable import RedlampUI

@main @MainActor
enum MixedSync {
    struct Failure: Error { let operation: String }
    static func check(_ condition: Bool, _ name: String) throws {
        if !condition {
            throw Failure(operation: name)
        }
    }

    static func main() async throws {
        let folder = URL(filePath: CommandLine.arguments[1], directoryHint: .isDirectory)
        let files = ["0.ARW", "1.ARW", "2.ARW", "3.JPG"].map { folder.appending(path: $0) }
        let store = SidecarStore()
        var initial = [EditRecipe]()
        for (i, url) in files.enumerated() {
            let meta = PhotoMetadataReader.read(url: url)
            print(i, meta?.model ?? url.pathExtension)
            guard !FileManager.default.fileExists(atPath: store.url(for: url).path)
            else { throw Failure(operation: "Non-empty test folder") }
            var recipe = EditRecipe()
            recipe.crop = CropRect(left: 0.02 * Double(i + 1), top: 0.12, right: 0.8, bottom: 0.9)
            recipe.whiteBalanceMode = .custom
            recipe[.temperature] = Double(4800 + 300 * i)
            recipe[.tint] = Double(10 + i)
            recipe[.exposure] = Double(i) / 4
            recipe[.contrast] = Double(i)
            let gradient = LinearMask(start: ImagePoint(x: 0.2, y: 0.4), end: ImagePoint(x: 0.7, y: 0.9))
            recipe.masks = [MaskLayer(name: "own-\(i)", components: [MaskComponent(shape: .linear(gradient))])]
            try store.save(Sidecar(recipe: recipe), for: url)
            initial.append(recipe)
        }
        let engine = try RedlampEngine(decoder: InProcessDecoder(), worker: true)
        let model = EditorModel(
            engine: engine,
            thumbnailLoader: ThumbnailLoader(
                packs: ThumbnailPacks(directory: folder.appending(path: "cache")),
                decode: { _, _ in nil },
            ),
        )
        model.makeWorkerEngine = { try? RedlampEngine(decoder: InProcessDecoder(), worker: true) }
        for file in files {
            model.library.insert(LibraryItem(url: file))
        }
        model.select(files[0])
        for _ in 0 ..< 1500 where model.info?.url != files[0] {
            try await Task.sleep(for: .milliseconds(20))
        }
        try check(model.info?.url == files[0], "Open source")
        model.selectAllPhotos()
        try check(model.selectedPhotos.count == 4, "Select mixed")
        model.setValue(.exposure, 1.25)
        model.setValue(.contrast, 48)
        model.copySelection = SettingsSelection(items: ["basic.exposure"], masks: false)
        model.syncSettings()
        await model.settingsSync.idle()
        for i in 1 ... 3 {
            let actual = try store.loadThrowing(for: files[i])?.recipe
            var expected = initial[i]
            expected[.exposure] = 1.25
            expected.exposureAnchor = actual?.exposureAnchor
            try check(actual == expected, "Only exposure on \(i)")
        }
        model.undoSync()
        await model.settingsSync.idle()
        for i in 1 ... 3 {
            try check(store.loadThrowing(for: files[i])?.recipe == initial[i], "Undo \(i)")
        }
        model.copySelection = SettingsSelection(items: ["basic.contrast"], masks: false)
        model.syncSettings()
        await model.settingsSync.idle()
        for i in 1 ... 3 {
            let actual = try store.loadThrowing(for: files[i])?.recipe
            var expected = initial[i]
            expected[.contrast] = 48
            expected.exposureAnchor = actual?.exposureAnchor
            try check(actual == expected, "Only contrast on \(i)")
        }
        model.undoSync()
        await model.settingsSync.idle()
        for i in 1 ... 3 {
            try check(store.loadThrowing(for: files[i])?.recipe == initial[i], "Second undo \(i)")
        }
        print("Mixed selection, targeted edits and undo PASS")
        await engine.releaseResources()
    }
}
