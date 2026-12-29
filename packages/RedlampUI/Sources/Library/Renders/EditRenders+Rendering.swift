import CoreGraphics
import Foundation
import RedlampDocument
import RedlampEngineAPI
import RedlampLibrary
import RedlampRecipes

extension EditRenders {
    /// Starts rendering the next photo that needs it, `focus`'s rows first, unless one is rendering.
    func renderNext(_ focus: [Int]) {
        guard current == nil else { return }
        if engineBytes > Self.engineBudget {
            releaseEngine()
        }
        guard isRunning, isWindowOpen, makeEngine != nil, let next = nextRender(focus) else {
            releaseEngineWhenIdle()
            return
        }
        idleRelease?.cancel()
        idleRelease = nil
        let task = Task { [weak self] in
            guard let self else { return }
            await render(next.item, key: next.key, store: next.store, digest: next.digest)
        }
        current = (next.item.address, task)
    }

    /// Renders `item`'s edit, whose digest was read as `digest`, and stores its tiers: the sidecar read
    /// again with its masks' bitmaps, the photo opened and its edit rendered at the preview tier's size,
    /// each step once `mayGoOn` says so, then both tiers made from that render off the main thread, and the
    /// edit recorded in the index as rendered, for the file's other photos read with the same edit too.
    private func render(_ item: LibraryItem, key: ContentKey, store: PhotoStore, digest: EditDigest) async {
        let (url, photo) = (item.url, item.address)
        defer {
            current = nil
            schedulePump()
        }
        // Don't keep a sidecar's mask bitmaps open through a long export.
        guard await mayGoOn(rendering: photo) else { return }
        let sidecars = library.sidecars
        let loaded = try? await scheduler.run(.background) {
            sidecars.store(for: url).load(for: url)?[edit: photo.version]?.recipe
        }
        guard !Task.isCancelled else { return }
        guard let recipe = loaded ?? nil, EditDigest(rendering: recipe) == digest else {
            // Changed since it was read: read again.
            if known[photo]?.digest == digest {
                set(photo, nil)
                revisit(photo)
            }
            return
        }
        guard await mayGoOn(rendering: photo), let engine = await workerEngine(), !Task.isCancelled else { return }
        let opening = ContinuousClock.now
        stepRunning = true
        engine.expect(recipe.rawRevision, for: url)
        let opened = try? await engine.open(url)
        stepRunning = false
        guard !Task.isCancelled else { return }
        guard let info = opened else { return failed(photo, digest) }
        var step = Statistics.Step(
            pixels: info.pixelSize.width * info.pixelSize.height, opening: Self.seconds(.now - opening), rendering: 0,
            storing: 0,
        )
        engineBytes += step.pixels * 32 / 3
        if !engine.canRender(recipe.baseLook), let look = editor?.recipes.library.definition(for: recipe.baseLook) {
            engine.registerBaseLook(look)
        }
        // Without its look the engine renders the edit without it, which would be kept under its digest.
        guard engine.canRender(recipe.baseLook) else { return failed(photo, digest) }
        var request = StillRequest(
            recipe: EditorModel.asShot(recipe, info), maxLongEdge: PhotoStore.Tier.preview.pixelSize,
            colorSpace: .displayP3, purpose: .preview,
        )
        request.source = url
        guard await mayGoOn(rendering: photo) else { return }
        let rendering = ContinuousClock.now
        stepRunning = true
        let rendered = try? await engine.renderStill(request)
        stepRunning = false
        guard !Task.isCancelled else { return }
        guard let image = rendered else { return failed(photo, digest) }
        step.rendering = Self.seconds(.now - rendering)
        let storing = ContinuousClock.now
        let keeping = claims(of: key, except: photo).union([digest])
        let (size, modified) = (item.size, item.modified)
        let stored = try? await scheduler.run(.background) {
            Self.store(image, key: key, edit: digest, size: size, modified: modified, in: store, keeping: keeping)
        }
        guard !Task.isCancelled, let stored else { return }
        guard stored else { return failed(photo, digest) }
        step.storing = Self.seconds(.now - storing)
        statistics.steps.append(step)
        statistics.rendered += 1
        guard let entry = known[photo], entry.digest == digest, entry.state == .unrendered else { return }
        let photos = [photo] + sharing(entry, with: photo)
        for rendered in photos {
            settle(rendered, as: .rendered)
        }
        notify(photos)
        record(photos.map { Record(photo: $0, sidecarModified: item.sidecarModified, digest: digest) })
    }

