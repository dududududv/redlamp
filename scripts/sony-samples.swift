// B009. Keep capture metadata and the review thumbnails in the local run directory.
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import RedlampEngine
import RedlampEngineAPI
import RedlampServices

struct Capture: Codable {
    let key: String
    let digest: String
    let raw: String
    let camera: RawFileIdentity
    let style: String?
    let embeddedSize: PixelSize
    let measurements: DecodeMeasurements
    let recipeVersion: Int
}

struct Run: Codable {
    let decoder: String
    var captures: [Capture] = []
}

enum Problem: Error { case invalidRaw, duplicate, preview, export, arguments }

/// Sony TIFF MakerNote Creative Style (0xb020). Only read the little-endian
/// layout observed on the A6700. Unknown formats leave this field empty.
func creativeStyle(_ url: URL) -> String? {
    guard let f = try? FileHandle(forReadingFrom: url) else { return nil }
    defer { try? f.close() }
    guard let bytes = try? f.read(upToCount: 128 * 1024), bytes.starts(with: [73, 73, 42, 0]) else { return nil }
    func word(_ i: Int) -> Int {
        Int(bytes[i]) + (Int(bytes[i + 1]) << 8)
    }
    func offset(_ i: Int) -> Int {
        word(i) + (word(i + 2) << 16)
    }
    func entry(_ start: Int, _ tag: Int, _ type: Int) -> Int? {
        guard start >= 8, start + 2 <= bytes.count else { return nil }
        let end = start + 2 + 12 * word(start)
        guard end <= bytes.count else { return nil }
        return stride(from: start + 2, to: end, by: 12).first { word($0) == tag && word($0 + 2) == type }
    }
    guard bytes.count >= 8, let exif = entry(offset(4), 0x8769, 4),
          let maker = entry(offset(exif + 8), 0x927C, 7),
          let style = entry(offset(maker + 8), 0xB020, 2) else { return nil }
    let n = offset(style + 4), start = offset(style + 8)
    guard (5 ... 64).contains(n), start + n <= bytes.count else { return nil }
    let text = bytes[start ..< (start + n)].prefix { $0 != 0 }
    guard !text.isEmpty, text.allSatisfy({ (32 ... 126).contains($0) }) else { return nil }
    return String(bytes: text, encoding: .ascii)
}

func digest(_ raw: URL) throws -> String {
    let file = try FileHandle(forReadingFrom: raw)
    defer { try? file.close() }
    var hash = SHA256()
    while let chunk = try file.read(upToCount: 1024 * 1024), !chunk.isEmpty {
        hash.update(data: chunk)
    }
    return hash.finalize().map { String(format: "%02x", $0) }.joined()
}

struct Frame {
    let mid: [Double]
    let highlights: [Double]

