import AppKit
import CoreGraphics
import Foundation
import ImageIO
import RedlampDocument
import RedlampEngineAPI
import Testing
@testable import RedlampUI

@MainActor
struct DesktopSessionTests {
    private func request(
        _ token: String,
        _ name: String,
        _ arguments: [String: Any] = [:],
    ) async throws -> [String: Any] {
        let data = try JSONSerialization.data(withJSONObject: ["name": name, "arguments": arguments])
        let reply = try await Task.detached { try DesktopLink.request(data, code: token) }.value
        let text = String(decoding: reply, as: UTF8.self)
        #expect(!text.contains("private-frame"))
        #expect(!text.contains("/Users/"))
        return try #require(JSONSerialization.jsonObject(with: reply) as? [String: Any])
    }

    @Test func `a local session rejects wrong credentials and unbounded messages`() async throws {
        let service = try DesktopLink { data in data }
        defer { withExtendedLifetime(service) {} }
        let token = service.code
        let wrong = String(token.prefix(37)) + UUID().uuidString
        let payload = Data("session".utf8)
        let attempts = await Task.detached {
            [
                try? DesktopLink.request(payload, code: wrong),
                try? DesktopLink.request(Data(repeating: 1, count: 16385), code: token),
                try? DesktopLink.request(payload, code: token),
            ]
        }.value
        #expect(attempts == [nil, nil, payload])
    }

    @Test func `read only sharing is scoped to one selection and strips file metadata`() async throws {
        let engine = StubEngine()
        let model = EditorModel(engine: engine)
        let session = DesktopSession()
        #expect(throws: DesktopLink.Failure.self) { try session.authorize(model, service: "Codex", preview: true) }
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let a = folder.appending(path: "private-frame.CR3"), b = folder.appending(path: "second.CR3")
        for url in [a, b] {
            model.library.insert(LibraryItem(url: url))
        }
        model.select(a)
        for _ in 0 ..< 400 where !DesktopSession.available(model) {
            try await Task.sleep(for: .milliseconds(5))
        }
        let initial = model.recipe
        try session.authorize(model, service: "Codex", preview: false)
        let token = try #require(session.code)
        let info = try await request(token, "current_photo")
        let id = try #require(info["photo"] as? String)
        let limited = try await request(token, "inspect_photo")
        #expect(limited["jpeg"] == nil && limited["previewAllowed"] as? Bool == false)
        let selection = try await request(token, "selection")
        #expect(selection["photos"] as? [String] == [id])
        let recipe = try await request(token, "current_recipe", ["photo": id])
        #expect((recipe["parameters"] as? [String: Double])?["basic.exposure"] == initial[.exposure])
        let histogram = try await request(token, "histogram", ["photo": id])
        let bins = try #require(histogram["bins"] as? [String: [Int]])
        #expect(bins.count == 4 && bins.values.allSatisfy { $0.count == 256 && $0.reduce(0,+) > 0 })
        for tool in ["preview", "apply", "save_candidate", "render", "export"] {
            let denied = try await request(token, tool, ["photo": id, "size": 500])
            #expect(denied["error"] != nil)
        }
        try session.authorize(model, service: "agy", preview: true)
        let next = try #require(session.code)
        let nextInfo = try await request(next, "current_photo")
        let photo = try #require(nextInfo["photo"] as? String)
        #expect(photo != id)
        for invalid: [String: Any] in [
            ["photo": id, "size": 256],
            ["photo": photo, "size": 769],
            ["photo": photo, "size": 0],
            ["photo": photo, "size": true],
            ["photo": photo, "size": 128, "path": b.path],
        ] {
            let response = try await request(next, "preview", invalid)
            #expect(response["error"] != nil)
        }
        let preview = try await request(next, "preview", ["photo": photo, "size": 128])
        let encoded = try #require(preview["jpeg"] as? String)
        let jpeg = try #require(Data(base64Encoded: encoded))
        let source = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let decoded = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(max(decoded.width, decoded.height) <= 128)
        let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any])
        #expect(properties[kCGImagePropertyExifDictionary as String] == nil)
        #expect(properties[kCGImagePropertyGPSDictionary as String] == nil)
        #expect(engine.stills.last?.source == a)
        #expect(engine.stills.last?.maxLongEdge == 128)
        #expect(model.recipe == initial)
        #expect(model.selection == a)
        model.select(b)
        #expect(session.code == nil)
        model.select(a)
        #expect(session.code == nil)
        let expired = try? await request(next, "current_photo")
        #expect(expired?["photo"] == nil)
    }

    @Test func `proposals are opt in, editable, idempotent and commit as a single undo`() async throws {
        let engine = StubEngine(), session = DesktopSession()
        let model = EditorModel(engine: engine)
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "private-frame.CR3")
        model.library.insert(LibraryItem(url: url))
        model.select(url)
        for _ in 0 ..< 400 where !DesktopSession.available(model) {
            try await Task.sleep(for: .milliseconds(5))
        }
        let initial = model.recipe
        let history = model.history.count
        let token = UUID().uuidString
        let tools = [["key": "basic.exposure", "value": 0.5], [
            "key": "basic.highlights",
            "value": -20,
        ]] as [[String: Any]]
        func propose(_ id: String) async throws -> [String: Any] {
            let code = try #require(session.code)
            let info = try await request(code, "current_photo")
            let photo = try #require(info["photo"] as? String)
            return try await request(code, "propose_adjustment", ["photo": photo, "request": id, "adjustments": tools])
        }
        try session.authorize(model, service: "Codex", preview: false)
        let denied = try await propose(token)
        #expect(denied["error"] != nil)
        try session.authorize(model, service: "Codex", preview: false, suggestions: true)
        let reply = try await propose(token)
        #expect(reply["pending"] as? Bool == true)
        #expect(model.recipe == initial)
        #expect(engine.stills.suffix(2).allSatisfy { $0.source == url && $0.maxLongEdge == 768 })
        let repeated = try await propose(token)
        #expect(repeated["error"] != nil)
        session.review.reject()
        let replay = try await propose(token)
        #expect(replay["error"] != nil)
        #expect(!session.review.accept())
        #expect(model.history.count == history)
        _ = try await propose(UUID().uuidString)
        try await session.review.revise(.exposure, to: 0.35)
        #expect(model.recipe == initial)
        #expect(session.review.accept())
        #expect(!session.review.accept())
        #expect(model.recipe[.exposure] == 0.35)
        #expect(model.recipe[.highlights] == -20)
        #expect(model.history.count == history + 1)
        model.undo()
        #expect(model.recipe == initial)
    }

    @Test func `an interrupted provider cannot restore a cancelled suggestion`() async throws {
        let model = EditorModel(engine: StubEngine())
        let session = DesktopSession()
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".CR3")
        model.library.insert(LibraryItem(url: url))
        model.select(url)
        for _ in 0 ..< 400 where !DesktopSession.available(model) {
            try await Task.sleep(for: .milliseconds(5))
        }
        let initial = model.recipe
        let adjustment = Data(#"{"adjustments":[{"key":"basic.exposure","value":0.5}]}"#.utf8)
        let retry = UUID()
        let history = model.history.count
        for disconnect in [false, true] {
            try session.authorize(model, service: "agy", preview: false, suggestions: true)
            await #expect(throws: AdjustmentReview.Failure.self) {
                try await session.review.propose(id: retry) { _ in
                    if disconnect {
                        session.stop()
                    } else {
                        session.review.reject()
                    }
                    return adjustment
                }
            }
            #expect(!session.review.canAccept && session.review.draft == nil)
            #expect(model.recipe == initial)
        }
        try session.authorize(model, service: "agy", preview: false, suggestions: true)
        try await session.review.propose(id: retry) { _ in
            try AdjustmentACP.result(String(decoding: adjustment, as: UTF8.self))
        }
        #expect(session.review.accept())
        #expect(model.recipe[.exposure] == 0.5)
        #expect(model.history.count == history + 1)
        session.stop()
        model.undo()
        #expect(model.recipe == initial)
        try session.authorize(model, service: "agy", preview: false, suggestions: true)
        await #expect(throws: AdjustmentReview.Failure.busy) {
            try await session.review.propose(id: retry) { _ in adjustment }
        }
        #expect(!session.review.accept())
        #expect(model.recipe == initial)
    }

    @Test func `ACP requires one complete structured message`() throws {
        let output = #"{"adjustments":[{"key":"basic.exposure","value":0.5}]}"#
        let fenced = try AdjustmentACP.result("```json\n" + output + "\n```")
        #expect(try AdjustmentReview.parse(fenced)[.exposure] == 0.5)
        for text in ["", "Apply this " + output, output + output, String(output.dropLast())] {
            #expect(throws: (any Error).self) { try AdjustmentACP.result(text) }
        }
    }

    @Test func `clipping counts any color channel once without counting opaque alpha`() throws {
        let context = try #require(CGContext(
            data: nil,
            width: 4,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 16,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
        ))
        context.setFillColor(gray: 0.25, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 4, height: 1))
        context.setFillColor(red: 1, green: 0, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
        let image = try #require(context.makeImage())
        #expect(try AdjustmentBatch.clipped(image) == 0.25)
    }

    @Test func `the provider response has a closed and range checked schema`() throws {
        for invalid in [
            #"{"adjustments":[{"key":"basic.exposure","value":true}]}"#,
            #"{"adjustments":[{"key":"basic.exposure","value":99}]}"#,
            #"{"adjustments":[{"key":"basic.exposure","value":1},{"key":"basic.exposure","value":2}]}"#,
            #"{"adjustments":[{"key":"basic.exposure","value":1}],"apply":true}"#,
            #"{"adjustments":[{"key":"mask.local","value":1}]}"#,
            #"{"adjustments":[]}"#,
        ] {
            #expect(throws: AdjustmentReview.Failure.self) { try AdjustmentReview.parse(Data(invalid.utf8)) }
        }
    }
}

