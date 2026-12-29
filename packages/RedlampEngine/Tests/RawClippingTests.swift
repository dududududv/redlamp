import Foundation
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
