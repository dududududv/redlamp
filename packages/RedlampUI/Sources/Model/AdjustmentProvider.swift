import Darwin
import Foundation
import RedlampEngineAPI

/// Invoke only explicitly selected local clients. Prompts and responses never appear in
/// launch arguments, console output, telemetry or edit history.
public enum AdjustmentProvider {
    public enum Failure: Error { case missing, authorization, rejected, interrupted, timeout }

    public static func suggest(
        _ instruction: String,
        for base: EditRecipe,
        service: String,
        match: ReferenceMatch? = nil,
    ) async throws -> Data {
        let text = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || match != nil, text.utf8.count <= 2048,
              ["agy", "Codex"].contains(service) else { throw Failure.rejected }
        let values = AdjustmentReview.controls.map { field in
            "\(field.rawValue)=\(base[field]) (\(field.spec.range.lowerBound)...\(field.spec.range.upperBound))"
        }
        let prompt = """
        You translate photography instructions into Redlamp slider targets. No tools or file access.
        Output only absolute targets for changed sliders in the response schema. Exposure is in EV.
        Omit unchanged values, never exceed a range. Return an empty array if the instruction cannot be met.
        Current values and ranges:
        \(values.joined(separator: "\n"))
        \(match?.prompt ?? "")
        Photographer's instruction:
        \(text)
        """
        if service == "agy" {
            let home = ProcessInfo.processInfo.environment["HOME"] ?? FileManager.default.homeDirectoryForCurrentUser
                .path
            let paths = [
                home + "/Library/Application Support/Redlamp/Tools/agy",
                home + "/.local/bin/agy",
                "/opt/homebrew/bin/agy",
                "/usr/local/bin/agy",
            ]
            guard let path = paths.first(where: { FileManager.default.isExecutableFile(atPath: $0) })
            else { throw Failure.missing }
            return try await run(path, prompt: prompt, acp: true)
        }
        let paths = [
            "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
            "/opt/homebrew/bin/codex", "/usr/local/bin/codex",
            FileManager.default.homeDirectoryForCurrentUser.appending(path: ".local/bin/codex").path,
        ]
        guard let path = paths.first(where: { FileManager.default.isExecutableFile(atPath: $0) })
        else { throw Failure.missing }
        return try await run(path, prompt: prompt)
    }

    private static func schema() throws -> Data {
        let key: [String: Any] = ["type": "string", "enum": AdjustmentReview.controls.map(\.rawValue)]
        let item: [String: Any] = [
            "type": "object",
            "properties": ["key": key, "value": ["type": "number"]],
            "additionalProperties": false,
            "required": ["key", "value"],
        ]
        return try JSONSerialization.data(withJSONObject: [
            "type": "object",
            "additionalProperties": false,
            "properties": ["adjustments": [
                "type": "array",
                "items": item,
            ]],
            "required": ["adjustments"],
        ])
    }

    private static func run(_ path: String, prompt: String, acp: Bool = false) async throws -> Data {
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try manager.createDirectory(
            at: folder,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700],
        )
        defer { try? manager.removeItem(at: folder) }
        if acp {
            let format = try String(decoding: schema(), as: UTF8.self)
            return try await AdjustmentACP.request(
                path: path,
                in: folder,
                prompt: "Return plain JSON without Markdown. Schema: " + format + "\n" + prompt,
            )
        }
        let shape = folder.appending(path: "schema.json"), reply = folder.appending(path: "result.json")
        try schema().write(to: shape)
        let client = Process(), input = Pipe()
        client.executableURL = URL(fileURLWithPath: path)
        client.currentDirectoryURL = folder
        client.arguments = [
            "exec",
            "--sandbox",
            "read-only",
            "--skip-git-repo-check",
            "--ignore-user-config",
            "--ephemeral",
            "-c",
            "features.shell_tool=false",
            "--output-schema",
            shape.path,
            "-o",
            reply.path,
            "-",
        ]
        client.environment = ProcessInfo.processInfo.environment.filter { [
            "HOME",
            "USER",
            "LANG",
            "LC_CTYPE",
            "TMPDIR",
            "CODEX_HOME",
        ].contains($0.key) }
            .merging(["PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"]) { _, new in new }
        client.standardInput = input
        client.standardOutput = FileHandle.nullDevice
        client.standardError = FileHandle.nullDevice
        try Task.checkCancellation()
        guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1
        else { throw Failure.interrupted }
        try client.run()
        defer {
            if client.isRunning {
                client.terminate()
            }
        }
        try input.fileHandleForWriting.write(contentsOf: Data(prompt.utf8))
        try input.fileHandleForWriting.close()
        let deadline = ContinuousClock.now + .seconds(90)
        while client.isRunning {
            guard ContinuousClock.now < deadline else { throw Failure.timeout }
            try await Task.sleep(for: .milliseconds(100))
        }
        try Task.checkCancellation()
        guard client.terminationStatus == 0, let size = try? reply.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size > 0, size <= 16384 else { throw Failure.interrupted }
        return try Data(contentsOf: reply)
    }
}

/// One ACP connection per request. The client exposes no filesystem, terminal or MCP
/// capabilities. Only final text from this session may enter the review transaction.
enum AdjustmentACP {
    typealias Failure = AdjustmentProvider.Failure
    private typealias Object = [String: Any]

