import Foundation
import RedlampDocument
import RedlampEngine
import RedlampEngineAPI
import RedlampServices
@testable import RedlampLibrary
@testable import RedlampUI

extension Delivery {
    private static func wait(_ stage: String, until ready: () -> Bool) async throws {
        for _ in 0 ..< 1500 {
            if ready() {
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw Failure(stage: stage)
    }

    private static func open(_ root: URL, files: [URL]) async throws -> EditorModel {
        let model = try EditorModel(
            engine: RedlampEngine(decoder: InProcessDecoder(), worker: true),
            thumbnailLoader: ThumbnailLoader(
                packs: ThumbnailPacks(directory: root.appending(path: "cache")),
                decode: { _, _ in nil },
            ),
        )
        model.makeWorkerEngine = { try? RedlampEngine(decoder: InProcessDecoder(), worker: true) }
        model.open([root.appending(path: "photos", directoryHint: .isDirectory)])
        try await wait("folder import") { Set(model.items.map(\.url)) == Set(files) }
        model.showModule(.develop)
        return model
    }

    static func trial() async throws {
        let start = Date()
        func progress(_ message: String) {
            print(String(format: "%.2fs", Date().timeIntervalSince(start)), message)
            fflush(stdout)
        }
        let args = CommandLine.arguments
        try check(args.count == 3, "arguments")
        let root = URL(filePath: args[2], directoryHint: .isDirectory).standardizedFileURL
        let response = root.appending(path: "reply.json")
        if args[1] == "suggest" {
            // This process never opens the photos. Only the two requested numbers can be used.
            let reply = try await AdjustmentProvider.suggest(
                "Set only contrast to +8 and highlights to -12.", for: EditRecipe(), service: "agy",
            )
            try check(AdjustmentReview.parse(reply) == [.contrast: 8, .highlights: -12], "provider reply")
            try reply.write(to: response, options: .withoutOverwriting)
            progress("agy ACP validated")
            return
        }
        try check(["offline", "agy"].contains(args[1]), "mode")
        let files = (0 ..< 7).map { root.appending(path: "photos/frame\($0).ARW") }
        if args[1] == "agy" {
            try await process(root, files, reply: Data(contentsOf: response), progress: progress)
        } else {
            try await process(root, files, reply: nil, progress: progress)
        }
        let fresh = try await open(root, files: files)
        let store = SidecarStore()
        var verified = 0
        for url in files {
            fresh.select(url)
            try await wait("reopen photo") { fresh.info?.url == url && !fresh.isLoading }
            if let saved = try store.loadThrowing(for: url) {
                try check(
                    fresh.recipe == saved.recipe && fresh.recipe[.highlights] == -12 &&
                        fresh.recipe[.contrast] == 8 && fresh.recipe[.texture] == 4,
                    "reopened recipe",
                )
                verified += 1
            } else {
                try check(fresh.recipe[.contrast] == 0 && fresh.recipe[.texture] == 0, "unselected")
            }
        }
        try check(verified == 3, "saved photo count")
        progress("reopened three edits and four untouched photos")
    }

    private static func process(_ root: URL, _ files: [URL], reply: Data?, progress: (String) -> Void) async throws {
        let model = try await open(root, files: files)
        progress("imported seven RAW files")
        var input = StackLibrary()
        var frames = [SoftFrames.Frame]()
        for (i, url) in files.enumerated() {
            let metadata = await Task.detached { PhotoMetadataReader.read(url: url) }.value
            guard let info = metadata, let date = info.captured,
                  info.model == (i < 4 ? "ILCE-7M5" : "ILCE-7CR") else { throw Failure(stage: "camera") }
            let id = input.add(
                url.lastPathComponent,
                at: date.timeIntervalSince1970,
                camera: i < 4 ? 1 : 2,
                shutter: info.shutter,
            )
            let sharpness = try await SharpnessReader.measure(url, imageSize: nil, scheduler: model.library.scheduler)
            frames.append(SoftFrames.Frame(photos: [id], sharpness: sharpness))
        }
        let groups = input.find().photos(.burst)
        guard let race = groups.first(where: { Set($0) == [1, 2, 3, 4] }) else { throw Failure(stage: "burst") }
        let votes = SoftFrames.judge(
            frames,
            bursts: groups.map { $0.map { Int($0 - 1) } },
            moments: [],
            mode: .runsOnly,
        )
        guard let best = race.first(where: { votes.verdict(of: $0) == .proposed }) else { throw Failure(stage: "pick") }
        let chosen = [files[Int(best - 1)], files[best == 2 ? 0 : 1], files[4]]
        for (index, url) in chosen.enumerated() {
            model.click(url, toggling: index > 0)
            try await wait("selection") { model.info?.url == url && !model.isLoading }
        }
        try check(Set(model.selectedPhotos) == Set(chosen), "selected photos")
        progress("burst proposal #\(best), second race frame and high-resolution control selected")
        var expected = [URL: AdjustmentBatch.Item]()
        if let reply {
            let session = DesktopSession()
            defer { session.stop() }
            try session.authorize(model, service: "agy", preview: false, suggestions: true)
            try await session.review.propose(id: UUID()) { _ in reply }
            try await session.review.prepareBatch()
            let batch = session.review.batch
            try check(batch.items.count == chosen.count && batch.included.count == chosen.count, "unsafe preview")
            for item in batch.items {
                try check(item.candidate[.contrast] == 8 && item.candidate[.highlights] == -12, "proposal")
                expected[item.id.url] = item
            }
            progress("reviewed three agy previews")
            try session.review.applyBatch()
            await model.settingsSync.idle()
            try check(model.settingsSync.changedCount == 3, "approval")
        } else {
            let worker = try RedlampEngine(decoder: InProcessDecoder(), worker: true)
            for url in chosen {
                _ = try await worker.open(url)
                var candidate = EditRecipe()
                candidate[.contrast] = 8
                candidate[.highlights] = -12
                var still = StillRequest(recipe: candidate, maxLongEdge: 256)
                still.source = url
                let image = try await worker.renderStill(still)
                try check(max(image.width, image.height) == 256, "local preview")
            }
            progress("reviewed three local previews")
            model.setValue(.contrast, 8)
            model.setValue(.highlights, -12)
            model.copySelection = SettingsSelection(items: ["basic.contrast", "basic.highlights"], masks: false)
            model.syncSettings()
            await model.settingsSync.idle()
            try check(model.settingsSync.changedCount == 2, "sync")
        }
        for url in chosen {
            model.select(url)
            try await wait("manual edit") { model.info?.url == url && !model.isLoading }
            if let item = expected[url], let info = model.info {
                try check(model.recipe == EditorModel.asShot(item.candidate, info), "approved recipe")
                var request = StillRequest(recipe: model.recipe, maxLongEdge: 256)
                request.source = url
                let actual = try await model.engine.renderStill(request)
                guard let a = actual.dataProvider?.data, let b = item.after.dataProvider?.data,
                      actual.width == item.after.width, actual.height == item.after.height,
                      a as Data == b as Data else { throw Failure(stage: "preview pixels") }
            }
            try check(model.recipe[.contrast] == 8 && model.recipe[.highlights] == -12, "before hand edit")
            model.setValue(.texture, 4)
            guard case .saved = model.saveBeforeQuitting(within: .seconds(10)) else { throw Failure(stage: "save") }
            try check(SidecarStore().loadThrowing(for: url)?.recipe == model.recipe, "saved recipe")
        }
        progress("three manual edits saved")
        try await exportAndCheck(root, chosen, recover: true, progress: progress)
    }
}
