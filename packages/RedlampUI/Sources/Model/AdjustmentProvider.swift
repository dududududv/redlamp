import Foundation
import RedlampEngineAPI

/// Invoke only explicitly selected local clients. Prompts and responses never appear in
/// launch arguments, console output, telemetry or edit history.
public enum AdjustmentProvider {
    public enum Failure: Error { case missing, rejected, interrupted, timeout }

    public static func suggest(_ instruction: String, for base: EditRecipe, service: String) async throws -> Data {
        let text = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= 2048, service == "Codex" else { throw Failure.rejected }
        let values = AdjustmentReview.controls.map { field in
            "\(field.rawValue)=\(base[field]) (\(field.spec.range.lowerBound)...\(field.spec.range.upperBound))"
        }
        let prompt = """
        You translate photography instructions into Redlamp slider targets. No tools or file access.
        Output only absolute targets for changed sliders in the response schema. Exposure is in EV.
        Omit unchanged values, never exceed a range. Return an empty array if the instruction cannot be met.
        Current values and ranges:
        \(values.joined(separator: "\n"))
        Photographer's instruction:
        \(text)
        """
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

    private static func run(_ path: String, prompt: String) async throws -> Data {
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try manager.createDirectory(
            at: folder,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700],
        )
        defer { try? manager.removeItem(at: folder) }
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
