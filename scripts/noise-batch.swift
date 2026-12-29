import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import RedlampDocument
import RedlampEngine
import RedlampEngineAPI
import RedlampLibrary
import RedlampServices
@_spi(Harness) import RedlampUI

/// No app window, shared catalog, external sidecars or model downloads.
@main @MainActor
struct DenoiseBatch {
    static let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    static let model = URL(fileURLWithPath: CommandLine.arguments[2])
    static let missing = root.appending(path: "absent.mlmodelc")
    static let photos = (0 ..< 3).map { root.appending(path: "\($0).ARW") }
    static let store = SidecarStore()

    static func memory(_ phase: String) {
        var usage = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
            }
        }
        guard status == 0 else { return }
        print(
            phase,
            "current_MiB",
            usage.ri_phys_footprint >> 20,
            "peak_MiB",
            usage.ri_lifetime_max_phys_footprint >> 20,
        )
    }

    static func engine(_ url: URL) throws -> RedlampEngine {
        try RedlampEngine(decoder: InProcessDecoder(), worker: true, denoiseModelURL: url)
    }

    static func settings(_ name: String) throws -> ExportSettings {
        var settings = ExportSettings()
        settings.setFormat(.jpeg)
        settings.destinationFolder = root.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: settings.destinationFolder!, withIntermediateDirectories: true)
        settings.metadata = .none
        settings.revealInFinder = false
        settings.quality = 96
        settings.sizing.mode = .longEdge
        settings.sizing.longEdge = 2048
        return settings
    }

    static func digest(_ image: CGImage) -> SHA256.Digest {
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        bytes.withUnsafeMutableBytes { ptr in
            let context = CGContext(
                data: ptr.baseAddress,
                width: image.width,
                height: image.height,
                bitsPerComponent: 8,
                bytesPerRow: image.width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
            )!
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return SHA256.hash(data: bytes)
    }

    static func jpeg(_ url: URL) -> SHA256.Digest {
        let src = CGImageSourceCreateWithURL(url as CFURL, nil)!
        let image = CGImageSourceCreateImageAtIndex(src, 0, nil)!
        precondition(max(image.width, image.height) == 2048)
        return digest(image)
    }

    static func batch(_ name: String, modelURL: URL) async throws -> BatchExport.Report {
        let settings = try settings(name)
        let names = try ExportNames(
            photos.map { ExportNames.Photo(url: $0) },
            settings: settings,
            reading: InProcessDecoder(),
        )
        let editor = try EditorModel(engine: engine(modelURL))
        editor.makeWorkerEngine = { try? engine(modelURL) }
        let result: BatchExport.Report = await withCheckedContinuation { done in
            editor.batchExport.measureExport(names.targets, settings: settings) { done.resume(returning: $0) }
        }
        withExtendedLifetime(editor) {}
        memory(name)
        print(name, result.total, "written", result.written.count, "failed", result.failures.map(\.reason))
        precondition(result.total == 3 && result.cancelled == 0 && result.skipped == 0)
        return result
    }

    static func reference(_ url: URL, index: Int) async throws -> SHA256.Digest {
        if CommandLine.arguments.contains("--rotated") {
            let raw = try InProcessDecoder().decode(url)
            precondition(raw.orientation == [6, 5, 3][index])
            precondition(raw.info.pixelSize == raw.orientedSize)
            print("orientation", raw.orientation, raw.orientedSize, "model", raw.info.model ?? "?")
            fflush(stdout)
        }
        let engine = try engine(model)
        let info = try await engine.open(url)
        precondition(info.model == ["ILCE-7M5", "ILCE-7CR", "ILCE-6700"][index] && info.aiDenoise == .ready)
        var recipe = EditRecipe()
        if let wb = info.asShotWhiteBalance {
            recipe[.temperature] = wb.temperature
            recipe[.tint] = wb.tint
        }
        recipe[.noiseLuminance] = 20
        recipe[.noiseColor] = 25
        func preview(_ edit: EditRecipe) async throws -> SHA256.Digest {
            try await digest(engine.renderStill(StillRequest(recipe: edit, maxLongEdge: 3072)))
        }
        var unfiltered = recipe
        unfiltered[.noiseLuminance] = 0
        unfiltered[.noiseColor] = 0
        let none = try await preview(unfiltered)
        let off = try await preview(recipe)
        precondition(none != off)
        memory("off")
        recipe[.aiDenoise] = 100
        let full = try await preview(recipe)
        unfiltered[.aiDenoise] = 100
        let onlyAI = try await preview(unfiltered)
        precondition(onlyAI == full && onlyAI != none)
        memory("full")
        recipe[.aiDenoise] = 50
        let half = try await preview(recipe)
        unfiltered[.aiDenoise] = 50
        let onlyHalf = try await preview(unfiltered)
        precondition(onlyHalf == half)
        // Reuse the engine to catch stale prediction, tile and pyramid caches on process switches.
        var previous = unfiltered
        previous.processVersion = 31
        let legacy = try await preview(previous)
        let returned = try await preview(unfiltered)
        precondition(legacy != onlyHalf && returned == onlyHalf)
        memory("half")
        precondition(off != full && off != half && half != full)
        recipe.setPanel(.detail, on: false)
        let bypass = try await preview(recipe)
        recipe[.aiDenoise] = 0
        recipe.setPanel(.detail, on: false)
        let noAI = try await preview(recipe)
        precondition(bypass == noAI)
        recipe.setPanel(.detail, on: true)
        let reset = try await preview(recipe)
        memory("reset")
        precondition(reset == off)
        recipe[.aiDenoise] = [50.0, 100.0, 75.0][index]
        try store.save(Sidecar(recipe: recipe), for: url)
        let saved = try store.loadThrowing(for: url)!.recipe
        precondition(saved == recipe)
        let json = try JSONEncoder().encode(saved)
        precondition(String(decoding: json, as: UTF8.self).contains("detail.noise.pmrid.v1"))
        let settings = try settings("individual")
        let image = try await engine.renderStill(settings.stillRequest(
            recipe: saved,
            source: url,
            size: info.pixelSize,
        ))
        precondition((image.width > image.height) == (info.pixelSize.width > info.pixelSize.height))
        let dest = settings.destinationFolder!.appending(path: "\(index).jpg")
        try ImageExporter.write(image, to: dest, settings: settings, reading: InProcessDecoder())
        memory("export")
        print(info.model!, saved[.aiDenoise], "individual PASS")
        fflush(stdout)
        await engine.releaseResources()
        try await Task.sleep(for: .seconds(2))
        memory("released")
        return jpeg(dest)
    }

    static func checkMissingModel() async throws {
        let engine = try engine(missing)
        for photo in photos {
            let info = try await engine.open(photo)
            precondition(info.aiDenoise == .missingModel)
            var recipe = try store.loadThrowing(for: photo)!.recipe
            precondition(recipe[.aiDenoise] > 0)
            let fallback = try await engine.renderStill(StillRequest(recipe: recipe, maxLongEdge: 1024))
            recipe[.aiDenoise] = 0
            let plain = try await engine.renderStill(StillRequest(recipe: recipe, maxLongEdge: 1024))
            precondition(digest(fallback) == digest(plain))
            await engine.releaseResources()
            print("missing model preview matches traditional settings", info.model ?? "?")
        }
    }

    static func main() async throws {
        var expected = [SHA256.Digest]()
        for (i, url) in photos.enumerated() {
            try await expected.append(reference(url, index: i))
        }
        let result = try await batch("reopened", modelURL: model)
        precondition(result.failures.isEmpty && result.written.map(jpeg) == expected)
        try await checkMissingModel()
        var plain = try store.loadThrowing(for: photos[1])!.recipe
        plain[.aiDenoise] = 0
        try store.save(Sidecar(recipe: plain), for: photos[1])
        let fallback = try await batch("missing", modelURL: missing)
        precondition(fallback.failures.map(\.photo) == [photos[0], photos[2]])
        precondition(fallback.written.count == 1 && jpeg(fallback.written[0]) != expected[1])
        let kept = try store.loadThrowing(for: photos[0])!.recipe
        precondition(kept[.aiDenoise] == 50)
        print("PASS: strength, reset, bypass, version, reopen, batch pixel parity, missing model isolation")
    }
}
