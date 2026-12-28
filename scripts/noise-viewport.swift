import AppKit
import IOSurface
import RedlampCanvas
import RedlampDocument
import RedlampEngine
import RedlampEngineAPI
import RedlampServices
import RedlampUI

@main @MainActor
struct ViewportCheck {
    struct Failure: Error { let reason: String }
    static func wait(_ reason: String, _ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(75)
        while !ready() {
            if ContinuousClock.now > deadline {
                throw Failure(reason: reason)
            }
            try await Task.sleep(for: .milliseconds(4))
        }
    }

    static func pixels(_ frame: RenderedFrame) -> [Float16] {
        let surface = frame.surface
        IOSurfaceLock(surface, .readOnly, nil)
        defer { IOSurfaceUnlock(surface, .readOnly, nil) }
        var output: [Float16] = []
        for row in 0 ..< frame.size.height {
            let address = IOSurfaceGetBaseAddress(surface) + row * IOSurfaceGetBytesPerRow(surface)
            output += UnsafeBufferPointer(
                start: address.assumingMemoryBound(to: Float16.self),
                count: frame.size.width * 4,
            )
        }
        return output
    }

    static func main() async throws {
        _ = NSApplication.shared
        let url = URL(fileURLWithPath: CommandLine.arguments[1])
        let model = URL(fileURLWithPath: CommandLine.arguments[2])
        let engine = try RedlampEngine(decoder: InProcessDecoder(), denoiseModelURL: model)
        let editor = EditorModel(engine: engine)
        editor.canvas.updateView(size: CGSize(width: 960, height: 640), backingScale: 1)
        let next = url.deletingLastPathComponent().appendingPathComponent("next.ARW")
        guard FileManager.default.fileExists(atPath: next.path), url.lastPathComponent == "image.ARW",
              url.deletingLastPathComponent().lastPathComponent.hasPrefix("photo-")
        else { throw Failure(reason: "use noise-viewport.sh with scratch copies") }
        let cropped = ProcessInfo.processInfo.environment["CROPPED"] == "1"
        if cropped {
            var edit = EditRecipe()
            edit.crop = CropRect(left: 0.11, top: 0.1, right: 0.9, bottom: 0.89)
            edit.orientation = ImageOrientation(quarterTurns: 1, mirrored: true)
            try SidecarStore().save(Sidecar(recipe: edit), for: url)
        }
        editor.select(url)
        try await wait("open") { editor.frames.current != nil && editor.info != nil }
        guard editor.info?.aiDenoise == .ready else { throw Failure(reason: "AI unavailable") }
        print("opened", editor.info!.model!, editor.info!.pixelSize)
        if cropped {
            precondition(editor.recipe.orientation == ImageOrientation(quarterTurns: 1, mirrored: true))
        }
        editor.canvas.zoom = .oneToOne
        editor.requestRender()
        try await wait("zoom") { editor.frames.current?.region != .full }
        try await Task.sleep(for: .milliseconds(200))
        let start = Date()
        editor.setValue(.aiDenoise, 85)
        try await Task.sleep(for: .milliseconds(80))
        for step in 1 ... 40 {
            editor.canvas.center = CGPoint(x: 0.2 + Double(step) * 0.014, y: 0.76 - Double(step) * 0.011)
            editor.requestRender()
        }
        let region = editor.canvas.renderTarget.region!
        let count = editor.debugFrameCount
        try await wait("first visible region") { editor.debugFrameCount > count }
        let preview = editor.frames.current!
        guard preview.region == region else { throw Failure(reason: "obsolete frame") }
        let first = -start.timeIntervalSinceNow
        print("viewport", region, "first", first)
        fflush(stdout)
        let a = pixels(preview)
        try await wait("whole sensor") { editor.debugFrameCount > count + 1 }
        let final = editor.frames.current!
        let seconds = -start.timeIntervalSinceNow
        guard preview.generation == final.generation,
              final.region == region else { throw Failure(reason: "mismatched frames") }
        let b = pixels(final)
        precondition(a.count == b.count)
        var square = 0.0, peak = 0.0
        for i in a.indices {
            let d = abs(Double(a[i]) - Double(b[i]))
            square += d * d
            peak = max(peak, d)
        }
        let rms = sqrt(square / Double(a.count))
        print("full", seconds, "RMS", rms, "max", peak)
        guard rms < 0.002, peak < 0.05 else { throw Failure(reason: "preview differs from full") }
        editor.requestRender()
        try await wait("stable") { editor.debugFrameCount > count + 2 }
        precondition(pixels(editor.frames.current!) == b)
        editor.setValue(.aiDenoise, 0)
        try await wait("disable") { editor.debugFrameCount > count + 3 }
        precondition(pixels(editor.frames.current!) != b)
        editor.setValue(.aiDenoise, 85)
        try await Task.sleep(for: .milliseconds(100))
        editor.select(next)
        try await wait("switch") { editor.frames.current != nil && editor.info != nil && editor.recipe[.aiDenoise] == 0
        }
        try await Task.sleep(for: .milliseconds(500))
        precondition(editor.recipe[.aiDenoise] == 0)
        await engine.releaseResources()
        print("PASS viewport before complete, latest pan, full rerender")
    }
}