    /// A render that couldn't be made, for `photo` and the file's other photos read with the same edit.
    private func failed(_ photo: PhotoAddress, _ digest: EditDigest) {
        statistics.failed += 1
        guard let entry = known[photo], entry.digest == digest else { return }
        for failed in [photo] + sharing(entry, with: photo) {
            settle(failed, as: .failed)
        }
    }

    /// Both tiers of `image`, a render of `edit`, stored for the photo `key` names, as its file was
    /// (`size` bytes, modified at `modified`); then its renders of edits other than `keeping`'s go.
    nonisolated static func store(
        _ image: CGImage, key: ContentKey, edit: EditDigest, size: Int64, modified: Date, in store: PhotoStore,
        keeping: Set<EditDigest>,
    ) -> Bool {
        let encoder = StoreImageEncoder()
        guard let grid = encoder.encode(image, for: .grid), let preview = encoder.encode(image, for: .preview),
              store.store(grid, for: key, tier: .grid, edit: edit, size: size, modified: modified),
              store.store(preview, for: key, tier: .preview, edit: edit, size: size, modified: modified)
        else { return false }
        store.removeEdits(of: key, keeping: keeping)
        return true
    }

    // MARK: - Keeping out of Develop's way

    /// Waits until a render's next step may run: no export runs and no dialog is open; Develop isn't
    /// shown, or it has asked for no frame for `developQuiet` and isn't opening a photo; no thumbnail on
    /// screen waits; the Mac isn't hot or saving power; and renders aren't paused, nor the window closed.
    /// False when the render is to stop instead: it was cancelled, or its photo opened in Develop.
    private func mayGoOn(rendering photo: PhotoAddress) async -> Bool {
        let started = ContinuousClock.now
        var waited = false
        defer {
            if waited {
                statistics.waits += 1
                statistics.waited += .now - started
            }
        }
        while !Task.isCancelled, !isOpenInDevelop(photo) {
            if isRunning, isWindowOpen, isDevelopQuiet, scheduler.load().waiting[.onScreen, default: 0] == 0,
               WorkScheduler.isRelaxed() {
                return true
            }
            // A paused render still counts as current, so the normal idle timer
            // won't fire. Drop its session and let the pump retry the same edit.
            if engine != nil, .now - started >= engineIdle {
                revisit(photo)
                releaseEngine()
                return false
            }
            waited = true
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    private var isDevelopQuiet: Bool {
        guard let editor else { return true }
        guard !editor.isModalDialogOpen, editor.exportStatus == nil, !editor.batchExport.isRunning else { return false }
        guard editor.module == .develop else { return true }
        return !editor.isLoading && developActive.map { .now - $0 >= Self.developQuiet } ?? true
    }

    // MARK: - The engine

    /// The engine renders are made in, made off the main thread when there's none.
    private func workerEngine() async -> (any EditingEngine)? {
        if let engine {
            return engine
        }
        guard let makeEngine else { return nil }
        let made = await Task.detached(priority: .utility) { makeEngine() }.value
        engine = made
        statistics.engines += made == nil ? 0 : 1
        return made
    }

    /// Lets the engine go after `engineIdle` with nothing to render.
    private func releaseEngineWhenIdle() {
        guard engine != nil, idleRelease == nil else { return }
        idleRelease = Task { [weak self, engineIdle] in
            try? await Task.sleep(for: engineIdle)
            guard let self, !Task.isCancelled, current == nil else { return }
            idleRelease = nil
            releaseEngine()
        }
    }

    /// Lets the engine go, freed off the main thread: freeing its photos' GPU memory takes milliseconds.
    /// Only once no render holds it, or the render frees it on the main thread when it ends.
    func releaseEngine() {
        guard let released = engine else { return }
        engine = nil
        engineBytes = 0
        Task.detached(priority: .utility) { withExtendedLifetime(released) {} }
    }

    nonisolated static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }
}

/// Limit both full-size ImageIO reads and one-shot render engines. Compare
/// needs two slots. A cancelled read holds its slot until it actually exits.
@MainActor
final class FullPhotoSlots {
    private var available = 2
    private var waiting: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

    func acquire() async -> Bool {
        guard !Task.isCancelled else { return false }
        if available > 0 {
            available -= 1
            return true
        }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { waiting.append((id, $0)) }
        } onCancel: {
            Task { @MainActor in
                if let index = self.waiting.firstIndex(where: { $0.id == id }) {
                    self.waiting.remove(at: index).continuation.resume(returning: false)
                }
            }
        }
    }

    func release() {
        if waiting.isEmpty {
            available += 1
        } else {
            waiting.removeFirst().continuation.resume(returning: true)
        }
    }
}

