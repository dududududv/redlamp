import Foundation
import Metal
import Synchronization
import Testing
@testable import RedlampCanvas

/// An idle canvas leaves its display link off the render thread's run loop, so the thread
/// doesn't wake; a scene published at any point of the link leaving or coming back is drawn.
@Suite(.enabled(if: MTLCreateSystemDefaultDevice() != nil))
struct CanvasRendererTests {
    final class Link: CanvasDisplayLink, @unchecked Sendable {
        private struct State {
            var paused = false
            var attached = false
        }

        private let state = Mutex(State())

        var isPaused: Bool {
            get { state.withLock { $0.paused } }
            set { state.withLock { $0.paused = newValue } }
        }

        var isAttached: Bool {
            state.withLock { $0.attached }
        }

        func add(to _: RunLoop, forMode _: RunLoop.Mode) {
            state.withLock { $0.attached = true }
        }

        func remove(from _: RunLoop, forMode _: RunLoop.Mode) {
            state.withLock { $0.attached = false }
        }

        func invalidate() {
            state.withLock { $0.attached = false }
        }
    }

    let link = Link()
    let renderer: CanvasRenderer

    init() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        renderer = try #require(CanvasRenderer(device: device, link: link))
    }

    @MainActor @Test func `leaving an HDR display clears preview without changing zoom`() {
        defer { renderer.shutdown() }
        let controller = CanvasController()
        controller.zoom = .twoToOne
        var changes = 0
        controller.onDisplayChange = { changes += 1 }
        controller.supportsHDR = true
        controller.previewHDR = true
        controller.supportsHDR = true
        #expect(controller.previewHDR)
        controller.supportsHDR = false
        #expect(!controller.previewHDR)
        #expect(controller.zoom == .twoToOne)
        #expect(changes == 2)
    }

    @Test func `EDR separates highlights within the available range and returns to exact SDR`() throws {
        defer { renderer.shutdown() }
        let device = try #require(MTLCreateSystemDefaultDevice())
        typealias Pixel = SIMD4<Float16>
        let pixels: [Pixel] = [Pixel(0.25, 0.25, 0.25, 1)] +
            [1, 1.5, 2, 3, 4].map { Pixel(1, 1, 1, $0) }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float,
            width: pixels.count,
            height: 1,
            mipmapped: false,
        )
        desc.storageMode = .shared
        desc.usage = [.shaderRead, .renderTarget]
        let source = try #require(device.makeTexture(descriptor: desc))
        let target = try #require(device.makeTexture(descriptor: desc))
        let region = MTLRegionMake2D(0, 0, pixels.count, 1)
        let stride = MemoryLayout<Pixel>.stride * pixels.count
        pixels.withUnsafeBytes { source.replace(
            region: region,
            mipmapLevel: 0,
            withBytes: $0.baseAddress!,
            bytesPerRow: stride,
        ) }
        let layer = CanvasRenderer.Layer(texture: source, rect: SIMD4(-1, 1, 1, -1), nearest: true, clip: .zero)
        for limit: Float in [1, 1.5, 4, 8, .nan, 1] {
            var frame = scene(0)
            frame.layers = [layer]
            frame.headroom = limit
            renderer.render(frame, into: target)
            var result = Array(repeating: Pixel.zero, count: pixels.count)
            result.withUnsafeMutableBytes { target.getBytes(
                $0.baseAddress!,
                bytesPerRow: stride,
                from: region,
                mipmapLevel: 0,
            ) }
            let cap = limit.isFinite ? min(limit, 4) : 1
            for (input, output) in zip(pixels, result) {
                let expected = Float(input.x) * (1 + (cap - 1) * (Float(input.w) - 1) / 3)
                #expect(abs(Float(output.x) - expected) < 0.001)
                #expect(output.x == output.y && output.y == output.z && output.w == 1)
            }
            if cap == 1 {
                #expect(result.map(\.x) == pixels.map(\.x))
            }
        }
    }

    private func scene(_ red: Double) -> CanvasRenderer.Scene {
        CanvasRenderer.Scene(layers: [], clearColor: MTLClearColor(red: red, green: 0, blue: 0, alpha: 1))
    }

    /// The scene a display update draws, if any, on the render thread.
    private func update() async -> Double? {
        await withCheckedContinuation { continuation in
            renderer.onRenderThread { [renderer] in
                continuation.resume(returning: renderer.nextScene()?.clearColor.red)
            }
        }
    }

    /// Once the render thread has done what was asked of it so far.
    private func settled() async {
        await withCheckedContinuation { continuation in
            renderer.onRenderThread { continuation.resume() }
        }
    }

    private var running: Bool {
        !link.isPaused && link.isAttached
    }

    private var idle: Bool {
        link.isPaused && !link.isAttached
    }

    @Test func `an idle canvas takes its display link off the run loop`() async {
        defer { renderer.shutdown() }
        await settled()
        #expect(idle, "nothing is shown yet")
        renderer.publish(scene(1))
        await settled()
        #expect(running)
        #expect(await update() == 1)
        #expect(await update() == nil)
        #expect(idle)
    }

    @Test func `a scene published as the link leaves the run loop is drawn`() async {
        defer { renderer.shutdown() }
        renderer.publish(scene(1))
        await settled()
        #expect(await update() == 1)
        let published = Mutex(false)
        let next = scene(2)
        renderer.beforeIdling = { [renderer] in
            guard !published.withLock({ $0 }) else { return }
            published.withLock { $0 = true }
            renderer.publish(next)
        }
        #expect(await update() == nil)
        await settled()
        #expect(running)
        #expect(await update() == 2)
    }

    @Test func `a scene published as the link comes back to the run loop is drawn`() async {
        defer { renderer.shutdown() }
        renderer.publish(scene(1))
        await settled()
        #expect(await update() == 1)
        #expect(await update() == nil)
        let published = Mutex(false)
        let next = scene(3)
        renderer.whileWaking = { [renderer] in
            guard !published.withLock({ $0 }) else { return }
            published.withLock { $0 = true }
            renderer.publish(next)
        }
        renderer.publish(scene(2))
        await settled()
        #expect(running)
        #expect(await update() == 3)
        await settled()
        #expect(running)
        #expect(await update() == nil)
    }
}
