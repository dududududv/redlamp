// B030. Exercise the editor's drawing and save paths without opening an app
// window. All pixel comparisons stay in memory.
import CoreGraphics
import Foundation
import RedlampDocument
import RedlampEngine
import RedlampEngineAPI
import RedlampMasking
import RedlampServices
@_spi(Harness) import RedlampUI

@main @MainActor struct PortraitEdges {
    struct Failure: Error { let message: String }
    static func check(_ ok: Bool, _ message: String) throws {
        guard ok else { throw Failure(message: message) }
    }

    static func open(_ url: URL) async throws -> (EditorModel, RedlampEngine) {
        let engine = try RedlampEngine(decoder: InProcessDecoder(), worker: true)
        let editor = EditorModel(engine: engine)
        editor.select(url)
        for _ in 0 ..< 1500 {
            if editor.info != nil, editor.canCreateMask(.people), !editor.isLoading {
                return (editor, engine)
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw Failure(message: "Photo failed to open")
    }

    static func pixels(_ recipe: EditRecipe, _ engine: RedlampEngine, overlay: Bool = true) async throws -> [UInt8] {
        var request = StillRequest(recipe: recipe, maxLongEdge: 2048, purpose: .export)
        if overlay {
            request.maskOverlay = recipe.masks[0].id
            request.maskOverlayStyle = .blackAndWhite
        }
        let image = try await engine.renderStill(request)
        let w = image.width, h = image.height
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        try bytes.withUnsafeMutableBytes { data in
            guard let ctx = CGContext(
                data: data.baseAddress,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
            )
            else { throw Failure(message: "No sRGB context") }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return overlay ? stride(from: 0, to: bytes.count, by: 4).map { bytes[$0] } : bytes
    }

    static func person(_ recipe: EditRecipe) throws -> AIMask {
        guard case let .ai(ai) = recipe.masks.first?.components.first?.shape
        else { throw Failure(message: "Missing person") }
        return ai
    }

    static func run(_ url: URL, pair: Bool) async throws {
        let (model, engine) = try await open(url)
        try check(model.recipe.masks.isEmpty, "Expected a clean session")
        await model.createAIMask(.people)
        guard let layer = model.recipe.masks.first else { throw Failure(message: "No people") }
        try check(layer.components.count == (pair ? 2 : 1), "Unexpected person count")
        let first = try person(model.recipe)
        let component = layer.components[0]
        guard let original = first.bitmap.png.flatMap(GrayMask.decode) else { throw Failure(message: "No PNG") }
        if pair {
            guard case let .ai(second) = layer.components[1].shape, second.instance != first.instance,
                  let other = second.bitmap.png.flatMap(GrayMask.decode)
            else { throw Failure(message: "Unseparated pair") }
            // The two silhouettes must actually meet near the correction.
            var touching = 0
            let w = original.width, h = original.height
            for y in Int(0.55 * Double(h)) ..< Int(0.66 * Double(h)) {
                for x in Int(0.35 * Double(w)) ..< Int(0.45 * Double(w))
                    where original[x, y] > 127 && other[x + 12, y] > 127 {
                    touching += 1
                }
            }
            print("pair boundary", touching)
            try check(touching > 0, "No overlap near the shoulder")
            model.startRefiningEdges(component.id, in: layer.id)
            model.beginStroke(at: ImagePoint(x: 0.392, y: 0.605))
            model.selectedComponentID = layer.components[1].id
            try check(!model.isRefiningEdges && model.edgeBrushStrokes.isEmpty, "Stale brush after changing people")
        }
        model.startRefiningEdges(component.id, in: layer.id)
        model.setMaskValue(.maskAIFeather, 34)
        model.setMaskValue(.maskAIEdge, -8)
        model.setMaskValue(.localExposure, -1.5)
        // The hairline and shared shoulder, respectively. Two partly
        // overlapping strokes in the same main-actor turn.
        let x = pair ? 0.392 : 0.437, y = pair ? 0.605 : 0.45
        for dx in [0.0, 0.002] {
            model.beginStroke(at: ImagePoint(x: x + dx, y: y - 0.012))
            model.continueStroke(to: ImagePoint(x: x + dx, y: y + 0.012))
            model.endStroke()
        }
        for _ in 0 ..< 1500 {
            if model.edgeBrushStrokes.isEmpty, !model.isSolvingEdges {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        let refined = try person(model.recipe)
        try check(refined.refinements?.count == 2, "Stalled stroke queue")
        guard let solved = refined.bitmap.png.flatMap(GrayMask.decode) else { throw Failure(message: "Missing result") }
        let w = original.width, h = original.height
        try check(w == solved.width && h == solved.height, "Unexpected resampling")
        var changed = 0, outside = 0
        let radius = model.edgeBrushRadius * Double(h) + 1
        for i in original.pixels.indices where original.pixels[i] != solved.pixels[i] {
            changed += 1
            let u = Double(i % w) + 0.5, v = Double(i / w) + 0.5
            let dy = max(0, abs(v - y * Double(h)) - 0.012 * Double(h))
            let dx = min(abs(u - x * Double(w)), abs(u - (x + 0.002) * Double(w)))
            if hypot(dx, dy) > radius {
                outside += 1
            }
        }
        print(url.lastPathComponent, "refined", changed, "outside", outside)
        try check(changed > 0 && outside == 0, "Refinement footprint")
        model.cancelDrawing()
        if pair {
            try check(model.recipe.masks[0].components.last == layer.components[1], "Changed the other person")
            // Isolate the first silhouette to measure the two signed strokes.
            model.deleteComponent(layer.components[1].id, in: layer.id)
        }
        let shaped = try await pixels(model.recipe, engine)
        model.brushes.a = BrushSettings(size: 10, feather: 30)
        let side = pair ? 1.0 : -1.0
        func stroke(_ op: MaskOperation, _ offset: Double) {
            model.startDrawing(.brush, operation: op, addingTo: layer.id)
            model.beginStroke(at: ImagePoint(x: x + offset, y: y - 0.006))
            model.continueStroke(to: ImagePoint(x: x + offset, y: y + 0.006))
            model.endStroke()
            model.cancelDrawing()
        }
        let shift = pair ? 0.014 : 0.007
        stroke(.add, side * shift)
        let added = try await pixels(model.recipe, engine)
        stroke(.subtract, -side * shift)
        let subtracted = try await pixels(model.recipe, engine)
        let inc = zip(shaped, added).count { $0 < $1 }
        let dec = zip(added, subtracted).count { $0 > $1 }
        print("add", inc, "subtract", dec)
        try check(
            inc > 0 && dec > 0 && !zip(shaped, added).contains { $0 > $1 } && !zip(added, subtracted)
                .contains { $0 < $1 },
            "Paint polarity",
        )
        model.undo()
        try await check(pixels(model.recipe, engine) == added, "Undo")
        model.redo()
        try await check(pixels(model.recipe, engine) == subtracted, "Redo")
        model.setMaskInverted(layer.id, true)
        let inverse = try await pixels(model.recipe, engine)
        let error = zip(subtracted, inverse).map { abs(Int($0) + Int($1) - 255) }.max()!
        print("inverse max", error)
        try check(error <= 1, "Inversion")
        await model.updateAIMasks()
        let updated = try person(model.recipe)
        try check(
            updated.feather == 34 && updated.edge == -8 && updated.refinements == refined.refinements && updated
                .instance == first.instance,
            "Lost edge controls",
        )
        try check(model.maskMessage == nil && updated.bitmap.sha256 == refined.bitmap.sha256, "Replay differs")
        let expected = model.recipe
        let edited = expected.masks[0]
        try check(
            edited.inverted && edited[.localExposure] == -1.5 &&
                edited.components.map(\.operation) == [.add, .add, .subtract],
            "Lost component settings",
        )
        try await check(pixels(expected, engine) == inverse, "Updated overlay changed")
        let rendered = try await pixels(expected, engine, overlay: false)
        try check(model.saveBeforeQuitting(within: .seconds(15)) == .saved, "Save")
        guard let disk = try SidecarStore().loadThrowing(for: url) else { throw Failure(message: "Missing sidecar") }
        // Sidecar dates are ISO 8601 at whole-second precision. Check
        // every other field, plus the bitmap bytes (equality uses SHA).
        var stored = expected.masks
        var storedAI = updated
        storedAI.createdAt = Date(timeIntervalSince1970: floor(updated.createdAt.timeIntervalSince1970))
        stored[0].components[0].shape = .ai(storedAI)
        try check(disk.recipe.masks == stored, "Sidecar")
        try check(person(disk.recipe).bitmap.png == updated.bitmap.png, "Bitmap bytes")
        await engine.releaseResources()
        let (reopened, fresh) = try await open(url)
        try check(reopened.recipe.masks == stored, "Reopen")
        try await check(pixels(reopened.recipe, fresh) == inverse, "Reopened overlay")
        try await check(pixels(reopened.recipe, fresh, overlay: false) == rendered, "Reopened RGB")
        print("replay, sidecar, fresh editor, overlay and RGB PASS")
        await fresh.releaseResources()
    }

    static func main() async {
        do {
            for (i, path) in CommandLine.arguments.dropFirst().enumerated() {
                try await run(URL(fileURLWithPath: path), pair: i == 1)
            }
        } catch {
            print("FAIL", error)
            exit(1)
        }
    }
}
