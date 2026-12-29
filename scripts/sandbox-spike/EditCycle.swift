import AppKit
import Foundation
import ImageIO
import RedlampDocument
import RedlampEngine
@_spi(Harness) import RedlampEngineAPI
import RedlampServices

/// Standalone acceptance driver, never linked into the product.
@main
@MainActor
final class EditCycle: NSObject, NSApplicationDelegate {
    struct State: Codable {
        let root: WorkingFolder
        let profile: Data
        let destinations: FolderBookmarks
        let destination: String
    }

    private var opened: [URL] = []
    private let fm = FileManager.default
    private let state = URL.applicationSupportDirectory.appending(path: "sandbox-run.json")
    private var log = ""

    static func main() {
        let app = NSApplication.shared
        let delegate = EditCycle()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }

    func application(_: NSApplication, open urls: [URL]) {
        opened += urls
    }

    func applicationDidFinishLaunching(_: Notification) {
        Task {
            try? await Task.sleep(for: .milliseconds(500))
            guard let output = opened.first(where: { $0.lastPathComponent.hasPrefix("out-") }) else { exit(2) }
            do {
                try verify(FolderAccess.isSandboxed, "App Sandbox")
                if output.lastPathComponent == "out-select" {
                    try select()
                } else {
                    let saved = try JSONDecoder().decode(State.self, from: Data(contentsOf: state))
                    if output.lastPathComponent == "out-offline" {
                        try verify(saved.root.resolve() == nil, "offline root unavailable")
                    } else {
                        try await edit(saved, reopening: output.lastPathComponent == "out-reopen")
                    }
                }
                log += "DONE\n"
            } catch {
                log += "ERROR \(error)\n"
            }
            do { try log.write(to: output.appending(path: "report"), atomically: true, encoding: .utf8) } catch {
                exit(2)
            }
            exit(log.hasSuffix("DONE\n") ? 0 : 1)
        }
    }

    private func verify(_ ok: Bool, _ description: String) throws {
        log += (ok ? "PASS " : "FAIL ") + description + "\n"
        if !ok {
            throw CocoaError(.fileReadUnknown)
        }
    }

