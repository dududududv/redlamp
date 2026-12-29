import Darwin
import Foundation
import RedlampCanvas
import RedlampDocument
import RedlampEngineAPI
@_spi(Harness) import RedlampUI

extension WindowMemoryBench {
    private static func energy() -> UInt64 {
        var usage = rusage_info_v6()
        let result = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V6, $0)
            }
        }
        check(result == 0, "process energy")
        return usage.ri_energy_nj
    }

    /// A triangular sweep at 120 input updates/s, timed at the canvas feed.
    static func drag(_ model: EditorModel, name: String) async throws {
        let mask = name == "mask"
        let parameter: ParameterID = mask ? .localExposure : name == "shadows" ? .shadows : .exposure
        if mask {
            model.drawMask(.linear(LinearMask(start: ImagePoint(x: 0.2, y: 0.3), end: ImagePoint(x: 0.5, y: 0.7))))
        }
        try await Task.sleep(for: .milliseconds(400))
        if mask {
            model.selectMask(model.masks.last?.id)
            check(model.selectedMaskID != nil, "mask selection")
        }
        let initial = model.debugFrameCount
        let startEnergy = energy()
        model.beginEdit(parameter)
        let start = ProcessInfo.processInfo.systemUptime
        var sent = -1, changes = 0
        var shown = model.frames.current?.generation
        var arrivals = [Double]()
        while true {
            let now = ProcessInfo.processInfo.systemUptime - start
            guard now < 10 else { break }
            if let generation = model.frames.current?.generation, generation != shown {
                arrivals.append(now)
                shown = generation
            }
            let i = Int(now * 120)
            if i > sent {
                let value = Double(abs(i % 160 - 80) * 2 - 80)
                let before = model.recipe
                if mask {
                    model.setMaskValue(parameter, value / 40)
                } else {
                    model.setValue(parameter, parameter == .shadows ? value : value / 40)
                }
                if before != model.recipe {
                    changes += 1
                }
                sent = i
            }
            try await Task.sleep(for: .microseconds(800))
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        let endEnergy = energy()
        let total = model.debugFrameCount - initial
        model.endEdit()
        print("ticks", name, total, changes, arrivals.count, startEnergy, endEnergy, model.masks.count)
        check(changes > 0 && arrivals.count > 1 && endEnergy >= startEnergy, "no interaction")
        let timeline = [0.0] + arrivals + [elapsed]
        let gaps = zip(timeline.dropFirst(), timeline).map { ($0 - $1) * 1000 }
        let missed = gaps.reduce(0) { $0 + max(0, Int(($1 * 0.06).rounded()) - 1) }
        print(
            "drag",
            name,
            "rendered",
            total,
            "observed",
            arrivals.count,
            "updates",
            changes,
            "fps",
            Double(arrivals.count) / elapsed,
            "p95ms",
            gaps.sorted()[Int(ceil(0.95 * Double(gaps.count))) - 1],
            "missed60",
            missed,
            "energy_nj",
            endEnergy - startEnergy,
        )
        sample()
    }
}

import ImageIO
@_spi(Harness) import RedlampEngine

extension WindowMemoryBench {
    /// 32 different files per camera, alternating by filename. Stride 17
    /// visits all 64 once and avoids stepping onto a warmed neighbour.
    static func qualify(_ model: EditorModel, engine: RedlampEngine, urls: [URL], output: URL) async throws {
        check(urls.count == 64, "64 alternating RAWs required")
        let clock = ProcessInfo.processInfo
        print("bench", clock.operatingSystemVersionString, clock.physicalMemory, model.canvas.viewSize)
        func visit(_ index: Int, warm: Bool) async throws {
            let url = urls[index]
            let frames = model.debugFrameCount
            let hits = engine.sessionStatistics.hits
            let start = clock.systemUptime
            model.select(url)
            model.showModule(.develop)
            var first: Double?
            var provisional: CGImage?
            var embedded: Double?
            while model.info?.url != url || model.isLoading || model.debugFrameCount <= frames || !model.hasFrame {
                check(clock.systemUptime - start < 30 && model.errorMessage == nil, "render stalled")
                #if PROGRESSIVE_BENCH
                    let waitingForPreview = model.sensorPreviewURL == nil
                #else
                    let waitingForPreview = true
                #endif
                if embedded == nil, first == nil, waitingForPreview,
                   model.selectionThumbnail != nil {
                    embedded = (clock.systemUptime - start) * 1000
                }
                #if PROGRESSIVE_BENCH
                    if first == nil, model.sensorPreviewURL == url, model.selectionThumbnail != nil {
                        first = (clock.systemUptime - start) * 1000
                        provisional = model.selectionThumbnail
                    }
                #endif
                try await Task.sleep(for: .microseconds(750))
            }
            let total = (clock.systemUptime - start) * 1000
            if index == 0 {
                print("canvas", model.canvas.viewSize)
            }
            let hit = engine.sessionStatistics.hits > hits
            check(model.selection == url && model.frames.current != nil, "wrong frame")
            print("visit", warm ? "warm" : "cold", index, model.info?.model ?? "?", hit, first ?? total, total)
            sample()
            if let embedded, !warm {
                print("placeholder", index, embedded)
            }
            #if PROGRESSIVE_BENCH
                if let provisional, let frame = model.frames.current {
                    let mae = try difference(grid(provisional), grid(frame))
                    print("provisional", index, provisional.width, provisional.height, mae)
                }
            #endif
        }

        for i in 0 ..< 64 {
            try await visit((i * 17) % 64, warm: false)
        }
        let last = 63 * 17 % 64
        try await visit(last + 1, warm: false)
        for i in 0 ..< 64 {
            try await visit(last + i % 2, warm: true)
        }
        for index in [0, 1] {
            try await visit(index, warm: false)
            let name = model.info?.model ?? "?"
            print("interact", name)
            sample()
            for stage in ["exposure", "shadows", "mask"] {
                try await drag(model, name: stage)
            }
            model.activeTool = .edit
            try await idle("single-" + name, 30)
            let frames = model.debugFrameCount
            let detailStart = clock.systemUptime
            model.canvas.zoom = .oneToOne
            try await wait("one to one") {
                model.debugFrameCount > frames && model.frames.current?.region != nil && model.frames.current?
                    .region != .full
            }
            print("native", name, 1000 * (clock.systemUptime - detailStart))
            sample()
            var settings = ExportSettings()
            settings.format = .tiff
            settings.tiffCompression = .none
            settings.bitDepth = 16
            settings.sizing.mode = .full
            settings.revealInFinder = false
            let target = output.appending(path: "full-\(index).tiff")
            let started = clock.systemUptime
            print("exporting", name)
            try await model.export(settings, to: target)
            let elapsed = 1000 * (clock.systemUptime - started)
            guard let source = CGImageSourceCreateWithURL(target as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil), image.bitsPerComponent == 16,
                  image.width == model.info?.pixelSize.width, image.height == model.info?.pixelSize.height
            else { throw EngineError.decodeFailed("full export") }
            print("exported", name, elapsed)
        }
    }
}
