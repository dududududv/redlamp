import AppKit
import IOSurface
import RedlampDocument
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

    static func grid(_ image: CGImage) throws -> [SIMD3<Float>] {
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

    static func grid(_ frame: RenderedFrame) throws -> [SIMD3<Float>] {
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
        region: ImageRect? = nil,
    ) async throws -> [SIMD3<Float>] {
        let engine = try engine(worker: true)
        engine.expect(recipe.rawRevision, for: url)
        _ = try await engine.open(url)
        if recipe.baseLook.isAdobeProfile {
            _ = await engine.cameraProfileLooks()
            check(engine.canRender(recipe.baseLook), "reference engine missing profile")
        }
        let edge = max(image.width, image.height)
        let request = RenderRequest(
            recipe: recipe,
            targetSize: PixelSize(width: edge, height: edge),
            region: region,
            generation: 1,
        )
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
            frame.size.width == image.width && frame.size.height == image.height && frame.region == (region ?? .full),
            "canvas and loupe sizes differ",
        )
        let canvas = try grid(frame)
        if verifiesEdits {
            let still = try await engine.renderStill(StillRequest(
                recipe: recipe,
                maxLongEdge: region == nil ? edge : nil,
                colorSpace: .displayP3,
                bitsPerComponent: 16,
                purpose: .export,
            ))
            let output = try exportGrid(still, region: region, matching: image)
            let loupe = try grid(image)
            let exportError = difference(output, canvas)
            let libraryError = difference(output, loupe)
            let screenError = difference(canvas, loupe)
            print(
                "compare16",
                url.lastPathComponent,
                region == nil ? "fit" : "native",
                image.width,
                image.height,
                "canvas-export",
                exportError,
                "library-export",
                libraryError,
                "library-canvas",
                screenError,
            )
            check([exportError, libraryError, screenError].allSatisfy { $0.isFinite && $0 < 3 }, "16-bit comparison")
        }
        return canvas
    }

    private static var verifiesEdits: Bool {
        ProcessInfo.processInfo.environment["REDLAMP_BENCH_EDITS"] == "1"
    }

    /// Read native 16-bit values, including the exact viewport of a full export.
    private static func exportGrid(
        _ image: CGImage,
        region: ImageRect?,
        matching reference: CGImage,
    ) throws -> [SIMD3<Float>] {
        guard image.colorSpace?.name == CGColorSpace.displayP3, image.bitsPerComponent == 16, image.bitsPerPixel == 64,
              image.bytesPerRow >= 8 * image.width, let data = image.dataProvider?.data,
              let ptr = CFDataGetBytePtr(data),
              CFDataGetLength(data) >= image.height * image.bytesPerRow
        else { throw EngineError.decodeFailed("export encoding") }
        let rect = region ?? .full
        let x0 = Int((rect.x * Double(image.width)).rounded())
        let y0 = Int((rect.y * Double(image.height)).rounded())
        let w = Int((rect.width * Double(image.width)).rounded())
        let h = Int((rect.height * Double(image.height)).rounded())
        guard w == reference.width, h == reference.height, x0 >= 0, y0 >= 0, x0 + w <= image.width,
              y0 + h <= image.height else { throw EngineError.decodeFailed("export geometry") }
        let linear = (0 ... 65535).map { i -> Float in let x = Float(i) / 65535; return x <= 0.04045 ? x / 12.92 : pow(
            (x + 0.055) / 1.055,
            2.4,
        ) }
        return withExtendedLifetime(data) {
            grid(w, h) { x, y in
                let p = UnsafeRawPointer(ptr + (y + y0) * image.bytesPerRow + (x + x0) * 8)
                    .assumingMemoryBound(to: UInt16.self)
                return SIMD3(linear[Int(p[0])], linear[Int(p[1])], linear[Int(p[2])])
            }
        }
    }

    static func difference(_ preview: [SIMD3<Float>], _ canvas: [SIMD3<Float>]) -> Float {
        zip(preview, canvas).reduce(Float.zero) { sum, pair in
            let d = pair.0 - pair.1
            return sum + abs(d.x) + abs(d.y) + abs(d.z)
        } / Float(preview.count * 3)
    }

    /// R007. Use the real snapshot action so the library must invalidate
    /// both fit and native pixels and read the saved edit on a later visit.
    private static func checkEdit(_ model: EditorModel, in window: NSWindow, url: URL, other: URL) async throws {
        func shown() -> LibraryPhotoFrames.Shown? {
            LibraryPhotoFrames.shown("library.loupe", in: window)
        }
        let initial = model.recipe
        var edit = initial
        if let name = ProcessInfo.processInfo.environment["REDLAMP_BENCH_PROFILE"] {
            let profiles = await model.engine.cameraProfileLooks()
            guard let selected = profiles.first(where: { $0.reference.name == name }),
                  model.engine.canRender(selected.reference)
            else { throw EngineError.decodeFailed("profile unavailable") }
            edit.baseLook = selected.reference.withAmount(100)
            print("profile", name, edit.processVersion)
        }
        edit[.exposure] = 0.65
        edit.orientation = ImageOrientation(quarterTurns: 1)
        edit.crop = CropRect(left: 0.08, top: 0.15, right: 0.77, bottom: 0.93)
        var layer = MaskLayer(
            name: "R007",
            components: [MaskComponent(shape: .linear(LinearMask(
                start: ImagePoint(x: 0.23, y: 0.5),
                end: ImagePoint(x: 0.48, y: 0.5),
            )))],
        )
        layer[.localExposure] = 1.5
        edit.masks = [layer]
        model.applySnapshot(Snapshot(name: "R007", recipe: edit))
        // The first edit pins the photo's base exposure, also on disk.
        edit.exposureAnchor = model.recipe.exposureAnchor
        check(model.recipe == edit && model.canUndo, "snapshot")
        model.undo()
        check(model.recipe == initial && model.canRedo, "undo")
        let before = model.debugFrameCount
        model.redo()
        check(model.recipe == edit, "redo")
        model.saveNow()
        try await wait("edited frame") { model.hasFrame && model.debugFrameCount > before && model.recipe == edit }
        guard let frame = model.frames.current, let info = model.info else { throw EngineError.noImageOpen }
        let canvas = try grid(frame)
        let expected = edit.borderedSize(imageSize: info.pixelSize)
        print("edited", url.lastPathComponent, expected, frame.size)
        model.showLibrary(.loupe)
        model.setLoupeZoom(.fit)
        try await wait("edited preview") {
            shown()?.filename == url.lastPathComponent && shown()?.ready == true && shown()?
                .showsEdit == true && shown()?.showsFullPhoto == false
        }
        guard let image = shown()?.contents else { throw EngineError.noImageOpen }
        let preview = try grid(image)
        if model.library.service != nil {
            guard let item = model.items.first(where: { $0.url == url }) else { throw EngineError.noImageOpen }
            check(model.editRenders.renders(item), "missing indexed edit")
            print("indexed edit", url.lastPathComponent)
        }
        let fitDiff = difference(preview, canvas)
        print("edited fit", url.lastPathComponent, image.width, image.height, fitDiff)
        check(fitDiff.isFinite && fitDiff < 3, "edit vs displayed canvas")
        _ = try await matchedCanvas(url, edit, image)
        model.setLoupeZoom(.actual)
        try await wait("edited detail") { shown()?.showsFullPhoto == true && shown()?.showsEdit == true }
        guard let detail = shown()?.contents, detail.width == expected.width,
              detail.height == expected.height else { throw EngineError.decodeFailed("detail geometry") }
        let side = 768, x = expected.width / 3 - side / 2, y = expected.height / 2 - side / 2
        let region = ImageRect(
            x: Double(x) / Double(expected.width),
            y: Double(y) / Double(expected.height),
            width: Double(side) / Double(expected.width),
            height: Double(side) / Double(expected.height),
        )
        guard let patch = detail.cropping(to: CGRect(x: x, y: y, width: side, height: side))
        else { throw EngineError.decodeFailed("patch") }
        _ = try await matchedCanvas(url, edit, patch, region: region)
        model.setLoupeZoom(.fit)
        for _ in 0 ..< 3 {
            model.select(other)
            try await Task.sleep(for: .milliseconds(60))
            model.select(url)
            try await Task.sleep(for: .milliseconds(15))
        }
        try await wait("revisited preview") {
            shown()?.filename == url.lastPathComponent && shown()?.showsEdit == true && shown()?
                .ready == true && shown()?.showsFullPhoto == false
        }
        try await Task.sleep(for: .milliseconds(800))
        guard let again = shown()?.contents,
              shown()?.filename == url.lastPathComponent else { throw EngineError.imageChanged }
        let drift = try difference(preview, grid(again))
        print("revisit", url.lastPathComponent, drift)
        check(drift < 3, "stale render")
        model.select(other)
        model.showModule(.develop)
        try await wait("other open") { model.info?.url == other && !model.isLoading && model.hasFrame }
        model.select(url)
        try await wait("reopen") { model.info?.url == url && !model.isLoading && model.hasFrame }
        check(model.recipe == edit && model.saveError == nil, "saved edit")
        guard let restored = model.frames.current else { throw EngineError.noImageOpen }
        let after = try difference(canvas, grid(restored))
        print("reopen", url.lastPathComponent, after)
        check(after < 3, "restored canvas")
        print("verified edit", url.lastPathComponent)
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
            if verifiesEdits, let other = urls.first(where: { $0 != url }) {
                try await checkEdit(model, in: window, url: url, other: other)
            }
            check(preview.contains { $0.max() > 5 } && canvas.contains { $0.max() > 5 }, "empty comparison")
        }
    }
}