/// A loupe result carries the recipe that actually produced its pixels.
/// A cropped or turned version can have different dimensions from its original.
struct LibraryFullPhoto {
    let image: CGImage
    let edit: EditDigest?
    var pixelSize: CGSize?
}

extension EditorModel {
    /// Loupe and Compare use the same loader. Never let a late original replace
    /// an edited preview, and never open another file in Develop's engine.
    func fullPhoto(
        for item: LibraryItem, expectedSize: CGSize?, space: CGColorSpace?, fitEdge: Int? = nil,
        provisional: (@MainActor @Sendable (CGImage) -> Void)? = nil,
    ) async -> LibraryFullPhoto? {
        let url = item.url
        if library.needsDownload(url) {
            guard let originals, await (try? originals.local(url, priority: .open)) != nil else { return nil }
        } else if !item.isLocal {
            return nil
        }
        let slots = editRenders.fullPhotoSlots
        guard await slots.acquire() else { return nil }
        defer { slots.release() }
        guard !Task.isCancelled else { return nil }
        let scheduler = library.scheduler
        if SupportedFormats.isRaw(url), editRenders.makeEngine != nil {
            return await sensorPhoto(item, edge: fitEdge, space: space, provisional: provisional)
        }
        guard fitEdge == nil else { return nil }
        // A disk listing can discover the sidecar before its edit badge arrives.
        if item.hasEdits || item.hasSidecar || item.version != nil {
            let sidecars = library.sidecars
            let loaded = try? await scheduler.run(.onScreen) {
                sidecars.store(for: url).load(for: url)?[edit: item.version]?.recipe
            }
            guard let recipe = loaded ?? nil, !recipe.requiresNewerProcess, !Task.isCancelled else { return nil }
            if !recipe.isPristine {
                guard let digest = EditDigest(rendering: recipe) else { return nil }
                return await renderDetail(url, recipe: recipe, digest: digest, space: space)
            }
        }
        let engine = engine
        let result = try? await scheduler.run(.onScreen) { () -> CGImage? in
            var size = expectedSize
            if size == nil, let header = PhotoDetails(reading: url),
               let width = header.width, let height = header.height, width > 0, height > 0 {
                size = CGSize(width: width, height: height)
            }
            let edge = size.map { Int(max($0.width, $0.height)) } ?? 1 << 14
            guard let decoded = engine.decodeThumbnail(for: url, maxPixelSize: edge) else { return nil }
            if let size, CGFloat(decoded.width) < size.width || CGFloat(decoded.height) < size.height {
                return nil
            }
            return decoded
        }
        guard !Task.isCancelled else { return nil }
        if let image = result ?? nil {
            let drawn = try? await scheduler.run(.onScreen) { GridThumbnails.drawn(image, in: space) }
            return drawn.map { LibraryFullPhoto(image: $0, edit: nil) }
        }
        // Some RAW files contain only a small JPEG. Use the sensor render if available.
        guard SupportedFormats.isRaw(url), !Task.isCancelled else { return nil }
        return await renderDetail(url, recipe: EditRecipe(), digest: nil, space: space)
    }

    /// Fit and 1:1 use the same RAW recipe even when the embedded JPEG is large
    /// enough for 1:1. The embedded crop is not the sensor's active rectangle.
    private func sensorPhoto(
        _ item: LibraryItem,
        edge: Int?,
        space: CGColorSpace?,
        provisional: (@MainActor @Sendable (CGImage) -> Void)?,
    ) async -> LibraryFullPhoto? {
        let url = item.url
        guard !item.isSettling, item.sidecarIsLocal else { return nil }
        await saves.wait(for: url)
        await settingsSync.wait(for: url)
        guard !Task.isCancelled else { return nil }
        let store = library.sidecars.store(for: url)
        guard let read = try? await library.scheduler.run(.onScreen, {
            OpenedSidecar(url, in: store)
        }), !read.failed, read.protection == nil, !Task.isCancelled else { return nil }

        let recipe: EditRecipe
        let alreadyOpen = info?.url == url && openVersion == item.version && opening == nil && selection == url
        if alreadyOpen {
            // Includes unsaved changes and any Lightroom conversion already applied.
            recipe = self.recipe
        } else if let saved = read.sidecar?[edit: item.version] {
            recipe = saved.recipe
        } else {
            guard item.version == nil, !item.hasEdits, !item.hasSidecar else { return nil }
            recipe = EditRecipe()
        }
        guard !recipe.requiresNewerProcess, let digest = EditDigest(rendering: recipe) else { return nil }
        var key: PhotoPreviews.RawKey?
        if let edge, let source = PhotoPreviews.RawSource(item), read.lightroom == nil {
            key = .init(source: source, recipe: digest, edge: edge)
            if let cached = previews.developed, cached.key == key {
                return cached.result
            }
        }
        // Develop keeps its session briefly when switching modules. A native
        // loupe of that exact edit can borrow it without opening the RAW again.
        // A parked session, another version or a lost session uses the worker.
        if edge == nil, alreadyOpen, parkedPhoto == nil, let info, engine.canRender(recipe.baseLook) {
            let edit = await libraryRecipe(recipe, read: nil, info: info)
            if let full = await drawDetail(
                using: engine, info: info, recipe: edit, digest: recipe.isPristine ? nil : digest, space: space,
                edge: nil,
            ) {
                return full
            }
        }
        let result = await renderDetail(
            url, recipe: recipe, digest: recipe.isPristine ? nil : digest,
            space: space, edge: edge, read: alreadyOpen ? nil : read,
            provisional: edge != nil && recipe.isPristine && read.sidecar == nil && read
                .lightroom == nil ? provisional : nil,
        )
        guard !Task.isCancelled, let result else { return nil }
        if let key, let current = editRenders.item(item.address), key.source == PhotoPreviews.RawSource(current) {
            previews.developed = (key, result)
        }
        return result
    }

