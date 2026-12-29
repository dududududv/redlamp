// B012. Keep all capture and rendered pixel digests in the private run directory.
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import IOSurface
import RedlampEngine
import RedlampEngineAPI
import RedlampServices

enum Failure: Error {
    case input, missing(String), preview, export, stale, flat
}

let edge = 1200
let target = PixelSize(width: edge, height: edge)
let linear: [Double] = (0 ... 65535).map {
    let x = Double($0) / 65535
    return x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
}

func digest(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

/// Use a common linear Display P3 grid. Integrate small areas to limit differences
/// from the interactive mip and the full-resolution export's downsampling filter.
struct Sample {
    let grid: [Double]
    let hash: String

    init(width: Int, height: Int, bytes: Data, preview: Bool, side: Int = 40, undoTurn: Bool = false) throws {
        guard width > 0, height > 0, bytes.count == width * height * 8 else { throw Failure.input }
        let cols = ((undoTurn ? height : width) + side - 1) / side
        let rows = ((undoTurn ? width : height) + side - 1) / side
        var counts = [Int](repeating: 0, count: rows * cols)
        var values = [Double](repeating: 0, count: cols * rows * 3)
        try bytes.withUnsafeBytes { raw in
            let words = raw.bindMemory(to: UInt16.self)
            for y in 0 ..< height {
                for x in 0 ..< width {
                    let col = undoTurn ? y : x
                    let row = undoTurn ? width - 1 - x : y
                    let cell = 3 * ((row / side) * cols + col / side)
                    counts[cell / 3] += 1
                    let offset = 4 * (y * width + x)
                    for c in 0 ..< 3 {
                        let word = words[offset + c]
                        let value = preview ? Double(Float16(bitPattern: word)) : linear[Int(word)]
                        guard value.isFinite else { throw Failure.flat }
                        values[cell + c] += value
                    }
                }
            }
        }
        grid = values.indices.map { values[$0] * 255 / Double(counts[$0 / 3]) }
        guard grid.max()! - grid.min()! > 1 else { throw Failure.flat }
        hash = digest(bytes)
    }

    init(frame: RenderedFrame, side: Int = 40, undoTurn: Bool = false) throws {
        let surface = frame.surface
        guard IOSurfaceLock(surface, .readOnly, nil) == 0 else { throw Failure.preview }
        defer { IOSurfaceUnlock(surface, .readOnly, nil) }
        // SurfacePool rounds capacity up. Only the rendered rectangle holds this frame.
        guard IOSurfaceGetWidth(surface) >= frame.size.width, IOSurfaceGetHeight(surface) >= frame.size.height,
              IOSurfaceGetBytesPerElement(surface) == 8 else { throw Failure.preview }
        let stride = IOSurfaceGetBytesPerRow(surface)
        var data = Data(capacity: frame.size.width * frame.size.height * 8)
        let width = frame.size.width
        for y in 0 ..< frame.size.height {
            let row = (IOSurfaceGetBaseAddress(surface) + y * stride).assumingMemoryBound(to: UInt8.self)
            data.append(row, count: width * 8)
        }
        try self.init(
            width: width,
            height: frame.size.height,
            bytes: data,
            preview: true,
            side: side,
            undoTurn: undoTurn,
        )
    }

    init(image: CGImage, undoTurn: Bool = false) throws {
        guard image.colorSpace?.name == CGColorSpace.displayP3, image.bitsPerComponent == 16,
              image.bitsPerPixel == 64, image.bytesPerRow == image.width * 8,
              let data = image.dataProvider?.data else { throw Failure.export }
        try self.init(width: image.width, height: image.height, bytes: data as Data, preview: false, undoTurn: undoTurn)
    }
}

struct Pair {
    let preview: Sample
    let export: Sample

    func matches(_ other: Pair) -> Bool {
        preview.hash == other.preview.hash && export.hash == other.export.hash
    }

    var error: Double {
        zip(preview.grid, export.grid).map { abs($0 - $1) }.reduce(0, +) / Double(export.grid.count)
    }

    func change(from base: Pair) throws -> (Double, Double) {
        var dot = 0.0, shown = 0.0, saved = 0.0
        for i in preview.grid.indices {
            let a = preview.grid[i] - base.preview.grid[i]
            let b = export.grid[i] - base.export.grid[i]
            dot += a * b
            shown += a * a
            saved += b * b
        }
        guard min(shown, saved) > 0 else { throw Failure.flat }
        return (dot / sqrt(shown * saved), sqrt(shown / saved))
    }
}

func nextFrame(_ engine: RedlampEngine, _ request: RenderRequest) async throws -> RenderedFrame {
    // A failed interactive request does not yield a frame.
    let stream = engine.frames()
    engine.render(request)
    return try await withThrowingTaskGroup(of: RenderedFrame.self) { group in
        group.addTask {
            for await frame in stream where frame.generation == request.generation {
                return frame
            }
            throw Failure.stale
        }
        group.addTask {
            try await Task.sleep(for: .seconds(30))
            throw Failure.preview
        }
        defer { group.cancelAll() }
        return try await group.next()!
    }
}

func render(
    _ engine: RedlampEngine,
    recipe: EditRecipe,
    size: PixelSize,
    generation: UInt64,
    undoTurn: Bool = false,
) async throws -> Pair {
    let frame = try await nextFrame(engine, RenderRequest(recipe: recipe, targetSize: target, generation: generation))
    guard frame.size == size else { throw Failure.preview }
    let preview = try Sample(frame: frame, undoTurn: undoTurn)
    let image = try await engine.renderStill(StillRequest(
        recipe: recipe, maxLongEdge: edge, colorSpace: .displayP3, bitsPerComponent: 16, purpose: .export,
    ))
    guard image.width == size.width, image.height == size.height else { throw Failure.export }
    return try Pair(preview: preview, export: Sample(image: image, undoTurn: undoTurn))
}

func check(_ url: URL, index: Int) async throws -> Bool {
    let model = ["ILCE-6700", "ILCE-6700", "DC-S5M2X", "ILCE-7M5", "ILCE-7CR"][index]
    let sony = model != "DC-S5M2X"
    let engine = try RedlampEngine(decoder: InProcessDecoder(), cameraProfiles: .user)
    let offline = try RedlampEngine(decoder: InProcessDecoder())
    let info = try await engine.open(url)
    guard info.isRaw, info.model == model, info.pixelSize.width > info.pixelSize.height,
          url.pathExtension.uppercased() == (sony ? "ARW" : "RW2") else { throw Failure.input }
    // Reject reduced-resolution ARWs in the full-frame stress cases.
    if model == "ILCE-7CR", info.pixelSize.width * info.pixelSize.height < 60_000_000 {
        throw Failure.input
    }
    if model == "ILCE-7M5", info.pixelSize.width * info.pixelSize.height < 32_000_000 {
        throw Failure.input
    }
    _ = try await offline.open(url)
    let looks = await engine.cameraProfileLooks()
    func profile(_ name: String, _ group: CameraProfileLook.Group) throws -> BaseLookReference {
        guard let look = looks.first(where: { $0.group == group && $0.reference.name == name }),
              engine.canRender(look.reference), !offline.canRender(look.reference),
              look.reference.adobeStandIn == .color else { throw Failure.missing(name) }
        return look.reference
    }
    let color = BuiltInBaseLook.color.reference
    // Adobe Standard is a distinct Adobe Raw look. Never borrow another camera's calibration.
    var profiles = try [
        color,
        profile("Adobe Color", .adobeRaw),
        model == "ILCE-7M5"
            ? profile("Adobe Standard", .adobeRaw)
            : profile(sony ? "Camera ST" : "Camera Standard", .cameraMatching),
    ]
    if model == "ILCE-7M5" {
        try profiles.append(profile("Camera ST", .cameraMatching))
    }
    let rotated = index == 1
    let rawSize = info.pixelSize
    let oriented = rotated ? PixelSize(width: rawSize.height, height: rawSize.width) : rawSize
    let size = oriented.fitted(within: target)
    let source = try digest(Data(contentsOf: url, options: .mappedIfSafe))
    var ok = true
    var generation: UInt64 = 0
    // Pin the edits on both sides of the Sony and Panasonic tone changes.
    let versions = Set([sony ? 21 : 23, 24, EditRecipe.currentProcessVersion])
    for version in versions.sorted() {
        var base: Pair?
        for look in profiles {
            var edit = EditRecipe()
            edit.processVersion = version
            edit.baseLook = look
            edit.orientation = ImageOrientation(quarterTurns: rotated ? 1 : 0)
            let saved = try JSONEncoder().encode(edit)
            let recipe = try JSONDecoder().decode(EditRecipe.self, from: saved)
            guard recipe == edit else { throw Failure.stale }
            generation += 1
            let current = try await render(engine, recipe: recipe, size: size, generation: generation)
            let fallback = try await render(offline, recipe: recipe, size: size, generation: generation)
            let delta = try base.map { try current.change(from: $0) }
            let matches = fallback.matches(base ?? current)
            let agrees = delta.map { $0.0 > 0.85 && (0.8 ... 1.25).contains($0.1) } ?? true
            let pass = current.error < 3 && matches && agrees
            let fields = [
                String(index + 1),
                model,
                String(version),
                look == color ? "default" : look.name,
                String(format: "%.4f", current.error),
                delta.map { String(format: "%.4f", $0.0) } ?? "-",
                delta.map { String(format: "%.4f", $0.1) } ?? "-",
                String(matches),
                pass ? "pass" : "FAIL",
                source,
                current.preview.hash,
                current.export.hash,
            ]
            print(fields.joined(separator: "\t"))
            if !pass {
                ok = false
            }
            if base == nil {
                base = current
            }
        }
    }
    return ok
}

/// Run in a fresh process per photo. The CLI's full-frame stress test deliberately
/// allocates full-sized surfaces. This path measures the visible region used when editing.
func viewport(_ url: URL) async throws {
    func memory(_ phase: String) throws {
        var usage = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
            }
        }
        guard status == 0 else { throw Failure.input }
        print(
            phase,
            "current_MiB",
            usage.ri_phys_footprint >> 20,
            "peak_MiB",
            usage.ri_lifetime_max_phys_footprint >> 20,
        )
    }
    func ms(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) * 1000 + Double(parts.attoseconds) / 1e15
    }
    let engine = try RedlampEngine(decoder: InProcessDecoder(), cameraProfiles: .user)
    let clock = ContinuousClock()
    let start = clock.now
    let info = try await engine.open(url)
    let size = info.pixelSize
    let view = PixelSize(width: 2560, height: 1600)
    guard info.isRaw, size.width >= view.width, size.height >= view.height else { throw Failure.input }
    print("size", size.width, size.height, "open_ms", ms(clock.now - start))
    try memory("open")
    var edit = EditRecipe()
    edit[.contrast] = 15
    edit[.shadows] = 30
    edit[.vibrance] = 20
    let w = Double(view.width) / Double(size.width)
    let h = Double(view.height) / Double(size.height)
    var generation: UInt64 = 0
    for phase in ["fit", "detail", "pan"] {
        var times: [Double] = []
        for n in 0 ..< 23 {
            let x = phase == "pan" ? Double(n) / 22 : 0.5
            let region = phase == "fit" ? nil : ImageRect(x: (1 - w) * x, y: (1 - h) / 2, width: w, height: h)
            if phase != "pan" {
                edit[.exposure] = Double(n) * 0.01
            }
            generation += 1
            let request = RenderRequest(recipe: edit, targetSize: view, region: region, generation: generation)
            let sent = clock.now
            let frame = try await nextFrame(engine, request)
            let elapsed = ms(clock.now - sent)
            guard frame.size == (region == nil ? size.fitted(within: view) : view),
                  frame.region == (region ?? .full) else { throw Failure.preview }
            if n == 0 {
                print(phase, "first_ms", elapsed)
            }
            if n >= 3 {
                times.append(elapsed)
            }
        }
        times.sort()
        print(phase, "median_ms", (times[9] + times[10]) / 2, "p95_ms", times[18])
        try memory(phase)
        if phase == "pan" {
            // Wait out the engine's idle timers while the photo remains open.
            try await Task.sleep(for: .seconds(30))
            try memory("idle30")
        }
    }
    /// Keep the returned full-size CGImage out of the cleanup measurement.
    func exportOnce() async throws {
        let exportStart = clock.now
        let image = try await engine.renderStill(StillRequest(
            recipe: edit, colorSpace: .displayP3, bitsPerComponent: 16, purpose: .export,
        ))
        guard image.width == size.width, image.height == size.height, image.bitsPerComponent == 16 else {
            throw Failure.export
        }
        print("export16_ms", ms(clock.now - exportStart))
        try withExtendedLifetime(image) { try memory("export16") }
    }
    try await exportOnce()
    await engine.releaseResources()
    try await Task.sleep(for: .seconds(2))
    try memory("released2")
    // EditorModel.enteredLibrary reclaims free allocator pages two seconds after
    // parking the edit. Record both sides so allocator slack is visible.
    malloc_zone_pressure_relief(nil, 0)
    try memory("afterRelief")
    try await Task.sleep(for: .seconds(28))
    try memory("released30")
    withExtendedLifetime(engine) {}
}

