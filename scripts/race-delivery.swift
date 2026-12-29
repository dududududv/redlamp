import Foundation
import ImageIO
import RedlampDocument
import RedlampEngine
import RedlampEngineAPI
import RedlampRecipes
import RedlampServices
@testable import RedlampLibrary
@testable import RedlampUI

@main @MainActor
enum Delivery {
    struct Failure: Error { var stage: String }
    static func check(_ ok: Bool, _ stage: String) throws {
        if !ok {
            throw Failure(stage: stage)
        }
    }

    /// Distinct extra exposures for the JPEG lane. These are derived JPEGs, not camera originals.
    static func jpeg(_ source: URL) throws -> URL {
        let url = source.deletingPathExtension().appendingPathExtension("jpg")
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 2048,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let src = CGImageSourceCreateWithURL(source as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary),
              let out = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil)
        else { throw Failure(stage: "preview") }
        CGImageDestinationAddImage(out, image, nil)
        try check(CGImageDestinationFinalize(out), "jpeg")
        return url
    }

    static func main() async {
        do {
            #if DELIVERY_TRIAL
                try await trial()
            #else
                try await deliver()
            #endif
        } catch let failure as Failure {
            print("Failed at", failure.stage)
            exit(1)
        } catch {
            print("Delivery error", (error as NSError).domain, (error as NSError).code)
            exit(1)
        }
    }

    private static func deliver() async throws {
        let root = URL(filePath: CommandLine.arguments[1], directoryHint: .isDirectory)
        let start = Date()
        func progress(_ operation: String) {
            print(String(format: "%.2fs", Date().timeIntervalSince(start)), operation)
            fflush(stdout)
        }
        var input = StackLibrary()
        var files: [URL] = []
        var measures = [Int64: PhotoSharpness]()
        let scheduler = WorkScheduler(canRunBackground: { true })
        var cameras = [String: Int]()
        for day in 0 ... 2 {
            let count = [250, 260, 6][day]
            for index in 0 ..< count {
                let source = root.appending(path: String(format: "%d-%03d.ARW", day, index))
                let url = index >= 250 ? try jpeg(source) : source
                let metadata = PhotoMetadataReader.read(url: source)
                guard let date = metadata?.captured,
                      let model = metadata?.model else { throw Failure(stage: "metadata \(day) \(index)") }
                cameras[model, default: 0] += 1
                let id = input.add(
                    url.lastPathComponent,
                    folder: Int64(day + 1),
                    at: date.timeIntervalSince1970,
                    camera: day == 2 ? 2 : 1,
                    shutter: metadata?.shutter,
                )
                files.append(url)
                measures[id] = try await SharpnessReader.measure(url, imageSize: nil, scheduler: scheduler)
                if files.count % 100 == 0 {
                    progress("measured \(files.count)")
                }
            }
        }
        let groups = input.find().photos(.burst)
        let votes = SoftFrames.judge(
            input.photos.map { SoftFrames.Frame(photos: [$0.id], sharpness: measures[$0.id]) },
            bursts: groups.map { $0.map { Int($0 - 1) } },
            moments: [],
            mode: .runsOnly,
        )
        let leaders = groups.compactMap { group in group.first { votes.verdict(of: $0) == .proposed } }
        progress("cameras \(cameras), bursts \(groups.count), proposed \(leaders.count)")
        let raw = leaders.filter { $0 <= 500 }.sorted()
        try check(raw.count >= 12, "too few proposals")
        let chosen = (0 ..< 12).map { files[Int(raw[$0 * raw.count / 12]) - 1] } + [
            files[500],
            files[505],
            files[510],
            files[512],
        ]
        try check(Set(chosen).count == 16, "unique picks")
        let store = SidecarStore()
        for (index, url) in chosen.enumerated() {
            var recipe = EditRecipe()
            let gradient = LinearMask(start: ImagePoint(x: 0.5, y: 0.1), end: ImagePoint(x: 0.5, y: 0.6))
            recipe.masks = [MaskLayer(
                name: "Sky",
                components: [MaskComponent(shape: .linear(gradient))],
                adjustments: [.localExposure: -0.1 - Double(index) / 100],
            )]
            try store.save(Sidecar(recipe: recipe), for: url)
        }
        let engine = try RedlampEngine(decoder: InProcessDecoder(), worker: true)
        let editor = EditorModel(engine: engine, thumbnailLoader: ThumbnailLoader(
            packs: ThumbnailPacks(directory: root.appending(path: "cache")), decode: { _, _ in nil },
        ))
        editor.makeWorkerEngine = { try? RedlampEngine(decoder: InProcessDecoder(), worker: true) }
        for url in chosen {
            editor.library.insert(LibraryItem(url: url))
        }
        editor.select(chosen[0])
        for _ in 0 ..< 1500 where editor.info?.url != chosen[0] {
            try await Task.sleep(for: .milliseconds(20))
        }
        try check(editor.info?.url == chosen[0], "open")
        let xml = """
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
        <rdf:Description xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/" crs:PresetType="Normal"
            crs:Contrast2012="15" crs:Highlights2012="-12" />
        </rdf:RDF>
        """
        let imported = try LightroomPreset.convert(Data(xml.utf8), name: "Race")
        editor.applyRecipe(imported.recipe)
        editor.selectAllPhotos()
        try check(editor.selectedPhotos.count == chosen.count, "selection")
        editor.copySelection = SettingsSelection(items: ["basic.contrast", "basic.highlights"], masks: false)
        editor.syncSettings()
        await editor.settingsSync.idle()
        _ = editor.saveBeforeQuitting(within: .seconds(10))
        for (i, url) in chosen.enumerated() {
            let edit = try store.loadThrowing(for: url)?.recipe
            try check(edit?[.contrast] == 15 && edit?[.highlights] == -12, "sync \(i)")
            try check(abs((edit?.masks.first?[.localExposure] ?? 0) + 0.1 + Double(i) / 100) < 1e-7, "mask \(i)")
        }
        progress("selected, local masks and sync verified \(chosen.count)")
        try await exportAndCheck(root, chosen, progress: progress)
    }

    static func exportAndCheck(
        _ root: URL,
        _ chosen: [URL],
        recover: Bool = false,
        progress: (String) -> Void,
    ) async throws {
        for printCopy in [false, true] {
            let name = printCopy ? "print" : "web"
            let target = root.appending(path: name, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            var settings = ExportSettings()
            settings.setFormat(printCopy ? .tiff : .jpeg)
            settings.quality = 94
            settings.sizing = ExportSizing(mode: .longEdge)
            settings.sizing.longEdge = printCopy ? 1800 : 1440
            settings.destinationFolder = target
            settings.sharpening = .standard
            settings.sharpeningMedium = printCopy ? .matte : .screen
            settings.naming = ExportNaming(template: "race-{sequence:3}")
            settings.revealInFinder = false
            if printCopy {
                settings.bitDepth = 16
                settings.outputICC = .adobeRGB
            } else {
                var credit = ExportWatermark()
                credit.text = "© 赛车"
                settings.watermark = credit
            }
            let names = try ExportNames(
                chosen.map { ExportNames.Photo(url: $0) },
                settings: settings,
                reading: InProcessDecoder(),
            )
            let batch = BatchExport()
            batch.makeEngine = { try? RedlampEngine(decoder: InProcessDecoder(), worker: true) }
            func run(_ targets: [ExportNames.Target]) async -> BatchExport.Report {
                await withCheckedContinuation { cont in
                    batch.run(.init(
                        targets: targets,
                        settings: settings,
                        open: nil,
                        done: { cont.resume(returning: $0) },
                    ))
                }
            }
            var report: BatchExport.Report
            if recover, !printCopy, let first = names.targets.first {
                // Another writer wins between naming and export. Never replace its file.
                let marker = Data("reserved".utf8)
                try marker.write(to: first.url, options: .withoutOverwriting)
                report = await run(names.targets)
                try check(
                    report.failures.map(\.photo) == [first.photo] && report.written.count == chosen.count - 1,
                    "collision isolation",
                )
                try check(Data(contentsOf: first.url) == marker, "collision protection")
                try FileManager.default.removeItem(at: first.url)
                let retry = await run([first])
                try check(retry.failures.isEmpty && retry.written == [first.url], "retry")
                report.written += retry.written
                report.failures = []
                progress("one late collision protected, only failed photo retried")
            } else {
                report = await run(names.targets)
            }
            progress(
                "\(name) written \(report.written.count) failed \(report.failures.count) skipped \(report.skipped)",
            )
            try check(report.written.count == chosen.count && report.failures.isEmpty, "batch")
            for url in report.written {
                try autoreleasepool {
                    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                          let image = CGImageSourceCreateImageAtIndex(
                              src,
                              0,
                              [kCGImageSourceShouldCacheImmediately: true] as CFDictionary,
                          )
                    else { throw Failure(stage: "readback") }
                    try check(max(image.width, image.height) == settings.sizing.longEdge, "dimensions")
                    try check(image.bitsPerComponent == (printCopy ? 16 : 8), "depth")
                    try check(
                        image.colorSpace?.name == (printCopy ? CGColorSpace.adobeRGB1998 : CGColorSpace.sRGB),
                        "profile",
                    )
                }
            }
            progress("\(name) verified")
        }
    }
}
