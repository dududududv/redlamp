// R001. One local RAW, one fresh engine. The caller owns a new, private output folder.
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import IOSurface
import RedlampDocument
import RedlampEngine
import RedlampEngineAPI
import RedlampLibrary
import RedlampServices

enum Failure: Error {
    case input, thumbnail, frame, timeout, memory, pixels
}

guard CommandLine.arguments.count == 3 else {
    print("usage: probe <input.ARW> <new-directory>")
    exit(2)
}

let source = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
let directory = URL(fileURLWithPath: CommandLine.arguments[2]).standardizedFileURL
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
let edge = PhotoStore.Tier.preview.pixelSize
let view = PixelSize(width: edge, height: edge)
let p3 = CGColorSpace(name: CGColorSpace.displayP3)!

func mark(_ stage: String, _ start: ContinuousClock.Instant, _ width: Int = 0, _ height: Int = 0) throws {
    let elapsed = (ContinuousClock.now - start).components
    let ms = Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15
    var usage = rusage_info_v4()
    let status = withUnsafeMutablePointer(to: &usage) {
        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
            proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
        }
    }
    guard status == 0 else { throw Failure.memory }
    print(stage, ms, width, height, usage.ri_phys_footprint, usage.ri_lifetime_max_phys_footprint, separator: "\t")
}

/// Canonical P3 staging for comparisons only. Never include row padding or an unused alpha byte.
func capture(_ image: CGImage, _ name: String) throws {
    let width = image.width, height = image.height
    guard let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: p3,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue,
    ), let bytes = context.data else { throw Failure.pixels }
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    try Data(bytesNoCopy: bytes, count: width * height * 4, deallocator: .none)
        .write(to: directory.appending(path: name + ".rgba"))
    withExtendedLifetime(context) {}
}

/// Exercise the actual tier codec without writing into the user's catalog.
func storeRoundTrip(_ image: CGImage, tier: PhotoStore.Tier, name: String) throws {
    let start = ContinuousClock.now
    guard let data = StoreImageEncoder().encode(image, for: tier),
          let decoded = StoreImageEncoder.decode(data) else { throw Failure.pixels }
    try mark(name, start, decoded.width, decoded.height)
    try capture(decoded, name)
}

func capture(_ frame: RenderedFrame, _ name: String) throws {
    let surface = frame.surface
    let width = frame.size.width, height = frame.size.height
    guard IOSurfaceGetBytesPerElement(surface) == 8, IOSurfaceGetWidth(surface) >= width,
          IOSurfaceGetHeight(surface) >= height,
          IOSurfaceLock(surface, .readOnly, nil) == 0 else { throw Failure.pixels }
    defer { IOSurfaceUnlock(surface, .readOnly, nil) }
    var data = Data(capacity: width * height * 8)
    for y in 0 ..< height {
        let row = IOSurfaceGetBaseAddress(surface) + y * IOSurfaceGetBytesPerRow(surface)
        data.append(row.assumingMemoryBound(to: UInt8.self), count: width * 8)
    }
    try data.write(to: directory.appending(path: name + ".half"))
}

func interactive(_ engine: RedlampEngine, _ request: RenderRequest, _ name: String) async throws {
    let stream = engine.frames()
    let start = ContinuousClock.now
    engine.render(request)
    let frame = try await withThrowingTaskGroup(of: RenderedFrame.self) { group in
        group.addTask {
            for await frame in stream where frame.generation == request.generation {
                return frame
            }
            throw Failure.frame
        }
        group.addTask {
            try await Task.sleep(for: .seconds(30))
            throw Failure.timeout
        }
        defer { group.cancelAll() }
        return try await group.next()!
    }
    try mark(name, start, frame.size.width, frame.size.height)
    guard frame.region == (request.region ?? .full) else { throw Failure.frame }
    try capture(frame, name)
}

func gallery(_ engine: RedlampEngine, _ recipe: EditRecipe, _ name: String) async throws {
    var request = StillRequest(recipe: recipe, maxLongEdge: view.width, colorSpace: .displayP3, purpose: .preview)
    request.source = source
    let start = ContinuousClock.now
    let image = try await engine.renderStill(request)
    try mark(name, start, image.width, image.height)
    try capture(image, name)
    try storeRoundTrip(image, tier: .preview, name: name + "Cache")
}