/// Sharpening can disappear at fit. Compare the exact pixels of a native
/// region against the same rectangle of a full 16-bit export instead.
func nativeDetail(
    _ engine: RedlampEngine,
    recipe: EditRecipe,
    size: PixelSize,
    generation: UInt64,
    focus: CGPoint = CGPoint(x: 0.5, y: 0.5),
    save: ((CGImage) throws -> Void)? = nil,
) async throws -> Pair {
    let side = 512
    guard min(size.width, size.height) >= side else { throw Failure.input }
    let x = max(0, min(size.width - side, Int(Double(size.width) * focus.x) - side / 2))
    let y = max(0, min(size.height - side, Int(Double(size.height) * focus.y) - side / 2))
    let w = Double(size.width), h = Double(size.height)
    let region = ImageRect(x: Double(x) / w, y: Double(y) / h, width: Double(side) / w, height: Double(side) / h)
    let view = PixelSize(width: side, height: side)
    let frame = try await nextFrame(
        engine,
        RenderRequest(recipe: recipe, targetSize: view, region: region, generation: generation),
    )
    guard frame.size == view, frame.region == region else { throw Failure.preview }
    let shown = try Sample(frame: frame, side: 1)
    let image = try await engine.renderStill(StillRequest(
        recipe: recipe,
        colorSpace: .displayP3,
        bitsPerComponent: 16,
        purpose: .export,
    ))
    guard image.width == size.width, image.height == size.height, image.bitsPerComponent == 16,
          image.bitsPerPixel == 64,
          image.colorSpace?.name == CGColorSpace.displayP3, let data = image.dataProvider?.data,
          let start = CFDataGetBytePtr(data),
          CFDataGetLength(data) >= image.bytesPerRow * image.height else { throw Failure.export }
    if let save {
        guard let detail = image.cropping(to: CGRect(x: x, y: y, width: side, height: side))
        else { throw Failure.export }
        try save(detail)
    }
    var crop = Data(capacity: side * side * 8)
    withExtendedLifetime(data) {
        for row in y ..< y + side {
            crop.append(start + row * image.bytesPerRow + x * 8, count: side * 8)
        }
    }
    return try Pair(preview: shown, export: Sample(width: side, height: side, bytes: crop, preview: false, side: 1))
}

