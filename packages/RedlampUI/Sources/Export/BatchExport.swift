import Foundation
import Observation
import RedlampDocument
import RedlampEngineAPI
import RedlampLibrary

/// Several photos exported at once, in the background (EDT-16, `docs/plans/2026-10-01-export-design.md`), in an
/// engine of the batch's own with its own GPU queue, so Develop's frames never wait behind an export.
///
/// - **As they were when Export was clicked:** a batch takes every photo's edit as soon as it's asked for, the
///   open photo's as it is on screen and the others' from their sidecars once their saves are on disk, so a change
///   made while it runs or waits its turn is never in its file. Until a photo's edit is taken, opening it waits, and
///   so do Sync Settings' writes to it (`wait(for:)`). The edits are kept without their masks' bitmaps, which are
///   read again from each photo's sidecar when its turn comes.
/// - **One at a time:** a downscaled export still renders at full resolution, in half floats, so each photo is
///   opened, rendered and written, and let go, before the next one opens.
/// - **Cancel** stops after the photo being written: what's written stays, and no file is left half written.
/// - **A photo that fails** (moved or deleted while it waited, a file that doesn't open, a write that fails) is
///   left, and the rest go on; the report names each with its reason.
/// - A batch asked for while one runs waits its turn.
@MainActor
@Observable
public final class BatchExport {
    public struct Progress: Equatable, Sendable {
        public var done: Int
        public var total: Int
    }

    /// A photo a batch didn't export, and why, in words.
    public struct Failure: Equatable, Sendable {
        public var photo: URL
        public var reason: String
    }

    /// How a batch went.
    public struct Report: Equatable, Sendable {
        /// The files written, in the batch's order.
        public var written: [URL] = []
        public var failures: [Failure] = []
        /// Photos left because a file was there and the batch was to skip them.
        public var skipped = 0
        /// Photos left when the batch was cancelled.
        public var cancelled = 0
        public var total = 0
    }

    /// A batch to export: where each photo goes, the edit of it each exports, and the settings.
    struct Job {
        var targets: [ExportNames.Target]
        /// The edit each target exports, in their order: its file's own, or a version's (LIB-48); the file's own for a
        /// target beyond them.
        var photos: [PhotoAddress] = []
        var settings: ExportSettings
        /// The edit open in the editor, when it's one of them.
        var open: Open?
        var done: @MainActor (Report) -> Void = { _ in }
    }

    /// The edit open in the editor as it is on screen, and when it's a version's, the version's metadata (EDT-09).
    struct Open: Sendable {
        var photo: PhotoAddress
        var recipe: EditRecipe
        var metadata: PhotoMetadata?
    }

    /// The batch under way: its photos done and in all; nil while none runs.
    public private(set) var progress: Progress?
    /// How the last batch went, in a line, for a few seconds after it ends.
    public private(set) var summary: String?
    /// How long `summary` shows.
    static let summaryShown = Duration.seconds(6)
    @ObservationIgnored private var summaryTask: Task<Void, Never>?

