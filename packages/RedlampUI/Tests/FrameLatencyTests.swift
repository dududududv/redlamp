import CoreGraphics
import Foundation
import RedlampDocument
import RedlampEngineAPI
import Testing
@testable import RedlampUI

/// The time from each render's request to its frame reaching the editor, which the performance
/// sweep reports (RESP-10).
@MainActor
struct FrameLatencyTests {
    private func openEditor() async throws -> (EditorModel, GatedEngine, () -> Void) {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let engine = GatedEngine()
        engine.sendsFrames = true
        let model = EditorModel(engine: engine)
        model.canvas.updateView(size: CGSize(width: 300, height: 200), backingScale: 1)
        model.select(folder.appending(path: "IMG_0001.ARW"))
        for _ in 0 ..< 400 where !model.hasFrame {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(model.hasFrame)
        // Opening renders more than once, and on a busy Mac a later frame can still be on its
        // way when the first is shown.
        try await receiveEveryFrame(model, from: engine)
        return (model, engine, { try? FileManager.default.removeItem(at: folder) })
    }

    private func receiveEveryFrame(_ model: EditorModel, from engine: GatedEngine) async throws {
        for _ in 0 ..< 400 where model.debugFrameCount < engine.framesSent {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(model.debugFrameCount == engine.framesSent)
    }

    @Test func `undo and redo before the first resized frame skip both superseded geometries`() async throws {
        let (model, engine, cleanup) = try await openEditor()
        defer { cleanup() }
        let initial = model.recipe
        var edit = initial
        edit.orientation = ImageOrientation(quarterTurns: 1)
        edit.crop = CropRect(left: 0.08, top: 0.15, right: 0.77, bottom: 0.93)
        let info = try #require(model.info)
        let size = edit.borderedSize(imageSize: info.pixelSize)
        try #require(size != model.canvas.imageSize)
        let before = model.debugFrameCount
        let requests = engine.framesSent
        // GatedEngine queues these on the stream before the main actor can
        // consume any. Only the last geometry belongs on the canvas.
        model.applySnapshot(Snapshot(name: "Rotated", recipe: edit))
        model.undo()
        model.redo()
        try #require(engine.framesSent == requests + 3)
        // Fitting the new canvas may enqueue a follow-up at the final size.
        // Account for every request, including that follow-up, and require
        // exactly the two superseded frames to be discarded.
        for _ in 0 ..< 400 where model.frames.current?.generation != engine.base.lastRender?.generation {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(model.frames.current?.generation == engine.base.lastRender?.generation)
        #expect(model.canvas.imageSize == size)
        #expect(engine.framesSent - requests - (model.debugFrameCount - before) == 2)
    }

    private func holdMainActor(for seconds: TimeInterval) {
        Thread.sleep(forTimeInterval: seconds)
    }

    @Test func `each frame received records the time since its render was asked for`() async throws {
        let (model, engine, cleanup) = try await openEditor()
        defer { cleanup() }
        let frames = model.debugFrameCount
        let latencies = model.debugFrameLatencies.count
        model.beginEdit(.exposure)
        model.setSliderValue(.exposure, 0.5)
        // The frame is already sent; holding the main actor keeps it from being received.
        holdMainActor(for: 0.05)
        try #require(engine.framesSent == frames + 1)
        try await receiveEveryFrame(model, from: engine)
        defer { model.endEdit() }
        #expect(model.debugFrameLatencies.count == latencies + 1)
        let latency = try #require(model.debugFrameLatencies.last)
        #expect(latency >= .milliseconds(50))
        #expect(latency < .seconds(2))
    }
}