/// R004. Redraw a saved recipe on a warm session, then return to the original
/// pixels. Only judge the strength of edits that are visible at fit resolution.
func adjustments(_ url: URL) async throws {
    let engine = try RedlampEngine(decoder: InProcessDecoder(), lensProfiles: .user, cameraProfiles: .user)
    var initial = EditRecipe()
    engine.expect(initial.rawRevision, for: url)
    let info = try await engine.open(url)
    guard info.isRaw, let model = info.model, let wb = info.asShotWhiteBalance else { throw Failure.input }
    initial[.temperature] = wb.temperature
    initial[.tint] = wb.tint
    let size = info.pixelSize.fitted(within: target)
    print(model, info.pixelSize, "lens", info.lensCorrection != nil, "Bayer", String(describing: info.aiDenoise))
    var tests = [(String, EditRecipe)]()
    func add(_ name: String, _ change: (inout EditRecipe) -> Void) {
        var recipe = initial
        change(&recipe)
        tests.append((name, recipe))
    }
    add("exposure") { $0[.exposure] = 1 }
    add("curve") { $0.pointCurve = [CurvePoint(x: 0, y: 0), CurvePoint(x: 0.45, y: 0.62), CurvePoint(x: 1, y: 1)] }
    add("mask") {
        var layer = MaskLayer(name: "Left", components: [MaskComponent(shape: .linear(LinearMask(
            start: ImagePoint(x: 0.3, y: 0.5), end: ImagePoint(x: 0.5, y: 0.5),
        )))])
        layer[.localExposure] = 1
        $0.masks = [layer]
    }
    add("balance") {
        $0.whiteBalanceMode = .custom
        $0[.temperature] = wb.temperature < 5000 ? 7200 : 3500
    }
    add("noise") { $0[.noiseLuminance] = 85 }
    add("sharp") { $0[.sharpenAmount] = 110 }
    if info.lensCorrection != nil {
        add("profile") { $0[.lensProfile] = initial[.lensProfile] > 0.5 ? 0 : 1 }
    }
    add("lens") { $0[.lensDistortion] = 20 }
    var generation: UInt64 = 1
    let base = try await render(engine, recipe: initial, size: size, generation: generation)
    print("default", base.error)
    guard base.error < 3 else { throw Failure.preview }
    var valid = true
    for (name, recipe) in tests {
        generation += 1
        let first = try await render(engine, recipe: recipe, size: size, generation: generation)
        let saved = try JSONEncoder().encode(recipe)
        let reopened = try JSONDecoder().decode(EditRecipe.self, from: saved)
        generation += 1
        let replay = try await render(engine, recipe: reopened, size: size, generation: generation)
        generation += 1
        let back = try await render(engine, recipe: initial, size: size, generation: generation)
        let detail = ["sharp", "noise"].contains(name)
        let delta = try? first.change(from: base)
        let visible = delta.map { $0.0 > 0.85 && (0.8 ... 1.25).contains($0.1) } ?? false
        let changed = first.export.hash != base.export.hash && (detail || first.preview.hash != base.preview.hash)
        let ok = first.error < 3 && changed && (visible || detail) && first.matches(replay) && back.matches(base)
        print(
            name,
            first.error,
            delta?.0 ?? 0,
            delta?.1 ?? 0,
            "changed",
            changed,
            "repeat",
            first.matches(replay),
            "reset",
            back.matches(base),
            ok ? "pass" : "FAIL",
        )
        valid = valid && ok
    }
    generation += 1
    let reference = try await nativeDetail(engine, recipe: initial, size: info.pixelSize, generation: generation)
    print("native-default", reference.error)
    valid = valid && reference.error < 3
    for (name, recipe) in tests where ["noise", "sharp"].contains(name) {
        generation += 1
        let pair = try await nativeDetail(engine, recipe: recipe, size: info.pixelSize, generation: generation)
        let (cosine, ratio) = try pair.change(from: reference)
        print("native-" + name, pair.error, cosine, ratio)
        valid = valid && pair.error < 3 && cosine > 0.85 && (0.8 ... 1.25).contains(ratio)
    }
    await engine.releaseResources()
    if !valid {
        throw Failure.stale
    }
}