extension DesktopSessionTests {
    @Test func `reference measurements and local adjustments`() throws {
        func solid(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) throws -> CGImage {
            let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
            let context = try #require(CGContext(
                data: nil,
                width: 8,
                height: 8,
                bitsPerComponent: 8,
                bytesPerRow: 32,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
            ))
            context.setFillColor(red: r, green: g, blue: b, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
            return try #require(context.makeImage())
        }
        let gray = try solid(0.22, 0.22, 0.22)
        let warm = try solid(0.94, 0.58, 0.37)
        let match = try ReferenceMatch(gray, warm)
        #expect(match.target.middle > match.source.middle)
        #expect(match.target.warmth > 100 && match.source.warmth == 0)
        #expect(match.target.contrast == 0)
        #expect(!match.prompt.contains("file:") && !match.prompt.contains("base64"))
        let values = try AdjustmentReview.parse(match.local(EditRecipe()))
        #expect(values[.exposure] == 0.65 && values[.vibrance] == 25)
        let camera = try [3100.0, 3200.0, 5500.0, 5700.0].map {
            try SceneLight(image: gray, balance: WhiteBalanceValue(temperature: $0, tint: 0))
        }
        #expect(SceneLight.groups(camera, active: 2) == [[2, 3], [0, 1]])
        let cool = try solid(0.37, 0.58, 0.94)
        let images = try [warm, cool, warm, cool].map { try SceneLight(image: $0, balance: nil) }
        #expect(SceneLight.groups(images, active: 0) == [[0, 2], [1, 3]])
        #expect(!camera[0].similar(to: images[0]))
        let identical = try ReferenceMatch(gray, gray)
        #expect(throws: AdjustmentReview.Failure.unchanged) { try AdjustmentReview.parse(identical.local(EditRecipe()))
        }
    }
}