    /// Preserve framing by using the same upright normalized coordinates in both
    /// exports. Average linear luminance per 32 px tile to limit edge misalignment.
    init(_ image: CGImage, destination: URL) throws {
        let width = 1536, height = 1024, side = 32
        guard abs(Double(image.width) / Double(image.height) - 1.5) < 0.01 else { throw Problem.preview }
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        try bytes.withUnsafeMutableBytes { buffer in
            guard let ctx = CGContext(
                data: buffer.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue,
            ) else { throw Problem.export }
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard let rendered = ctx.makeImage(), let dst = CGImageDestinationCreateWithURL(
                destination as CFURL,
                "public.jpeg" as CFString,
                1,
                nil,
            ) else { throw Problem.export }
            CGImageDestinationAddImage(
                dst,
                rendered,
                [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary,
            )
            guard CGImageDestinationFinalize(dst) else { throw Problem.export }
        }
        let linear = (0 ... 255).map { n -> Double in
            let x = Double(n) / 255
            return x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
        }
        var tiles = [Double](repeating: 0, count: width * height / (side * side))
        var peak = [Int](repeating: 0, count: 3)
        for y in 0 ..< height {
            for x in 0 ..< width {
                let i = 4 * (y * width + x)
                let luma = 0.2126 * linear[Int(bytes[i])] + 0.7152 * linear[Int(bytes[i + 1])] + 0.0722 *
                    linear[Int(bytes[i + 2])]
                tiles[y / side * (width / side) + x / side] += luma / Double(side * side)
                for k in 0 ..< 3 where bytes[i + k] >= 254 {
                    peak[k] += 1
                }
            }
        }
        mid = tiles
        highlights = peak.map { 100 * Double($0) / Double(width * height) }
    }

    func row(_ key: String, _ name: String, versus ref: Frame) -> String {
        let stops = zip(mid, ref.mid).compactMap { current, baseline -> Double? in
            guard (0.125 ... 0.25).contains(baseline) else { return nil }
            return log2(max(current, 1e-8) / baseline)
        }.sorted()
        let n = stops.count
        let median = n < 8 ? "NA" : String(format: "%.3f", (stops[(n - 1) / 2] + stops[n / 2]) / 2)
        return ([key, name, String(n), median] + highlights.map { String(format: "%.4f", $0) }).joined(separator: "\t")
    }
}

func reference(_ raw: URL, out: URL, key: String) throws -> (Frame, PixelSize) {
    guard let jpg = Thumbnails.cameraPreview(of: raw, maxPixelSize: 10000),
          max(jpg.width, jpg.height) >= 1536 else { throw Problem.preview }
    return try (
        Frame(jpg, destination: out.appending(path: key + "-camera.jpg")),
        PixelSize(width: jpg.width, height: jpg.height),
    )
}

do {
    guard CommandLine.arguments.count >= 3 else { throw Problem.arguments }
    let out = URL(fileURLWithPath: CommandLine.arguments[1])
    var run = Run(decoder: ImageDecoder.rawDecoderVersion)
    var lines = ["sample\tprofile\tmidTiles\tmedianEV\tR254pct\tG254pct\tB254pct"]
    let engine = try RedlampEngine(decoder: InProcessDecoder(), cameraProfiles: .user)
    for (index, path) in CommandLine.arguments.dropFirst(2).enumerated() {
        let raw = URL(fileURLWithPath: path).standardizedFileURL
        let key = String(format: "S%02d", index + 1)
        guard raw.pathExtension.lowercased() == "arw" else { throw Problem.invalidRaw }
        let hash = try digest(raw)
        guard !run.captures.contains(where: { $0.digest == hash }) else { throw Problem.duplicate }
        let (ref, size) = try autoreleasepool { try reference(raw, out: out, key: key) }
        let info = try await engine.open(raw)
        guard info.isRaw, let diagnostics = info.diagnostics,
              diagnostics.identity.refusal == nil else { throw Problem.invalidRaw }
        let entry = Capture(
            key: key,
            digest: hash,
            raw: raw.path,
            camera: diagnostics.identity,
            style: creativeStyle(raw),
            embeddedSize: size,
            measurements: diagnostics.measurements,
            recipeVersion: EditRecipe.currentProcessVersion,
        )
        run.captures.append(entry)
        lines.append(ref.row(key, "camera", versus: ref))
        var variants = [("default", EditRecipe())]
        if entry.style == "Standard",
           let match = await engine.cameraProfileLooks()
           .first(where: { $0.group == .cameraMatching && $0.reference.name == "Camera ST" }) {
            var edit = EditRecipe()
            edit.baseLook = match.reference
            variants.append(("Camera ST", edit))
        }
        for (label, edit) in variants {
            let image = try await engine.renderStill(StillRequest(
                recipe: edit,
                maxLongEdge: 1536,
                colorSpace: .sRGB,
                bitsPerComponent: 16,
                purpose: .export,
            ))
            let frame = try Frame(
                image,
                destination: out.appending(path: key + "-" + label.replacingOccurrences(of: " ", with: "-") + ".jpg"),
            )
            lines.append(frame.row(key, label, versus: ref))
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(run).write(to: out.appending(path: "captures.json"), options: .atomic)
        try (lines.joined(separator: "\n") + "\n").write(
            to: out.appending(path: "metrics.tsv"),
            atomically: true,
            encoding: .utf8,
        )
        print(key, entry.camera.model ?? "?", variants.count)
    }
} catch {
    FileHandle.standardError.write(Data("Check ARW inputs, embedded JPEGs and renderer. \(type(of: error))\n".utf8))
    exit(1)
}
