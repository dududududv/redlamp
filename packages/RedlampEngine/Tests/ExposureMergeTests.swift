import CoreGraphics
import Foundation
import ImageIO
import RedlampEngineAPI
import simd
import Testing
@testable import RedlampEngine

struct ExposureMergeTests {
    let width = 360
    let height = 240

    /// A textured room with a bright window. The sensor clips the window in the
    /// middle and long exposures, and the short exposure loses the deepest shadows.
    func scene(_ x: Int, _ y: Int) -> Float {
        let wood = 0.75 + 0.12 * sin(Float(x) * 0.17) + 0.09 * cos(Float(y) * 0.31)
        if x > 200, x < 330, y > 28, y < 154 {
            if x % 45 < 4 || y % 55 < 4 {
                return 0.16
            }
            return wood * 2.6
        }
        if x < 110, y > 100 {
            return wood * 0.022
        }
        return wood * (x % 75 < 40 ? 0.24 : 0.12)
    }

    func frame(_ exposure: Float, shift: Int = 0) -> ExposureFrame {
        var pixels = [SIMD4<Float>]()
        for y in 0 ..< height {
            for x in 0 ..< width {
                let v = min(1, scene(x - shift, y) * exposure)
                pixels.append(SIMD4(repeating: v < 0.006 ? 0 : v))
            }
        }
        return ExposureFrame(width: width, height: height, pixels: pixels)
    }

    @Test func `three offset exposures preserve texture both inside and outside`() throws {
        let frames = [frame(4, shift: 1), frame(0.25, shift: -2), frame(1)]
        let solution = try ExposureMerge.align(frames, reference: nil)
        #expect(solution.reference == 2)
        #expect(abs(solution.transforms[0].tx - 1) < 0.4)
        #expect(abs(solution.transforms[1].tx + 2) < 0.4)
        #expect(abs(solution.stops[0] - 2) < 0.05)
        #expect(abs(solution.stops[1] + 2) < 0.05)
        let pixels = try ExposureMerge.fuse(frames, solution: solution)
        for (x, y) in [(22, 180), (38, 184), (250, 60), (278, 70)] {
            let expected = scene(x, y)
            let actual = pixels[y * width + x].x
            #expect(abs(actual - expected) < expected * 0.05)
        }
        let engine = try RedlampEngine()
        let output = try engine.compositeOutput(pixels, width: width, height: height, solution: solution)
        #expect(output.image.colorSpace?.name == CGColorSpace.displayP3)
        #expect(output.hdr.colorSpace?.name == CGColorSpace.itur_2100_PQ)
    }

    @Test func `moving silhouette and thin leaves follow the selected reference without a second copy`() throws {
        let exposures: [Float] = [0.5, 1, 2]
        let starts = [118, 145, 172]
        let frames = exposures.indices.map { i -> ExposureFrame in
            let input = frame(exposures[i])
            var pixels = input.pixels
            for y in 60 ..< 150 {
                for x in 110 ..< 194 {
                    let u = x - starts[i]
                    let head = (u - 5) * (u - 5) + (y - 80) * (y - 80) <= 25
                    let body = (85 ..< 123).contains(y) && (0 ... 10).contains(u)
                    let leaf = (135 ..< 146).contains(y) && (0 ... 1).contains(u - (y - 135) / 2)
                    if head || body || leaf {
                        let c = SIMD4<Float>(0.32, 0.06, 0.03, 0.32) * exposures[i]
                        pixels[y * width + x] = c
                    }
                }
            }
            return ExposureFrame(width: width, height: height, pixels: pixels)
        }
        for index in frames.indices {
            let solution = try ExposureMerge.align(frames, reference: index)
            let output = try ExposureMerge.fuse(frames, solution: solution)
            for i in starts.indices {
                for (x, y) in [(starts[i] + 5, 80), (starts[i] + 4, 100), (starts[i] + 2, 139)] {
                    let red = output[y * width + x].x
                    let expected: Float = i == index ? 0.32 : scene(x, y)
                    #expect(abs(red - expected) < 0.02)
                }
            }
        }
    }

    @Test func `unrelated frame fails before output and identifies its position`() throws {
        let bad = ExposureFrame(
            width: width,
            height: height,
            pixels: [SIMD4<Float>](repeating: SIMD4(repeating: 0.5), count: width * height),
        )
        do {
            _ = try ExposureMerge.align([frame(0.5), frame(1), bad], reference: 1)
            Issue.record("Unrelated frame accepted")
        } catch let EngineError.renderFailed(message) {
            #expect(message.contains("3"))
        }
    }

