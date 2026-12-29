import AppKit
import ImageIO
import RedlampUI

extension WindowMemoryBench {
    /// Use the built CLI over pipes. Neither launch arguments nor logs contain a session code.
    static func desktop(_ model: EditorModel, urls: [URL]) async throws {
        let session = DesktopSession()
        guard let cli = ProcessInfo.processInfo.environment["REDLAMP_QA_CLI"] else { throw CocoaError(.fileNoSuchFile) }
        let original = model.recipe
        let photo = model.selection
        let history = model.history.count
        try session.authorize(model, service: "Codex", preview: true)
        guard let code = session.code else { throw CocoaError(.userCancelled) }

        func call(_ tool: String, _ args: [String: Any] = [:], denied: Bool = false) async throws -> [String: Any] {
            let message = try JSONSerialization.data(withJSONObject: [
                "jsonrpc": "2.0",
                "id": 1,
                "method": "tools/call",
                "params": ["name": tool, "arguments": args],
            ]) + Data([10])
            let reply = try await Task.detached {
                let process = Process(), input = Pipe(), output = Pipe()
                process.executableURL = URL(fileURLWithPath: cli)
                process.arguments = ["mcp", "--desktop"]
                process.environment = ProcessInfo.processInfo.environment
                    .merging(["REDLAMP_DESKTOP_SESSION": code]) { _, new in new }
                process.standardInput = input
                process.standardOutput = output
                try process.run()
                try input.fileHandleForWriting.write(contentsOf: message)
                try input.fileHandleForWriting.close()
                let data = try output.fileHandleForReading.readToEnd() ?? Data()
                process.waitUntilExit()
                guard process.terminationStatus == 0 else { throw CocoaError(.executableLoad) }
                return data
            }.value
            let object = try JSONSerialization.jsonObject(with: reply) as? [String: Any]
            guard let response = object?["result"] as? [String: Any],
                  let content = response["content"] as? [[String: String]],
                  let text = content.first?["text"] else { throw CocoaError(.fileReadCorruptFile) }
            check(!text.contains("/") && !text.contains("shot000") && !text.contains(code), "private information")
            check((response["isError"] as? Bool ?? false) == denied, tool + " error status")
            if denied {
                return [:]
            }
            if tool == "preview" {
                guard let encoded = content.last?["data"], let jpeg = Data(base64Encoded: encoded),
                      let src = CGImageSourceCreateWithData(jpeg as CFData, nil),
                      let image = CGImageSourceCreateImageAtIndex(src, 0, nil),
                      let info = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any]
                else { throw CocoaError(.fileReadCorruptFile) }
                check(
                    max(image.width, image.height) == 512 && info[kCGImagePropertyGPSDictionary as String] == nil &&
                        info[kCGImagePropertyExifDictionary as String] == nil,
                    "preview size or metadata",
                )
            }
            return try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] ?? [:]
        }
        let info = try await call("current_photo")
        guard let id = info["photo"] as? String else { throw CocoaError(.fileReadCorruptFile) }
        let selection = try await call("selection")
        check(selection["active"] as? String == id && selection["photos"] as? [String] == [id], "selection")
        let edit = try await call("current_recipe", ["photo": id])
        check((edit["parameters"] as? [String: Double])?["basic.exposure"] == original[.exposure], "exposure")
        let histogram = try await call("histogram", ["photo": id])
        check((histogram["bins"] as? [String: [Int]])?["luminance"]?.reduce(0,+) ?? 0 > 0, "empty histogram")
        _ = try await call("preview", ["photo": id, "size": 512])
        _ = try await call("preview", ["photo": id, "size": 769], denied: true)
        _ = try await call("current_recipe", ["photo": "different"], denied: true)
        _ = try await call("render", ["image": "chart"], denied: true)
        check(
            model.recipe == original && model.selection == photo && model.history.count == history && !NSApp.isActive,
            "read side effects",
        )
        guard let other = urls.first(where: { $0 != photo }) else { throw CocoaError(.fileNoSuchFile) }
        model.select(other)
        _ = try await call("current_photo", denied: true)
        try await wait("second frame") { model.info?.url == other && !model.isLoading && model.hasFrame }
        check(session.code == nil && !NSApp.isActive, "revocation")
        print("PASS desktop MCP · five reads, preview bound, authorization, history, switch, inactive")
    }
}
