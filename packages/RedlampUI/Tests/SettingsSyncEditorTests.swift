import Foundation
import RedlampDocument
import RedlampEngineAPI
import Testing
@testable import RedlampUI

/// A batch of Settings Sync reaching the photo open in the editor changes it there, as a step of
/// its history, rather than writing its sidecar behind the editor (CONC-06); a photo edited
/// between the batch's read and its write is left as it was edited.
@MainActor
struct SettingsSyncEditorTests {
    private let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private let a: URL
    private let b: URL
    private let c: URL
    private let store = SidecarStore()
    private let engine = StubEngine()
    private let worker = StubEngine()
    private let model: EditorModel

    init() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        (a, b, c) = (folder.appending(path: "A.ARW"), folder.appending(path: "B.ARW"), folder.appending(path: "C.ARW"))
        model = EditorModel(engine: engine)
        model.makeWorkerEngine = { [worker] in worker }
        [a, b, c].forEach { model.library.insert(LibraryItem(url: $0)) }
        model.copySelection = .default
    }

    private func open(_ url: URL) async throws {
        model.select(url, keepingSelection: true)
        for _ in 0 ..< 2000 where model.info?.url != url || model.isLoading {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(model.info?.url == url)
    }

    /// A open with Exposure 1, and A, B and C selected.
    private func start() async throws {
        try await open(a)
        model.setValue(.exposure, 1)
        model.selectAllPhotos()
    }

    private func prepared(pristine: Bool = false) async throws -> DesktopSession {
        for url in [a, b, c] {
            try SourcesSandbox.jpeg(number: 1).write(to: url)
        }
        if pristine {
            try await open(a)
            model.selectAllPhotos()
        } else {
            try await start()
        }
        let session = DesktopSession()
        try session.authorize(model, service: "agy", preview: false, suggestions: true)
        try await session.review.propose(id: UUID()) { _ in
            Data(#"{"adjustments":[{"key":"basic.exposure","value":1.5}]}"#.utf8)
        }
        try await session.review.prepareBatch()
        try #require(session.review.batch.items.count == 3)
        #expect(worker.discardedPhotos == 2)
        #expect(engine.discardedPhotos == 0)
        #expect(engine.trimmedNeighbors >= 2)
        return session
    }

    @Test func `batch undo restores a pristine RAW without adding an exposure anchor`() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = try await prepared(pristine: true)
        let baseline = model.recipe
        try #require(baseline.exposureAnchor == nil)
        try session.review.applyBatch()
        await model.settingsSync.idle()
        #expect(model.recipe.exposureAnchor != nil)
        model.undoSync()
        await model.settingsSync.idle()
        #expect(model.recipe == baseline)
        #expect(model.history[model.historyIndex].recipe == baseline)
    }

    @Test func `reviewed changes use per-photo deltas and one undo includes the active photo`() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        var existing = EditRecipe()
        existing[.contrast] = 18
        try store.save(Sidecar(recipe: existing), for: c)
        let session = try await prepared()
        let batch = session.review.batch
        #expect(!batch.included.contains(PhotoAddress(url: c)))
        #expect(batch.included.count == 2)
        #expect(!session.review.canAccept)
        try session.review.applyBatch()
        await model.settingsSync.idle()
        #expect(model.settingsSync.changedCount == 2)
        #expect(model.settingsSync.canUndoAssistantBatch)
        #expect(model.recipe[.exposure] == 1.5)
        #expect(store.load(for: b)?.recipe[.exposure] == 0.5)
        #expect(store.load(for: c)?.recipe == existing)
        model.undoSync()
        await model.settingsSync.idle()
        #expect(model.recipe[.exposure] == 1)
        #expect(store.load(for: b) == nil)
        #expect(store.load(for: c)?.recipe == existing)
        #expect(!model.settingsSync.canUndoAssistantBatch)
    }

    @Test func `review ignores edits made during review and undo keeps later manual changes`() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = try await prepared()
        var manual = EditRecipe()
        manual[.shadows] = 30
        try store.save(Sidecar(recipe: manual), for: c)
        try session.review.applyBatch()
        await model.settingsSync.idle()
        #expect(model.settingsSync.changedCount == 2)
        #expect(store.load(for: c)?.recipe == manual)
        model.setValue(.exposure, 2)
        model.undoSync()
        await model.settingsSync.idle()
        #expect(model.recipe[.exposure] == 2)
        #expect(store.load(for: b) == nil)
        #expect(store.load(for: c)?.recipe == manual)
    }

    @Test func `excluding everything and disconnecting cannot change any photo`() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = try await prepared()
        for row in session.review.batch.items {
            session.review.batch.include(row, false)
        }
        #expect(throws: AdjustmentReview.Failure.self) { try session.review.applyBatch() }
        session.stop()
        #expect(session.review.batch.items.isEmpty)
        #expect(model.recipe[.exposure] == 1)
        #expect(store.load(for: b) == nil && store.load(for: c) == nil)
    }

    @Test func `reviewed selection can retry after cancellation and disconnect`() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = try await prepared(pristine: true)
        let baseline = model.recipe
        let review = session.review
        review.batch.reset()
        let pending = Task { try await review.prepareBatch() }
        pending.cancel()
        do {
            try await pending.value
            Issue.record("A cancelled preview finished")
        } catch {}
        #expect(review.batch.items.isEmpty && !review.batch.preparing)
        try await review.prepareBatch()
        review.batch.selectSuggested(in: 1, include: false)
        #expect(review.batch.included.isEmpty)
        session.stop()
        #expect(throws: AdjustmentReview.Failure.self) { try review.applyBatch() }
        #expect(model.recipe == baseline)
        for photo in [a, b, c] {
            #expect(store.load(for: photo) == nil)
        }
        try session.authorize(model, service: "agy", preview: false, suggestions: true)
        try await review.propose(id: UUID()) { _ in
            Data(#"{"adjustments":[{"key":"basic.contrast","value":12}]}"#.utf8)
        }
        try await review.prepareBatch()
        let batch = review.batch
        batch.selectSuggested(in: 1, include: true)
        try batch.include(#require(batch.items.first { $0.id.url == c }), false)
        try review.applyBatch()
        await model.settingsSync.idle()
        #expect(model.settingsSync.changedCount == 2)
        session.stop()
        await model.saves.wait(for: a)
        let disk = SidecarStore()
        #expect(disk.load(for: b)?.recipe[.contrast] == 12)
        #expect(disk.load(for: c) == nil)
        model.undoSync()
        await model.settingsSync.idle()
        await model.saves.wait(for: a)
        #expect(model.recipe == baseline)
        let restarted = EditorModel(engine: StubEngine())
        for url in [a, b, c] {
            restarted.library.insert(LibraryItem(url: url))
            restarted.select(url)
            for _ in 0 ..< 400 where restarted.info?.url != url || restarted.isLoading {
                try await Task.sleep(for: .milliseconds(5))
            }
            try #require(restarted.info?.url == url)
            #expect(restarted.recipe == baseline)
        }
    }

    private func subject(_ hash: String) -> AIMask {
        AIMask(
            kind: .subject, provider: "stub", revision: 1, analysisHash: hash,
            center: ImagePoint(x: 0.5, y: 0.5), bitmap: MaskBitmap(sha256: hash, width: 4, height: 4),
        )
    }

    /// Opens `url` in the editor, gives it Exposure 3 and goes back to A, its save landed.
    private func edit(_ url: URL) async {
        try? await open(url)
        model.setValue(.exposure, 3)
        try? await open(a)
        model.saveNow()
        await model.saves.wait(for: url)
    }

    private let damaged = Data(#"{"format":"app.redlamp.edit","recipe":{"version":3,"#.utf8)

    private func damage(_ url: URL) {
        try? damaged.write(to: store.editURL(for: url))
    }

    @Test func `a sync reaches a photo opened while its edit is worked out as a step of the editor's history`(
    ) async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try await start()
        model.settingsSync.beforeWriting = { [self] url in
            if url == b {
                try? await open(b)
            }
        }
        model.syncSettings()
        await model.settingsSync.idle()

        #expect(model.info?.url == b)
        #expect(model.recipe[.exposure] == 1, "the editor shows the sync")
        #expect(model.history.last?.name == "Sync Settings")
        #expect(store.load(for: c)?.recipe[.exposure] == 1, "C, in the background")
        model.undo()
        #expect(model.recipe[.exposure] == 0, "the editor's Undo takes it back")
    }

    @Test func `a sync reaches a photo opened before the batch gets to it as a step of the editor's history`(
    ) async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try await start()
        model.settingsSync.beforeWriting = { [self] url in
            if url == b {
                try? await open(c)
            }
        }
        model.syncSettings()
        await model.settingsSync.idle()

        #expect(model.info?.url == c)
        #expect(model.recipe[.exposure] == 1)
        #expect(model.history.last?.name == "Sync Settings")
        #expect(store.load(for: b)?.recipe[.exposure] == 1)
    }

    /// The batch's save of B waits on the save queue behind a slow save of C; B opens meanwhile.
    @Test func `a photo opened while the sync's save of it is on its way is read after the save`() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try await start()
        let presenter = SidecarIOOffMainTests.SlowPresenter(store.url(for: c))
        NSFileCoordinator.addFilePresenter(presenter)
        model.settingsSync.beforeWriting = { [self] url in
            guard url == b else { return }
            model.saves.enqueue(.metadata { $0.rating = 2 }, for: c)
            Task { model.select(b, keepingSelection: true) }
        }
        model.syncSettings()
        await model.settingsSync.idle()
        for _ in 0 ..< 2000 where model.info?.url != b || model.isLoading {
            try await Task.sleep(for: .milliseconds(5))
        }
        await Task.detached { NSFileCoordinator.removeFilePresenter(presenter) }.value

        #expect(model.info?.url == b)
        #expect(model.recipe[.exposure] == 1, "the editor read B after the sync saved it")
        #expect(store.load(for: b)?.recipe == model.recipe)
    }

    @Test func `Update AI Masks across the selection updates a photo opened meanwhile in the editor`() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        engine.computed = [subject("editor")]
        worker.computed = [subject("worker")]
        try await start()
        await model.createAIMask(.subject)
        model.syncSettings()
        await model.settingsSync.idle()
        engine.computed = [subject("editor, updated")]
        worker.computed = [subject("worker, updated")]
        model.settingsSync.beforeWriting = { [self] url in
            if url == b {
                try? await open(b)
            }
        }
        await model.updateAIMasksInSelection()
        await model.settingsSync.idle()

        #expect(model.info?.url == b)
        #expect(model.history.last?.name == "Update AI Masks")
        guard case let .ai(mask)? = model.recipe.masks.first?.components.first?.shape else {
            Issue.record("B has no AI mask")
            return
        }
        #expect(mask.analysisHash == "editor, updated", "computed by the editor for B")
    }

    @Test func `Undo Sync puts the open photo back as a step of the editor's history`() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try await start()
        model.syncSettings()
        await model.settingsSync.idle()
        try await open(b)
        try #require(model.recipe[.exposure] == 1)

        model.undoSync()
        await model.settingsSync.idle()
        #expect(model.recipe[.exposure] == 0, "the editor shows B put back")
        #expect(model.history.last?.name == "Undo Sync Settings")
        #expect(store.load(for: c) == nil, "C, in the background")
    }

    @Test func `Undo Sync leaves a photo edited between its read and its write as it was edited`() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try await start()
        model.syncSettings()
        await model.settingsSync.idle()
        model.settingsSync.beforeWriting = { [self] url in
            if url == b {
                await edit(b)
            }
        }
        model.undoSync()
        await model.settingsSync.idle()

        #expect(store.load(for: b)?.recipe[.exposure] == 3)
        #expect(store.load(for: c) == nil)
    }

    @Test func `a sync leaves a photo edited between its read and its write as it was edited`() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try await start()
        model.copySelection = SettingsSelection(items: ["basic.contrast"], masks: false)
        model.setValue(.contrast, 20)
        model.settingsSync.beforeWriting = { [self] url in
            if url == b {
                await edit(b)
            }
        }
        model.syncSettings()
        await model.settingsSync.idle()

        #expect(store.load(for: b)?.recipe[.exposure] == 3, "the edit made meanwhile is kept")
        #expect(model.settingsSync.report?.contains("edited while") == true)
        #expect(store.load(for: c)?.recipe[.contrast] == 20)
        model.copySelection = .default
    }

    /// DATA-18: nothing ever writes over a sidecar that can't be read, even one damaged after the
    /// batch read it.
    @Test func `neither a sync nor its undo writes over a sidecar that stopped reading after the batch read it`(
    ) async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try await start()
        model.syncSettings()
        await model.settingsSync.idle()
        model.settingsSync.beforeWriting = { [self] url in
            if url == b {
                damage(b)
            }
        }
        model.undoSync()
        await model.settingsSync.idle()
        #expect(try Data(contentsOf: store.editURL(for: b)) == damaged, "Undo Sync")
        #expect(model.settingsSync.report?.contains("can't be read") == true)

        try? FileManager.default.removeItem(at: store.url(for: b))
        model.setValue(.exposure, 2)
        model.syncSettings()
        await model.settingsSync.idle()
        #expect(try Data(contentsOf: store.editURL(for: b)) == damaged, "Sync Settings")
        #expect(model.settingsSync.report?.contains("can't be read") == true)
        #expect(store.load(for: c)?.recipe[.exposure] == 2)
    }
}
