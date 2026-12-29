import CoreGraphics
import Foundation
import ImageIO
import IOSurface
import RedlampEngineAPI
import Testing
@testable import RedlampEngine

/// The raw clipping overlay (UX-05): photosites the sensor clipped, whatever the edit did.
struct RawClippingTests {
    let detail: DetailStageTests

    init() throws {
        detail = try DetailStageTests()
    }

    @Test func `clipped photosites are painted by channel`() throws {
        // Left: every photosite at the clip level. Top right: only the red ones. Bottom right: none.
        let size = 256
        let session = try detail.makeSession(.bayer, width: size, height: size, noiseScale: 0) { x, y in
            if x < size / 2 {
                return 1
            }
            return y < size / 2 && x % 2 == 0 && y % 2 == 0 ? 1 : DetailStageTests.level
        }
        let engine = try RedlampEngine()
        var request = RenderRequest(recipe: EditRecipe(), targetSize: PixelSize(width: size, height: size))
        request.showRawClipping = true
        let marked = try pixels(engine.renderFrame(request, session: session))
        request.showRawClipping = false
        let plain = try pixels(engine.renderFrame(request, session: session))

        func at(_ image: [SIMD3<Float>], _ x: Int, _ y: Int) -> SIMD3<Float> {
            image[y * size + x]
        }
        #expect(at(marked, 64, 128) == SIMD3(0, 0, 0), "all clipped: \(at(marked, 64, 128))")
        #expect(at(marked, 192, 64) == SIMD3(1, 0, 0), "red clipped: \(at(marked, 192, 64))")
        #expect(at(marked, 192, 192) == at(plain, 192, 192), "unclipped: \(at(marked, 192, 192))")
        #expect(at(plain, 64, 128).min() > 0.5, "the overlay is off by default: \(at(plain, 64, 128))")
    }

