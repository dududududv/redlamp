// Local-only compatibility report. Never serialize identity hashes, paths, tables, or adjustment values.
import Foundation
@_spi(Harness) import RedlampEngineAPI
@_spi(Harness) import RedlampServices

private struct Inventory {
    private var rows: [String] = []
    private var impact: [String: Set<String>] = [:]
    private var partial = Set<String>()
    private var excluded: [String] = []
    private var totals: [String: Int] = [:]

    init(_ roots: [URL]) {
        let library = CameraProfileLibrary(locations: .init(
            cameraRaw: nil, userCameraRaw: nil, lightroomResources: roots,
        ))
        for raw in [true, false] {
            let found = library.profiles(make: raw ? "SONY" : nil, model: raw ? "ILCE-6700" : nil, isRaw: raw)
            let input = raw ? "RAW" : "bitmap"
            for profile in found.profiles {
                add(input, profile.source, profile.dcp.name, base: "-", fields: [], id: profile.dcp.identity)
            }
            for candidate in found.looks {
                let look = candidate.look
                let base = raw ? look.baseProfile ?? "Adobe Standard" : "-"
                if raw, found.base(for: look) == nil {
                    excluded.append([input, safe(look.name), "missing-dcp", safe(base)].joined(separator: "\t"))
                    continue
                }
                add(input, candidate.source, look.name, base: base, fields: look.omittedFields, id: look.identity)
            }
        }
        for url in library.issues.keys {
            // Classify the actual error, independent of the system language.
            var reason = "unreadable"
            if url.pathExtension.lowercased() == "xmp", let data = try? Data(contentsOf: url, options: .alwaysMapped) {
                do { _ = try AdobeLook(xmp: data) }
                catch {
                    switch error {
                    case .needsPhotoTables: reason = "requires-photo-tables"
                    case .missingTable: reason = "missing-table"
                    case .unreadableTable: reason = "invalid-table"
                    case .nothingToRender: reason = "no-renderable-data"
                    case .notALook: continue
                    default: reason = "invalid-profile"
                    }
                }
            }
            let name = safe(url.deletingPathExtension().lastPathComponent)
            excluded.append("filtered\t\(name)\t\(reason)\t-")
        }
    }

    private func safe(_ text: String) -> String {
        guard text.count <= 120, text.rangeOfCharacter(from: .controlCharacters) == nil,
              !text.contains("/"), !text.contains("\\"), !text.hasPrefix("Table_") else { return "[redacted]" }
        return text
    }

    private mutating func add(
        _ input: String, _ source: CameraProfileLibrary.Source, _ name: String,
        base: String, fields: [String], id: String,
    ) {
        let keys = Set(fields.map(safe)).sorted()
        let status = keys.isEmpty ? "supported" : "partial"
        let reason = keys.isEmpty ? "-" : "unhandled-settings"
        rows.append([
            input,
            source.rawValue,
            safe(name),
            safe(base),
            status,
            reason,
            keys.isEmpty ? "-" : keys.joined(separator: ","),
        ].joined(separator: "\t"))
        totals[input, default: 0] += 1
        if !keys.isEmpty {
            totals[input + "-partial", default: 0] += 1
            partial.insert(id)
            for field in keys {
                impact[field, default: []].insert(id)
            }
        }
    }

    var report: String {
        var lines = [
            "camera\tSONY ILCE-6700",
            "RAW\t\(totals["RAW", default: 0])",
            "bitmap\t\(totals["bitmap", default: 0])",
            "partial-unique\t\(partial.count)",
            "excluded\t\(excluded.count)",
            "RAW-partial\t\(totals["RAW-partial", default: 0])",
            "bitmap-partial\t\(totals["bitmap-partial", default: 0])",
            "field\taffected",
        ]
        let ordered = impact.sorted {
            $0.value.count == $1.value.count ? $0.key < $1.key : $0.value.count > $1.value.count
        }
        lines += ordered.map { "\($0.key)\t\($0.value.count)" }
        lines.append("input\tsource\tprofile\tbase\tstatus\treason\tfields")
        lines += rows.sorted()
        lines.append("excluded-input\tprofile\treason\tbase")
        lines += excluded.sorted()
        return lines.joined(separator: "\n")
    }
}

private func verify() throws {
    typealias Fixture = SyntheticCameraProfiles
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    func write(_ file: String, _ data: Data) throws {
        let url = root.appending(path: file)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }
    let camera = "Sony ILCE-6700"
    let matrix = [0.67, -0.06, -0.09, -0.42, 1.24, 0.20, -0.09, 0.21, 0.56]
    try write("CameraProfiles/Adobe Standard/\(camera) Adobe Standard.dcp", Fixture.dcp(
        name: "Adobe Standard", camera: camera, colorMatrices: [matrix, matrix],
    ))
    let folder = "Settings/Adobe/Profiles/Modern/"
    let mixed = Fixture.xmpLook(
        name: "Shared",
        baseProfile: nil,
        lookTable: .uniform(shift: SIMD3(3, 1, 1)),
        settings: [
            "Shadows2012": "+11",
            "Clarity2012": "+9",
        ],
    )
    try write(folder + "shared.xmp", mixed)
    try write(folder + "duplicate.xmp", mixed)
    try write(folder + "missing.xmp", Fixture.xmpLook(
        name: "Missing",
        baseProfile: "Absent",
        lookTable: .uniform(shift: SIMD3(7, 1, 1)),
    ))
    try write(folder + "adaptive.xmp", Fixture.xmpLook(name: "Adaptive", requiresRGBTables: true))
    let preset = Fixture.xmpLook(
        name: "Normal preset",
        baseProfile: nil,
        lookTable: .uniform(shift: SIMD3(9, 1, 1)),
    )
    try write(folder + "preset.xmp", Data(String(decoding: preset, as: UTF8.self)
            .replacingOccurrences(of: "PresetType=\"Look\"", with: "PresetType=\"Normal\"").utf8))
    try write(folder + "private.xmp", Fixture.xmpLook(
        name: "/Users/private/name", baseProfile: "Missing",
        lookTable: .uniform(shift: SIMD3(13, 1, 1)),
    ))
    let report = Inventory([root]).report
    precondition(report == Inventory([root]).report)
    precondition(report
        .contains("RAW\t2\nbitmap\t1\npartial-unique\t1\nexcluded\t3\nRAW-partial\t1\nbitmap-partial\t1"))
    precondition(report.contains("Clarity2012\t1\nShadows2012\t1"))
    precondition(report.contains("missing-dcp\tAbsent") && report.contains("requires-photo-tables"))
    precondition(!report.contains(root.path) && !report.contains("Table_") && !report.contains("+11"))
    precondition(!report.contains("/Users/") && report.contains("[redacted]"))
    print("Synthetic inventory passed")
}

do {
    let args = Array(CommandLine.arguments.dropFirst())
    if args == ["--self-test"] {
        try verify()
    } else {
        let roots: [URL]
        if args.isEmpty {
            roots = CameraProfileLibrary.Locations.standard.lightroomResources
        } else if args.count == 2, args[0] == "--resources" {
            roots = [URL(fileURLWithPath: args[1], isDirectory: true)]
        } else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        guard roots.contains(where: {
            FileManager.default.fileExists(atPath: $0.appending(path: "Settings/Adobe/Profiles").path)
        }) else { throw CocoaError(.fileNoSuchFile) }
        print(Inventory(roots).report)
    }
} catch {
    FileHandle.standardError.write(Data("Check the Lightroom Classic resources directory or test fixture.\n".utf8))
    exit(1)
}