extension DesktopSessionTests {
    private func readyEditor(
        in folder: URL,
        inbox: URL? = nil,
        engine: any EditingEngine = StubEngine(),
    ) async throws -> EditorModel {
        let model = EditorModel(engine: engine)
        let url = folder.appending(path: "private-frame.CR3")
        model.library.insert(LibraryItem(url: url))
        model.select(url)
        for _ in 0 ..< 400 where !DesktopSession.available(model) {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(DesktopSession.available(model))
        try model.assistant.listen(model, at: inbox ?? folder.appending(path: DesktopLink.inbox.lastPathComponent))
        return model
    }

    private func waitForPrompt(_ session: DesktopSession) async throws -> DesktopSession.Invitation {
        for _ in 0 ..< 500 where session.pending == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        let pending = session.pending
        return try #require(pending)
    }

    @Test func `pending request cannot follow the user to another photo`() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = try await readyEditor(in: folder)
        let session = model.assistant
        defer { session.disableRequests() }
        let locator = try String(
            contentsOf: folder.appending(path: DesktopLink.inbox.lastPathComponent),
            encoding: .utf8,
        )
        let invitation = Data(#"{"client":"Untrusted name","tool":"selection"}"#.utf8)
        let pending = Task.detached { try DesktopLink.request(invitation, code: locator) }
        let item = try await waitForPrompt(session)
        #expect(item.service == "MCP")
        let second = folder.appending(path: "other.CR3")
        model.library.insert(LibraryItem(url: second))
        model.select(second)
        session.allow(item.id, preview: true, control: true)
        let response = try await pending.value
        #expect(String(decoding: response, as: UTF8.self).contains("error"))
        #expect(session.code == nil && session.pending == nil)
    }

    @Test func `request and status fit in the editor without activating it`() async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = try await readyEditor(in: folder)
        let session = model.assistant
        defer { session.disableRequests() }
        model.onShowAssistant = {}
        let controller = EditorWindowController(
            model: model, theme: ThemeSettings(), onOpen: {}, onExport: {}, onExportWithPrevious: {},
        )
        let window = try #require(controller.window)
        let root = try #require(window.contentView)
        let overlay = try #require(root.subviews.last)
        let locator = try String(
            contentsOf: folder.appending(path: DesktopLink.inbox.lastPathComponent),
            encoding: .utf8,
        )
        let invitation = Data(#"{"client":"Codex","tool":"selection"}"#.utf8)
        let answer = Task.detached { try DesktopLink.request(invitation, code: locator) }
        let item = try await waitForPrompt(session)
        try await Task.sleep(for: .milliseconds(150))
        root.layoutSubtreeIfNeeded()
        #expect(!window.isKeyWindow && !window.isVisible)
        #expect(!overlay.isHidden && root.bounds.contains(overlay.frame))
        #expect((340 ... 360).contains(overlay.frame.width))
        #expect((200 ... 550).contains(overlay.frame.height))
        session.allow(item.id, preview: false, control: false)
        _ = try await answer.value
        try await Task.sleep(for: .milliseconds(150))
        root.layoutSubtreeIfNeeded()
        #expect(!overlay.isHidden && (24 ... 70).contains(overlay.frame.height))
        #expect(!window.isKeyWindow && !window.isVisible)
        session.disableRequests()
        try await Task.sleep(for: .milliseconds(50))
        #expect(session.code == nil && overlay.isHidden)
        #expect(!window.isKeyWindow && !window.isVisible)
    }

    @Test func `incoming access`() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = try await readyEditor(in: folder)
        let session = model.assistant
        defer { session.disableRequests() }
        let url = folder.appending(path: DesktopLink.inbox.lastPathComponent)
        let locator = try String(contentsOf: url, encoding: .utf8)
        let invitation = Data(#"{"client":"Codex","tool":"current_photo"}"#.utf8)
        let first = Task.detached { try DesktopLink.request(invitation, code: locator) }
        let original = try await waitForPrompt(session)
        #expect(session.code == nil && !session.external)
        let parallel = try await Task.detached { try DesktopLink.request(invitation, code: locator) }.value
        #expect(String(decoding: parallel, as: UTF8.self).contains("error"))
        session.decline(original.id)
        let denied = try await first.value
        #expect(String(decoding: denied, as: UTF8.self).contains("error"))
        let second = Task.detached { try DesktopLink.request(invitation, code: locator) }
        let next = try await waitForPrompt(session)
        session.allow(original.id, preview: true, control: true)
        #expect(session.code == nil && session.pending?.id == next.id)
        session.allow(next.id, preview: false, control: false)
        let response = try await second.value
        let grant = try #require(JSONDecoder().decode([String: String].self, from: response)["grant"])
        #expect(grant != locator && session.external && !session.review.enabled)
        #expect(session.recentActions.isEmpty && !session.history.isEmpty)
        #expect(try String(contentsOf: url, encoding: .utf8) == locator)
        let info = try await request(grant, "current_photo")
        let id = try #require(info["photo"] as? String)
        let attempt = try await request(grant, "preview", ["photo": id, "size": 256])
        #expect(attempt["error"] != nil && session.history.first?.failed == true)
        #expect(session.recentActions.map(\.failed) == [true, false])
        for _ in 0 ..< 6 {
            _ = try await request(grant, "selection")
        }
        #expect(session.recentActions.count == 5 && session.recentActions.allSatisfy { !$0.failed })
        let recipe = model.recipe
        let other = folder.appending(path: "other.CR3")
        model.library.insert(LibraryItem(url: other))
        model.select(other)
        #expect(session.code == nil && !session.external)
        #expect(session.recentActions.isEmpty && !session.history.isEmpty)
        #expect(model.recipe == recipe)
        session.disableRequests()
        #expect(!FileManager.default.fileExists(atPath: url.path))
        session.clearHistory()
        #expect(session.history.isEmpty)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["REDLAMP_QA_CLI"] != nil))
    func `stdio consent`() async throws {
        let binary = try #require(ProcessInfo.processInfo.environment["REDLAMP_QA_CLI"])
        let namespace = UUID().uuidString
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = try await readyEditor(in: folder, inbox: DesktopLink.inbox.appendingPathExtension(namespace))
        let session = model.assistant
        defer { session.disableRequests() }
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = ["mcp", "--desktop"]
        process.environment = ["TMPDIR": folder.path, "REDLAMP_QA_INBOX": namespace]
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        defer {
            if process.isRunning {
                process.terminate()
            }
        }
        let writer = input.fileHandleForWriting
        try writer.write(contentsOf: Data("""
        {"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"codex","version":"1"}}}
        {"jsonrpc":"2.0","id":2,"method":"tools/list"}

        """.utf8))
        try await Task.sleep(for: .milliseconds(250))
        #expect(session.history.isEmpty && session.pending == nil)
        try writer.write(contentsOf: Data("""
        {"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"current_photo","arguments":{}}}
        {"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"selection","arguments":{}}}

        """.utf8))
        let item = try await waitForPrompt(session)
        #expect(item.service == "Codex" && item.count == 1)
        session.allow(item.id, preview: true, control: true)
        let token = try #require(session.code)
        #expect(session.allowsPreview && session.driver == .agent && !session.review.enabled)
        // Even a copied token is unusable by a different local process.
        let refused = try await request(token, "current_photo")
        #expect(refused["error"] != nil && refused["photo"] == nil)
        for _ in 0 ..< 200 where session.history.count < 4 {
            try await Task.sleep(for: .milliseconds(10))
        }
        let second = folder.appending(path: "second.CR3")
        model.library.insert(LibraryItem(url: second))
        model.select(second)
        for _ in 0 ..< 400 where model.info?.url != second || !DesktopSession.available(model) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(session.code == nil)
        func reconnect(_ id: Int) throws {
            try writer.write(contentsOf: Data("""
            {"jsonrpc":"2.0","id":\(id),"method":"tools/call","params":{"name":"request_access","arguments":{}}}

            """.utf8))
        }
        try reconnect(5)
        let denied = try await waitForPrompt(session)
        session.decline(denied.id)
        try reconnect(6)
        let again = try await waitForPrompt(session)
        #expect(again.fileName == second.lastPathComponent)
        session.allow(again.id, preview: true, control: true)
        #expect(session.code != nil && session.code != token)
        try writer.close()
        for _ in 0 ..< 500 where process.isRunning {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(!process.isRunning)
        let reply = try String(decoding: output.fileHandleForReading.readToEnd() ?? Data(), as: UTF8.self)
        #expect(reply.split(separator: "\n").count == 6)
        #expect(reply.contains("selectionCount") && reply.contains("photos"))
        #expect(!reply.contains(token) && !reply.contains("private-frame") && reply.components(separatedBy: "isError")
            .count == 2)
        for _ in 0 ..< 200 where session.code != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(session.code == nil && session.ending == .interrupted)
    }
}

extension DesktopSessionTests {
    @Test func `all proposed sliders share one animation and undo`() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = try await readyEditor(in: folder)
        let session = model.assistant
        defer { session.disableRequests(); session.stop() }
        try session.authorize(model, service: "Codex", preview: false, suggestions: true)
        let base = model.recipe, history = model.history.count
        let grant = try #require(session.code)
        let info = try await request(grant, "current_photo")
        let photo = try #require(info["photo"] as? String)
        let fields = AdjustmentReview.controls
        let items: [[String: Any]] = fields.map {
            ["key": $0.rawValue, "value": $0 == .exposure ? 0.65 : ($0 == .saturation ? -24 : 32)]
        }
        let response = try await request(grant, "propose_adjustment", [
            "photo": photo, "request": UUID().uuidString, "adjustments": items,
        ])
        #expect(response["pending"] as? Bool == true)
        let draft = try #require(session.review.draft)
        #expect(draft.fields.count == 11)
        let motion = model.assistantSliders
        #expect(motion.indication(for: .temperature) == nil)
        #expect(fields.allSatisfy { motion.indication(for: $0)?.preview == true })
        #expect(model.recipe == base && model.history.count == history)
        motion.show(draft, preview: true, reduceMotion: true)
        for field in fields {
            let cue = try #require(motion.indication(for: field))
            #expect(abs(cue.position - field.spec.position(for: draft.recipe[field])) < 0.00001)
        }
        try await session.review.revise(.contrast, to: base[.contrast])
        #expect(motion.indication(for: .contrast) == nil)
        #expect(session.review.accept())
        #expect(model.history.count == history + 1)
        #expect(model.recipe[.saturation] == -24 && model.recipe[.contrast] == base[.contrast])
        #expect(motion.indication(for: .saturation)?.preview == false)
        model.undo()
        #expect(model.recipe == base && motion.indication(for: .saturation) == nil)

        motion.show(draft, preview: false, reduceMotion: false)
        let before = try #require(motion.indication(for: .contrast))
        #expect(before.origin == before.position)
        motion.advance(to: 0.11)
        let x = try #require(motion.indication(for: .contrast))
        let y = try #require(motion.indication(for: .saturation))
        let a = (x.position - x.origin) / (ParameterID.contrast.spec.position(for: 32) - x.origin)
        let b = (y.position - y.origin) / (ParameterID.saturation.spec.position(for: -24) - y.origin)
        #expect(abs(a - 0.875) < 0.00001 && abs(a - b) < 0.00001)
        motion.advance(to: 0.37)
        let fading = try #require(motion.indication(for: .contrast))
        #expect(abs(fading.opacity - 0.5) < 0.00001)
        motion.advance(to: 0.53)
        #expect(motion.indication(for: .contrast) == nil)
        motion.show(draft, preview: false, reduceMotion: false)
        model.beginEdit(.contrast)
        #expect(motion.indication(for: .contrast) == nil && motion.indication(for: .saturation) == nil)
        model.endEdit()
    }

    @Test func `concurrent proposals cannot replace the pending batch`() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = try await readyEditor(in: folder)
        let session = model.assistant
        defer { session.disableRequests(); session.stop() }
        try session.authorize(model, service: "Codex", preview: false, suggestions: true)
        let grant = try #require(session.code)
        let info = try await request(grant, "current_photo")
        let photo = try #require(info["photo"] as? String)
        let initial = model.recipe
        let packets = try [30, -40].map { value in
            let changes: [[String: Any]] = [
                ["key": "basic.contrast", "value": value],
                ["key": "basic.saturation", "value": -value],
            ]
            let args: [String: Any] = ["photo": photo, "request": UUID().uuidString, "adjustments": changes]
            return try JSONSerialization.data(withJSONObject: ["name": "propose_adjustment", "arguments": args])
        }
        let first = Task.detached { try DesktopLink.request(packets[0], code: grant) }
        let second = Task.detached { try DesktopLink.request(packets[1], code: grant) }
        let replies = try await [first.value, second.value].map { String(decoding: $0, as: UTF8.self) }
        #expect(replies.filter { $0.contains("error") }.count == 1)
        let draft = try #require(session.review.draft)
        #expect(draft.fields.count == 2 && draft.recipe[.contrast] == -draft.recipe[.saturation])
        #expect(replies.filter { $0.contains(draft.id.uuidString) }.count == 1)
        session.review.reject()
        #expect(model.assistantSliders.indication(for: .contrast) == nil)
        #expect(model.assistantSliders.indication(for: .saturation) == nil)
        #expect(model.recipe == initial)
    }
}

