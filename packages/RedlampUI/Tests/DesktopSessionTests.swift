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
}