/// R005. Never infer a camera mode from a filename. Report what the
/// decoder saw and check the sensor and displayed axes independently.
func mode(_ url: URL) async throws {
    guard let header = ImageDecoder.identify(url), header.refusal == nil,
          let decoder = header.decoder else { throw Failure.input }
    let engine = try RedlampEngine(decoder: InProcessDecoder())
    var recipe = EditRecipe()
    engine.expect(recipe.rawRevision, for: url)
    let info = try await engine.open(url)
    let sensor = header.imageSize
    let flipped = PixelSize(width: sensor.height, height: sensor.width)
    let swapped = [5, 6].contains(header.orientation)
    guard info.isRaw, let identity = info.diagnostics?.identity, identity.decoder == decoder,
          identity.orientation == header.orientation, header.model == identity.model,
          info.pixelSize == (swapped ? flipped : sensor) else { throw Failure.input }
    if let wb = info.asShotWhiteBalance {
        recipe[.temperature] = wb.temperature
        recipe[.tint] = wb.tint
    }
    let plain = try await render(engine, recipe: recipe, size: info.pixelSize.fitted(within: target), generation: 1)
    recipe.orientation = ImageOrientation(quarterTurns: 1)
    let rotated = try await render(
        engine,
        recipe: recipe,
        size: (swapped ? sensor : flipped).fitted(within: target),
        generation: 2, undoTurn: true,
    )
    let turnPreview = Pair(preview: plain.preview, export: rotated.preview).error
    let turnExport = Pair(preview: plain.export, export: rotated.export).error
    print(
        identity.model ?? "?",
        decoder,
        identity.sensor ?? "?",
        header.orientation,
        info.pixelSize.width,
        info.pixelSize.height,
        String(describing: info.aiDenoise),
        plain.error,
        rotated.error, turnPreview, turnExport,
    )
    await engine.releaseResources()
    guard max(plain.error, rotated.error, turnPreview, turnExport) < 3 else { throw Failure.preview }
}