    /// Makes the engine photos are exported in; nil exports nothing.
    @ObservationIgnored var makeEngine: () -> (any EditingEngine)? = { nil }
    @ObservationIgnored var sidecars = SidecarPlacement()
    /// Returns once a photo's saves are on disk: the editor's and Sync Settings'.
    @ObservationIgnored var saved: @MainActor (URL) async -> Void = { _ in }
    /// A Base Look an edit uses that the engine doesn't know, from the looks installed.
    @ObservationIgnored var baseLook: @MainActor (BaseLookReference) -> BaseLookDefinition? = { _ in nil }
    /// The library's fields for a photo, or with a version's metadata, the version's over its file's, which go with it
    /// under the settings' metadata policy.
    @ObservationIgnored var fields: @MainActor (URL, PhotoMetadata?) async -> ExportMetadata.Fields? = { _, _ in nil }
    /// Waited for as each photo's export starts: a photo kept in Apple Photos has its original downloaded from iCloud
    /// here (LIB-60), whose failure is the photo's. Tests hold a photo here.
    @ObservationIgnored var beforeExporting: @MainActor (URL) async throws -> Void = { _ in }
    /// Told as each photo's export ends, written or not.
    @ObservationIgnored var afterExporting: @MainActor (URL) -> Void = { _ in }
    /// Why a file may not be written where its export goes, nil where it may: in Redlamp's cache of originals from
    /// Apple Photos, beside a photo kept there, nothing is ever written (LIB-60).
    @ObservationIgnored var refusing: @MainActor (URL) -> String? = { _ in nil }
    /// Whether a photo's original has to be downloaded from iCloud before it's exported (LIB-60).
    @ObservationIgnored var needsDownload: @MainActor (URL) -> Bool = { _ in false }
    /// Asked to download the originals of the photos to export next, so each is there as its turn comes.
    @ObservationIgnored var downloadAhead: @MainActor ([URL]) -> Void = { _ in }
    /// Cancel stops the downloads of the batch's photos too.
    @ObservationIgnored var cancelDownloads: @MainActor ([URL]) -> Void = { _ in }
    /// The batch's photos downloaded from iCloud and in all, while it has any to download (LIB-60).
    public private(set) var downloads: Progress?
    /// The photos downloaded ahead of the one being exported.
    static let downloadsAhead = 3
    @ObservationIgnored private var downloading: [URL] = []

    /// A job, its targets to export, and the edits it took for them when it was asked for.
    private struct Queued {
        var job: Job
        var photos: [ExportNames.Target]
        var edits: Task<[Edit]?, Never>
    }

    @ObservationIgnored private var queue: [Queued] = []
    @ObservationIgnored private var task: Task<Void, Never>?
    /// The photos whose edits are being taken, and the tasks taking them, by batch.
    @ObservationIgnored private var taking: [UUID: (photos: Set<URL>, task: Task<[Edit]?, Never>)] = [:]

    init() {}

    public var isRunning: Bool {
        task != nil
    }

    /// Use the real queue, sidecars and engine for isolated on-disk export measurements.
    @_spi(Harness) public func measureExport(
        _ targets: [ExportNames.Target], settings: ExportSettings, done: @escaping @MainActor (Report) -> Void,
    ) {
        run(Job(targets: targets, settings: settings, open: nil, done: done))
    }

    /// Takes `job`'s edits now, and exports it once the batch under way, if any, is done.
    func run(_ job: Job) {
        let exported = job.targets.indices.filter { job.targets[$0].existing != .skipped }
        let edits = exported
            .map { job.photos.indices.contains($0) ? job.photos[$0] : PhotoAddress(url: job.targets[$0].photo) }
        queue.append(Queued(job: job, photos: exported.map { job.targets[$0] }, edits: take(edits, open: job.open)))
        if task == nil {
            startNext()
        }
    }

    /// A fresh task per batch so a new export requested while a cancelled write finishes
    /// doesn't inherit the cancellation of its predecessor.
    private func startNext() {
        guard !queue.isEmpty else {
            progress = nil
            task = nil
            return
        }
        let next = queue.removeFirst()
        task = Task { [weak self] in
            guard let self else { return }
            await export(next)
            startNext()
        }
    }

    /// Stops the batch after the photo being written, and drops those waiting, with the downloads from iCloud.
    public func cancel() {
        for pending in taking.values {
            pending.task.cancel()
        }
        queue = []
        task?.cancel()
        cancelDownloads(downloading)
    }

    /// Returns once the batches asked for so far have taken `url`'s edit.
    func wait(for url: URL) async {
        for pending in taking.values where pending.photos.contains(url) {
            _ = await pending.task.value
        }
    }

    // MARK: - A batch

