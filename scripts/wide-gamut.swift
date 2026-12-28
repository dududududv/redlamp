// B095. Exercise the actual still renderer, including the export downscaler.
import CoreGraphics
import Foundation
import ImageIO
import RedlampDocument
import RedlampEngine
import RedlampEngineAPI
import RedlampServices
import UniformTypeIdentifiers

setbuf(stdout, nil)
let root = URL(filePath: CommandLine.arguments[1])
let work = CGColorSpace(name: CGColorSpace.itur_2020_sRGBGamma)!
let p3 = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
let linear = CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020)!
let input = root.appending(path: "patches.tif")
let ctx = CGContext(
    data: nil,
    width: 960,
    height: 320,
    bitsPerComponent: 16,
    bytesPerRow: 0,
    space: work,
    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGImageByteOrderInfo.order16Little.rawValue,
)!
for (i, rgb) in [[0.12, 0.79, 0.23], [0.80, 0.14, 0.10], [0.45, 0.45, 0.45]].enumerated() {
    ctx.setFillColor(CGColor(colorSpace: work, components: rgb.map { CGFloat($0) } + [1])!)
    ctx.fill(CGRect(x: i * 320, y: 0, width: 320, height: 320))
}

let dest = CGImageDestinationCreateWithURL(input as CFURL, UTType.tiff.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
precondition(CGImageDestinationFinalize(dest))
func patch(_ image: CGImage, _ index: Int, _ space: CGColorSpace) -> [Float] {
    let c = CGContext(
        data: nil,
        width: 1,
        height: 1,
        bitsPerComponent: 32,
        bytesPerRow: 16,
        space: space,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents
            .rawValue | CGImageByteOrderInfo.order32Little.rawValue,
    )!
    c.setRenderingIntent(.relativeColorimetric)
    c.draw(
        image.cropping(to: CGRect(x: (index * 2 + 1) * image.width / 6, y: image.height / 2, width: 1, height: 1))!,
        in: CGRect(x: 0, y: 0, width: 1, height: 1),
    )
    return Array(UnsafeBufferPointer(start: c.data!.assumingMemoryBound(to: Float.self), count: 3))
}

let engine = try RedlampEngine(decoder: InProcessDecoder(), worker: true)
let info = try await engine.open(input)
for detail in [false, true] {
    for limit in [960, 480] {
        var settings = ExportSettings()
        settings.setFormat(.tiff)
        settings.bitDepth = 16
        settings.outputICC = .proPhoto
        settings.sharpening = .standard
        var edit = EditRecipe()
        edit.setPanel(.detail, on: detail)
        var request = settings.stillRequest(
            recipe: edit,
            source: input,
            size: info.pixelSize,
        )
        request.maxLongEdge = limit
        let intermediate = try await engine.renderStill(request)
        print(
            intermediate.colorSpace?.name as Any,
            intermediate.bitsPerComponent,
        )
        precondition(intermediate.colorSpace?.name == work.name && intermediate
            .bitsPerComponent == 16)
        request.workingGamutForICC = false
        let old = try await engine.renderStill(request)
        print(
            "input",
            patch(ctx.makeImage()!, 0, p3),
            "render",
            patch(intermediate, 0, linear),
            "legacy",
            patch(old, 0, linear),
        )
        let test = patch(intermediate, 0, p3).min()!
        print(limit, "min linear P3 before ICC", test, "previous", patch(old, 0, p3).min()!)
        precondition(test < -0.01 && patch(old, 0, p3).min()! >= -0.001)
        for format in [ExportFormat.tiff, .png] {
            settings.setFormat(format)
            settings.bitDepth = 16
            let data = try ImageExporter.encode(intermediate, settings: settings)
            let rendered = CGImageSourceCreateImageAtIndex(CGImageSourceCreateWithData(data as CFData, nil)!, 0, nil)!
            precondition(rendered.bitsPerComponent == 16)
            var maxError: Float = 0
            for i in 0 ..< 3 {
                let error = zip(patch(rendered, i, linear), patch(intermediate, i, linear)).map { abs($0 - $1) }.max()!
                maxError = max(error, maxError)
            }
            print(format, "max error", maxError, "min linear P3", patch(rendered, 0, p3).min()!)
            guard maxError < 0.005,
                  patch(rendered, 0, p3).min()! < -0.01 else { throw CocoaError(.fileReadCorruptFile) }
            try data.write(to: root.appending(path: "prophoto-\(detail)-\(limit).\(format.fileExtension)"))
        }
    }
}
