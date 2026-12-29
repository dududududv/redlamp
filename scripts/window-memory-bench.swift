import AppKit
import CryptoKit
import RedlampCanvas
import RedlampDocument
@_spi(Harness) import RedlampEngine
import RedlampEngineAPI
import RedlampLibrary
import RedlampServices
@_spi(Harness) import RedlampUI

@main @MainActor struct WindowMemoryBench {
    nonisolated static func engine(worker: Bool = false) throws -> RedlampEngine {
        #if B083
            try RedlampEngine(decoder: DecodeServiceClient(), lensProfiles: .user, cameraProfiles: .user)
        #else
            try RedlampEngine(
                decoder: DecodeServiceClient(),
                lensProfiles: .user,
                cameraProfiles: .user,
                worker: worker,
            )
        #endif
    }

    static func check(_ ok: Bool, _ problem: String) {
        if !ok {
            print("FAIL", problem)
            sample()
            exit(1)
        }
    }

    static func wait(_ what: String, _ until: () -> Bool) async throws {
        let start = ContinuousClock.now
        while !until() {
            check(start.duration(to: .now) < .seconds(120), what)
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    static func idle(_ stage: String, _ seconds: Int) async throws {
        print("start", stage, Date().timeIntervalSince1970)
        for t in 0 ... seconds {
            if t > 0 {
                try await Task.sleep(for: .seconds(1))
            }
            if [0, 5, 30, 120, seconds].contains(t) {
                print("idle", stage, t)
                sample()
            }
        }
    }

    static func main() {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        Task { @MainActor in
            do { try await run() } catch {
                print("FAIL", error.localizedDescription)
                exit(1)
            }
        }
        NSApp.run()
    }

    static func run() async throws {
        setbuf(stdout, nil)
        let args = CommandLine.arguments
        let root = Bundle.main.bundleURL.deletingLastPathComponent().appending(
            path: "inputs",
            directoryHint: .isDirectory,
        )
        let mode = args[1]
        let count = Int(args[2])!, seconds = 30, rounds = mode == "cycle" ? 3 : 1
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(
            deadline: .now(),
            repeating: .milliseconds(mode == "qualify" || mode == "edit" || mode == "batch" ? 50 : 250),
        )
        timer.setEventHandler { sample() }
        timer.resume()
        let primary = try engine()
        let library = FolderLibrary()
        let indexedPreview = mode == "rawpreview" && ProcessInfo.processInfo.environment["REDLAMP_BENCH_INDEX"] == "1"
        if mode == "library" || indexedPreview {
            let service = LibraryService(
                paths: LibraryPaths(root: root.deletingLastPathComponent().appending(
                    path: "catalog",
                    directoryHint: .isDirectory,
                )),
                sidecars: library.sidecars,
            ) { url, size in
                primary.decodeThumbnail(for: url, maxPixelSize: size)
            }
            library.attach(service)
        }
        let model = EditorModel(engine: primary, library: library)
        func stats() {
            #if !B083
                print("cache", primary.sessionStatistics, "thumbs", model.thumbnailLoader.memoryUsed)
            #endif
        }
        model.makeWorkerEngine = { try? engine(worker: true) }
        model.editRenders.makeEngine = { try? engine(worker: true) }
        if mode == "library" || mode == "rawpreview" || mode == "qualify" {
            model.showLibrary(.grid)
        } else {
            model.showModule(.develop)
        }
        let wc = EditorWindowController(
            model: model,
            theme: ThemeSettings(),
            onOpen: {},
            onExport: {},
            onExportWithPrevious: {},
        )
        let w = wc.window!
        w.setFrame(NSRect(x: -18000, y: 0, width: 1600, height: 1000), display: false)
        w.orderBack(nil)
        w.contentView?.layoutSubtreeIfNeeded()
        print("pid", getpid())
        print("window", w.frame, w.isVisible, NSApp.isActive)
        let started = Date()
        model.open([root])
        try await wait("load") {
            model.library
                .count >= count &&
                (mode == "library" || mode == "rawpreview" || mode == "qualify" || model.hasFrame && !model
                    .isLoading)
        }
        if indexedPreview {
            guard let service = library.service else { throw EngineError.decodeFailed("no catalog") }
            while await !(service.canShow(root, includingSubfolders: true)) {
                check(-started.timeIntervalSinceNow < 90, "index timeout")
                try await Task.sleep(for: .milliseconds(100))
            }
            print("indexed preview inputs", count)
        }
        var urls = Array(model.items.prefix(count).map(\.url))
        check(urls.count == count && Set(urls).count == count, "missing or repeated URLs")
        if mode == "speed" {
            check(count > 1, "speed needs multiple images")
        }
        print("loaded", model.library.count, model.canvas.viewSize, urls[0].lastPathComponent)
        func select(_ u: URL, step: Bool = false) async throws {
            let n = model.debugFrameCount
            let same = model.info?.url == u && model.hasFrame
            if !same {
                if step {
                    check(model.perform(.nextPhoto), "next")
                } else {
                    model.select(u)
                }
            }
            try await wait("frame " + u.lastPathComponent) {
                model.errorMessage != nil || model.info?.url == u && !model.isLoading && model
                    .hasFrame && (same || model.debugFrameCount > n)
            }
            check(
                model.errorMessage == nil && model.saveError == nil && model.selection == u && model.frames
                    .current != nil,
                "open/save/frame",
            )
        }
        #if DESKTOP_BENCH
            if mode == "desktop" {
                try await select(urls[0])
                try await desktop(model, urls: urls)
                withExtendedLifetime(wc) {}
                exit(0)
            }
        #endif
        func detail() async throws {
            model.showLibrary(.loupe)
            model.setLoupeZoom(.actual)
            try await wait("full photo") { LibraryPhotoFrames.shown("library.loupe", in: w)?.showsFullPhoto == true }
            sample()
            print("detail", LibraryPhotoFrames.shown("library.loupe", in: w)!)
        }
        func compare() async throws {
            check(model.perform(.compareView), "compare unavailable")
            for side in ["select", "candidate"] {
                let name = "library.compare." + side
                try await wait(name) { LibraryPhotoFrames.shown(name, in: w)?.image != nil }
                print("compare", side, LibraryPhotoFrames.shown(name, in: w)!)
            }
        }
        func probe(_ stage: String) async throws {
            guard urls.count >= 30 else { return }
            try await select(urls[0])
            var times = [Double]()
            for u in urls.dropFirst().prefix(25) {
                let t = ProcessInfo.processInfo.systemUptime
                try await select(u, step: true)
                times.append((ProcessInfo.processInfo.systemUptime - t) * 1000)
            }
            print("probe", stage, times.sorted()[12], times.sorted()[23], times)
        }
        if mode == "library" {
            print("thumbnail backlog", model.thumbnailLoader.warmingRemaining)
            if count >= 100_000 {
                check(model.thumbnailLoader.warmingRemaining <= 1000, "unbounded thumbnail queue")
            }
            urls.removeAll()
            print("first list seconds", -started.timeIntervalSinceNow)
            guard let service = model.library.service else { throw EngineError.decodeFailed("library") }
            try await wait("grid") {
                LibraryGridViews.grid(in: w).map { LibraryGridViews.items(in: $0) == count } == true
            }
            let list = LibraryGridViews.grid(in: w)!
            var times = [Double]()
            for step in 0 ..< 40 {
                let target = Double(step) / 39
                let time = Date()
                LibraryGridViews.scroll(list, to: target)
                w.contentView?.layoutSubtreeIfNeeded()
                w.displayIfNeeded()
                try await wait("visible row") {
                    guard let pos = LibraryGridViews.position(of: list) else { return false }
                    return abs(pos.fraction - target) <= pos.row
                }
                times.append(-time.timeIntervalSinceNow * 1000)
                try await Task.sleep(for: .milliseconds(100))
            }
            print("grid cell p50/p95 ms", times.sorted()[19], times.sorted()[37])
            while await !(service.canShow(root, includingSubfolders: true)) {
                check(-started.timeIntervalSinceNow < 2400, "index timed out")
                try await Task.sleep(for: .seconds(1))
            }
            print("indexed seconds", -started.timeIntervalSinceNow)
            let filterTime = Date()
            service.filters.setText("name:shot000")
            try await wait("filter") { model.library.count == 100 }
            check(model.items.allSatisfy { $0.url.lastPathComponent.hasPrefix("shot000") }, "filter contents")
            print("filter seconds", -filterTime.timeIntervalSinceNow)
            service.filters.setText("")
            try await wait("clear filter") { model.library.count == count }
            print("clear cumulative", -filterTime.timeIntervalSinceNow)
            try await Task.sleep(for: .seconds(1))
            model.showModule(.develop)
            try await wait("editor ready") { model.hasFrame && !model.isLoading }
            // Capture-time neighbours can be clones. Sample across the
            // indexed source, requesting sparse rows just as the grid does.
            // Copy N came from SHA-distinct source N % sourceCount.
            let manifest = root.deletingLastPathComponent().appending(path: "source-count")
            guard let sourceCount = try Int(String(contentsOf: manifest, encoding: .utf8)), sourceCount >= 26 else {
                throw EngineError.decodeFailed("missing source count")
            }
            func sourceID(_ url: URL) -> Int {
                Int(url.deletingPathExtension().lastPathComponent.dropFirst(4))! % sourceCount
            }
            // Optional diagnosis separate from the timed run. A direct
            // selection of a hidden photo should land on its cover until
            // the stack opens. Verify the actual file in both states.
            if let probe = ProcessInfo.processInfo.environment["LIBRARY_PROBE_COPY"], let i = Int(probe) {
                let target = root.appending(path: String(format: "shot%05d.arw", i))
                try await wait("stack index") { model.gridStacks.isIdle }
                guard let id = model.library.photoID(of: target),
                      let index = model.library.photoList.index(of: id)
                else { throw EngineError.decodeFailed("invalid probe") }
                let visible = model.gridStacks.list?.cell(for: id) ?? id
                guard let cover = model.library.photoList.index(of: visible) else {
                    throw EngineError.decodeFailed("missing stack cover")
                }
                model.library.askForRows(at: [index, cover])
                try await wait("probe rows") { model.items.row(index) != nil && model.items.row(cover) != nil }
                let expected = model.items.row(cover)!.url
                print("direct", target.lastPathComponent, "visible", expected.lastPathComponent)
                if visible != id {
                    model.select(target)
                    try await wait("stack cover") {
                        model.selection == expected && model.info?.url == expected && model.hasFrame && !model.isLoading
                    }
                    print("cover rendered", expected.lastPathComponent)
                }
                _ = model.perform(.openAllStacks)
                try await wait("probe visible") { model.gridStacks.list?.isShown(id) != false }
                try await select(target)
                print("direct rendered", target.lastPathComponent)
            }
            var seen: Set<Int> = [sourceID(model.selection!)]
            var targets = [URL]()
            var switches = [Double]()
            _ = model.perform(.openAllStacks)
            for n in 0 ..< count {
                let row = (n % 25 * count / 25 + n / 25 + 1) % count
                let start = Date()
                model.library.askForRows(at: [row])
                try await wait("visible target") { model.items.row(row) != nil }
                let target = model.items.row(row)!.url
                guard seen.insert(sourceID(target)).inserted else { continue }
                print("select", row, target.lastPathComponent)
                try await select(target)
                switches.append(-start.timeIntervalSinceNow * 1000)
                targets.append(target)
                if targets.count == 25 {
                    break
                }
            }
            check(targets.count == 25, "distinct sources")
            print("switch p50/p95 ms", switches.sorted()[12], switches.sorted()[23])
            print("selected copies", targets.map(\.lastPathComponent))

            try await detail()
        }
        #if RAW_PREVIEW_BENCH
            if mode == "rawpreview" {
                try await rawPreviews(model, in: w, urls: urls)
            }
        #endif
        if mode == "stages" {
            for (name, v) in [("jpg", "jpg"), ("raw", "arw")] {
                guard let u = urls.first(where: { $0.pathExtension == v }) else { throw EngineError.decodeFailed(v) }
                try await select(u)
                print("dimensions", name, model.info!.pixelSize)
                try await idle(name, seconds)
            }
            try await detail()
            try await idle("1to1", seconds)
            try await compare()
            try await idle("compare", seconds)
            model.showLibrary(.grid)
            try await idle("grid", seconds)
            stats()
            let visited = model.debugFrameCount
            model.showModule(.develop)
            try await wait("resume") { model.hasFrame && model.debugFrameCount > visited }
            print("resumed", model.canvas.viewSize)
        }
        if mode == "edit" {
            try await probe("begin")
        }
        if mode == "qualify" {
            print("backingScale", w.backingScaleFactor)
            #if PERF_BENCH
                try await qualify(
                    model,
                    engine: primary,
                    urls: urls,
                    output: root.deletingLastPathComponent().appending(path: "exports"),
                )
            #endif
        } else if mode == "speed" {
            // Run unchanged on B083 and the candidate. Warm up on the identical sequence.
            for lap in 0 ... 3 {
                try await select(urls[0])
                var times = [Double]()
                for url in urls.dropFirst() {
                    let start = ProcessInfo.processInfo.systemUptime
                    try await select(url, step: true)
                    times.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
                }
                let sorted = times.sorted()
                let p95 = sorted[Int(ceil(Double(times.count) * 0.95)) - 1]
                print("timed", lap, sorted[times.count / 2], p95, times)
            }
        } else if mode == "batch" || mode == "cancel" {
            #if !B083
                let output = root.deletingLastPathComponent().appending(path: "exports", directoryHint: .isDirectory)
                var settings = ExportSettings()
                // R020 uses a homogeneous set of full-size RAWs, without sidecars.
                let full = ProcessInfo.processInfo.environment["BENCH_FULL_TIFF"] == "1"
                let overlap = ProcessInfo.processInfo.environment["BENCH_REVERSE"] == "1"
                if overlap {
                    check(full && mode == "batch" && count >= 5, "reverse needs five TIFFs")
                    try await select(urls[4])
                }
                if full {
                    settings.format = .tiff
                    settings.bitDepth = 16
                    settings.tiffCompression = .none
                    settings.sizing.mode = .full
                } else {
                    settings.sizing.mode = .longEdge
                    settings.sizing.longEdge = 1024
                }
                settings.destinationFolder = output
                settings.revealInFinder = false
                let targets = try ExportNames(
                    urls.map { ExportNames.Photo(url: $0) },
                    settings: settings,
                    reading: primary.files,
                ).targets
                check(
                    targets.count == count && targets
                        .allSatisfy {
                            $0.url.deletingLastPathComponent().standardizedFileURL.path == output.path && $0
                                .existing == .none
                        },
                    "unsafe target",
                )
                var report: BatchExport.Report?
                model.batchExport.measureExport(targets, settings: settings) { report = $0 }
                print("queued", count, settings.format, Date().timeIntervalSince1970)
                sample()
                var queuedJobRan = false
                if mode == "cancel" {
                    check(count >= 10, "cancel needs at least ten images")
                    try await wait("first outputs") { (model.batchExport.progress?.done ?? 0) >= 2 || report != nil }
                    check(report == nil, "batch finished before cancellation")
                    model.setValue(.exposure, 0.35)
                    model.saveNow()
                    model.batchExport.measureExport(Array(targets.suffix(2)), settings: settings) { _ in
                        queuedJobRan = true
                    }
                    model.batchExport.cancel()
                }
                if overlap {
                    try await wait("export active") { model.batchExport.progress != nil || report != nil }
                    try await Task.sleep(for: .milliseconds(200))
                    check(report == nil, "no overlap")
                    print("reversing")
                    for offset in 1 ... 4 {
                        check(model.perform(.previousPhoto), "reverse")
                        try await Task.sleep(for: .milliseconds(40))
                        print("back", offset)
                        sample()
                    }
                    try await wait("reverse settle") {
                        model.info?.url == urls[0] && model.hasFrame && !model.isLoading
                    }
                    print("settled", report == nil)
                    sample()
                }
                var last = 0
                var progressAt = ContinuousClock.now
                while report == nil {
                    check(progressAt.duration(to: .now) < .seconds(600), "batch stalled")
                    try await Task.sleep(for: .milliseconds(100))
                    if let done = model.batchExport.progress?.done, done >= last + (full ? 1 : 100) {
                        progressAt = .now
                        last = done
                        print("written", done, Date().timeIntervalSince1970)
                        sample()
                    }
                }
                guard let report else { throw EngineError.decodeFailed("no export report") }
                let written = report.written.count
                check(report.written == targets.prefix(written).map(\.url), "export order")
                check(report.failures.isEmpty && report.cancelled == count - written, "export totals")
                check(mode == "cancel" ? report.cancelled > 0 : written == count, "export completion")
                print("export-finished")
                for target in targets.prefix(written) {
                    guard let source = CGImageSourceCreateWithURL(target.url as CFURL, nil),
                          let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
                          let size = model.info?.pixelSize else { throw EngineError.decodeFailed("output") }
                    if full {
                        check(
                            image.bitsPerComponent == 16 && image.width == size.width && image.height == size.height &&
                                CGImageSourceGetType(source) as String? == "public.tiff",
                            "full TIFF",
                        )
                        if ProcessInfo.processInfo.environment["BENCH_VERIFY_PIXELS"] == "1" {
                            try autoreleasepool {
                                guard let bytes = image.dataProvider?.data
                                else { throw EngineError.decodeFailed("TIFF data") }
                                print("pixel", SHA256.hash(data: bytes as Data))
                            }
                        }
                    } else {
                        check(max(image.width, image.height) == 1024, "JPEG size")
                    }
                }
                print("verified", written, "cancelled", report.cancelled)
                try await idle(mode, seconds)
                check(!queuedJobRan && model.batchExport.progress == nil, "queue not drained")
                if mode == "cancel" {
                    check(SidecarStore().load(for: urls[0])?.recipe[.exposure] == 0.35, "lost concurrent edit")
                }
            #endif
        } else if mode != "stages", mode != "library", mode != "rawpreview" {
            for r in 1 ... rounds {
                var times = [Double]()
                for (i, u) in urls.enumerated() {
                    let t = ProcessInfo.processInfo.systemUptime
                    try await select(u, step: i > 0)
                    let ms = (ProcessInfo.processInfo.systemUptime - t) * 1000
                    times.append(ms)
                    print("frame", r, i + 1, u.pathExtension, ms, model.frames.current?.generation ?? 0)
                    if mode == "edit" {
                        model.setValue(.exposure, Double(i % 9 + 1) / 10)
                        if i % 100 == 49 {
                            model.setCrop(CropRect(left: 0.05, top: 0.05, right: 0.95, bottom: 0.95))
                            model.drawMask(.linear(LinearMask(
                                start: ImagePoint(x: 0.2, y: 0.3),
                                end: ImagePoint(x: 0.5, y: 0.7),
                            )))
                            model.setMaskValue(.localExposure, 0.2)
                            check(model.masks.first?[.localExposure] == 0.2, "local exposure")
                            model.activeTool = .edit
                        }
                        model.saveNow()
                        if i % 100 == 49 || i % 100 == 99 {
                            var settings = ExportSettings()
                            settings.sizing.mode = .longEdge
                            let dst = root.deletingLastPathComponent().appending(path: "exports/test-\(i).jpg")
                            try await model.export(settings, to: dst)
                            let src = CGImageSourceCreateWithURL(dst as CFURL, nil)!
                            let img = CGImageSourceCreateImageAtIndex(src, 0, nil)!
                            check(max(img.width, img.height) == 2048, "export")
                            print("export", i + 1, model.masks.count, img.width, img.height)
                        }
                    }
                    if (i + 1) % 100 == 0 || i + 1 == count {
                        print("group", r, i + 1, times.sorted()[Int(ceil(0.95 * Double(times.count))) - 1])
                        stats()
                        sample()
                        times = []
                        if mode == "edit" {
                            try await wait("writes") { model.unsavedPhotos(under: root).isEmpty }
                            for j in max(0, i - 99) ... i {
                                check(
                                    SidecarStore().load(for: urls[j])?.recipe[.exposure] == Double(j % 9 + 1) / 10,
                                    "save \(j)",
                                )
                            }
                            print("saved", i + 1)
                            if i >= 5 {
                                for offset in 1 ... 4 {
                                    check(model.perform(.previousPhoto), "reverse")
                                    try await Task.sleep(for: .milliseconds(40))
                                    print("back", offset, model.selection?.lastPathComponent ?? "-")
                                }
                                try await wait("reverse settle") {
                                    model.info?.url == urls[i - 4] && model.hasFrame && !model.isLoading
                                }
                                print("settled", i - 4)
                                sample()
                                try await detail()
                                try await compare()
                                model.showLibrary(.grid)
                                try await Task.sleep(for: .milliseconds(300))
                                model.select(u)
                                model.showModule(.develop)
                                try await select(u)
                            }
                        }
                    }
                }
                try await idle("round\(r)", seconds)
            }
        }
        if mode == "edit" {
            model.selectAllPhotos()
            check(model.canSync, "canSync")
            model.syncSettings()
            try await wait("sync") { model.settingsSync.progress == nil && model.settingsSync.canUndo }
            print("sync", model.settingsSync.report ?? "-")
            for u in urls {
                check(SidecarStore().load(for: u)?.recipe[.exposure] == model.recipe[.exposure], "sync mismatch")
            }
            model.undoSync()
            try await wait("undo") { model.settingsSync.progress == nil && !model.settingsSync.canUndo }
            print("undo", model.settingsSync.report ?? "-")
            for (j, u) in urls.enumerated() {
                let recipe = SidecarStore().load(for: u)?.recipe
                check(recipe?[.exposure] == Double(j % 9 + 1) / 10, "undo \(j)")
                if j % 100 == 49 {
                    check(recipe?.masks.count == 1 && recipe?.masks.first?[.localExposure] == 0.2, "mask")
                }
            }
            print("verified", urls.count)
            try await idle("undo", seconds)
            try await probe("end")
        }
        model.showLibrary(.grid)
        try await idle("finalgrid", seconds)
        stats()
        check(!NSApp.isActive && w.isVisible, "invalid benchmark window")
        print("PASS", w.frame, NSApp.isActive)
        timer.cancel()
        withExtendedLifetime(wc) {}
        exit(0)
    }
}
