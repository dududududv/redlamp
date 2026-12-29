import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import RedlampDocument
import RedlampEngine
import RedlampEngineAPI
import RedlampRecipes
import RedlampServices

/// Run against local copies only. All derivatives live in a unique scratch directory.
/// No application window, shared library, sidecar, download or external decoder.
@main
struct CompositePressure {
    static let fm = FileManager.default
    static let enlargementEdge = ProcessInfo.processInfo.environment["REDLAMP_PRESSURE_100MP"] == "1" ? 3072 : 1536

    enum Job: String, CaseIterable { case panorama, merge, enlarge }
    enum Failure: Error { case unexpectedOutput, residualFiles, changedSource, noMetrics }

    static func check(_ label: String, _ dir: URL) throws {
        var usage = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
            }
        }
        guard status == 0 else { throw Failure.noMetrics }
        let files = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])
        let bytes = try files.reduce(0) { try $0 + ($1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }
        print(
            label,
            "current/peak MiB",
            usage.ri_phys_footprint >> 20,
            usage.ri_lifetime_max_phys_footprint >> 20,
            "scratch bytes",
            bytes,
            "files",
            files.count,
        )
        fflush(stdout)
    }

    static func save(_ image: CGImage, _ url: URL, _ engine: RedlampEngine, hdr: Bool = false) throws {
        var settings = ExportSettings()
        settings.setFormat(.png)
        settings.hdrPNG = hdr
        settings.bitDepth = hdr ? 16 : 8
        try ImageExporter.write(image, to: url, settings: settings, expected: .absent, reading: engine.files)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              props[kCGImagePropertyPixelWidth] as? Int == image.width,
              props[kCGImagePropertyPixelHeight] as? Int == image.height else { throw Failure.unexpectedOutput }
    }

    static func prepare(_ raw: URL, _ dir: URL) async throws {
        let engine = try RedlampEngine(decoder: InProcessDecoder(), worker: true)
        let renderer = RecipeRenderer(engine: engine, library: RecipeLibrary(root: dir))
        let wide = try await renderer.render(nil, image: raw, maxLongEdge: 4096)
        guard wide.width == 4096, wide.height >= 1360 else { throw Failure.unexpectedOutput }
        for i in 0 ..< 3 {
            let x = i * 1024
            guard let piece = wide.cropping(to: CGRect(x: x, y: (wide.height - 1360) / 2, width: 2048, height: 1360))
            else { throw Failure.unexpectedOutput }
            try save(piece, dir.appending(path: "panorama\(i).png"), engine)
            let exposure = try await renderer.render(
                nil,
                image: raw,
                maxLongEdge: 3072,
                settings: [.exposure: Double(i - 1)],
            )
            try save(exposure, dir.appending(path: "merge\(i).png"), engine)
        }
        await engine.releaseResources()
        try check("prepared", dir)
    }

    static func run(_ job: Job, dir: URL, cancel: Bool, worker: RedlampEngine) async throws {
        let output = dir.appending(path: job.rawValue + ".png")
        let inputs = (0 ..< 3).map { dir.appending(path: "\(job.rawValue)\($0).png") }
        let started = ContinuousClock.now
        let task = Task.detached {
            let image: CGImage
            switch job {
            case .panorama:
                image = try await worker.panorama(inputs).hdr
            case .merge:
                image = try await worker.mergeExposures(inputs, reference: 1).hdr
            case .enlarge:
                guard let source = CGImageSourceCreateWithURL(dir.appending(path: "merge1.png") as CFURL, nil),
                      let still = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                          kCGImageSourceCreateThumbnailFromImageAlways: true,
                          kCGImageSourceThumbnailMaxPixelSize: enlargementEdge,
                      ] as CFDictionary) else { throw Failure.unexpectedOutput }
                let result = try LocalEnlargement.render(still, requested: 4) { fraction in
                    if cancel, fraction > 0 {
                        withUnsafeCurrentTask { $0?.cancel() }
                    }
                }
                guard result.factor == 4, result.image.width == enlargementEdge * 4,
                      result.image.height == still.height * 4 else { throw Failure.unexpectedOutput }
                image = result.image
            }
            try Task.checkCancellation()
            try save(image, output, worker, hdr: job != .enlarge)
            return "\(image.width)x\(image.height)"
        }
        if cancel, job != .enlarge {
            try await Task.sleep(for: .milliseconds(80))
            task.cancel()
        }
        let result = await task.result
        await worker.releaseResources()
        switch result {
        case let .success(size):
            guard !cancel else { throw Failure.unexpectedOutput }
            print(job.rawValue, size, started.duration(to: .now))
        case let .failure(error):
            guard cancel, error is CancellationError else { throw error }
            guard !fm.fileExists(atPath: output.path) else { throw Failure.unexpectedOutput }
            print(job.rawValue, "cancelled", started.duration(to: .now))
        }
        try check(job.rawValue, dir)
    }

    static func digest(_ url: URL) throws -> SHA256.Digest {
        try SHA256.hash(data: Data(contentsOf: url, options: .mappedIfSafe))
    }

    static func main() async throws {
        guard CommandLine.arguments.count > 1 else { throw CocoaError(.fileReadNoSuchFile) }
        // Separate fixture generation from the worker measurement on request.
        let args = CommandLine.arguments
        if args.count == 4, args[1] == "--prepare" {
            try await prepare(URL(fileURLWithPath: args[2]), URL(fileURLWithPath: args[3]))
            return
        }
        let isolated = args[1] == "--isolated"
        let paths = args.dropFirst(isolated ? 2 : 1)
        guard !paths.isEmpty else { throw Failure.unexpectedOutput }
        let dir = fm.temporaryDirectory.appending(path: UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: dir) }
        let volume = try dir.resourceValues(forKeys: [.volumeAvailableCapacityKey])
        print("initial disk available bytes", volume.volumeAvailableCapacity ?? -1)
        let worker = try RedlampEngine(decoder: InProcessDecoder(), worker: true)
        try check("start", dir)
        for (index, path) in paths.enumerated() {
            let raw = URL(fileURLWithPath: path)
            print("round", index + 1)
            let before = try digest(raw)
            if isolated {
                let generator = Process()
                generator.executableURL = URL(fileURLWithPath: args[0])
                generator.arguments = ["--prepare", raw.path, dir.path]
                try generator.run()
                generator.waitUntilExit()
                guard generator.terminationStatus == 0 else { throw Failure.unexpectedOutput }
            } else {
                try await prepare(raw, dir)
            }
            let queue = Job.allCases.flatMap { [($0, true), ($0, false)] }
            for (job, cancel) in queue {
                try await run(job, dir: dir, cancel: cancel, worker: worker)
            }
            guard try before == digest(raw) else { throw Failure.changedSource }
            for job in Job.allCases {
                try fm.removeItem(at: dir.appending(path: job.rawValue + ".png"))
                if job != .enlarge {
                    for i in 0 ..< 3 {
                        try fm.removeItem(at: dir.appending(path: "\(job.rawValue)\(i).png"))
                    }
                }
            }
            guard try fm.contentsOfDirectory(atPath: dir.path).isEmpty else { throw Failure.residualFiles }
            try await Task.sleep(for: .seconds(2))
            try check("clean", dir)
        }
        try await Task.sleep(for: .seconds(10))
        try check("idle", dir)
    }
}
