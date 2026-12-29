import Foundation
import ImageIO
import Observation
import RedlampDocument
import RedlampEngineAPI
import RedlampRecipes

/// Session-only. A rewrite or late notification cannot re-apply a
/// preset to a path already accepted during this session.
struct CaptureIntake {
    var accepted: Set<URL>
    private var incomplete: [URL: PhotoEntry] = [:]
    private var pending: [URL: (entry: PhotoEntry, since: ContinuousClock.Instant)] = [:]
    init(existing: [PhotoEntry]) {
        accepted = Set(existing.map(\.url))
    }

    var waiting: Bool {
        !pending.isEmpty
    }

    mutating func ready(_ entries: [PhotoEntry], at now: ContinuousClock.Instant) -> [PhotoEntry] {
        var candidates = [PhotoEntry]()
        var next = [URL: (entry: PhotoEntry, since: ContinuousClock.Instant)]()
        for item in entries
            where !accepted.contains(item.url) && item.isLocal && item.size > 0 && !SupportedFormats.isStack(item.url) {
            if let old = incomplete[item.url], old.size == item.size, old.modified == item.modified {
                continue
            }
            incomplete[item.url] = nil
            if let last = pending[item.url], last.entry.size == item.size, last.entry.modified == item.modified {
                if now - last.since >= .seconds(2) {
                    candidates.append(item)
                }
                next[item.url] = last
            } else {
                next[item.url] = (item, now)
            }
        }
        pending = next
        return candidates.sorted { a, b in a.modified == b.modified ? a.name < b.name : a.modified < b.modified }
    }

    /// The last write may have paused after a readable header. Check the file
    /// trailer as well on the two streaming formats commonly dropped here.
    static func complete(_ entry: PhotoEntry) -> Bool {
        let url = entry.url
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              (attrs[.size] as? NSNumber)?.int64Value == entry.size,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetCount(source) > 0,
              CGImageSourceCopyPropertiesAtIndex(source, 0, nil) != nil,
              CGImageSourceGetStatus(source) == .statusComplete else { return false }
        let suffix: [UInt8]
        switch url.pathExtension.lowercased() {
        case "jpg", "jpeg": suffix = [0xFF, 0xD9]
        case "png": suffix = [73, 69, 78, 68, 174, 66, 96, 130]
        default: return true
        }
        guard entry.size >= suffix.count, let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: UInt64(entry.size) - UInt64(suffix.count))
            return try handle.read(upToCount: suffix.count) == Data(suffix)
        } catch { return false }
    }
}

@MainActor @Observable
public final class HotFolder {
    public private(set) var folder: URL?
    public private(set) var received = 0
    public private(set) var ready = false
    public var autoSelect = true
    public var preset: Recipe?
    public private(set) var errorMessage: String?
    @ObservationIgnored private var token = UUID()
    @ObservationIgnored private var watcher: FolderWatcher?
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var dirty = false

    public func stop() {
        token = UUID()
        watcher?.stop()
        watcher = nil
        work?.cancel()
        work = nil
        folder = nil
        ready = false
    }

    public func start(_ model: EditorModel) {
        stop()
        guard let url = model.folder else { return }
        errorMessage = nil
        folder = url
        received = 0
        let generation = token
        work = Task { [weak self, weak model] in
            do {
                let existing = try await Self.scan(url)
                guard let self, generation == token else { return }
                guard model?.folder == url else { stop(); return }
                var intake = CaptureIntake(existing: existing.photos)
                watcher = FolderWatcher(paths: [url.path]) { [weak self] _ in
                    Task { @MainActor in
                        guard let self, self.token == generation else { return }
                        self.dirty = true
                    }
                }
                ready = true
                var idle = 0
                while !Task.isCancelled {
                    guard model?.folder == url, token == generation else { break }
                    if idle == 0 || dirty || intake.waiting {
                        dirty = false
                        let listing = try await Self.scan(url)
                        guard token == generation, model?.folder == url else { break }
                        let candidates = intake.ready(listing.photos, at: .now)
                        if !candidates.isEmpty {
                            let valid = await Self.verify(candidates)
                            guard token == generation, let model, model.folder == url else { break }
                            var batch = [PhotoEntry]()
                            for entry in valid
                                where intake.accepted.insert(entry.url).inserted {
                                batch.append(entry)
                            }
                            // An incomplete file stays eligible after its next change.
                            for item in candidates
                                where !intake.accepted.contains(item.url) {
                                intake.deferInvalid(item)
                            }
                            if !batch.isEmpty {
                                receive(batch, model: model)
                            }
                        }
                    }
                    idle = (idle + 1) % 20
                    try await Task.sleep(for: .milliseconds(500))
                }
                if generation == token {
                    stop()
                }
            } catch {
                if let self, generation == token {
                    stop()
                    errorMessage = error.localizedDescription
                }
            }
        }
    }

    @concurrent private static func scan(_ url: URL) async throws -> FolderListing {
        guard try url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        return try FolderScanner.list(url)
    }

    @concurrent private static func verify(_ batch: [PhotoEntry]) async -> [PhotoEntry] {
        batch.filter { !Task.isCancelled && CaptureIntake.complete($0) }
    }

    private func receive(_ batch: [PhotoEntry], model: EditorModel) {
        received += batch.count
        if let preset {
            let base = EditRecipe()
            let target = model.recipes.resolved(preset).apply(to: base)
            let addresses = batch.filter { !$0.hasSidecar }.map { PhotoAddress(url: $0.url) }
            if !addresses.isEmpty {
                let changes = Dictionary(uniqueKeysWithValues: addresses.map { (
                    $0,
                    SettingsSync.Reviewed(base: base, candidate: target),
                ) })
                model.settingsSync.run(
                    .reviewed(changes),
                    on: addresses,
                    title: String(localized: "Hot folder preset"),
                    done: model.written,
                )
            }
        }
        if autoSelect, let newest = batch.last,!model.isModalDialogOpen {
            model.select(newest.url)
        }
    }
}

extension CaptureIntake {
    mutating func deferInvalid(_ item: PhotoEntry) {
        pending[item.url] = nil
        incomplete[item.url] = item
    }
}
