import CoreGraphics
import Foundation
import Observation
import RedlampDocument
import RedlampEngine
import RedlampEngineAPI

struct Viewport: Equatable {
    var scale: CGFloat = 1
    var offset: CGSize = .zero

    func transformed(magnification: CGFloat, anchor: CGPoint, drag: CGSize, image: CGSize, canvas: CGSize) -> Self {
        let next = min(8, max(1, scale * magnification))
        func axis(
            _ position: CGFloat,
            _ extent: CGFloat,
            _ size: CGFloat,
            _ focus: CGFloat,
            _ delta: CGFloat,
        ) -> CGFloat {
            let bound = max(0, (extent * next - size) / 2)
            let value = position + (position - focus) * (next / scale - 1) + delta
            return min(bound, max(-bound, value))
        }
        return Self(scale: next, offset: CGSize(
            width: axis(offset.width, image.width, canvas.width, anchor.x, drag.width),
            height: axis(offset.height, image.height, canvas.height, anchor.y, drag.height),
        ))
    }

    static func fit(_ image: CGSize, in canvas: CGSize) -> CGSize {
        guard image.width > 0, image.height > 0 else { return .zero }
        let factor = min(canvas.width / image.width, canvas.height / image.height)
        return CGSize(width: image.width * factor, height: image.height * factor)
    }
}

/// Device-owned copies only. Security-scoped access ends when the import finishes. Use an atomic
/// manifest so interrupted imports never redirect the user's last session to a partial file.
struct MobileLibrary: Sendable {
    let root: URL

