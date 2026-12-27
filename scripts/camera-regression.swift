// B012. Keep all capture and rendered pixel digests in the private run directory.
import CoreGraphics
import CryptoKit
import Foundation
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

    init(width: Int, height: Int, bytes: Data, preview: Bool) throws {
        guard width > 0, height > 0, bytes.count == width * height * 8 else { throw Failure.input }
        let side = 40
        let cols = (width + side - 1) / side
        let rows = (height + side - 1) / side
        var counts = [Int](repeating: 0, count: rows * cols)
        var values = [Double](repeating: 0, count: cols * rows * 3)
        try bytes.withUnsafeBytes { raw in
            let words = raw.bindMemory(to: UInt16.self)
            for y in 0 ..< height {
                for x in 0 ..< width {
                    let cell = 3 * ((y / side) * cols + x / side)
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

    init(frame: RenderedFrame) throws {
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
        try self.init(width: width, height: frame.size.height, bytes: data, preview: true)
    }

    init(image: CGImage) throws {
        guard image.colorSpace?.name == CGColorSpace.displayP3, image.bitsPerComponent == 16,
              image.bitsPerPixel == 64, image.bytesPerRow == image.width * 8,
              let data = image.dataProvider?.data else { throw Failure.export }
        try self.init(width: image.width, height: image.height, bytes: data as Data, preview: false)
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

func render(_ engine: RedlampEngine, recipe: EditRecipe, size: PixelSize, generation: UInt64) async throws -> Pair {
    // A failed interactive request does not yield a frame.
    let stream = engine.frames()
    engine.render(RenderRequest(recipe: recipe, targetSize: target, generation: generation))
    let frame = try await withThrowingTaskGroup(of: RenderedFrame.self) { group in
        group.addTask {
            for await frame in stream where frame.generation == generation {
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
    guard frame.size == size else { throw Failure.preview }
    let preview = try Sample(frame: frame)
    let image = try await engine.renderStill(StillRequest(
        recipe: recipe, maxLongEdge: edge, colorSpace: .displayP3, bitsPerComponent: 16, purpose: .export,
    ))
    guard image.width == size.width, image.height == size.height else { throw Failure.export }
    return try Pair(preview: preview, export: Sample(image: image))
}

func check(_ url: URL, index: Int) async throws -> Bool {
    let sony = index < 2
    let model = sony ? "ILCE-6700" : "DC-S5M2X"
    let engine = try RedlampEngine(decoder: InProcessDecoder(), cameraProfiles: .user)
    let offline = try RedlampEngine(decoder: InProcessDecoder())
    let info = try await engine.open(url)
    guard info.isRaw, info.model == model, info.pixelSize.width > info.pixelSize.height,
          url.pathExtension.uppercased() == (sony ? "ARW" : "RW2") else { throw Failure.input }
    _ = try await offline.open(url)
    let looks = await engine.cameraProfileLooks()
    func profile(_ name: String, _ group: CameraProfileLook.Group) throws -> BaseLookReference {
        guard let look = looks.first(where: { $0.group == group && $0.reference.name == name }),
              engine.canRender(look.reference), !offline.canRender(look.reference),
              look.reference.adobeStandIn == .color else { throw Failure.missing(name) }
        return look.reference
    }
    let color = BuiltInBaseLook.color.reference
    let profiles = try [
        color,
        profile("Adobe Color", .adobeRaw),
        profile(sony ? "Camera ST" : "Camera Standard", .cameraMatching),
    ]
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

do {
    guard CommandLine.arguments.count == 4 else { throw Failure.input }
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