func refuseInvalidRaw() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let engine = try RedlampEngine(decoder: InProcessDecoder())
    for (name, bytes) in [
        ("unknown.ARW", Data(repeating: 0x5A, count: 4096)),
        ("short.NEF", Data([73, 73, 42, 0, 8, 0, 0, 0])),
    ] {
        let file = dir.appending(path: name)
        try bytes.write(to: file, options: .withoutOverwriting)
        do {
            _ = try await engine.open(file)
            throw Failure.input
        } catch let error as EngineError {
            switch error {
            case .unsupportedFile, .decodeFailed, .incompleteRaw, .notSupportedYet: print(name, error)
            default: throw error
            }
        }
        guard try Data(contentsOf: file) == bytes else { throw Failure.input }
    }
}

/// R006. Keep images in the caller's private run directory. Inspect clipping
/// in the 16-bit output, before any colour conversion by a viewer.
func limits(_ url: URL, directory: URL, focus: CGPoint) async throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    let engine = try RedlampEngine(decoder: InProcessDecoder(), lensProfiles: .user, cameraProfiles: .user)
    var base = EditRecipe()
    engine.expect(base.rawRevision, for: url)
    let info = try await engine.open(url)
    guard info.isRaw, let wb = info.asShotWhiteBalance else { throw Failure.input }
    base[.temperature] = wb.temperature
    base[.tint] = wb.tint
    print("input", directory.lastPathComponent, info.model ?? "?", info.iso ?? -1, info.pixelSize)
    func write(_ image: CGImage, _ name: String) throws {
        let path = directory.appending(path: name + ".png")
        guard let sink = CGImageDestinationCreateWithURL(path as CFURL, "public.png" as CFString, 1, nil)
        else { throw Failure.export }
        CGImageDestinationAddImage(sink, image, nil)
        guard CGImageDestinationFinalize(sink) else { throw Failure.export }
    }
    let variants: [(String, ParameterID, Double)] = [
        ("base", .exposure, 0), ("dark", .exposure, -3), ("bright", .exposure, 3), ("highlights", .highlights, -100),
        ("shadows", .shadows, 100), ("cool", .temperature, 2500), ("warm", .temperature, 10000),
    ]
    let size = info.pixelSize.fitted(within: target)
    var valid = true
    var normal: (mean: Double, clipped: Int, black: Int)?
    var coolBalance: Double?
    for (i, variant) in variants.enumerated() {
        let (name, parameter, value) = variant
        var recipe = base
        if parameter == .temperature {
            recipe.whiteBalanceMode = .custom
        }
        recipe[parameter] = value
        guard recipe[parameter] == value else { throw Failure.input }
        let frame = try await nextFrame(
            engine,
            RenderRequest(recipe: recipe, targetSize: target, generation: UInt64(i + 1)),
        )
        guard frame.size == size else { throw Failure.preview }
        let preview = try Sample(frame: frame)
        let image = try await engine.renderStill(StillRequest(
            recipe: recipe,
            maxLongEdge: edge,
            colorSpace: .displayP3,
            bitsPerComponent: 16,
            purpose: .export,
        ))
        guard image.width == size.width, image.height == size.height,
              let data = image.dataProvider?.data else { throw Failure.export }
        let pair = try Pair(preview: preview, export: Sample(image: image))
        var any = 0, white = 0, black = 0
        let count = image.width * image.height
        (data as Data).withUnsafeBytes { bytes in
            let values = bytes.bindMemory(to: UInt16.self)
            for j in 0 ..< count {
                let k = 4 * j
                let lo = min(values[k], values[k + 1], values[k + 2])
                let hi = max(values[k], values[k + 1], values[k + 2])
                if hi == 65535 {
                    any += 1
                }
                if lo == 65535 {
                    white += 1
                }
                if hi == 0 {
                    black += 1
                }
            }
        }
        let mean = pair.export.grid.reduce(0, +) / Double(pair.export.grid.count)
        print(
            name,
            pair.error,
            mean,
            Double(any) / Double(count),
            Double(white) / Double(count),
            Double(black) / Double(count),
        )
        let grid = pair.export.grid
        let balance = stride(from: 0, to: grid.count, by: 3)
            .reduce(0.0) { $0 + grid[$1] - grid[$1 + 2] } / Double(grid.count / 3)
        if let normal {
            let expected: Bool
            switch name {
            case "dark": expected = mean < normal.mean
            case "bright": expected = mean > normal.mean
            case "highlights": expected = any <= normal.clipped && mean < normal.mean
            case "shadows": expected = black <= normal.black && mean > normal.mean
            case "cool":
                coolBalance = balance
                expected = true
            case "warm": expected = coolBalance.map { balance > $0 } ?? false
            default: throw Failure.input
            }
            if !expected {
                print("Unexpected response", name)
                valid = false
            }
        } else {
            normal = (mean, any, black)
        }
        try write(image, name)
        valid = valid && pair.error < 3
    }
    let detail = try await nativeDetail(engine, recipe: base, size: info.pixelSize, generation: 20, focus: focus) {
        try write(
            $0,
            "native",
        )
    }
    print("native", detail.error)
    await engine.releaseResources()
    if !valid || detail.error >= 3 {
        throw Failure.preview
    }
}