    @Test func `a clipped moving car and its dark tyres stay on the chosen frame`() throws {
        let exposures: [Float] = [0.5, 1, 2]
        let frames = exposures.indices.map { i -> ExposureFrame in
            var pixels = frame(exposures[i]).pixels
            let start = 20 + i * 52
            for y in 50 ..< 70 {
                for x in start ..< start + 44 {
                    let tyre = y >= 64 && (x - start) % 32 < 8
                    let paint = tyre ? SIMD4<Float>(repeating: 0.003) : SIMD4(0.8, 0.14, 0.02, 0.8)
                    pixels[y * width + x] = simd_min(paint * exposures[i], SIMD4(repeating: 1))
                }
            }
            return ExposureFrame(width: width, height: height, pixels: pixels)
        }
        let solution = try ExposureMerge.align(frames, reference: 2)
        let output = try ExposureMerge.fuse(frames, solution: solution)
        // No other exposure sees the car here. Keep the clipped reference
        // rather than borrowing the wall behind it.
        #expect(output[55 * width + 128].x >= 0.48)
        #expect(output[66 * width + 128].x < 0.01)
        #expect(abs(output[55 * width + 24].x - scene(24, 55)) < 0.01)
        #expect(abs(output[60 * width + 250].x - scene(250, 60)) < 0.1)
    }

    @Test func `a repeated exposure is rejected`() {
        let frames = [frame(1), frame(1), frame(1)]
        #expect(throws: EngineError.self) { try ExposureMerge.align(frames, reference: nil) }
    }

    /// Controlled exposures from local copies test real textures, not a physical bracket.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["REDLAMP_COMPOSITE_SAMPLES"] != nil))
    func `local RAW backgrounds retain a single moving edge at each reference`() async throws {
        let engine = try RedlampEngine()
        let path = try #require(ProcessInfo.processInfo.environment["REDLAMP_COMPOSITE_SAMPLES"])
        let files = try FileManager.default.contentsOfDirectory(
            at: URL(fileURLWithPath: path),
            includingPropertiesForKeys: nil,
        )
        .filter { $0.pathExtension.lowercased() == "arw" }
        try #require(!files.isEmpty)
        for file in files.prefix(2) {
            let info = try await engine.open(file)
            let session = try #require(engine.currentSession())
            let scene = try engine.renderQueue.sync { try engine.exposureFrame(session) }
            let w = min(640, scene.width)
            let h = min(480, scene.height)
            try #require(w >= 360 && h >= 240)
            let exposures: [Float] = [0.5, 1, 2]
            let frames = exposures.indices.map { i -> ExposureFrame in
                var pixels = [SIMD4<Float>]()
                for y in 0 ..< h {
                    for x in 0 ..< w {
                        let sx = x * scene.width / w
                        let sy = y * scene.height / h
                        let source = scene.pixels[sy * scene.width + sx]
                        var color = simd_clamp(source, SIMD4(repeating: 0.025), SIMD4(repeating: 0.39))
                        let dx = x - w / 3 - i * 47
                        if ((0 ..< 12).contains(dx) && (80 ..< 164).contains(y)) ||
                            ((0 ... 1).contains(dx - y % 9) && (204 ..< 222).contains(y)) {
                            color = SIMD4(0.45, 0.015, 0.02, 0.45)
                        }
                        color.w = max(color.x, max(color.y, color.z))
                        pixels.append(color * exposures[i])
                    }
                }
                return ExposureFrame(width: w, height: h, pixels: pixels)
            }
            for i in frames.indices {
                let solution = try ExposureMerge.align(frames, reference: i)
                let result = try ExposureMerge.fuse(frames, solution: solution)
                for j in frames.indices {
                    for (x, y) in [(w / 3 + j * 47 + 6, 100), (w / 3 + j * 47 + 3, 210)] {
                        let p = y * w + x
                        let expected = frames[i].pixels[p] / exposures[i]
                        let d = abs(result[p] - expected)
                        #expect(max(d.x, max(d.y, d.z)) < 0.02)
                    }
                }
                print("Bracket check", info.model ?? "unknown", i, solution.correlations)
            }
            await engine.releaseResources()
        }
    }

    func png(_ frame: ExposureFrame) throws -> Data {
        var bytes = [UInt8]()
        for p in frame.pixels {
            let v = UInt8((min(p.x, 1) * 255).rounded())
            bytes.append(contentsOf: [v, v, v, 255])
        }
        let provider = try #require(CGDataProvider(data: Data(bytes) as CFData))
        let space = try #require(CGColorSpace(name: CGColorSpace.linearSRGB))
        let image = try #require(CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent,
        ))
        let data = NSMutableData()
        let out = try #require(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(out, image, nil)
        try #require(CGImageDestinationFinalize(out))
        return data as Data
    }

    @Test func `merging on disk keeps all three sources byte identical`() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let inputs = try [0.25, 1, 4].map { try png(frame(Float($0))) }
        let urls = try inputs.indices.map { i in
            let file = root.appendingPathComponent("source-\(i).png")
            try inputs[i].write(to: file)
            return file
        }
        let engine = try RedlampEngine()
        let output = try await engine.mergeExposures(urls, reference: nil)
        #expect(output.reference == 1)
        #expect(output.image.width == width)
        #expect(try urls.map { try Data(contentsOf: $0) } == inputs)
        await #expect(throws: EngineError.self) {
            try await engine.mergeExposures([urls[1], urls[1], urls[1]], reference: nil)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() == urls
            .map(\.lastPathComponent))
        #expect(try urls.map { try Data(contentsOf: $0) } == inputs)
    }
}