    private func renderDetail(
        _ url: URL, recipe: EditRecipe, digest: EditDigest?, space: CGColorSpace?,
        edge: Int? = nil, read: OpenedSidecar? = nil,
        provisional: (@MainActor @Sendable (CGImage) -> Void)? = nil,
    ) async -> LibraryFullPhoto? {
        guard !Task.isCancelled, let makeEngine = editRenders.makeEngine,
              let worker = await Task.detached(priority: .userInitiated, operation: { makeEngine() }).value,
              !Task.isCancelled else { return nil }
        defer {
            Task.detached(priority: .utility) { withExtendedLifetime(worker) {} }
        }
        worker.expect(recipe.rawRevision, for: url)
        let opened: ImageInfo? = if let provisional {
            try? await worker.open(url, sensorPreview: { image in
                Task { @MainActor in provisional(image) }
            })
        } else {
            try? await worker.open(url)
        }
        guard let info = opened, info.url == url, !Task.isCancelled else { return nil }
        let recipe = await libraryRecipe(recipe, read: read, info: info)
        guard !Task.isCancelled else { return nil }
        if !worker.canRender(recipe.baseLook), let look = recipes.library.definition(for: recipe.baseLook) {
            worker.registerBaseLook(look)
        }
        guard worker.canRender(recipe.baseLook) else { return nil }
        return await drawDetail(using: worker, info: info, recipe: recipe, digest: digest, space: space, edge: edge)
    }

    private func drawDetail(
        using worker: any EditingEngine, info: ImageInfo, recipe: EditRecipe, digest: EditDigest?,
        space: CGColorSpace?, edge: Int?,
    ) async -> LibraryFullPhoto? {
        guard !Task.isCancelled else { return nil }
        var request = StillRequest(recipe: recipe, colorSpace: .displayP3, purpose: .preview)
        request.maxLongEdge = edge
        request.source = info.url
        guard let image = try? await worker.renderStill(request), !Task.isCancelled else { return nil }
        let drawn = try? await library.scheduler.run(.onScreen) { GridThumbnails.drawn(image, in: space) }
        guard let full = drawn ?? nil else { return nil }
        let size = recipe.developedSize(imageSize: info.pixelSize)
        return LibraryFullPhoto(image: full, edit: digest, pixelSize: CGSize(width: size.width, height: size.height))
    }
}

/// Only one detail request belongs to a photo view. Switching photo, version
/// or edit invalidates it even when the user comes back to the same file.
@MainActor
final class FullPhotoLoad {
    private var task: Task<Void, Never>?
    var onChange: ((PhotoResolution) -> Void)?
    private(set) var state = PhotoResolution.preview {
        didSet {
            if oldValue != state {
                onChange?(state)
            }
        }
    }

    func reset() {
        task?.cancel()
        task = nil
        state = .preview
    }

    func cancelPending() {
        if task != nil {
            reset()
        }
    }

    func start(
        _ item: LibraryItem, model: EditorModel, size: CGSize?, space: CGColorSpace?,
        display: @escaping (LibraryFullPhoto) -> Void,
    ) {
        guard state != .full, task == nil else { return }
        state = .loading
        task = Task { [weak self] in
            let result = await model.fullPhoto(for: item, expectedSize: size, space: space)
            guard let self, !Task.isCancelled else { return }
            task = nil
            guard let result else {
                state = .failed
                return
            }
            state = .full
            display(result)
        }
    }
}