    @Test func `highlight gain preserves SDR and remains separate in cached comparisons`() throws {
        let levels: [Float] = [0.02, 0.10, 0.25, 0.48, 0.70, 0.94]
        let session = try detail.makeSession(.bayer, width: 384, height: 128, noiseScale: 0) { x, _ in
            levels[x / 64]
        }
        let engine = try RedlampEngine()
        var recipe = EditRecipe()
        recipe[.exposure] = 3
        var request = RenderRequest(recipe: recipe, targetSize: PixelSize(width: 384, height: 128))
        request.region = .full
        request.comparison = recipe
        func gains(_ surface: IOSurfaceRef, _ size: PixelSize) -> [Float] {
            IOSurfaceLock(surface, .readOnly, nil)
            defer { IOSurfaceUnlock(surface, .readOnly, nil) }
            let offset = size.height / 2 * IOSurfaceGetBytesPerRow(surface)
            let row = (IOSurfaceGetBaseAddress(surface) + offset).assumingMemoryBound(to: Float16.self)
            return levels.indices.map { idx in
                let x = (2 * idx + 1) * size.width / 12
                return Float(row[x * 4 + 3])
            }
        }
        func check(_ frame: RenderedFrame, hdr: Bool) throws {
            let targets = try [
                (frame.surface, frame.size),
                (#require(frame.overview), frame.overviewSize),
                (#require(frame.comparison), frame.size),
                (#require(frame.comparisonOverview), frame.overviewSize),
            ]
            for (surface, size) in targets {
                let values = gains(surface, size)
                #expect(values.allSatisfy { (1 ... 4).contains($0) }, "\(values)")
                #expect(values[0] == 1)
                if hdr {
                    #expect(values[3] > 1 && values[4] > values[3] && values[5] > values[4], "\(values)")
                } else {
                    #expect(values.allSatisfy { $0 == 1 })
                }
            }
        }
        let base = try engine.renderFrame(request, session: session)
        try check(base, hdr: false)
        let rgb = pixels(base)
        request.includeHighlightGain = true
        let hdr = try engine.renderFrame(request, session: session)
        try check(hdr, hdr: true)
        #expect(pixels(hdr) == rgb)
        #expect(base.histogram == hdr.histogram)
        request.showClipping = true
        try check(engine.renderFrame(request, session: session), hdr: false)
        request.showClipping = false
        request.includeHighlightGain = false
        try check(engine.renderFrame(request, session: session), hdr: false)
    }

    @Test func `PQ full and reduced exports keep RAW highlight steps in absolute light`() throws {
        let levels: [Float] = [0.02, 0.10, 0.25, 0.48, 0.70, 0.94]
        let session = try detail.makeSession(.bayer, width: 384, height: 128, noiseScale: 0) { x, _ in
            levels[x / 64]
        }
        let engine = try RedlampEngine()
        var recipe = EditRecipe()
        recipe[.exposure] = 3
        var preview = RenderRequest(recipe: recipe, targetSize: PixelSize(width: 384, height: 128))
        preview.includeHighlightGain = true
        let surface = try engine.renderFrame(preview, session: session).surface
        let expected = (0 ..< 6).map { index -> Double in
            IOSurfaceLock(surface, .readOnly, nil)
            defer { IOSurfaceUnlock(surface, .readOnly, nil) }
            let row = (IOSurfaceGetBaseAddress(surface) + 64 * IOSurfaceGetBytesPerRow(surface))
                .assumingMemoryBound(to: Float16.self)
            let offset = (index * 64 + 32) * 4
            let y = 0.228975 * Double(row[offset]) + 0.691739 * Double(row[offset + 1]) + 0.079287 *
                Double(row[offset + 2])
            return 203 * y * Double(row[offset + 3])
        }
        func nits(_ code: UInt16) -> Double {
            let x = pow(Double(code) / 65535, 32 / 2523.0)
            return 10000 * pow(max(0, x - 3424 / 4096.0) / (2413 / 128.0 - 2392 / 128.0 * x), 16384 / 2610.0)
        }
        var request = StillRequest(recipe: recipe, bitsPerComponent: 16, purpose: .export)
        request.hdrPQ = true
        for width in [384, 192] {
            request.maxLongEdge = width
            let image = try engine.renderStillNow(request, session: session)
            #expect(image.colorSpace?.name == CGColorSpace.itur_2100_PQ)
            #expect(image.width == width)
            let data = try #require(image.dataProvider?.data)
            let bytes = try #require(CFDataGetBytePtr(data))
            let row = UnsafeRawPointer(bytes + image.height / 2 * image.bytesPerRow)
                .assumingMemoryBound(to: UInt16.self)
            var measured = [Double]()
            for i in levels.indices {
                let offset = (2 * i + 1) * width / 12 * 4
                let y = 0.2627 * nits(row[offset]) + 0.678 * nits(row[offset + 1]) + 0.0593 * nits(row[offset + 2])
                measured.append(y)
                #expect(abs(y - expected[i]) < 1.5)
            }
            #expect(measured[3] > 203 && measured[4] > measured[3] && measured[5] > measured[4])
            if let directory = ProcessInfo.processInfo.environment["REDLAMP_HDR_TEST_OUTPUT"] {
                let file = URL(fileURLWithPath: directory).appendingPathComponent("steps-\(width).png")
                let out = try #require(CGImageDestinationCreateWithURL(file as CFURL, "public.png" as CFString, 1, nil))
                CGImageDestinationAddImage(out, image, nil)
                #expect(CGImageDestinationFinalize(out))
            }
        }
        request.bitsPerComponent = 8
        #expect(throws: EngineError.self) { try engine.renderStillNow(request, session: session) }
    }

    private func pixels(_ frame: RenderedFrame) -> [SIMD3<Float>] {
        let surface = frame.surface
        IOSurfaceLock(surface, .readOnly, nil)
        defer { IOSurfaceUnlock(surface, .readOnly, nil) }
        let base = IOSurfaceGetBaseAddress(surface)
        let bytesPerRow = IOSurfaceGetBytesPerRow(surface)
        return (0 ..< frame.size.height).flatMap { y in
            let row = (base + y * bytesPerRow).assumingMemoryBound(to: Float16.self)
            return (0 ..< frame.size.width).map { x in
                SIMD3(Float(row[x * 4]), Float(row[x * 4 + 1]), Float(row[x * 4 + 2]))
            }
        }
    }
}
