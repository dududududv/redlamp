import CoreGraphics
import Foundation
import ImageIO
import RedlampEngineAPI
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

    @Test func `a repeated exposure is rejected`() {
        let frames = [frame(1), frame(1), frame(1)]
        #expect(throws: EngineError.self) { try ExposureMerge.align(frames, reference: nil) }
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
    }
}