do {
    if CommandLine.arguments.count >= 4, CommandLine.arguments[1] == "--limits" {
        let directory = URL(fileURLWithPath: CommandLine.arguments[2])
        var files = CommandLine.arguments.dropFirst(3)
        var focus = CGPoint(x: 0.5, y: 0.5)
        if files.first == "--focus" {
            guard files.count >= 4, let x = Double(files[4]), let y = Double(files[5]), (0 ... 1).contains(x),
                  (0 ... 1).contains(y) else { throw Failure.input }
            focus = CGPoint(x: x, y: y)
            files = files.dropFirst(3)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        var valid = true
        for (i, path) in files.enumerated() {
            do {
                let out = directory.appending(path: String(i))
                try await limits(URL(fileURLWithPath: path), directory: out, focus: focus)
            } catch {
                let failure = (error as? Failure).map { String(describing: $0) } ?? String(describing: type(of: error))
                print("FAIL", i, failure)
                valid = false
            }
        }
        if !valid {
            exit(1)
        }
        exit(0)
    }
    if CommandLine.arguments.count >= 3, CommandLine.arguments[1] == "--modes" {
        try await refuseInvalidRaw()
        var success = true
        for (i, path) in CommandLine.arguments.dropFirst(2).enumerated() {
            do { try await mode(URL(fileURLWithPath: path)) }
            catch {
                print(
                    "FAIL",
                    i + 1,
                    (error as? Failure).map { String(describing: $0) } ?? String(describing: type(of: error)),
                )
                success = false
            }
        }
        if !success {
            exit(1)
        }
        exit(0)
    }
    if CommandLine.arguments.count >= 3, CommandLine.arguments[1] == "--adjustments" {
        for path in CommandLine.arguments.dropFirst(2) {
            try await adjustments(URL(fileURLWithPath: path))
        }
        exit(0)
    }
    if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--viewport" {
        try await viewport(URL(fileURLWithPath: CommandLine.arguments[2]))
        exit(0)
    }
    guard [4, 6].contains(CommandLine.arguments.count) else { throw Failure.input }
    print(
        "case\tmodel\tversion\tprofile\tgridMAE\tcosine\tratio\tfallback\tstatus\tinputSHA256\tpreviewSHA256\texportSHA256",
    )
    var success = true
    for (index, path) in CommandLine.arguments.dropFirst().enumerated() {
        if try await !check(URL(fileURLWithPath: path), index: index) {
            success = false
        }
    }
    if !success {
        exit(1)
    }
} catch {
    let detail = (error as? Failure).map { String(describing: $0) } ?? String(describing: type(of: error))
    FileHandle.standardError.write(Data("Camera regression failed: \(detail)\n".utf8))
    exit(2)
}