    private func select() throws {
        guard let source = opened.first(where: { $0.lastPathComponent == "source" }),
              let profiles = opened.first(where: { $0.lastPathComponent == "profiles" }),
              let output = opened.first(where: { $0.lastPathComponent == "export" }) else {
            throw CocoaError(.fileNoSuchFile)
        }
        // RAW looks need a matching base DCP. Use generated test matrices only.
        let matrix = [0.67, -0.06, -0.09, -0.42, 1.24, 0.20, 0.01, 0.21, 0.56]
        for model in ["ILCE-7M5", "ILCE-7CR"] {
            let dcp = SyntheticCameraProfiles.dcp(
                name: "Adobe Standard",
                camera: "Sony " + model,
                colorMatrices: [matrix, matrix],
            )
            try dcp.write(to: profiles.appending(path: model + ".dcp"), options: .withoutOverwriting)
        }
        let look = SyntheticCameraProfiles.xmpLook(
            name: "Sandbox Color", baseProfile: nil, cluster: nil,
            lookTable: .uniform(shift: SIMD3(12, 0.65, 1)),
        )
        try look.write(to: profiles.appending(path: "test.xmp"), options: .withoutOverwriting)
        let root = WorkingFolder.make(for: source)
        var destinations = FolderBookmarks()
        try verify(root.isSecurityScoped && destinations.remember(output), "scoped original and export")
        guard let profile = FolderAccess.bookmark(for: profiles, readOnly: true) else {
            throw CocoaError(.fileReadNoPermission)
        }
        let saved = State(root: root, profile: profile, destinations: destinations, destination: output.path)
        try fm.createDirectory(at: state.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(saved).write(to: state, options: .atomic)
    }

    private func edit(_ saved: State, reopening: Bool) async throws {
        try verify(FolderAccess.reach(saved.destination) == .refused, "no implicit export access")
        guard let root = saved.root.resolve(), let profile = FolderAccess.resolve(saved.profile) else {
            throw CocoaError(.fileReadNoPermission)
        }
        let source = FolderAccess.Scope(root.url)
        let profiles = FolderAccess.Scope(profile.url)
        let destinations = saved.destinations.restored(for: [saved.destination])
        defer { withExtendedLifetime((source, profiles, destinations)) {} }
        guard let output = destinations.values.first?.url else { throw CocoaError(.fileWriteNoPermission) }
        try verify(source.started && profiles.started, "restored source and profile")
        let test = profile.url.appending(path: "forbidden")
        try verify((try? Data([1]).write(to: test, options: .withoutOverwriting)) == nil, "read-only profile directory")
        let library = CameraProfileLibrary(locations: .init(cameraRaw: nil, userCameraRaw: nil, chosen: [profile.url]))
        let engine = try RedlampEngine(decoder: DecodeServiceClient(), cameraProfiles: library, worker: true)
        let raw = source.url.appending(path: "sample.ARW")
        let info = try await engine.open(raw)
        try verify(info.isRaw, "XPC decoded RAW")
        let catalog = await engine.cameraProfileCatalog()
        guard let look = catalog.looks.first(where: { $0.reference.name == "Sandbox Color" }) else {
            log += "No matching synthetic profile, \(catalog.looks.count) available, \(catalog.unavailable)\n"
            throw CocoaError(.fileReadCorruptFile)
        }
        var recipe = EditRecipe()
        recipe[.exposure] = 0.75
        recipe.baseLook = look.reference
        let store = SidecarStore()
        if !reopening {
            try store.save(Sidecar(recipe: recipe, metadata: PhotoMetadata(rating: 4)), for: raw)
        }
        guard let loaded = try store.loadThrowing(for: raw) else { throw CocoaError(.fileNoSuchFile) }
        try verify(
            loaded.recipe[.exposure] == 0.75 && loaded.recipe.baseLook == look.reference &&
                loaded.metadata?.rating == 4,
            "sidecar exposure, profile, rating",
        )
        var settings = ExportSettings()
        settings.setFormat(.png)
        settings.sizing.mode = .longEdge
        settings.sizing.longEdge = 960
        let image = try await engine.renderStill(settings.stillRequest(
            recipe: loaded.recipe,
            source: raw,
            size: info.pixelSize,
        ))
        let baseline = try await engine.renderStill(settings.stillRequest(
            recipe: EditRecipe(),
            source: raw,
            size: info.pixelSize,
        ))
        guard let originalPixels = baseline.dataProvider?.data, let changed = image.dataProvider?.data else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try verify(!CFEqual(originalPixels, changed), "edits affect rendered pixels")
        let file = output.appending(path: reopening ? "after.png" : "before.png")
        try ImageExporter.write(
            image,
            to: file,
            settings: settings,
            source: raw,
            expected: .absent,
            reading: engine.files,
        )
        guard let input = CGImageSourceCreateWithURL(file as CFURL, nil),
              let result = CGImageSourceCreateImageAtIndex(input, 0, nil)
        else { throw CocoaError(.fileReadCorruptFile) }
        try verify(max(result.width, result.height) == 960, "PNG size and readback")
        let bytes = try Data(contentsOf: file)
        do {
            try ImageExporter.write(
                image,
                to: file,
                settings: settings,
                source: raw,
                expected: .absent,
                reading: engine.files,
            )
            throw CocoaError(.fileWriteUnknown)
        } catch is ExportError {
            try verify(Data(contentsOf: file) == bytes, "existing output preserved")
        }
        if reopening {
            let first = output.appending(path: "before.png")
            guard let original = CGImageSourceCreateWithURL(first as CFURL, nil),
                  let check = CGImageSourceCreateImageAtIndex(original, 0, nil),
                  let a = check.dataProvider?.data,
                  let b = result.dataProvider?.data else { throw CocoaError(.fileReadCorruptFile) }
            try verify(CFEqual(a, b), "same pixels after restart")
            try fm.removeItem(at: state)
        }
        await engine.releaseResources()
    }
}
