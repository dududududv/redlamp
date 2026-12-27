// B029 headless RAW comparison. Use the same local-exposure path for
// the full-coverage control as for the mask under test.
import CoreGraphics
import Foundation
import ImageIO
import RedlampEngine
import RedlampEngineAPI
import RedlampMasking
import RedlampServices

@main struct MaskEdges {
    enum Failure: Error { case missingBitmap, mismatchedInverse, outputFailed }

    static func main() async throws {
        let args = CommandLine.arguments
        let names = ["wheel", "fence", "branch", "trees", "sky", "rail"]
        precondition(args.count == names.count + 2)
        let dir = URL(fileURLWithPath: args[1], isDirectory: true)
        let engine = try RedlampEngine()
        for (name, path) in zip(names, args.dropFirst(2)) {
            let kind: MaskKind = name == "wheel" || name == "fence" ? .background : .sky
            func output(_ part: String) -> URL {
                dir.appending(path: name + "-" + part + ".png")
            }
            let info = try await engine.open(URL(fileURLWithPath: path))
            var recipe = EditRecipe().unframed
            if let wb = info.asShotWhiteBalance {
                recipe[.temperature] = wb.temperature
                recipe[.tint] = wb.tint
            }
            func render(_ part: String, _ r: EditRecipe) async throws {
                let frame = try await engine.renderStill(StillRequest(recipe: r, maxLongEdge: 4096, purpose: .preview))
                guard let dest = CGImageDestinationCreateWithURL(
                    output(part) as CFURL,
                    "public.png" as CFString,
                    1,
                    nil,
                ) else {
                    throw Failure.outputFailed
                }
                CGImageDestinationAddImage(dest, frame, nil)
                guard CGImageDestinationFinalize(dest) else { throw Failure.outputFailed }
            }
            try await render("base", recipe)
            func bitmap(_ value: UInt8) throws -> MaskBitmap {
                guard let result = GrayMask(width: 32, height: 32, pixels: [UInt8](repeating: value, count: 1024))
                    .bitmap()
                else { throw Failure.missingBitmap }
                return result
            }
            let mask: AIMask
            do {
                guard let first = try await engine.computeMasks(MaskRequest(kind: kind)).first else {
                    throw MaskComputationError.nothingFound(kind)
                }
                mask = first
            } catch MaskComputationError.nothingFound where kind == .sky {
                // Preserve an absent baseline as no edit. The scorer rejects
                // this placeholder in a candidate run.
                mask = try AIMask(
                    kind: .sky,
                    provider: "absent",
                    revision: 0,
                    analysisHash: "",
                    center: ImagePoint(x: 0.5, y: 0.5),
                    bitmap: bitmap(0),
                )
            }
            guard let png = mask.bitmap.png else { throw Failure.missingBitmap }
            if kind == .background {
                guard let subject = try await engine.computeMasks(MaskRequest(kind: .subject)).first,
                      let data = subject.bitmap.png, let a = GrayMask.decode(data), let b = GrayMask.decode(png),
                      a.inverted == b else { throw Failure.mismatchedInverse }
            }
            try png.write(to: output("mask"))
            var layer = MaskLayer(name: name, components: [MaskComponent(shape: .ai(mask))])
            layer[.localExposure] = -1.5
            recipe.masks = [layer]
            try await render("edit", recipe)
            var all = mask
            all.bitmap = try bitmap(255)
            layer.components[0].shape = .ai(all)
            recipe.masks = [layer]
            try await render("dark", recipe)
            print(name, mask.provider, mask.revision, mask.bitmap.width, mask.bitmap.height)
            await engine.releaseResources()
        }
    }
}
