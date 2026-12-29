// B027 acceptance. Run only on the three B025 fixtures. No library or sidecar access.
import AppKit
import Foundation
import ImageIO
import RedlampEngineAPI
import RedlampServices

enum CheckError: Error {
    case fixture, pixels, cancelled, fallback, seam, grid
}

func now() -> Double {
    Double(DispatchTime.now().uptimeNanoseconds) / 1e6
}

struct Fixture {
    let raw: DecodedImage
    let root, model: URL
    let region: SensorRegion

    init(file: URL, root: URL, model: URL, viewing: Bool) throws {
        let raw = try ImageDecoder.decode(file)
        self.raw = raw
        self.root = root
        self.model = model
        let x, y: Int
        switch (raw.info.model, raw.info.iso) {
        case ("ILCE-7M5", 8000): (x, y) = (2420, 2380)
        case ("ILCE-7CR", 5000): (x, y) = (4050, 2240)
        case ("ILCE-6700", 6400): (x, y) = ((raw.width - 1280) / 4 * 2, (raw.height - 800) / 4 * 2)
        default:
            guard viewing else { throw CheckError.fixture }
            (x, y) = ((raw.width - 1280) / 2, (raw.height - 800) / 2)
        }
        region = SensorRegion(x ..< x + 1280, y ..< y + 800)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func save(_ image: CGImage, as name: String) throws {
        guard image.bytesPerRow == image.width * 8, let data = image.dataProvider?.data as Data?,
              let target = CGImageDestinationCreateWithURL(
                  root.appending(path: name + ".png") as CFURL,
                  "public.png" as CFString,
                  1,
                  nil,
              )
        else { throw CheckError.pixels }
        try data.write(to: root.appending(path: name + ".rgba16"))
        CGImageDestinationAddImage(target, image, nil)
        guard CGImageDestinationFinalize(target) else { throw CheckError.pixels }
    }

    var corner: SensorRegion {
        SensorRegion(raw.width - 1280 ..< raw.width, raw.height - 800 ..< raw.height)
    }

    func full(render: Bool) async throws {
        let session = DenoiseSession(raw: raw, modelURL: model)
        let grid = try MosaicGrid(raw)
        let start = now()
        let result = try await session.process(nil)
        if let error = result.fallback {
            throw error
        }
        let tiles = await session.inferences
        guard tiles == grid.columns.count * grid.rows.count else { throw CheckError.grid }
        print("full", raw.width, raw.height, tiles, now() - start, "ms")
        if render {
            let image = try await DenoiseSession.render(result, viewport: region)
            try save(image, as: "full")
            try await save(DenoiseSession.render(result, viewport: corner), as: "cornerFull")
        } else {
            try testSeams(grid, result.image)
        }
    }

    @MainActor func preview(start: Double) async throws {
        let session = DenoiseSession(raw: raw, modelURL: model)
        let ready = now()
        let first = try await session.preview(region)
        guard !first.fallback else { throw CheckError.fallback }
        let end = now()
        print("first", end - ready, "with_decode", end - start, "tiles", first.inferred)
        try save(first.image, as: "preview")
        let pan = SensorRegion(
            region.x.lowerBound + 96 ..< region.x.upperBound + 96,
            region.y.lowerBound - 64 ..< region.y.upperBound - 64,
        )
        let next = now()
        let moved = try await session.preview(pan)
        guard !moved.fallback, moved.reusedRenderer || moved.reused > 0 else { throw CheckError.pixels }
        print("pan", now() - next, "tiles", moved.inferred, "reused", moved.reused, "renderer", moved.reusedRenderer)
        try save(moved.image, as: "pan")
        let back = try await session.preview(region)
        guard !back.fallback, back.image.dataProvider?.data as Data? == first.image.dataProvider?.data as Data?
        else { throw CheckError.pixels }
        let jumpStart = now()
        let last = try await session.preview(corner)
        guard !last.fallback, last.inferred > 0 else { throw CheckError.pixels }
        print("jump", now() - jumpStart, "tiles", last.inferred)
        try save(last.image, as: "corner")
        await session.reset()
        let missing = DenoiseSession(raw: raw, modelURL: root.appending(path: "absent.mlmodelc"))
        let fallback = try await missing.preview(region)
        guard fallback.fallback else { throw CheckError.fallback }
        try save(fallback.image, as: "fallback")
    }

    var center: CGPoint {
        CGPoint(x: region.x.lowerBound + 640, y: region.y.lowerBound + 400)
    }

    @MainActor func canvasTest() async throws {
        let canvas = PreviewCanvas(
            session: DenoiseSession(raw: raw, modelURL: model),
            raw: raw,
            center: center,
            frame: NSRect(x: 0, y: 0, width: 1280, height: 800),
        )
        canvas.refresh()
        await canvas.queue.wait()
        guard canvas.visible?.viewport == region else { throw CheckError.pixels }
        /// Exercise NSView drawing off screen, including its translated placeholder before
        /// a newer crop arrives. Check rows of actual pixels rather than just the origin.
        func snapshot() throws -> Data {
            guard let space = CGColorSpace(name: CGColorSpace.displayP3),
                  let context = CGContext(
                      data: nil,
                      width: 1280,
                      height: 800,
                      bitsPerComponent: 8,
                      bytesPerRow: 5120,
                      space: space,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
                  )
            else { throw CheckError.pixels }
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            canvas.draw(canvas.bounds)
            guard let data = context.data else { throw CheckError.pixels }
            return Data(bytes: data, count: 5120 * 800)
        }
        let before = try snapshot()
        func mouse(_ type: NSEvent.EventType, _ x: Int, _ y: Int) throws -> NSEvent {
            guard let event = NSEvent.mouseEvent(
                with: type,
                location: CGPoint(x: x, y: y),
                modifierFlags: [],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 1,
            ) else { throw CheckError.fixture }
            return event
        }
        try canvas.mouseDown(with: mouse(.leftMouseDown, 200, 200))
        for i in 1 ... 32 {
            try canvas.mouseDragged(with: mouse(.leftMouseDragged, 200 - i * 3, 200 - i * 2))
        }
        try canvas.mouseUp(with: mouse(.leftMouseUp, 104, 136))
        let moving = try snapshot()
        guard before != moving else { throw CheckError.pixels }
        for y in 0 ..< 736 {
            let from = y * 5120 + 96 * 4
            let to = (y + 64) * 5120
            guard before[from ..< from + 1184 * 4] == moving[to ..< to + 1184 * 4] else { throw CheckError.pixels }
        }
        await canvas.queue.wait()
        guard let moved = canvas.visible, canvas.updates == 2, !moved.fallback,
              moved.viewport.x.lowerBound == region.x.lowerBound + 96,
              moved.viewport.y.lowerBound == region.y.lowerBound - 64 else { throw CheckError.cancelled }
        try save(moved.image, as: "canvas")
        canvas.move(dx: 100_000, dy: -100_000)
        canvas.queue.cancel()
        await canvas.queue.wait()
        guard canvas.requested?.x.lowerBound == 0, canvas.requested?.y.lowerBound == 0,
              canvas.updates == 2 else { throw CheckError.cancelled }
    }

    @MainActor func drag() async throws {
        let session = DenoiseSession(raw: raw, modelURL: model)
        let queue = PreviewQueue(session: session)
        let (stream, events) = AsyncStream<TileKey>.makeStream()
        queue.progress = { key in events.yield(key) }
        var published = [SensorRegion]()
        queue.display = { result in
            if case let .success(frame) = result, !frame.fallback {
                published.append(frame.viewport)
            }
            events.finish()
        }
        queue.request(SensorRegion(0 ..< raw.width, 0 ..< raw.height))
        var it = stream.makeAsyncIterator()
        guard await it.next() != nil else { throw CheckError.cancelled }
        let start = now()
        for i in (0 ..< 40).reversed() {
            queue.request(SensorRegion(region.x.lowerBound + i ..< region.x.upperBound + i, region.y))
        }
        await queue.wait()
        let count = await session.inferences
        print("drag", queue.cancelled, "published", published.count, "tiles", count, "ms", now() - start)
        guard published == [region], queue.cancelled == 1, count < 20 else { throw CheckError.cancelled }
    }
}

@main enum Run {
    static func main() async {
        do {
            let start = now()
            let args = CommandLine.arguments
            guard args.count == 5 else { throw CheckError.fixture }
            let sample = try Fixture(
                file: URL(fileURLWithPath: args[4]),
                root: URL(fileURLWithPath: args[2]),
                model: URL(fileURLWithPath: args[3]),
                viewing: args[1] == "view",
            )
            switch args[1] {
            case "view": PreviewCanvas.show(raw: sample.raw, model: sample.model, center: sample.center)
            case "canvas": try await sample.canvasTest()
            case "standalone": try sample.standaloneSeams()
            case "full": try await sample.full(render: false)
            case "reference": try await sample.full(render: true)
            case "preview": try await sample.preview(start: start)
            case "drag": try await sample.drag()
            default: throw CheckError.fixture
            }
            print("PASS")
        } catch {
            print("FAIL", error)
            exit(1)
        }
    }
}