    static func result(_ text: String) throws -> Data {
        var body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if body.hasPrefix("```json"), body.hasSuffix("```"), body.count >= 10 {
            body = String(body.dropFirst(7).dropLast(3))
        }
        let data = Data(body.utf8)
        _ = try AdjustmentReview.parse(data)
        return data
    }

    static func request(path: String, in folder: URL, prompt: String) async throws -> Data {
        let client = Process(), input = Pipe(), output = Pipe()
        client.executableURL = URL(fileURLWithPath: path)
        client.currentDirectoryURL = folder
        client.arguments = [
            "acp",
            "--stdio",
            "--sandbox",
            "--disable-telemetry",
            "--include-default-customizations=false",
            "--log-file",
            folder.appending(path: "acp.log").path,
        ]
        client.environment = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": ProcessInfo.processInfo.environment["HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.path,
            "TMPDIR": folder.path,
        ]
        client.standardInput = input
        client.standardOutput = output
        client.standardError = FileHandle.nullDevice
        let writer = input.fileHandleForWriting, reader = output.fileHandleForReading
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) != -1,
              fcntl(reader.fileDescriptor, F_SETFL, O_NONBLOCK) != -1 else { throw Failure.interrupted }
        try Task.checkCancellation()
        try client.run()
        func send(_ body: Object) throws {
            var message = body
            message["jsonrpc"] = "2.0"
            var bytes = try JSONSerialization.data(withJSONObject: message)
            bytes.append(10)
            try writer.write(contentsOf: bytes)
        }
        var session: String?
        var finished = false
        defer {
            if let session, !finished, client.isRunning {
                try? send(["method": "session/cancel", "params": ["sessionId": session]])
            }
            try? writer.close()
            if client.isRunning {
                client.terminate()
            }
        }
        var pending = 1
        try send([
            "id": pending,
            "method": "initialize",
            "params": [
                "protocolVersion": 1,
                "clientCapabilities": Object(),
                "clientInfo": ["name": "Redlamp", "version": "1"],
            ],
        ])
        let deadline = ContinuousClock.now + .seconds(90)
        var buffer = Data(), bytes = [UInt8](repeating: 0, count: 8192), response = "", total = 0
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            let count = Darwin.read(reader.fileDescriptor, &bytes, bytes.count)
            if count < 0, errno == EAGAIN || errno == EINTR {
                try await Task.sleep(for: .milliseconds(25))
                continue
            }
            total += count
            guard count > 0, total <= 4_194_304 else { throw Failure.interrupted }
            buffer.append(contentsOf: bytes.prefix(count))
            while let end = buffer.firstIndex(of: 10) {
                try Task.checkCancellation()
                let line = buffer[..<end]
                buffer.removeSubrange(...end)
                if line.isEmpty {
                    continue
                }
                guard let packet = try JSONSerialization.jsonObject(with: line) as? Object,
                      packet["jsonrpc"] as? String == "2.0" else { throw Failure.interrupted }
                if let method = packet["method"] as? String {
                    if let id = packet["id"] {
                        if method == "session/request_permission" {
                            try send(["id": id, "result": ["outcome": ["outcome": "cancelled"]]])
                        } else {
                            try send(["id": id, "error": ["code": -32601, "message": "Not supported"]])
                        }
                        throw Failure.rejected
                    }
                    guard method == "session/update", let session, let params = packet["params"] as? Object,
                          params["sessionId"] as? String == session,
                          let update = params["update"] as? Object else { continue }
                    switch update["sessionUpdate"] as? String {
                    case "agent_message_chunk":
                        guard let content = update["content"] as? Object, content["type"] as? String == "text",
                              let text = content["text"] as? String,
                              response.utf8.count + text.utf8.count <= 16384 else { throw Failure.rejected }
                        response += text
                    case "tool_call", "tool_call_update": throw Failure.rejected
                    default: break
                    }
                    continue
                }
                guard packet["id"] as? Int == pending else { throw Failure.interrupted }
                if let error = packet["error"] as? Object,
                   error["code"] as? Int == -32000 {
                    throw Failure.authorization
                }
                guard let reply = packet["result"] as? Object else { throw Failure.interrupted }
                switch pending {
                case 1:
                    guard reply["protocolVersion"] as? Int == 1 else { throw Failure.rejected }
                    pending = 2
                    try send([
                        "id": pending,
                        "method": "session/new",
                        "params": ["cwd": folder.path, "mcpServers": [Object]()],
                    ])
                case 2:
                    guard let id = reply["sessionId"] as? String,!id.isEmpty,
                          id.utf8.count <= 512 else { throw Failure.interrupted }
                    session = id
                    pending = 3
                    try send([
                        "id": pending,
                        "method": "session/prompt",
                        "params": ["sessionId": id, "prompt": [["type": "text", "text": prompt]]],
                    ])
                default:
                    guard reply["stopReason"] as? String == "end_turn" else { throw Failure.interrupted }
                    finished = true
                    return try result(response)
                }
            }
            guard buffer.count <= 1_048_576 else { throw Failure.interrupted }
        }
        throw Failure.timeout
    }
}
