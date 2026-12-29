import AppKit
import Foundation

/// Launched once per observation. Launch Services grants only the output directory
/// and, during selection, a sibling directory. Nothing is stored in defaults.
@main
@MainActor
final class BookmarkCycle: NSObject, NSApplicationDelegate {
    private var opened: [URL] = []
    private let fm = FileManager.default
    private var record = [String]()

    static func main() {
        let app = NSApplication.shared
        let delegate = BookmarkCycle()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }

    func application(_: NSApplication, open urls: [URL]) {
        opened += urls
    }

    func applicationDidFinishLaunching(_: Notification) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.run() }
    }

    private func verify(_ condition: Bool, _ description: String) throws {
        guard condition else {
            record.append("FAIL " + description)
            throw CocoaError(.fileReadUnknown)
        }
        record.append("PASS " + description)
    }

    private func run() {
        guard let out = opened.first(where: { $0.lastPathComponent.hasPrefix("out-") }) else { exit(2) }
        do {
            try check(out)
            record.append("DONE")
        } catch {
            record.append("ERROR \((error as NSError).domain) \((error as NSError).code)")
        }
        try? record.joined(separator: "\n").appending("\n").write(
            to: out.appending(path: "report"), atomically: true, encoding: .utf8,
        )
        exit(record.last == "DONE" ? 0 : 1)
    }

    private func check(_ out: URL) throws {
        try verify(FolderAccess.isSandboxed, "running in App Sandbox")
        let dir = out.deletingLastPathComponent().appending(path: "chosen", directoryHint: .isDirectory)
        let path = dir.standardizedFileURL.path
        let unselected = out.deletingLastPathComponent().appending(path: "unselected", directoryHint: .isDirectory)
        try verify(FolderAccess.reach(unselected.path) == .refused, "sibling denied")
        let state = URL.applicationSupportDirectory.appending(path: "test-grants.json")
        let operation = String(out.lastPathComponent.dropFirst(4))
        switch operation {
        case "select", "reselect":
            guard let selected = opened.first(where: { $0.standardizedFileURL.path == path })
            else { throw CocoaError(.fileNoSuchFile) }
            try verify(FolderAccess.reach(path) == .listable, "explicit selection")
            var store = FolderBookmarks()
            if operation == "reselect" {
                store.keep([path], adding: [path: Data([0])])
            }
            try verify(store.remember(selected), "persist scoped bookmark")
            try fm.createDirectory(at: state.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(store).write(to: state, options: .atomic)
        case "restore", "confirm":
            try verify(FolderAccess.reach(path) == .refused, "no inherited access")
            let store = try JSONDecoder().decode(FolderBookmarks.self, from: Data(contentsOf: state))
            var scopes = store.restored(for: [path])
            try verify(scopes[path]?.started == true && FolderAccess.reach(path) == .listable, "restart restored")
            let original = try Data(contentsOf: dir.appending(path: "original"))
            try verify(original == Data("original".utf8), "original readable")
            let output = dir.appending(path: "copy-" + operation)
            try original.write(to: output, options: .withoutOverwriting)
            try verify(Data(contentsOf: output) == original, "copy round trip")
            try verify(FolderAccess.reach(unselected.path) == .refused, "scope limited to selection")
            scopes.removeAll()
            try verify(FolderAccess.reach(path) == .refused, "scope released")
            try fm.removeItem(at: state)
        case "revoked":
            try verify(
                !fm.fileExists(atPath: state.path) && FolderAccess.reach(path) == .refused,
                "forgotten after restart",
            )
            try verify(WorkingFolder(path: path).resolve() == nil, "path alone cannot restore")
        default: throw CocoaError(.fileReadUnsupportedScheme)
        }
    }
}