extension DesktopSessionTests {
    @Test func `unavailable and interrupted reviews never replay committed edits`() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let engine = StubEngine()
        let model = try await readyEditor(in: folder, engine: engine)
        let session = model.assistant
        defer { session.disableRequests(); session.stop() }
        let locator = try String(
            contentsOf: folder.appending(path: DesktopLink.inbox.lastPathComponent),
            encoding: .utf8,
        )
        let message = Data(#"{"client":"Codex","tool":"inspect_photo"}"#.utf8)
        let invite = Task.detached { try DesktopLink.request(message, code: locator) }
        let pending = try await waitForPrompt(session)
        session.allow(pending.id, preview: true, control: true)
        let decision = try await invite.value
        let grant = try #require(JSONDecoder().decode([String: String].self, from: decision)["grant"])
        let initial = try await request(grant, "inspect_photo")
        let photo = try #require(initial["photo"] as? String)
        let turn = try #require(initial["revision"] as? String)
        let base = model.recipe
        #expect(initial["jpeg"] != nil && initial["clipping"] != nil)
        func edit(_ revision: String, _ value: Int) async throws -> [String: Any] {
            try await request(grant, "edit_and_review", [
                "photo": photo, "revision": revision, "request": UUID().uuidString,
                "adjustments": [["key": "basic.contrast", "value": value]],
            ])
        }
        engine.beforeStill = { throw CancellationError() }
        let failure = try await edit(turn, 13)
        #expect(failure["applied"] as? Bool == true && failure["review"] as? String == "unavailable")
        let next = try #require(failure["revision"] as? String)
        let blocked = try await edit(next, 20)
        #expect(blocked["error"] != nil && model.recipe[.contrast] == 13)
        engine.beforeStill = nil
        _ = try await request(grant, "inspect_photo")
        engine.beforeStill = { [weak session] in session?.takeOver() }
        let late = try await edit(next, 18)
        #expect(late["review"] as? String == "interrupted" && late["jpeg"] == nil)
        #expect(session.driver == .user && model.recipe[.contrast] == 18)
        #expect(session.rounds.count == 2 && !model.assistantSliders.highlights(.basic))
        session.stop()
        session.restore(model)
        #expect(model.recipe == base)
    }

    @Test func `each reviewed write returns one fresh version and restores as a session`() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let engine = StubEngine()
        let model = try await readyEditor(in: folder, engine: engine)
        let session = model.assistant
        defer { session.disableRequests(); session.stop() }
        let locator = try String(
            contentsOf: folder.appending(path: DesktopLink.inbox.lastPathComponent),
            encoding: .utf8,
        )
        let message = Data(#"{"client":"Codex","tool":"inspect_photo"}"#.utf8)
        let invite = Task.detached { try DesktopLink.request(message, code: locator) }
        let pending = try await waitForPrompt(session)
        session.allow(pending.id, preview: true, control: true)
        let decision = try await invite.value
        let grant = try #require(JSONDecoder().decode([String: String].self, from: decision)["grant"])
        let initial = try await request(grant, "inspect_photo")
        let photo = try #require(initial["photo"] as? String)
        let turn = try #require(initial["revision"] as? String)
        let base = model.recipe
        #expect(initial["jpeg"] != nil && initial["clipping"] != nil)
        let count = engine.stills.count
        _ = try await request(grant, "inspect_photo")
        #expect(engine.stills.count == count)
        session.takeOver()
        session.handBack()
        let refreshed = try await request(grant, "inspect_photo")
        let fresh = try #require(refreshed["revision"] as? String)
        #expect(engine.stills.count == count + 1 && turn != fresh)
        let params: [String: Any] = [
            "photo": photo,
            "revision": fresh,
            "request": UUID().uuidString,
            "adjustments": [
                ["key": "basic.contrast", "value": 21],
                ["key": "basic.saturation", "value": -6],
            ],
        ]
        let first = try await request(grant, "edit_and_review", params)
        let next = try #require(first["revision"] as? String)
        #expect(first["jpeg"] != nil && first["review"] as? String == "ready" && next != fresh)
        #expect(engine.stills.last?.recipe == model.recipe && model.recipe[.contrast] == 21)
        let retry = try await request(grant, "edit_and_review", params)
        #expect(retry["error"] != nil)
        #expect(first["previousNearBlackWhitePercent"] != nil && session.rounds.count == 1)
        #expect(session.rounds.first?.changes.count == 2 && session.rounds.first?.measurement != nil)
        var rev = next
        for (target, points) in [
            ("linear", [0.0, 0.1, 0.0, 0.6]),
            ("radial", [0.5, 0.5, 0.2, 0.4]),
            ("luminanceRange", [55.0, 92]),
            ("colorRange", [0.3, 0.6]),
        ] {
            var entry: [String: Any] = [
                "photo": photo,
                "revision": rev,
                "request": UUID().uuidString,
                "target": target,
                "geometry": [true, false],
                "adjustments": [[
                    "key": "local.exposure",
                    "value": 0.2,
                ]],
            ]
            let invalid = try await request(grant, "edit_and_review", entry)
            #expect(invalid["error"] != nil)
            entry["geometry"] = points
            let applied = try await request(grant, "edit_and_review", entry)
            rev = try #require(applied["revision"] as? String)
            #expect(applied["jpeg"] != nil && applied["applied"] as? Bool == true)
        }
        #expect(model.recipe.masks.count == 4 && session.rounds.count == 5)
        _ = try await request(grant, "finish_edit", ["photo": photo, "revision": rev])
        #expect(session.rounds.count == 5)
        #expect(session.canRestore)
        session.restore(model)
        #expect(model.recipe == base)
    }

