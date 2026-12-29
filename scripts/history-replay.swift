// Compile separately against the v24 and current Release products. Only the
// old process writes a sidecar. The shell driver provides disposable images.
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import RedlampDocument
import RedlampEngine
import RedlampEngineAPI
import RedlampServices

enum Failure: Error {
    case arguments, source, profile, model, sidecar, image, fallback, cache, unexpectedExport
}

@main
struct HistoryReplay {
    static let store = SidecarStore()
    static let version = 24

    static func create(_ engine: RedlampEngine, photo: URL, name: String) async throws {
        let catalog = await engine.cameraProfileLooks()
        guard let profile = catalog.first(where: { $0.reference.name == name }),
              engine.canRender(profile.reference) else { throw Failure.profile }
        guard EditRecipe.currentProcessVersion == version,
              !FileManager.default.fileExists(atPath: store.url(for: photo).path) else { throw Failure.sidecar }
        var edit = EditRecipe()
        edit.baseLook = profile.reference.withAmount(100)
        edit[.exposure] = 0.4
        edit[.noiseColor] = 25
        var snapshots = [Snapshot(name: "DCP", recipe: edit)]
        var layer = MaskLayer(name: "Gradient", components: [MaskComponent(shape: .linear(LinearMask(
            start: ImagePoint(x: 0.2, y: 0.4), end: ImagePoint(x: 0.7, y: 0.6),
        )))])
        layer[.localExposure] = -1
        edit.masks = [layer]
        snapshots.append(Snapshot(name: "Mask", recipe: edit))
        edit[.aiDenoise] = 75
        try store.save(Sidecar(recipe: edit, snapshots: snapshots), for: photo)
    }

    static func load(_ photo: URL) throws -> [EditRecipe] {
        guard let sidecar = try store.loadThrowing(for: photo),
              sidecar.snapshots.map(\.name) == ["DCP", "Mask"] else { throw Failure.sidecar }
        let edits = sidecar.snapshots.map(\.recipe) + [sidecar.recipe]
        guard edits.allSatisfy({ $0.processVersion == version && $0.baseLook == edits[0].baseLook }),
              edits[0].masks.isEmpty, edits[1].masks.count == 1, edits[1].masks == edits[2].masks,
              edits[1].masks[0][.localExposure] == -1, edits[1][.aiDenoise] == 0,
              edits[2][.aiDenoise] == 75 else { throw Failure.sidecar }
        return edits
    }

    static func pixels(_ engine: RedlampEngine, photo: URL, recipe: EditRecipe, export: Bool) async throws -> String {
        var request = StillRequest(
            recipe: recipe, maxLongEdge: export ? nil : 2048, colorSpace: .displayP3,
            bitsPerComponent: 16, purpose: export ? .export : .preview,
        )
        request.source = photo
        let image = try await engine.renderStill(request)
        return try autoreleasepool {
            let rendered = try digest(image)
            guard export else { return rendered }
            let output = photo.deletingLastPathComponent().deletingLastPathComponent()
                .appending(path: UUID().uuidString + ".tif")
            var settings = ExportSettings()
            settings.format = .tiff
            settings.tiffCompression = .none
            settings.colorSpace = .displayP3
            settings.bitDepth = 16
            settings.metadata = .none
            try ImageExporter.write(image, to: output, settings: settings, source: photo, reading: engine.files)
            defer { try? FileManager.default.removeItem(at: output) }
            guard let input = CGImageSourceCreateWithURL(output as CFURL, nil),
                  CGImageSourceGetType(input) as String? == "public.tiff",
                  let reopened = CGImageSourceCreateImageAtIndex(input, 0, nil),
                  reopened.width == image.width, reopened.height == image.height else { throw Failure.image }
            return try rendered + " TIFF " + digest(reopened)
        }
    }