    private func export(_ queued: Queued) async {
        let (job, photos) = (queued.job, queued.photos)
        var report = Report(skipped: job.targets.count - photos.count, total: job.targets.count)
        progress = Progress(done: 0, total: photos.count)
        downloading = photos.map(\.photo).filter(needsDownload)
        let waiting = Set(downloading)
        downloads = downloading.isEmpty ? nil : Progress(done: 0, total: downloading.count)
        defer {
            downloading = []
            downloads = nil
            show(Self.summary(of: report))
            job.done(report)
        }
        guard let edits = await queued.edits.value, !Task.isCancelled else {
            report.cancelled = photos.count
            return
        }
        let engine = photos.isEmpty ? nil : makeEngine()
        for (index, target) in photos.enumerated() {
            if Task.isCancelled {
                report.cancelled = photos.count - index
                break
            }
            let next = photos[(index + 1)...].prefix(Self.downloadsAhead).map(\.photo).filter(waiting.contains)
            downloadAhead((waiting.contains(target.photo) ? [target.photo] : []) + next)
            do {
                guard let engine else { throw Problem(String(localized: "Redlamp couldn't start its export engine.")) }
                // A task of its own, which Cancel doesn't reach: the photo under way is finished, once its original
                // is here.
                let edit = edits[index]
                try await Task {
                    try await write(target, edit: edit, settings: job.settings, engine: engine)
                }.value
                report.written.append(target.url)
            } catch is CancellationError {
                afterExporting(target.photo)
                report.cancelled = photos.count - index
                break
            } catch {
                report.failures.append(Failure(photo: target.photo, reason: Self.reason(error)))
            }
            afterExporting(target.photo)
            if waiting.contains(target.photo) {
                downloads?.done += 1
            }
            await engine?.releaseResources()
            progress = Progress(done: index + 1, total: photos.count)
        }
    }

    /// "Exported 12 photos", "Exported 10 of 12 photos", or what Cancel left.
    static func summary(of report: Report) -> String {
        let written = report.written.count
        let photos = report.total == 1 ? String(localized: "photo") : String(localized: "photos")
        if report.cancelled > 0 {
            return String(
                localized: "Export cancelled: \(String(describing: written)) of \(String(describing: report.total)) \(String(describing: photos)) exported",
            )
        }
        return written == report
            .total ? String(localized: "Exported \(String(describing: written)) \(String(describing: photos))") :
            String(
                localized: "Exported \(String(describing: written)) of \(String(describing: report.total)) \(String(describing: photos))",
            )
    }

    private func show(_ line: String) {
        summaryTask?.cancel()
        summary = line
        summaryTask = Task { [weak self] in
            try? await Task.sleep(for: Self.summaryShown)
            guard !Task.isCancelled else { return }
            self?.summary = nil
        }
    }

    /// An edit as a batch took it, with a version's metadata (nil for a file's own edit, whose fields the library has).
    private enum Edit: Sendable {
        /// With its masks' bitmaps.
        case loaded(EditRecipe, PhotoMetadata?)
        /// Without them: they're read from the photo's sidecar.
        case unloaded(EditRecipe, PhotoMetadata?)
        /// Why the photo isn't exported.
        case unreadable(String)
    }

    /// Each edit as it is now: `open`'s as given, the others' read from their photos' sidecars off the main thread,
    /// once a sidecar each, once their saves are on disk, without their masks' bitmaps.
    private func take(_ photos: [PhotoAddress], open: Open?) -> Task<[Edit]?, Never> {
        let id = UUID()
        let files = SelectedPhotos.files(of: photos.filter { $0 != open?.photo })
        let task = Task(priority: .userInitiated) { [weak self, sidecars, saved] () -> [Edit]? in
            defer { self?.taking[id] = nil }
            for url in files {
                guard !Task.isCancelled else { return nil }
                await saved(url)
            }
            guard !Task.isCancelled else { return nil }
            return await Self.snapshot(photos, files: files, open: open, sidecars: sidecars)
        }
        taking[id] = (Set(photos.map(\.url)), task)
        return task
    }

    /// A SidecarRead owns the mask PNGs of the file, its snapshots and all versions. Take
    /// every requested version in one pass and drop the read before opening the next file.
    /// The export order is independent of the order in which versions are read.
    @concurrent
    private nonisolated static func snapshot(
        _ photos: [PhotoAddress], files: [URL], open: Open?, sidecars: SidecarPlacement,
    ) async -> [Edit]? {
        let indices = Dictionary(grouping: photos.indices) { photos[$0].url }
        var edits = Array(
            repeating: Edit.unreadable(String(localized: "Its edit couldn't be read.")),
            count: photos.count,
        )
        if let open {
            for index in indices[open.photo.url] ?? [] where photos[index] == open.photo {
                edits[index] = .loaded(open.recipe, open.metadata)
            }
        }
        for url in files {
            guard !Task.isCancelled else { return nil }
            autoreleasepool {
                let read = sidecars.store(for: url).readForEditing(for: url)
                for index in indices[url] ?? [] where photos[index] != open?.photo {
                    edits[index] = edit(of: photos[index], in: read)
                }
            }
        }
        return edits
    }