    @Test func `agent rounds respect interruptions, manual changes and one restore`() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = try await readyEditor(in: folder)
        let session = model.assistant
        defer { session.disableRequests(); session.stop() }
        let locator = try String(
            contentsOf: folder.appending(path: DesktopLink.inbox.lastPathComponent),
            encoding: .utf8,
        )
        let message = Data(#"{"client":"Codex","tool":"current_photo"}"#.utf8)
        let invite = Task.detached { try DesktopLink.request(message, code: locator) }
        let pending = try await waitForPrompt(session)
        session.allow(pending.id, preview: true, control: true)
        let decision = try await invite.value
        let grant = try #require(JSONDecoder().decode([String: String].self, from: decision)["grant"])
        let info = try await request(grant, "current_photo")
        let photo = try #require(info["photo"] as? String)
        let revision = try #require(info["revision"] as? String)
        let base = model.recipe
        func packet(_ turn: String, contrast: Int) -> [String: Any] {
            let changes: [[String: Any]] = [
                ["key": "basic.contrast", "value": contrast],
                ["key": "basic.saturation", "value": 18],
            ]
            return ["photo": photo, "revision": turn, "request": UUID().uuidString, "adjustments": changes]
        }
        let bad = try await request(grant, "apply_adjustments", packet(revision, contrast: 101))
        #expect(bad["error"] != nil && model.recipe == base)
        let first = try await request(grant, "apply_adjustments", packet(revision, contrast: 30))
        let next = try #require(first["revision"] as? String)
        #expect(session.review.draft == nil && session.driver == .agent)
        #expect(model.recipe[.contrast] == 30 && model.recipe[.saturation] == 18)
        #expect(model.assistantSliders.indication(for: .contrast)?.preview == false)
        #expect(model.assistantSliders.highlights(.basic) && !model.assistantSliders.highlights(.detail))
        let detail = try #require(session.recentActions.first?.action)
        #expect(detail.contains(ParameterID.contrast.spec.label) && detail.contains("+30"))
        #expect(detail.contains(ParameterID.saturation.spec.label) && detail.contains("+18"))
        let stale = try await request(grant, "apply_adjustments", packet(revision, contrast: 44))
        #expect(stale["error"] != nil && model.recipe[.contrast] == 30)
        model.beginEdit(.contrast)
        #expect(session.driver == .user)
        model.endEdit()
        var manual = model.recipe
        manual[.contrast] = 7
        model.commit(manual, .auto, "Manual")
        let blocked = try await request(grant, "apply_adjustments", packet(next, contrast: 44))
        #expect(blocked["error"] != nil && model.recipe[.contrast] == 7)
        session.handBack()
        let late = try await request(grant, "apply_adjustments", packet(next, contrast: 44))
        #expect(late["error"] != nil && model.recipe[.contrast] == 7)
        let read = try await request(grant, "current_recipe", ["photo": photo])
        let live = try #require(read["revision"] as? String)
        let prompt = try await request(
            grant,
            "request_user_action",
            ["photo": photo, "revision": live, "message": "Select a crop"],
        )
        #expect(prompt["paused"] as? Bool == true && session.instruction == "Select a crop")
        let status = try await request(grant, "agent_status")
        #expect(status["driver"] as? String == "input")
        let denied = try await request(grant, "preview", ["photo": photo, "size": 128])
        #expect(denied["error"] != nil)
        session.handBack()
        let resumed = try await request(grant, "agent_status")
        let fresh = try #require(resumed["revision"] as? String)
        let premature = try await request(grant, "finish_edit", ["photo": photo, "revision": fresh])
        #expect(premature["error"] != nil && session.driver == .agent)
        let blind = try await request(grant, "apply_adjustments", packet(fresh, contrast: 49))
        #expect(blind["error"] != nil)
        let now = try await request(grant, "current_recipe", ["photo": photo])
        #expect(now["protected"] as? [String] == ["basic.contrast"])
        _ = try await request(grant, "histogram", ["photo": photo])
        var mixed = packet(fresh, contrast: 49)
        mixed["adjustments"] = [["key": "basic.contrast", "value": 49], ["key": "basic.saturation", "value": 99]]
        let conflict = try await request(grant, "apply_adjustments", mixed)
        #expect((conflict["error"] as? String)?.contains("basic.contrast") == true)
        #expect(model.recipe[.contrast] == 7 && model.recipe[.saturation] == 18)
        session.unlock(.contrast)
        let refreshed = try await request(grant, "current_recipe", ["photo": photo])
        let unlocked = try #require(refreshed["revision"] as? String)
        _ = try await request(grant, "preview", ["photo": photo, "size": 128])
        let last = try await request(grant, "apply_adjustments", packet(unlocked, contrast: 49))
        let end = try #require(last["revision"] as? String)
        let delivered = try await request(grant, "finish_edit", ["photo": photo, "revision": end])
        #expect(delivered["finished"] as? Bool == true && session.code == nil && session.canRestore)
        session.restore(model)
        #expect(model.recipe[.contrast] == 7 && model.recipe[.saturation] == base[.saturation])
        #expect(!session.canRestore)
        model.undo()
        #expect(model.recipe[.contrast] == 49)
    }
}