func export(_ engine: RedlampEngine, _ recipe: EditRecipe, _ size: PixelSize) async throws {
    var settings = ExportSettings()
    settings.format = .tiff
    settings.tiffCompression = .none
    settings.bitDepth = 16
    settings.metadata = .none
    let request = settings.stillRequest(recipe: recipe, source: source, size: size)
    let start = ContinuousClock.now
    let image = try await engine.renderStill(request)
    try mark("export", start, image.width, image.height)
    guard image.width == size.width, image.height == size.height, image.bitsPerComponent == 16,
          image.colorSpace?.name == CGColorSpace.sRGB else { throw Failure.pixels }
    let write = ContinuousClock.now
    try autoreleasepool {
        try ImageExporter.write(
            image,
            to: directory.appending(path: "result.tif"),
            settings: settings,
            source: source,
            reading: engine.files,
        )
    }
    try mark("write", write, image.width, image.height)
}

func run() async throws {
    let start = ContinuousClock.now
    let engine = try RedlampEngine(decoder: InProcessDecoder(), lensProfiles: .user, cameraProfiles: .user)
    try mark("init", start)
    for (name, tier) in [("grid", PhotoStore.Tier.grid), ("library", .preview)] {
        try autoreleasepool {
            let sent = ContinuousClock.now
            guard let image = engine.decodeThumbnail(for: source, maxPixelSize: tier.pixelSize)
            else { throw Failure.thumbnail }
            try mark(name, sent, image.width, image.height)
            try capture(image, name)
            try storeRoundTrip(image, tier: tier, name: name + "Cache")
        }
    }
    let open = ContinuousClock.now
    // R001/B096 recorded process 24. Reproduce those edits even after a new process ships.
    var recipe = EditRecipe()
    recipe.processVersion = 24
    engine.expect(recipe.rawRevision, for: source)
    let info = try await engine.open(source)
    let size = info.pixelSize
    try mark("open", open, size.width, size.height)
    guard info.isRaw, let model = info.model else { throw Failure.input }
    print("info", model, recipe.processVersion, recipe.rawRevision.rawValue, separator: "\t")
    if let wb = info.asShotWhiteBalance, recipe.whiteBalanceMode == .asShot {
        recipe[.temperature] = wb.temperature
        recipe[.tint] = wb.tint
    }
    try await interactive(engine, RenderRequest(recipe: recipe, targetSize: view, generation: 1), "fit")
    let w = 1024 / Double(size.width), h = 1024 / Double(size.height)
    let region = ImageRect(x: (1 - w) / 2, y: (1 - h) / 2, width: w, height: h)
    try await interactive(engine, RenderRequest(
        recipe: recipe,
        targetSize: PixelSize(width: 1024, height: 1024),
        region: region,
        generation: 2,
    ), "detail")
    var edit = recipe
    edit[.exposure] = 0.5
    try await interactive(engine, RenderRequest(recipe: edit, targetSize: view, generation: 3), "edited")
    try await gallery(engine, edit, "editedPreview")
    try await gallery(engine, recipe, "defaultPreview")
    try await export(engine, recipe, size)
    let release = ContinuousClock.now
    await engine.releaseResources()
    try await Task.sleep(for: .seconds(2))
    try mark("released", release)
    try autoreleasepool {
        let sent = ContinuousClock.now
        guard let image = Thumbnails.cameraPreview(of: source, maxPixelSize: view.width)
        else { throw Failure.thumbnail }
        try mark("camera", sent, image.width, image.height)
        try capture(image, "camera")
        // Use the same orientation-aware header size as PhotoDetails for an unindexed photo.
        guard let file = CGImageSourceCreateWithURL(
            source as CFURL,
            [kCGImageSourceShouldCache: false] as CFDictionary,
        ),
            let props = CGImageSourceCopyPropertiesAtIndex(file, 0, nil) as? [CFString: Any],
            var width = props[kCGImagePropertyPixelWidth] as? Int,
            var height = props[kCGImagePropertyPixelHeight] as? Int else { throw Failure.input }
        if (5 ... 8).contains(props[kCGImagePropertyOrientation] as? Int ?? 1) {
            swap(&width, &height)
        }
        print("header", width, height, separator: "\t")
        let full = ContinuousClock.now
        guard let large = engine.decodeThumbnail(for: source, maxPixelSize: max(width, height))
        else { throw Failure.thumbnail }
        try mark("fullThumbnail", full, large.width, large.height)
    }
}

setbuf(stdout, nil)
do {
    try await run()
} catch {
    print("failed", error)
    exit(1)
}
