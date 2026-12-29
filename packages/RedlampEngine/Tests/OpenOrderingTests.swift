import Foundation
import RedlampEngineAPI
import RedlampServices
import Testing
@testable import RedlampEngine

/// Which photo the engine ends up on when opens overlap (CONC-01).
@MainActor
struct OpenOrderingTests {
    private func photos() throws -> (URL, URL) {
        let fixtures = EngineSmokeTests.fixtures
        try #require(fixtures.count >= 2)
        return (fixtures[0], fixtures[1])
    }

    private struct IncompleteFrameDecoder: ImageDecoding {
        let incomplete: URL

        func decode(_ url: URL) throws -> DecodedImage {
            guard url == incomplete else { return try InProcessDecoder().decode(url) }
            return DecodedImage(
                width: 4, height: 2, layout: .linearRGB, samples: [], blackLevels: [0, 0, 0],
                whiteLevel: 4095, asShotMultipliers: SIMD3(1, 1, 1),
                cameraToSRGB: [1, 0, 0, 0, 1, 0, 0, 0, 1], xyzToCamera: nil,
                orientation: 6, baselineExposure: 0,
                info: ImageInfo(
                    url: url,
                    pixelSize: PixelSize(width: 2, height: 4),
                    isRaw: true,
                    sensorDescription: "truncated linear RAW",
                ),
            )
        }
    }

    @Test(.enabled(if: EngineSmokeTests.canRender))
    func `a short in-process frame fails before upload and leaves the active photo usable`() async throws {
        let (shown, incomplete) = try photos()
        let engine = try RedlampEngine(decoder: IncompleteFrameDecoder(incomplete: incomplete))
        _ = try await engine.open(shown)
        let installed = try #require(engine.currentSession())
        await #expect(throws: EngineError.self) { try await engine.open(incomplete) }
        #expect(engine.currentSession() === installed)
        #expect(engine.openIfReady(incomplete) == nil)
        var request = StillRequest(recipe: EditRecipe(), purpose: .export)
        request.source = shown
        request.maxLongEdge = 256
        _ = try await engine.renderStill(request)
    }

    /// Going to an undecoded photo and straight back: the editor cancels the first open before
    /// its task has run, and shows the photo it came back to with `openIfReady`.
    @Test(.enabled(if: EngineSmokeTests.canRender))
    func `an open cancelled before it starts doesn't replace the photo opened since`() async throws {
        let engine = try RedlampEngine()
        let (shown, skipped) = try photos()
        _ = try await engine.open(shown)
        let open = Task { @MainActor in try await engine.open(skipped) }
        open.cancel()
        #expect(engine.openIfReady(shown) != nil)

        await #expect(throws: CancellationError.self) { try await open.value }
        #expect(engine.currentSession()?.info.url == shown)
        var request = StillRequest(recipe: EditRecipe(), purpose: .export)
        request.source = shown
        request.maxLongEdge = 256
        _ = try await engine.renderStill(request)
        #expect(engine.openIfReady(skipped) != nil, "the photo skipped was still decoded, for a later visit")
    }

    @Test(.enabled(if: EngineSmokeTests.canRender))
    func `opens one after another each change the photo`() async throws {
        let engine = try RedlampEngine()
        let (first, second) = try photos()
        _ = try await engine.open(first)
        _ = try await engine.open(second)
        #expect(engine.currentSession()?.info.url == second)
        _ = try await engine.open(first)
        #expect(engine.currentSession()?.info.url == first)
    }

    @Test func `sensor preview normalizes each site and keeps oriented extent`() throws {
        let size = PixelSize(width: 2054, height: 2048)
        let pair = Array(repeating: [UInt16(225), UInt16(380)], count: 1024).flatMap(\.self)
            + Array(repeating: [UInt16(620), UInt16(750)], count: 1024).flatMap(\.self)
        let pixels = Array(repeating: pair, count: 1027).flatMap(\.self)
        func mosaic(_ colors: [UInt8], _ samples: [UInt16]) -> DecodedImage {
            DecodedImage(
                width: 2048,
                height: 2054,
                layout: .mosaic(CFAPattern(width: 2, height: 2, colors: colors)),
                samples: samples,
                blackLevels: [100, 200, 300, 400],
                whiteLevel: 1100,
                asShotMultipliers: SIMD3(2, 1, 1.5),
                cameraToSRGB: [1, 0, 0, 0, 1, 0, 0, 0, 1],
                xyzToCamera: nil,
                orientation: 6,
                baselineExposure: 0,
                info: ImageInfo(
                    url: URL(fileURLWithPath: "/test.arw"),
                    pixelSize: size,
                    isRaw: true,
                    sensorDescription: "test",
                ),
            )
        }
        let cases: [([UInt8], [Float])] = [
            ([UInt8(0), 1, 1, 2], [Float(0.25), 0.3, 0.75, 1]),
            ([2, 1, 1, 0], [1, 0.3, 0.1875, 1]),
        ]
        for (colors, expected) in cases {
            let raw = mosaic(colors, pixels)
            let reduced = try #require(raw.pooledSensorImage())
            try reduced.validateForRendering()
            #expect(reduced.info.pixelSize == PixelSize(width: 513, height: 512))
            #expect(reduced.orientation == 6)
            for offset in [0, reduced.samples.count - 4] {
                for i in 0 ..< 4 {
                    let actual = Float(Float16(bitPattern: reduced.samples[offset + i]))
                    #expect(abs(actual - expected[i]) < 0.001)
                }
            }
            #expect(raw.samples == pixels)
            #expect(reduced.pooledSensorImage() == nil)
        }
        #expect(mosaic([0, 1, 1, 2], []).pooledSensorImage() == nil)
        #expect(mosaic([0, 0, 1, 2], pixels).pooledSensorImage() == nil)
    }
}