    func ingest(_ source: URL) throws -> URL {
        let scoped = source.startAccessingSecurityScopedResource()
        defer {
            if scoped {
                source.stopAccessingSecurityScopedResource()
            }
        }
        let properties = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard SupportedFormats.isRaw(source) || SupportedFormats.bitmapExtensions
            .contains(source.pathExtension.lowercased()),
            properties.isRegularFile == true, properties.isSymbolicLink != true,
            !source.lastPathComponent.isEmpty else { throw CocoaError(.fileReadUnsupportedScheme) }
        var storage = root
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try storage.setResourceValues(flags)
        let directory = root.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let url = directory.appending(path: source.lastPathComponent)
        do {
            try FileManager.default.copyItem(at: source, to: url)
            return url
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    private struct Selection: Codable {
        let paths: [[String]]
        let current: Int
    }

    func remember(_ image: URL, in photos: [URL]) throws {
        guard let current = photos.firstIndex(of: image) else { throw CocoaError(.fileNoSuchFile) }
        let paths = photos.map { [$0.deletingLastPathComponent().lastPathComponent, $0.lastPathComponent] }
        try JSONEncoder().encode(Selection(paths: paths, current: current))
            .write(to: root.appending(path: "selection.json"), options: .atomic)
    }

    func last() throws -> (selected: URL, photos: [URL])? {
        let path = root.appending(path: "selection.json")
        guard FileManager.default.fileExists(atPath: path.path) else { return nil }
        let data = try Data(contentsOf: path)
        let decoder = JSONDecoder()
        let list: Selection = if let legacy = try? decoder.decode([String].self, from: data) {
            Selection(paths: [legacy], current: 0)
        } else {
            try decoder.decode(Selection.self, from: data)
        }
        let photos = try list.paths.map { fields -> URL in
            guard fields.count == 2, UUID(uuidString: fields[0]) != nil, !fields[1].isEmpty,
                  !fields[1].contains("/"), fields[1] != "..",
                  fields[1] != "." else { throw CocoaError(.fileReadCorruptFile) }
            return root.appending(path: fields[0]).appending(path: fields[1])
        }
        guard photos.indices.contains(list.current) else { throw CocoaError(.fileReadCorruptFile) }
        return (photos[list.current], photos)
    }

    func ingestBatch(_ files: [URL]) throws -> [URL] {
        var copies = [URL]()
        do {
            for file in files {
                try Task.checkCancellation()
                try copies.append(ingest(file))
            }
        } catch {
            discard(copies)
            throw error
        }
        return copies
    }

    func discard(_ staged: [URL]) {
        for file in staged {
            let folder = file.deletingLastPathComponent()
            guard folder.deletingLastPathComponent().standardizedFileURL.path == root.standardizedFileURL.path,
                  UUID(uuidString: folder.lastPathComponent) != nil else { continue }
            try? FileManager.default.removeItem(at: folder)
        }
    }
}

@MainActor @Observable
final class PhotoSession {
    let library: MobileLibrary
    private(set) var photos: [URL] = []
    private(set) var pixels: CGSize = .zero
    private(set) var image: URL?

    func crop(aspect: Double?) {
        var crop = CropRect.full
        if let aspect {
            guard aspect.isFinite, aspect > 0, pixels.height > 0, pixels.width > 0 else { return }
            let relative = aspect / (pixels.width / pixels.height)
            let width = min(1, relative)
            let height = min(1, 1 / relative)
            crop = CropRect(
                left: (1 - width) / 2,
                top: (1 - height) / 2,
                right: (1 + width) / 2,
                bottom: (1 + height) / 2,
            )
        }
        edit { $0.recipe.crop = crop }
    }

    func choose(_ look: BuiltInBaseLook) {
        edit {
            $0.recipe.baseLook = look.reference
            $0.recipe.treatment = look == .monochrome ? .blackAndWhite : .color
        }
    }

    var position: Int {
        image.flatMap { photos.firstIndex(of: $0) } ?? 0
    }

    func select(_ index: Int) async {
        guard photos.indices.contains(index), index != position else { return }
        await open(photos[index], importing: false)
    }

    func judge(rating: Int) {
        edit {
            var metadata = $0.metadata ?? PhotoMetadata()
            metadata.rating = max(0, min(5, rating))
            $0.metadata = metadata.isEmpty ? nil : metadata
        }
    }

    func toggle(_ flag: PhotoFlag) {
        edit {
            var metadata = $0.metadata ?? PhotoMetadata()
            metadata.flag = metadata.flag == flag ? nil : flag
            $0.metadata = metadata.isEmpty ? nil : metadata
        }
    }

    private(set) var preview: CGImage?
    private(set) var document = Sidecar(recipe: EditRecipe())
    private(set) var busy = false
    private(set) var undoStack: [Sidecar] = []
    var error: String?
    var viewport = Viewport()
    @ObservationIgnored private var engine: RedlampEngine?
    @ObservationIgnored private var task: Task<Void, Never>?
    private var generation = 0
    private(set) var suspended = false
    private(set) var exporting = false
    private(set) var shareURL: URL?
    @ObservationIgnored private var exportTask: Task<Void, Never>?
    private var pressureGeneration = 0

    func paint(_ stroke: BrushStroke) {
        guard !stroke.points.isEmpty else { return }
        guard document.recipe.masks.count < MaskLayer.maximumLayers else {
            error = "画笔蒙版已达上限。请先撤销一笔。"
            return
        }
        edit {
            var layer = MaskLayer(name: "画笔", components: [MaskComponent(shape: .brush(BrushMask(strokes: [stroke])))])
            layer[.localExposure] = 0.75
            $0.recipe.masks.append(layer)
        }
    }

    func clearShare() {
        if let shareURL {
            try? FileManager.default.removeItem(at: shareURL)
        }
        shareURL = nil
    }

    func exportCopy() {
        guard let engine, let image, !busy, !exporting, !suspended else { return }
        clearShare()
        exporting = true
        var request = StillRequest(recipe: document.recipe, maxLongEdge: 2560, purpose: .export)
        request.source = image
        let folder = library.root.appending(path: "Shares")
        exportTask = Task {
            defer { exporting = false }
            do {
                try Task.checkCancellation()
                let result = try await engine.renderStill(request)
                try Task.checkCancellation()
                let copy = try await ShareCopy.write(result, to: folder)
                guard !Task.isCancelled else {
                    try? FileManager.default.removeItem(at: copy)
                    return
                }
                shareURL = copy
            } catch {
                if !Task.isCancelled {
                    self.error = "导出失败，已保留编辑。\n\(error.localizedDescription)"
                }
            }
        }
    }

    func cancelExport() {
        exportTask?.cancel()
    }

    func waitForExport() async {
        await exportTask?.value
    }

    func memoryWarning() async {
        generation += 1
        pressureGeneration += 1
        task?.cancel()
        cancelExport()
        suspended = true
        preview = nil
        undoStack.removeAll()
        let active = engine
        engine = nil
        await active?.releaseResources()
        await waitForExport()
    }

    func recover() async {
        guard suspended, !busy else { return }
        if let image {
            await open(image, importing: false)
        } else {
            suspended = false
        }
    }

    init(root: URL = URL.applicationSupportDirectory.appending(path: "MobileLibrary")) {
        library = MobileLibrary(root: root)
    }

    func resume() async {
        guard image == nil, !busy else { return }
        do {
            if let last = try library.last() {
                photos = last.photos
                await open(last.selected, importing: false)
            }
        } catch { self.error = "无法恢复上次编辑。原有文件已保留。" }
    }

    func open(_ url: URL, importing: Bool = true) async {
        await open([url], importing: importing)
    }

    func open(_ files: [URL], importing: Bool = true) async {
        guard !files.isEmpty else { return }
        guard !busy, !exporting else { return }
        let pressure = pressureGeneration
        busy = true
        defer { busy = false }
        generation += 1
        task?.cancel()
        var staged: [URL] = []
        do {
            if importing {
                staged = try await Task.detached(priority: .userInitiated) { [library] in
                    try library.ingestBatch(files)
                }.value
            }
            let source = importing ? staged[0] : files[0]
            let nextList = photos + staged
            guard nextList.contains(source) else { throw CocoaError(.fileReadNoPermission) }
            guard pressureGeneration == pressure else { throw CancellationError() }
            let stored = try SidecarStore().loadThrowing(for: source) ?? Sidecar(recipe: EditRecipe())
            let renderer = try engine ?? RedlampEngine()
            engine = renderer
            let info = try await renderer.open(source)
            let result = try await Self.render(renderer, source: source, recipe: stored.recipe)
            guard pressureGeneration == pressure else { throw CancellationError() }
            try library.remember(source, in: nextList)
            photos = nextList
            suspended = false
            clearShare()
            pixels = CGSize(width: info.pixelSize.width, height: info.pixelSize.height)
            image = source
            document = stored
            preview = result
            viewport = Viewport()
            undoStack.removeAll()
        } catch {
            library.discard(staged)
            guard pressureGeneration == pressure else { return }
            self.error = "无法打开照片或读取编辑。\n\(error.localizedDescription)"
            if let image {
                _ = try? await engine?.open(image)
            }
        }
    }

    private static func render(_ engine: RedlampEngine, source: URL, recipe: EditRecipe) async throws -> CGImage {
        var request = StillRequest(recipe: recipe, maxLongEdge: 1536)
        request.source = source
        return try await engine.renderStill(request)
    }

    func previewExposure(_ value: Double) {
        var recipe = document.recipe
        recipe[.exposure] = value
        refresh(recipe, debounce: true)
    }

    func edit(_ change: (inout Sidecar) -> Void) {
        var next = document
        change(&next)
        if next.recipe == document.recipe, next.metadata == document.metadata {
            refresh(document.recipe)
            return
        }
        let before = document
        if store(next) {
            undoStack.append(before)
            if undoStack.count > 24 {
                undoStack.removeFirst()
            }
        }
    }

    func undo() {
        if let previous = undoStack.last, store(previous) {
            undoStack.removeLast()
        }
    }

    private func store(_ next: Sidecar) -> Bool {
        guard !busy, !suspended, !exporting, let image else { return false }
        do {
            var saved = next
            saved.modified = Date()
            try SidecarStore().save(saved, for: image)
            clearShare()
            if document.recipe.crop != saved.recipe.crop {
                viewport = Viewport()
            }
            let changed = document.recipe != saved.recipe
            document = saved
            if changed {
                refresh(saved.recipe)
            }
            return true
        } catch {
            self.error = "未能存储本次修改。\n\(error.localizedDescription)"
            refresh(document.recipe)
            return false
        }
    }

    private func refresh(_ recipe: EditRecipe, debounce: Bool = false) {
        guard let engine, let image, !busy else { return }
        generation += 1
        let expected = generation
        task?.cancel()
        task = Task {
            do {
                if debounce {
                    try await Task.sleep(for: .milliseconds(36))
                }
                let frame = try await Self.render(engine, source: image, recipe: recipe)
                if !Task.isCancelled, generation == expected {
                    preview = frame
                }
            } catch {
                if !Task.isCancelled, generation == expected {
                    self.error = "显影失败。\n\(error.localizedDescription)"
                }
            }
        }
    }

    func waitForPreview() async {
        await task?.value
    }
}
