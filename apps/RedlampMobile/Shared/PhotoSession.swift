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

    func remember(_ image: URL) throws {
        let fields = [image.deletingLastPathComponent().lastPathComponent, image.lastPathComponent]
        try JSONEncoder().encode(fields).write(to: root.appending(path: "selection.json"), options: .atomic)
    }

    func last() throws -> URL? {
        let path = root.appending(path: "selection.json")
        guard FileManager.default.fileExists(atPath: path.path) else { return nil }
        let fields = try JSONDecoder().decode([String].self, from: Data(contentsOf: path))
        guard fields.count == 2, UUID(uuidString: fields[0]) != nil,
              !fields[1].contains("/"), fields[1] != "..",
              fields[1] != "." else { throw CocoaError(.fileReadCorruptFile) }
        return root.appending(path: fields[0]).appending(path: fields[1])
    }
}

@MainActor @Observable
final class PhotoSession {
    let library: MobileLibrary
    private(set) var image: URL?
    private(set) var preview: CGImage?
    private(set) var document = Sidecar(recipe: EditRecipe())
    private(set) var busy = false
    private(set) var undoStack: [Sidecar] = []
    var error: String?
    var viewport = Viewport()
    @ObservationIgnored private var engine: RedlampEngine?
    @ObservationIgnored private var task: Task<Void, Never>?
    private var generation = 0

    init(root: URL = URL.applicationSupportDirectory.appending(path: "MobileLibrary")) {
        library = MobileLibrary(root: root)
    }

    func resume() async {
        guard image == nil, !busy else { return }
        do {
            if let last = try library.last() {
                await open(last, importing: false)
            }
        } catch { self.error = "无法恢复上次编辑。原有文件已保留。" }
    }

    func open(_ url: URL, importing: Bool = true) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        generation += 1
        task?.cancel()
        var staged: URL?
        do {
            let source = try await Task.detached(priority: .userInitiated) { [library] in
                try importing ? library.ingest(url) : url
            }.value
            if importing {
                staged = source.deletingLastPathComponent()
            }
            let stored = try SidecarStore().loadThrowing(for: source) ?? Sidecar(recipe: EditRecipe())
            let renderer = try engine ?? RedlampEngine()
            engine = renderer
            _ = try await renderer.open(source)
            let result = try await Self.render(renderer, source: source, recipe: stored.recipe)
            try library.remember(source)
            image = source
            document = stored
            preview = result
            viewport = Viewport()
            undoStack.removeAll()
        } catch {
            if let staged {
                try? FileManager.default.removeItem(at: staged)
            }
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
        guard !busy, let image else { return false }
        do {
            var saved = next
            saved.modified = Date()
            try SidecarStore().save(saved, for: image)
            document = saved
            refresh(saved.recipe)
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
