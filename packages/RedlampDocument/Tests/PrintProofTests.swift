import CoreGraphics
import Foundation
import ImageIO
import RedlampEngineAPI
import Testing
@testable import RedlampDocument

struct PrintProofTests {
    @Test func `paper simulation is reversible and never changes the input or normal export`() throws {
        let p3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let ctx = try #require(CGContext(
            data: nil,
            width: 256,
            height: 8,
            bitsPerComponent: 8,
            bytesPerRow: 1024,
            space: p3,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue,
        ))
        for i in 0 ..< 256 {
            ctx.setFillColor(red: CGFloat(i) / 255, green: CGFloat(i % 16) / 15, blue: CGFloat(i % 8) / 7, alpha: 1)
            ctx.fill(CGRect(x: i, y: 0, width: 1, height: 8))
        }
        let source = try #require(ctx.makeImage())
        let paper = try #require(CGColorSpace(name: CGColorSpace.genericCMYK)?.copyICCData() as Data?)
        let normal = try ImageExporter.encode(source, settings: ExportSettings())
        func pixels(_ profile: Data, _ intent: PrintProof.Intent, _ warning: Bool = false) throws -> Data {
            let result = try PrintProof.render(source, paper: profile, intent: intent, warnings: warning)
            return try #require(result.dataProvider?.data as Data?)
        }
        let relative = try pixels(paper, .relative)
        let absolute = try pixels(paper, .absolute)
        let perceptual = try pixels(paper, .perceptual)
        // Generic CMYK uses identical tables for these intents on macOS.
        // Check an installed multitable press profile separately below.
        #expect(absolute.count == relative.count && perceptual.count == relative.count)
        let gamut = try pixels(paper, .relative, true)
        #expect(relative != gamut)
        #expect(try pixels(paper, .relative) == relative)
        #expect(throws: PrintProof.Failure.self) { try pixels(Data([0]), .relative) }
        let second = try #require(CGColorSpace(name: CGColorSpace.sRGB)?.copyICCData() as Data?)
        #expect(try pixels(second, .relative) != relative)
        if let path = ProcessInfo.processInfo.environment["REDLAMP_PAPER_ICC"] {
            let extra = try PrintProof.readProfile(URL(filePath: path))
            let secondPaper = try pixels(extra, .relative)
            let changed = zip(secondPaper, relative).count { $0 != $1 }
            print("PROOF second profile changed bytes", changed)
            #expect(changed > 0)
            let altered = try pixels(extra, .perceptual)
            let differences = zip(secondPaper, altered).count { $0 != $1 }
            print("PROOF press intent changes", differences)
            #expect(differences > 0)
        }
        print(
            "PROOF intent changes",
            zip(relative, absolute).count { $0 != $1 },
            zip(relative, perceptual).count { $0 != $1 },
            "warning changes",
            zip(relative, gamut).count { $0 != $1 },
        )
        #expect(try ImageExporter.encode(source, settings: ExportSettings()) == normal)
    }
}

struct ExportICCTests {
    @Test func `only a final ICC transform requests a tagged working gamut intermediate`() {
        var settings = ExportSettings()
        settings.setFormat(.png)
        settings.colorSpace = .sRGB
        settings.bitDepth = 8
        func request() -> StillRequest {
            settings.stillRequest(
                recipe: EditRecipe(),
                source: URL(filePath: "/sample"),
                size: PixelSize(width: 960, height: 320),
            )
        }
        #expect(!request().workingGamutForICC)
        #expect(request().bitsPerComponent == 8)
        for destination in [ExportICC.adobeRGB, .proPhoto] {
            settings.outputICC = destination
            #expect(request().workingGamutForICC)
            #expect(request().bitsPerComponent == 16)
        }
        settings.outputICC = nil
        #expect(!request().workingGamutForICC && request().colorSpace == .sRGB)
    }

    @Test func `16 bit output transforms primaries and retains its profile`() throws {
        let src = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try #require(CGContext(
            data: nil,
            width: 5,
            height: 1,
            bitsPerComponent: 16,
            bytesPerRow: 0,
            space: src,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGImageByteOrderInfo.order16Little.rawValue,
        ))
        for (
            i,
            c,
        ) in [[0.45, 0.45, 0.45], [0.7, 0.32, 0.44], [0.3, 0.65, 0.45], [0.2, 0.35, 0.67], [0.49, 0.512, 0.498]]
            .enumerated() {
            ctx.setFillColor(red: c[0], green: c[1], blue: c[2], alpha: 1)
            ctx.fill(CGRect(x: i, y: 0, width: 1, height: 1))
        }
        let source = try #require(ctx.makeImage())
        var settings = ExportSettings()
        settings.setFormat(.tiff)
        settings.tiffCompression = .none
        settings.bitDepth = 16
        let custom = try ExportICC.load(URL(filePath: "/System/Library/ColorSync/Profiles/DCI(P3) RGB.icc"))
        for (key, profile) in [("adobe", ExportICC.adobeRGB), ("romm", .proPhoto), ("custom", custom)] {
            settings.outputICC = profile
            let saved = try JSONEncoder().encode(settings)
            #expect(try JSONDecoder().decode(ExportSettings.self, from: saved) == settings)
            for type in [ExportFormat.tiff, .png] {
                settings.setFormat(type)
                settings.bitDepth = 16
                let data = try ImageExporter.encode(source, settings: settings)
                let decoder = try #require(CGImageSourceCreateWithData(data as CFData, nil))
                let output = try #require(CGImageSourceCreateImageAtIndex(decoder, 0, nil))
                #expect(output.bitsPerComponent == 16)
                // ImageIO can return an unnamed space for a tagged Adobe RGB PNG.
                // Compare the actual profile transform, not its optional alias.
                let actual = try #require(output.colorSpace)
                let expected = try profile.space()
                let reference = try #require(CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
                for patch: [CGFloat] in [[0.75, 0.3, 0.2, 1], [0.3, 0.8, 0.25, 1], [0.2, 0.25, 0.8, 1]] {
                    func value(_ space: CGColorSpace) throws -> [CGFloat] {
                        try #require(CGColor(colorSpace: space, components: patch)?.converted(
                            to: reference,
                            intent: .relativeColorimetric,
                            options: nil,
                        )?.components)
                    }
                    let difference = try zip(value(actual), value(expected)).map { abs($0 - $1) }.max()
                    #expect(try #require(difference) < 0.001)
                }
                if let folder = ProcessInfo.processInfo.environment["REDLAMP_ICC_FIXTURES"] {
                    try data.write(to: URL(filePath: folder).appending(path: key + "." + type.fileExtension))
                }
            }
        }
        settings.outputICC = .custom(name: "broken", profile: Data([0]))
        #expect(throws: PrintProof.Failure.self) { try ImageExporter.encode(source, settings: settings) }
    }
}