    private nonisolated static func edit(of photo: PhotoAddress, in read: SidecarRead) -> Edit {
        guard !read.failed else { return .unreadable(String(localized: "Its edit couldn't be read.")) }
        if read.sidecar == nil, let protection = read.protection {
            return .unreadable(protection == .damaged
                ?
                String(
                    localized: "Its edit is damaged. Open it in Develop, where Start Over sets the edit aside.",
                )
                : String(localized: "Its edit couldn't be read: a newer Redlamp may have written it."))
        }
        guard let edit = read.sidecar.map({ $0[edit: photo.version] })
            ?? (photo.version == nil ? SidecarEdit(recipe: EditRecipe()) : nil)
        else { return .unreadable(String(localized: "Its version was removed.")) }
        var recipe = edit.recipe
        recipe.unloadMaskBitmaps()
        return .unloaded(recipe, photo.version == nil ? nil : edit.metadata ?? PhotoMetadata())
    }

    /// Opens `target`'s photo, renders it with `edit` and writes it, with a version's metadata when its edit is a
    /// version's.
    private func write(
        _ target: ExportNames.Target, edit: Edit, settings: ExportSettings, engine: any EditingEngine,
    ) async throws {
        let url = target.photo
        if let reason = refusing(target.url) {
            throw Problem(reason)
        }
        try await beforeExporting(url)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw Problem(
                String(localized: "It isn't there any more: it was moved, renamed or deleted while it waited."),
            )
        }
        let recipe: EditRecipe
        let version: PhotoMetadata?
        switch edit {
        case let .loaded(loaded, metadata):
            recipe = loaded
            version = metadata
        case let .unloaded(unloaded, metadata):
            version = metadata
            let store = sidecars.store(for: url)
            recipe = await Task.detached(priority: .userInitiated) {
                var loaded = unloaded
                loaded.loadMaskBitmaps { try? Data(contentsOf: store.bitmapURL($0, for: url)) }
                return loaded
            }.value
            guard !recipe.maskBitmaps.contains(where: { $0.png == nil }) else {
                throw Problem(String(localized: "Its masks changed while it waited. Export it again."))
            }
        case let .unreadable(reason):
            throw Problem(reason)
        }
        engine.expect(recipe.rawRevision, for: url)
        let info = try await engine.open(url)
        if !engine.canRender(recipe.baseLook), let look = baseLook(recipe.baseLook) {
            engine.registerBaseLook(look)
        }
        guard engine.canRender(recipe.baseLook) else {
            throw Problem(
                String(localized: "Its Base Look, “\(String(describing: recipe.baseLook.name))”, isn't installed."),
            )
        }
        let request = settings.stillRequest(recipe: EditorModel.asShot(recipe, info), source: url, size: info.pixelSize)
        let image = try await engine.renderStill(request)
        // This worker owns no visible canvas. A large session can go before
        // ImageIO allocates its encoding buffers and the next file opens.
        if info.isRaw, info.pixelSize.width * info.pixelSize.height >= 40_000_000 {
            engine.leaveDevelop(keepingActivePhoto: false)
        }
        let files = engine.files
        let libraryFields = settings.metadata == .none ? nil : await fields(url, version)
        try await Task.detached(priority: .utility) {
            let metadata = ExportMetadata.properties(
                from: url, reading: files, policy: settings.metadata, recipe: request.recipe, fields: libraryFields,
            )
            try ImageExporter.write(
                image,
                to: target.url,
                settings: settings,
                metadata: metadata, captureDate: info.captureDate,
                source: url,
                expected: target.expected,
                reading: files,
            )
        }.value
    }

    /// Why a photo wasn't exported, in words.
    private struct Problem: LocalizedError {
        let errorDescription: String?

        init(_ reason: String) {
            errorDescription = reason
        }
    }

    private static func reason(_ error: any Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}