extension DesktopSessionTests {
    @Test(arguments: [true, false])
    func `single photo handoff`(autoSync: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let active = folder.appending(path: "private-frame.CR3")
        let bytes = try SourcesSandbox.jpeg(number: 1)
        try bytes.write(to: active)
        let model = try await readyEditor(in: folder)
        let session = model.assistant
        defer { session.disableRequests(); session.stop() }
        let others = (1 ... 19).map { folder.appending(path: "other-\($0).CR3") }
        for url in others {
            try bytes.write(to: url)
            model.library.insert(LibraryItem(url: url))
        }
        model.selectAllPhotos()
        try #require(model.selectedCount == 20)
        model.settingsSync.isAutoSyncing = autoSync
        let locator = try String(
            contentsOf: folder.appending(path: DesktopLink.inbox.lastPathComponent),
            encoding: .utf8,
        )
        let message = Data(#"{"client":"Codex","tool":"current_photo"}"#.utf8)
        let invite = Task.detached { try DesktopLink.request(message, code: locator) }
        let pending = try await waitForPrompt(session)
        session.allow(pending.id, preview: true, control: true)
        _ = try await invite.value
        let grant = try #require(session.code)
        let info = try await request(grant, "current_photo")
        let photo = try #require(info["photo"] as? String)
        let revision = try #require(info["revision"] as? String)
        let changes: [[String: Any]] = [
            ["key": "basic.contrast", "value": 30],
            ["key": "basic.saturation", "value": 18],
            ["key": "basic.shadows", "value": 40],
        ]
        let reply = try await request(
            grant,
            "apply_adjustments",
            ["photo": photo, "revision": revision, "request": UUID().uuidString, "adjustments": changes],
        )
        try #require(reply["applied"] as? Bool == true)
        model.beginEdit(.contrast)
        model.setValue(.contrast, 100)
        model.setValue(.contrast, 30)
        model.endEdit()
        #expect(session.protected.isEmpty)
        model.setValue(.shadows, 18)
        session.handBack()
        #expect(session.protected == [.shadows])
        #expect(!model.canSync)
        session.stop(autoSync ? .interrupted : .stopped)
        #expect(session.ending == (autoSync ? .interrupted : .stopped))
        #expect(session.canRestore)
        let run = try #require(model.agentRuns.first)
        session.restore(model)
        #expect(model.recipe[.shadows] == 18 && model.recipe[.contrast] == 0)
        model.undo()
        model.redo()
        model.undo()
        #expect(model.recipe[.contrast] == 30)
        await model.settingsSync.idle()
        #expect(model.settingsSync.isAutoSyncing == autoSync)
        for url in others {
            await model.saves.wait(for: url)
            #expect(!FileManager.default.fileExists(atPath: SidecarStore().url(for: url).path))
        }
        model.select(active)
        model.settingsSync.isAutoSyncing = false
        model.setValue(.saturation, 9)
        model.saveNow()
        await model.saves.wait(for: active)
        let saved = SidecarStore().loadHistory(for: active)
        #expect(saved.flatMap(\.steps).contains { $0.handoff?.task == run.id })
        let reopened = try await readyEditor(in: folder, inbox: folder.appending(path: "new-inbox"))
        defer { reopened.assistant.disableRequests() }
        await reopened.historyTask?.value
        let restoredRun = try #require(reopened.agentRuns.first)
        #expect(restoredRun.id == run.id)
        reopened.assistant.revisit(restoredRun, in: reopened)
        reopened.assistant.restore(reopened)
        #expect(reopened.recipe[.contrast] == 0 && reopened.recipe[.saturation] == 9 && reopened.recipe[.shadows] == 18)
        #expect(reopened.agentRuns.isEmpty)
        reopened.undo()
        #expect(reopened.agentRuns.first?.id == run.id)
        reopened.saveNow()
        await reopened.saves.wait(for: active)
    }
}

extension DesktopSessionTests {
    @Test func `restores camera precision white balance`() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = try await readyEditor(in: folder)
        defer { model.assistant.disableRequests() }
        var base = model.recipe
        base[.temperature] = 5166.87
        base[.tint] = 2.93
        base.whiteBalanceMode = .asShot
        model.commit(base, .edit, "Camera")
        let task = UUID()
        let start = model.history[model.historyIndex].id
        var edit = base
        edit[.temperature] = 5750
        edit[.tint] = 6
        edit.whiteBalanceMode = .custom
        model.commit(
            edit,
            .auto,
            "Agent",
            autoSyncs: false,
            handoff: .init(task: task, start: start, started: Date(), role: .agent),
        )
        model.setValue(.contrast, 17)
        let back = try #require(model.agentRecovery(task)?.restored)
        #expect(back.whiteBalanceMode == .asShot && back[.temperature] == 5166.87 && back[.tint] == 2.93)
        model.setValue(.tint, 14)
        let manual = try #require(model.agentRecovery(task)?.restored)
        #expect(manual.whiteBalanceMode == .custom && manual[.tint] == 14 && manual[.temperature] == 5166.87)
        model.saveNow()
        await model.saves.wait(for: folder.appending(path: "private-frame.CR3"))
    }

    @Test func `recovery respects later edits versions and a trimmed baseline`() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = try await readyEditor(in: folder)
        defer { model.assistant.disableRequests() }
        let first = UUID()
        let second = UUID()
        let initial = model.recipe
        func automatic(_ values: [ParameterID: Double], task: UUID) {
            let start = model.history[model.historyIndex].id
            var recipe = model.recipe
            for (key, value) in values {
                recipe[key] = value
            }
            model.commit(
                recipe,
                .auto,
                "Agent",
                autoSyncs: false,
                handoff: .init(task: task, start: start, started: Date(), role: .agent),
            )
        }
        automatic([.contrast: 36, .saturation: 19, .shadows: 10], task: first)
        #expect(model.agentRecovery(first)?.restored == initial)
        model.setValue(.contrast, 18)
        model.setValue(.contrast, 36)
        automatic([.saturation: 40], task: second)
        let current = model.recipe
        model.restoreAgentRun(first)
        #expect(model.recipe[.contrast] == 36 && model.recipe[.saturation] == 40 && model.recipe[.shadows] == 0)
        model.undo()
        #expect(model.recipe == current)
        model.history.removeFirst()
        model.historyIndex -= 1
        #expect(model.agentRecovery(first) == nil)
        model.restoreAgentRun(first)
        #expect(model.recipe == current)
        let other = HistorySession(steps: model.history, versionID: UUID())
        model.clearHistory()
        model.earlierSessions = [other]
        #expect(model.agentRuns.isEmpty)
        await model.saves.wait(for: folder.appending(path: "private-frame.CR3"))
    }
}

extension DesktopSessionTests {
    enum HandoffCase: CaseIterable {
        case batchRequest, localMasks, priorUndo, mixedUndo, latePaste, repeatedControl, sameTurn, olderFirst,
             newerFirst, switched,
             largeSelection, calibration, decline, unlocked, trimmedUndo, dragExpiry, readOnly, trimmedRestore,
             afterTrim, newSync, lateAuto, lateReturn, professional, failedSave
    }

