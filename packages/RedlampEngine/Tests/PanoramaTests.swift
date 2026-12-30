import Foundation
import RedlampEngineAPI
import simd
import Testing
@testable import RedlampEngine

struct PanoramaTests {
    func group(_ image: ExposureFrame, shift: Int, dy: Int = 2) -> [ExposureFrame] {
        let width = image.width - 2 * shift
        let height = image.height - 2 * dy
        return (0 ..< 3).map { index in
            var pixels = [SIMD4<Float>]()
            let scale: Float = [0.84, 1, 1.12][index]
            for y in 0 ..< height {
                let start = (y + index * dy) * image.width + index * shift
                pixels.append(contentsOf: image.pixels[start ..< start + width].map { $0 * scale })
            }
            return ExposureFrame(width: width, height: height, pixels: pixels)
        }
    }

    func chart() -> ExposureFrame {
        var state: UInt32 = 9
        var pixels = [SIMD4<Float>]()
        for y in 0 ..< 192 {
            for x in 0 ..< 768 {
                state = state &* 1_664_525 &+ 1_013_904_223
                let v = Float(state >> 24) / 1400 + 0.08
                let wall: Float = x % 53 < 6 || y % 37 < 3 ? 0.2 : 0.0
                let sky = Float(x) / 2300
                pixels.append(SIMD4(repeating: v + wall + sky))
            }
        }
        return ExposureFrame(width: 768, height: 192, pixels: pixels)
    }

    @Test func `three views align in either direction including vertical drift`() throws {
        let original = chart()
        let group = group(original, shift: 216)
        for frames in [group, Array(group.reversed())] {
            let layout = try Panorama.layout(frames)
            #expect(layout.width == original.width && layout.height == original.height - 8)
            for match in layout.matches {
                #expect(abs(match.x) == 216 && abs(match.y) == 2)
                #expect(match.rms < 0.25 && match.controls >= 12)
            }
            let result = try Panorama.stitch(frames, layout: layout)
            let expected = original.pixels.dropFirst(4 * original.width)
            let error = try #require(zip(result, expected).map { abs($0.x - $1.x) }.max())
            #expect(error < 0.0001)
        }
    }

    @Test func `reports the failed pair on inadequate overlap or a repetitive wall`() throws {
        var frames = group(chart(), shift: 216)
        frames[2] = ExposureFrame(
            width: frames[2].width,
            height: frames[2].height,
            pixels: Array(frames[2].pixels.reversed()),
        )
        do {
            _ = try Panorama.layout(frames)
            Issue.record("A mismatched third view was accepted")
        } catch let EngineError.renderFailed(reason) {
            #expect(reason.contains("2") && reason.contains("3"))
        }
        let stripes = (0 ..< 768 * 192).map { SIMD4<Float>(repeating: $0 % 16 < 8 ? 0.2 : 0.4) }
        let wall = ExposureFrame(width: 768, height: 192, pixels: stripes)
        #expect(throws: EngineError.self) { try Panorama.layout(group(wall, shift: 216)) }
    }

    @Test func `insufficient overlap identifies the failing pair in capture order`() throws {
        let image = chart()
        // The first overlap is 25%, the second only 16.7%.
        let frames = [0, 216, 456].map { origin in
            let pixels = (0 ..< image.height).flatMap { y in
                let start = y * image.width + origin
                return image.pixels[start ..< start + 288]
            }
            return ExposureFrame(width: 288, height: image.height, pixels: pixels)
        }
        for (ordered, pair) in [(frames, 2), (Array(frames.reversed()), 1)] {
            do {
                _ = try Panorama.layout(ordered)
                Issue.record("Accepted an overlap below 20%")
            } catch let EngineError.renderFailed(reason) {
                #expect(reason.contains(String(pair)) && reason.contains(String(pair + 1)))
            }
        }
    }

    @Test func `sky and straight rooflines remain continuous without transparent edges`() throws {
        var original = chart()
        var pixels = original.pixels
        for y in 0 ..< 90 {
            for x in 0 ..< original.width {
                let v = 0.12 + Float(x) / 2000 + Float(y) / 2000
                pixels[y * original.width + x] = SIMD4(v, v + 0.04, v + 0.12, v + 0.12)
            }
        }
        original = ExposureFrame(width: original.width, height: original.height, pixels: pixels)
        let frames = group(original, shift: 216)
        let layout = try Panorama.layout(frames)
        let panorama = try Panorama.stitch(frames, layout: layout)
        #expect(panorama.count == layout.width * layout.height)
        #expect(panorama.allSatisfy { $0.w == 1 && $0.x > 0 })
        for y in [0, 42, 85, 86, 87, layout.height - 1] {
            let offset = layout.width * y
            let row = panorama[offset ..< offset + layout.width]
            let source = pixels[(offset + 4 * layout.width)...]
            let maxError = try #require(zip(row, source).map { abs($0.z - $1.z) }.max())
            #expect(maxError < 0.0001)
        }
    }

    @Test func `a narrow moving edge is not blended into two faint copies`() throws {
        var frames = group(chart(), shift: 216)
        let original = frames[1]
        var pixels = original.pixels
        for y in 0 ..< original.height {
            for x in 53 ... 65 {
                pixels[y * original.width + x] = SIMD4(repeating: 0.95)
            }
        }
        frames[1] = ExposureFrame(width: original.width, height: original.height, pixels: pixels)
        let layout = try Panorama.layout(frames)
        let result = try Panorama.stitch(frames, layout: layout)
        let old = frames[0].pixels[92 * original.width + 276].x / 0.84
        let new = result[88 * layout.width + 276].x
        #expect(min(abs(old - new), abs(0.95 - new)) < 0.001)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["REDLAMP_COMPOSITE_SAMPLES"] != nil))
    func `local camera images with known overlapping crops`() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["REDLAMP_COMPOSITE_SAMPLES"])
        let files = try FileManager.default.contentsOfDirectory(
            at: URL(fileURLWithPath: path),
            includingPropertiesForKeys: nil,
        )
        .filter { $0.pathExtension.lowercased() == "arw" }
        try #require(!files.isEmpty)
        let engine = try RedlampEngine()
        for url in files.prefix(2) {
            let info = try await engine.open(url)
            let session = try #require(engine.currentSession())
            let image = try engine.renderQueue.sync { try engine.exposureFrame(session) }
            let dx = image.width * 27 / 100
            let frames = group(image, shift: dx, dy: 5)
            let layout = try Panorama.layout(frames)
            for match in layout.matches {
                #expect(match.x == dx && match.y == 5)
                print("Pair fit", info.model ?? "unknown", match)
            }
            let panorama = try Panorama.stitch(frames, layout: layout)
            try #require(layout.width == image.width && layout.height == image.height - 20)
            var worst: Float = 0
            var holes = 0
            for i in panorama.indices {
                let p = panorama[i]
                if p.w != 1 || !p.x.isFinite || !p.y.isFinite || !p.z.isFinite {
                    holes += 1
                }
                let d = abs(p - image.pixels[i + 10 * image.width])
                worst = max(worst, d.x, d.y, d.z)
            }
            print("Panorama reconstruction", info.model ?? "unknown", worst, holes)
            #expect(holes == 0)
            #expect(worst < 0.0001)
            await engine.releaseResources()
        }
    }
}
