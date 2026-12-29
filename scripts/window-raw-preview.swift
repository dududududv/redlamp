import AppKit
import IOSurface
import RedlampEngineAPI
@_spi(Harness) import RedlampUI

extension WindowMemoryBench {
    /// Compare the actual displayed loupe image and the active Develop surface in
    /// linear Display P3. As in R001, sample 100 pixels per normalised region.
    private static func grid(_ width: Int, _ height: Int, read: (Int, Int) -> SIMD3<Float>) -> [SIMD3<Float>] {
        var cells = [SIMD3<Float>](repeating: .zero, count: 96 * 64)
        for j in 0 ..< 640 {
            for i in 0 ..< 960 {
                let sample = read((2 * i + 1) * width / 1920, (2 * j + 1) * height / 1280)
                cells[(j / 10) * 96 + i / 10] += sample * 2.55
            }
        }
        return cells
    }

    private static func grid(_ image: CGImage) throws -> [SIMD3<Float>] {
        let width = image.width, height = image.height
        guard let p3 = CGColorSpace(name: CGColorSpace.displayP3),
              let bitmap = CGContext(
                  data: nil,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: width * 4,
                  space: p3,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                      | CGBitmapInfo.byteOrder32Big.rawValue,
              ),
              let data = bitmap.data else { throw EngineError.decodeFailed("P3 readback") }
        bitmap.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let linear = (0 ... 255).map { index -> Float in
            let v = Float(index) / 255
            return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        defer { withExtendedLifetime(bitmap) {} }
        return grid(width, height) { x, y in
            let p = data.assumingMemoryBound(to: UInt8.self) + (y * width + x) * 4
            return SIMD3(linear[Int(p[0])], linear[Int(p[1])], linear[Int(p[2])])
        }
    }

    private static func grid(_ frame: RenderedFrame) throws -> [SIMD3<Float>] {
        let surface = frame.surface
        guard IOSurfaceGetBytesPerElement(surface) == 8,
              frame.size.width <= IOSurfaceGetWidth(surface), frame.size.height <= IOSurfaceGetHeight(surface),
              IOSurfaceLock(surface, .readOnly, nil) == 0 else { throw EngineError.decodeFailed("surface") }
        defer { IOSurfaceUnlock(surface, .readOnly, nil) }
        let base = IOSurfaceGetBaseAddress(surface), stride = IOSurfaceGetBytesPerRow(surface)
        return grid(frame.size.width, frame.size.height) { x, y in
            let p = (base + y * stride + x * 8).assumingMemoryBound(to: Float16.self)
            return SIMD3(Float(p[0]), Float(p[1]), Float(p[2]))
        }
    }

    /// A separate stream cannot replace the active editor's frame consumer.
    private static func matchedCanvas(
        _ url: URL,
        _ recipe: EditRecipe,
        _ image: CGImage,
    ) async throws -> [SIMD3<Float>] {
        let engine = try engine(worker: true)
        engine.expect(recipe.rawRevision, for: url)
        _ = try await engine.open(url)
        let edge = max(image.width, image.height)
        let request = RenderRequest(recipe: recipe, targetSize: PixelSize(width: edge, height: edge), generation: 1)
        let stream = engine.frames()
        engine.render(request)
        let frame = try await withThrowingTaskGroup(of: RenderedFrame.self) { group in
            group.addTask {
                for await frame in stream where frame.generation == request.generation {
                    return frame
                }
                throw EngineError.decodeFailed("no frame")
            }
            group.addTask {
                try await Task.sleep(for: .seconds(30))
                throw EngineError.decodeFailed("timeout")
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
        check(
            frame.size.width == image.width && frame.size.height == image.height && frame.region == .full,
            "canvas and loupe sizes differ",
        )
        return try grid(frame)
    }

    private static func difference(_ preview: [SIMD3<Float>], _ canvas: [SIMD3<Float>]) -> Float {
        zip(preview, canvas).reduce(Float.zero) { sum, pair in
            let d = pair.0 - pair.1
            return sum + abs(d.x) + abs(d.y) + abs(d.z)
        } / Float(preview.count * 3)
    }

    static func rawPreviews(_ model: EditorModel, in window: NSWindow, urls: [URL]) async throws {
        func shown() -> LibraryPhotoFrames.Shown? {
            LibraryPhotoFrames.shown("library.loupe", in: window)
        }
        func now() -> Double {
            ProcessInfo.processInfo.systemUptime * 1000
        }
        check(urls.allSatisfy { SupportedFormats.isRaw($0) }, "RAW inputs only")
        for url in urls {
            model.showLibrary(.grid)
            model.select(url)
            let started = now()
            model.showLibrary(.loupe)
            model.setLoupeZoom(.fit)
            try await wait("placeholder") {
                shown()?.filename == url.lastPathComponent && shown()?.contents != nil
            }
            let first = now() - started
            let placeholder = shown()?.showsRawPreview == false
            try await wait("sensor preview") {
                shown()?.filename == url.lastPathComponent && shown()?.showsRawPreview == true
            }
            let rendered = now() - started
            guard let fit = shown(), let image = fit.contents, let sensor = fit.pixelSize else {
                throw EngineError.decodeFailed("missing preview")
            }
            check(!fit.showsFullPhoto && max(image.width, image.height) == PhotoPreviews.pixelSize, "fit dimensions")
            let preview = try grid(image)
            let zoom = now()
            model.setLoupeZoom(.actual)
            try await wait("sensor detail") { shown()?.showsFullPhoto == true }
            let detail = now() - zoom
            check(shown()?.image == sensor && shown()?.filename == url.lastPathComponent, "sensor crop")
            model.setLoupeZoom(.fit)
            try await wait("restored fit") { shown()?.showsRawPreview == true && shown()?.showsFullPhoto == false }
            check(shown()?.image == fit.image, "fit after zoom")
            let frameCount = model.debugFrameCount
            model.showModule(.develop)
            try await wait("matching canvas") {
                model.info?.url == url && model.hasFrame && !model.isLoading && model.debugFrameCount > frameCount
            }
            guard let frame = model.frames.current else { throw EngineError.decodeFailed("missing canvas") }
            let canvas = try grid(frame)
            let reference = try await matchedCanvas(url, model.recipe, image)
            let equalSize = difference(preview, reference)
            let actual = difference(preview, canvas)
            print("same-size", url.lastPathComponent, "mae", equalSize)
            check(equalSize.isFinite && equalSize < 3, "matched canvas mismatch")
            print(
                "rawpreview",
                url.lastPathComponent,
                "placeholder",
                placeholder,
                "first_ms",
                first,
                "rendered_ms",
                rendered,
                "detail_ms",
                detail,
                "fit",
                image.width,
                image.height,
                "sensor",
                sensor,
                "canvas",
                frame.size,
                "mae",
                actual,
            )
            check(actual.isFinite && actual < 3, "loupe and canvas mismatch")
            check(preview.contains { $0.max() > 5 } && canvas.contains { $0.max() > 5 }, "empty comparison")
        }
    }
}