    @Test(arguments: HandoffCase.allCases)
    func `handoff boundaries`(_ scenario: HandoffCase) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let active = folder.appending(path: "private-frame.CR3")
        let other = folder.appending(path: "other.CR3")
        let bytes = try SourcesSandbox.jpeg(number: 1)
        for url in [active, other] {
            try bytes.write(to: url)
        }
        let delayed = GatedEngine()
        let engine: any EditingEngine = (scenario == .lateAuto || scenario == .lateReturn) ? delayed : StubEngine()
        let model = try await readyEditor(in: folder, engine: engine)
        model.makeWorkerEngine = { StubEngine() }
        model.library.insert(LibraryItem(url: other))
        model.selectAllPhotos()
        let store = SidecarStore()
        let session = model.assistant
        defer { session.disableRequests(); session.stop() }
        let locator = try String(
            contentsOf: folder.appending(path: DesktopLink.inbox.lastPathComponent),
            encoding: .utf8,
        )
        func connect(decline: Bool = false) async throws {
            let message = Data(#"{"client":"Codex","tool":"current_photo"}"#.utf8)
            let invite = Task.detached { try DesktopLink.request(message, code: locator) }
            let pending = try await waitForPrompt(session)
            if scenario == .readOnly {
                model.isFindingDust = true
                #expect(!session.canGrantControl)
                model.isFindingDust = false
                #expect(session.canGrantControl)
            }
            if decline {
                session.decline(pending.id)
            } else {
                session.allow(pending.id, preview: true, control: true)
            }
            _ = try await invite.value
            #expect((session.driver == .agent) == !decline)
        }
        func adjust(_ values: [String: Int]) async throws {
            let grant = try #require(session.code)
            let info = try await request(grant, "current_photo")
            let photo = try #require(info["photo"] as? String)
            let current = try await request(grant, "current_recipe", ["photo": photo])
            let revision = try #require(current["revision"] as? String)
            _ = try await request(grant, "histogram", ["photo": photo])
            let changes: [[String: Any]] = values.map { ["key": "basic." + $0.key, "value": $0.value] }
            let reply = try await request(
                grant,
                "apply_adjustments",
                ["photo": photo, "revision": revision, "request": UUID().uuidString, "adjustments": changes],
            )
            try #require(reply["applied"] as? Bool == true)
        }
        func send(
            _ tool: String,
            _ values: [ParameterID: Double],
            extra: [String: Any] = [:],
        ) async throws -> [String: Any] {
            let grant = try #require(session.code)
            let info = try await request(grant, "current_photo")
            let photo = try #require(info["photo"] as? String)
            let state = try await request(grant, "current_recipe", ["photo": photo])
            let revision = try #require(state["revision"] as? String)
            _ = try await request(grant, "histogram", ["photo": photo])
            var packet: [String: Any] = [
                "photo": photo,
                "request": UUID().uuidString,
                "revision": revision,
                "adjustments": values
                    .map { ["key": $0.key.rawValue, "value": $0.value] as [String: Any] },
            ]
            packet.merge(extra) { _, v in v }
            return try await request(grant, tool, packet)
        }
        if scenario == .priorUndo || scenario == .mixedUndo || scenario == .trimmedUndo {
            model.settingsSync.isAutoSyncing = true
            model.setValue(.contrast, 10)
            await model.settingsSync.idle()
            try #require(store.load(for: other)?.recipe[.contrast] == 10)
        }
        try await connect()
        #expect(!model.canPerform(.toggleAutoSync))
        #expect(!model.canPerform(.undoSync))
        #expect(!model.canConvertLightroomEdits)
        switch scenario {
        case .priorUndo, .mixedUndo, .trimmedUndo:
            if scenario != .priorUndo {
                try await adjust(["contrast": 30])
            }
            session.stop()
            if scenario != .priorUndo {
                model.setValue(.saturation, 9)
                await model.settingsSync.idle()
            }
            if scenario == .trimmedUndo {
                for _ in 0 ..< 498 {
                    model.recordHistory(.edit, "later", autoSyncs: false)
                }
                try #require(model.history.first?.handoff?.role == .agent)
            }
            model.undo()
            await model.settingsSync.idle()
            #expect((store.load(for: other)?.recipe[.contrast] ?? 0) == (scenario != .priorUndo ? 10 : 0))
        case .lateAuto, .lateReturn:
            model.settingsSync.isAutoSyncing = true
            session.takeOver()
            delayed.gate.hold()
            defer { delayed.gate.release() }
            model.autoTone()
            try await SourcesSandbox.eventually { delayed.gate.arrived > 0 }
            if scenario == .lateAuto {
                session.stop()
            } else {
                session.handBack()
            }
            delayed.gate.release()
            try await Task.sleep(for: .milliseconds(200))
            await model.settingsSync.idle()
            #expect(model.recipe[.exposure] == 0)
            #expect(store.load(for: other) == nil)
        case .newSync:
            try await adjust(["contrast": 30])
            try await adjust(["contrast": 40])
            session.stop()
            for _ in 0 ..< 498 {
                model.recordHistory(.edit, "later", autoSyncs: false)
            }
            model.settingsSync.isAutoSyncing = true
            model.setValue(.saturation, 9)
            await model.settingsSync.idle()
            try #require(model.history.first?.handoff?.role == .agent)
            try #require(store.load(for: other)?.recipe[.saturation] == 9)
            model.undo()
            await model.settingsSync.idle()
            #expect((store.load(for: other)?.recipe[.saturation] ?? 0) == 0)
            #expect((store.load(for: other)?.recipe[.contrast] ?? 0) == 0)
        case .afterTrim:
            try await adjust(["contrast": 30])
            session.stop()
            session.restore(model)
            try await connect()
            try await adjust(["contrast": 50])
            session.stop()
            model.history.removeFirst()
            model.historyIndex -= 1
            try model.restoreAgentRun(#require(model.agentRuns.first).id)
            #expect(model.recipe[.contrast] == 0)
        case .latePaste:
            let previous = folder.appending(path: "previous.CR3")
            try bytes.write(to: previous)
            var past = EditRecipe()
            past[.contrast] = 51
            try store.saveOrRemove(Sidecar(recipe: past), for: previous)
            model.previousSelection = previous
            session.takeOver()
            model.pasteFromPrevious()
            session.stop()
            try await Task.sleep(for: .milliseconds(200))
            await model.settingsSync.idle()
            #expect(model.recipe[.contrast] == 0)
            #expect(store.load(for: other) == nil)
        case .readOnly:
            try await adjust(["contrast": 30])
            session.stop()
            model.readOnlyReason = .damaged
            #expect(!session.canRestore)
            model.readOnlyReason = nil
            #expect(session.canRestore)
        case .dragExpiry:
            try await adjust(["contrast": 30])
            model.beginEdit(.saturation)
            model.setValue(.saturation, 7)
            session.stop(.expired)
            model.endEdit()
            #expect(model.agentRuns.first?.outcome == DesktopSession.Ending.expired.rawValue)
            #expect(session.canRestore)
            session.restore(model)
            #expect(model.recipe[.saturation] == 7 && model.recipe[.contrast] == 0)
        case .sameTurn, .repeatedControl, .unlocked:
            try await adjust(["contrast": 30])
            model.setValue(.contrast, 7)
            if scenario == .unlocked {
                session.unlock(.contrast)
            }
            if scenario == .repeatedControl {
                session.handBack()
            }
            model.setValue(.contrast, 30)
            session.handBack()
            try await adjust(["saturation": 20])
            session.stop()
            session.restore(model)
            #expect(model.recipe[.contrast] == (scenario == .sameTurn ? 0 : 30))
            #expect(model.recipe[.saturation] == 0)
        case .olderFirst, .newerFirst, .trimmedRestore:
            let initial = model.recipe
            try await adjust(["contrast": 30, "saturation": 20])
            session.stop()
            try await connect()
            try await adjust(["contrast": 50])
            session.stop()
            let runs = model.agentRuns
            try #require(runs.count == 2)
            model.restoreAgentRun(runs[scenario != .newerFirst ? 1 : 0].id)
            #expect(model.recipe[.contrast] == (scenario != .newerFirst ? 50 : 30))
            #expect(model.recipe[.saturation] == (scenario != .newerFirst ? 0 : 20))
            if scenario == .trimmedRestore {
                model.history.removeFirst()
                model.historyIndex -= 1
                #expect(model.agentRecovery(runs[0].id) == nil)
                model.restoreAgentRun(runs[0].id)
                #expect(model.recipe[.contrast] == 50)
            } else {
                model.restoreAgentRun(runs[scenario != .newerFirst ? 0 : 1].id)
                #expect(model.recipe == initial)
            }
        case .switched:
            try await adjust(["contrast": 30])
            model.select(other)
            await model.saves.wait(for: active)
            #expect(store.loadHistory(for: active).flatMap(\.steps).last?.handoff?.outcome == DesktopSession.Ending
                .switched.rawValue)
        case .largeSelection, .decline:
            try await adjust(["contrast": 30])
            session.stop()
            if scenario == .decline {
                try await connect(decline: true)
            } else {
                for index in 1 ... 63 {
                    model.library.insert(LibraryItem(url: folder.appending(path: "\(index).CR3")))
                }
                model.selectAllPhotos()
                try #require(model.selectedCount == 65)
                try session.revisit(#require(model.agentRuns.first), in: model)
            }
            #expect(session.canRestore)
            session.restore(model)
            #expect(model.recipe[.contrast] == 0)
        case .professional:
            let original = model.recipe
            let invalid = try await send("apply_adjustments", [.exposure: 1, .sharpenRadius: 100])
            #expect(invalid["error"] != nil && model.recipe == original)
            let blocked = try await send("apply_adjustments", [.temperature: 5350, .contrast: 30])
            #expect(blocked["error"] != nil && model.recipe == original)
            let controls: [ParameterID: Double] = [
                .curveLights: 10,
                .hueRed: 11,
                .gradeMidtonesSaturation: 25,
                .sharpenRadius: 1.5,
                .lensVignetting: 19,
            ]
            let result = try await send("apply_adjustments", controls)
            try #require(result["applied"] as? Bool == true)
            for (key, value) in controls {
                #expect(model.recipe[key] == value)
            }
            model.setValue(.hueRed, 17)
            session.handBack()
            let conflict = try await send("apply_adjustments", [.hueRed: 18, .gradeMidtonesSaturation: 10])
            #expect(conflict["error"] != nil && model.recipe[.gradeMidtonesSaturation] == 25)
            session.stop()
            session.restore(model)
            #expect(model.recipe[.hueRed] == 17)
            for key in controls.keys where key != .hueRed {
                #expect(model.recipe[key] == original[key])
            }
        case .batchRequest:
            _ = NSApplication.shared
            model.onShowAssistant = {}
            let controller = EditorWindowController(
                model: model,
                theme: ThemeSettings(),
                onOpen: {},
                onExport: {},
                onExportWithPrevious: {},
            )
            let window = try #require(controller.window)
            let root = try #require(window.contentView)
            let overlay = try #require(root.subviews.last)
            func checkCard() async throws {
                try await Task.sleep(for: .milliseconds(120))
                root.layoutSubtreeIfNeeded()
                #expect(!window.isKeyWindow && !window.isVisible)
                #expect(!overlay.isHidden && root.bounds.contains(overlay.frame))
                #expect(overlay.frame.width >= 360 && overlay.frame.width < 410)
            }
            let original = model.recipe
            let bad = try await send("request_batch", [.curveLights: 17])
            #expect(bad["error"] != nil && session.selectionPlan == nil)
            let pending = try await send("request_batch", [.contrast: 16])
            try #require(pending["pending"] as? Bool == true)
            let first = try #require(session.selectionPlan)
            try await checkCard()
            #expect(session.driver == .input && first.batch.items.isEmpty && !first.batch.preparing)
            session.handBack()
            #expect(session.driver == .input && !session.applySelection(first.id))
            session.cancelSelection(first.id)
            session.handBack()
            await session.previewSelection(first.id)
            #expect(first.batch.items.isEmpty && model.recipe == original)
            _ = try await send("request_batch", [.contrast: 16])
            let plan = try #require(session.selectionPlan)
            await session.previewSelection(plan.id)
            try #require(plan.batch.items.count == 2)
            try await checkCard()
            #expect(model.recipe == original && store.load(for: other) == nil)
            for row in plan.batch.items {
                plan.batch.include(row, row.id.url != active)
            }
            try #require(session.applySelection(plan.id))
            await model.settingsSync.idle()
            #expect(session.code == nil && model.recipe == original)
            #expect(session.showsBatchResult(in: model))
            #expect(store.load(for: other)?.recipe[.contrast] == 16)
            model.undoSync()
            await model.settingsSync.idle()
            #expect(store.load(for: other) == nil)
        case .localMasks:
            let ticket = try #require(session.code)
            model.keepSelectionShown()
            try #require(session.code == ticket)
            let stub = try #require(engine as? StubEngine)
            let absent = try await send("apply_mask", [.localExposure: 1], extra: ["target": "sky"])
            #expect(absent["error"] != nil && model.recipe.masks.isEmpty)
            stub.computed = [AIMask(
                kind: .subject,
                provider: "stub",
                revision: 1,
                analysisHash: "h",
                center: ImagePoint(x: 0.5, y: 0.5),
                bitmap: MaskBitmap(sha256: "o", width: 4, height: 4),
            )]
            for target in ["subject", "people", "sky", "sky"] {
                let result = try await send(
                    "apply_mask",
                    [.localExposure: model.recipe.masks.count == 3 ? 0.3 : 0.5],
                    extra: ["target": target],
                )
                try #require(result["applied"] as? Bool == true)
            }
            try #require(model.recipe.masks.count == 3 && model.recipe.masks[2][.localExposure] == 0.3)
            var next = model.recipe
            next.masks[1][.localContrast] = 9
            model.commit(next, .mask(.people), "manual")
            session.handBack()
            let blocked = try await send("apply_mask", [.localExposure: 1], extra: ["target": "people"])
            #expect(blocked["error"] != nil)
            session.stop()
            session.restore(model)
            #expect(model.recipe.masks == [next.masks[1]])
        case .failedSave:
            let files = FileManager.default
            try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
            defer { try? files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
            try await adjust(["contrast": 30])
            model.setValue(.shadows, 13)
            session.stop(.interrupted)
            model.saveNow()
            await model.saves.flush()
            for _ in 0 ..< 200 where model.saveError == nil {
                try await Task.sleep(for: .milliseconds(5))
            }
            try #require(model.saveError?.url == active)
            try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
            model.saveNow()
            await model.saves.wait(for: active)
            let reopened = try await readyEditor(in: folder, engine: StubEngine())
            defer { reopened.assistant.disableRequests() }
            try #require(reopened.recipe[.contrast] == 30 && reopened.recipe[.shadows] == 13)
            try reopened.restoreAgentRun(#require(reopened.agentRuns.first).id)
            #expect(reopened.recipe[.contrast] == 0 && reopened.recipe[.shadows] == 13)
            reopened.saveNow()
            await reopened.saves.wait(for: active)
            #expect(store.load(for: active)?.recipe[.shadows] == 13)
        case .calibration:
            try await adjust(["contrast": 30])
            session.stop()
            var next = model.recipe
            next.exposureAnchor = ExposureAnchor(stops: 2, source: .target, camera: next.exposureAnchor?.camera)
            model.commit(next, .baseLook, "calibrated")
            try model.restoreAgentRun(#require(model.agentRuns.first).id)
            #expect(model.recipe.exposureAnchor == next.exposureAnchor)
            #expect(model.recipe[.contrast] == 0)
        }
        model.saveNow()
        await model.saves.wait(for: active)
        await model.saves.wait(for: other)
    }
}