    static func digest(_ image: CGImage) throws -> String {
        guard image.colorSpace?.name == CGColorSpace.displayP3,
              image.bitsPerComponent == 16, [48, 64].contains(image.bitsPerPixel),
              let bytes = image.dataProvider?.data, let base = CFDataGetBytePtr(bytes),
              CFDataGetLength(bytes) >= image.height * image.bytesPerRow else { throw Failure.image }
        var hash = SHA256()
        for y in 0 ..< image.height {
            hash.update(bufferPointer: UnsafeRawBufferPointer(
                start: base + y * image.bytesPerRow,
                count: image.width * image.bitsPerPixel / 8,
            ))
        }
        return "\(image.width)x\(image.height) \(hash.finalize())"
    }

    static func available(_ photo: URL, model: URL, camera: String, name: String, write: Bool) async throws {
        let engine = try RedlampEngine(decoder: InProcessDecoder(), cameraProfiles: .user, denoiseModelURL: model)
        let info = try await engine.open(photo)
        guard info.isRaw, info.model == camera, info.aiDenoise == .ready else { throw Failure.source }
        if write {
            try await create(engine, photo: photo, name: name)
        }
        let edits = try load(photo)
        _ = await engine.cameraProfileLooks()
        guard edits[0].baseLook.name == name, engine.canRender(edits[0].baseLook) else { throw Failure.profile }
        var previews: [String] = []
        var exports: [String] = []
        for (i, edit) in edits.enumerated() {
            let preview = try await pixels(engine, photo: photo, recipe: edit, export: false)
            let full = try await pixels(engine, photo: photo, recipe: edit, export: true)
            guard preview.hasPrefix("2048x") || preview.contains("x2048 "),
                  full.hasPrefix("\(info.pixelSize.width)x\(info.pixelSize.height) ") else { throw Failure.image }
            previews.append(preview)
            exports.append(full)
            print(camera, i, preview, full)
        }
        guard Set(previews).count == 3, Set(exports).count == 3 else { throw Failure.image }
        var plain = edits[0]
        plain.baseLook = BuiltInBaseLook.color.reference
        let standard = try await pixels(engine, photo: photo, recipe: plain, export: false)
        guard standard != previews[0] else { throw Failure.profile }
        await engine.releaseResources()
        _ = try await engine.open(photo)
        _ = await engine.cameraProfileLooks()
        guard try load(photo) == edits else { throw Failure.sidecar }
        for i in edits.indices.reversed() {
            let rebuilt = try await pixels(engine, photo: photo, recipe: edits[i], export: false)
            guard rebuilt == previews[i] else { throw Failure.cache }
        }
        await engine.releaseResources()
    }

    static func offline(_ photo: URL) async throws {
        let engine = try RedlampEngine(
            decoder: InProcessDecoder(),
            denoiseModelURL: photo.appendingPathExtension("absent"),
        )
        let info = try await engine.open(photo)
        let edits = try load(photo)
        guard info.aiDenoise == .missingModel else { throw Failure.model }
        guard !engine.canRender(edits[2].baseLook) else { throw Failure.profile }
        var plain = edits[1]
        plain.baseLook = BuiltInBaseLook.color.reference
        let fallback = try await pixels(engine, photo: photo, recipe: edits[2], export: false)
        let expected = try await pixels(engine, photo: photo, recipe: plain, export: false)
        guard fallback == expected else { throw Failure.fallback }
        do {
            _ = try await pixels(engine, photo: photo, recipe: edits[2], export: true)
            throw Failure.unexpectedExport
        } catch EngineError.renderFailed {}
        guard try load(photo) == edits else { throw Failure.sidecar }
        await engine.releaseResources()
    }

    static func main() async throws {
        let args = CommandLine.arguments
        guard args.count == 4, ["create", "read"].contains(args[1]) else { throw Failure.arguments }
        guard args[1] == "create" || EditRecipe.currentProcessVersion > version else { throw Failure.arguments }
        let root = URL(fileURLWithPath: args[2], isDirectory: true)
        let model = URL(fileURLWithPath: args[3])
        for (camera, name) in [("ILCE-7M5", "Adobe Standard"), ("ILCE-7CR", "Camera ST")] {
            let photo = root.appending(path: camera + ".ARW")
            try await available(photo, model: model, camera: camera, name: name, write: args[1] == "create")
            try await offline(photo)
        }
    }
}
