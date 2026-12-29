import CoreGraphics
import Foundation
import Metal
import RedlampEngine
import RedlampEngineAPI
import RedlampKernels
import Testing

/// Exports below full size are the full-resolution render, downscaled (EDT-13).
struct ExportTests {
    @Test(.enabled(if: MTLCreateSystemDefaultDevice() != nil))
    func `area reduction preserves fractional coverage, edges, and a monotone colour ramp`() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let queue = try #require(device.makeCommandQueue())
        let pipeline = try KernelLibrary(device: device).areaDownscale
        func texture(_ width: Int, _ height: Int) throws -> any MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba32Float, width: width, height: height, mipmapped: false,
            )
            descriptor.usage = [.shaderRead, .shaderWrite]
            descriptor.storageMode = .shared
            return try #require(device.makeTexture(descriptor: descriptor))
        }
        // The last column and row intersect different fractions of the footprint.
        // Blue is constant above SDR white. Green stays signed for ICC transforms.
        let input = try texture(7, 5)
        let output = try texture(3, 2)
        func reduce(_ intensity: Float) throws -> [SIMD4<Float>] {
            var values: [SIMD4<Float>] = []
            for y in 0 ..< 5 {
                for x in 0 ..< 7 {
                    let red = Float(x) / 8 + (x == 6 && y == 4 ? intensity : 0)
                    values.append(SIMD4(red, -0.125, 1.5, 1))
                }
            }
            values.withUnsafeBytes {
                input.replace(
                    region: MTLRegionMake2D(0, 0, 7, 5),
                    mipmapLevel: 0,
                    withBytes: $0.baseAddress!,
                    bytesPerRow: 7 * 16,
                )
            }
            let buffer = try #require(queue.makeCommandBuffer())
            let encoder = try #require(buffer.makeComputeCommandEncoder())
            encoder.setComputePipelineState(pipeline)
            encoder.setTexture(input, index: 0)
            encoder.setTexture(output, index: 1)
            encoder.dispatchGrid(width: 3, height: 2, pipeline: pipeline)
            encoder.endEncoding()
            buffer.commit()
            buffer.waitUntilCompleted()
            try #require(buffer.status == .completed)
            var result = [SIMD4<Float>](repeating: .zero, count: 6)
            result.withUnsafeMutableBytes {
                output.getBytes(
                    $0.baseAddress!,
                    bytesPerRow: 3 * 16,
                    from: MTLRegionMake2D(0, 0, 3, 2),
                    mipmapLevel: 0,
                )
            }
            return result
        }
        let ramp = try reduce(0)
        let highlight = try reduce(1)
        for i in ramp.indices {
            let expected = [Float(5), 21, 37][i % 3] / 56
            #expect(abs(ramp[i].x - expected) < 1e-6)
            #expect(abs(highlight[i].x - expected - (i == 5 ? Float(6) / 35 : 0)) < 1e-6)
            #expect(highlight[i].y == -0.125 && highlight[i].z == 1.5 && highlight[i].w == 1)
        }
    }

    private func pixels(_ image: CGImage) throws -> [UInt8] {
        let data = try #require(image.dataProvider?.data) as Data
        return [UInt8](data)
    }

    private static let decode: [Double] = (0 ..< 256).map { value in
        let c = Double(value) / 255
        return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
    }

    private static func encode(_ linear: Double) -> Double {
        let c = min(max(linear, 0), 1)
        return 255 * (c <= 0.0031308 ? 12.92 * c : 1.055 * pow(c, 1 / 2.4) - 0.055)
    }

    @Test(.enabled(if: EngineSmokeTests.canRender))
    func `tiny exports complete multiple coverage passes and old recipes keep their filter`() async throws {
        let url = try #require(EngineSmokeTests.fixtures.first { $0.lastPathComponent == "DSC_0750.NEF" })
        let engine = try RedlampEngine()
        _ = try await engine.open(url)
        func reduced(_ version: Int, _ size: Int) async throws -> [UInt8] {
            var recipe = EditRecipe()
            recipe.processVersion = version
            let image = try await engine.renderStill(StillRequest(recipe: recipe, maxLongEdge: size, purpose: .export))
            #expect(max(image.width, image.height) == size)
            return try pixels(image)
        }
        let old = try await reduced(26, 301)
        let area = try await reduced(27, 301)
        #expect(old != area)
        let tiny = try await reduced(27, 3)
        #expect(tiny.contains { $0 > 0 && $0 < 255 })
        let reopened = try await reduced(26, 301)
        #expect(old == reopened)
    }

    @Test(.enabled(if: EngineSmokeTests.canRender))
    func `a smaller export is the full render downscaled`() async throws {
        let url = try #require(EngineSmokeTests.fixtures.first { $0.lastPathComponent == "DSC_0750.NEF" })
        let engine = try RedlampEngine()
        _ = try await engine.open(url)
        var recipe = EditRecipe()
        recipe[.sharpenAmount] = 100
        let full = try await engine.renderStill(StillRequest(recipe: recipe, purpose: .export))
        let small = try await engine.renderStill(StillRequest(recipe: recipe, maxLongEdge: 1000, purpose: .export))
        let fullPixels = try pixels(full)
        let smallPixels = try pixels(small)

        // Area-average the full render in linear light onto the small grid.
        var sums = [Double](repeating: 0, count: small.width * small.height * 3)
        var counts = [Double](repeating: 0, count: small.width * small.height)
        let fullStride = full.bytesPerRow
        let bytesPerPixel = full.bitsPerPixel / 8
        for y in 0 ..< full.height {
            let sy = y * small.height / full.height
            for x in 0 ..< full.width {
                let sx = x * small.width / full.width
                let target = sy * small.width + sx
                let offset = y * fullStride + x * bytesPerPixel
                for channel in 0 ..< 3 {
                    sums[target * 3 + channel] += Self.decode[Int(fullPixels[offset + channel])]
                }
                counts[target] += 1
            }
        }
        var difference = 0.0
        var samples = 0.0
        for y in 4 ..< small.height - 4 {
            for x in 4 ..< small.width - 4 {
                let target = y * small.width + x
                let offset = y * small.bytesPerRow + x * (small.bitsPerPixel / 8)
                for channel in 0 ..< 3 {
                    let expected = Self.encode(sums[target * 3 + channel] / counts[target])
                    difference += abs(expected - Double(smallPixels[offset + channel]))
                    samples += 1
                }
            }
        }
        #expect(difference / samples < 1.5, "mean difference \(difference / samples) levels")
    }

    @Test(.enabled(if: EngineSmokeTests.canRender))
    func `a still of a photo that is no longer open fails`() async throws {
        let url = try #require(EngineSmokeTests.fixtures.first)
        let engine = try RedlampEngine()
        _ = try await engine.open(url)
        var request = StillRequest(recipe: EditRecipe(), maxLongEdge: 64, purpose: .export)
        request.source = url
        #expect(try await engine.renderStill(request).width <= 64)
        request.source = url.deletingLastPathComponent().appending(path: "other.NEF")
        await #expect(throws: EngineError.self) {
            _ = try await engine.renderStill(request)
        }
    }

    /// The mean absolute difference between horizontal neighbours, in levels.
    private func neighbourContrast(_ image: CGImage) throws -> Double {
        let bytes = try pixels(image)
        let step = image.bitsPerPixel / 8
        var total = 0.0
        var count = 0.0
        for y in 0 ..< image.height {
            for x in 1 ..< image.width {
                let offset = y * image.bytesPerRow + x * step + 1
                total += abs(Double(bytes[offset]) - Double(bytes[offset - step]))
                count += 1
            }
        }
        return total / count
    }

    @Test(.enabled(if: EngineSmokeTests.canRender))
    func `output sharpening sharpens a reduced export and leaves a full-size one as it is`() async throws {
        let url = try #require(EngineSmokeTests.fixtures.first { $0.lastPathComponent == "DSC_0750.NEF" })
        let engine = try RedlampEngine()
        _ = try await engine.open(url)
        func render(_ sharpening: OutputSharpening, maxLongEdge: Int?) async throws -> CGImage {
            var request = StillRequest(recipe: EditRecipe(), maxLongEdge: maxLongEdge, purpose: .export)
            request.outputSharpening = sharpening
            return try await engine.renderStill(request)
        }
        let plain = try await render(.off, maxLongEdge: 1000)
        let sharpened = try await render(.high, maxLongEdge: 1000)
        #expect(sharpened.width == plain.width && sharpened.height == plain.height)
        let before = try neighbourContrast(plain)
        let after = try neighbourContrast(sharpened)
        #expect(after > before * 1.1, "neighbour contrast \(before) became \(after)")

        let full = try await render(.off, maxLongEdge: nil)
        let fullSharpened = try await render(.high, maxLongEdge: nil)
        #expect(try pixels(full) == pixels(fullSharpened))
    }
}
