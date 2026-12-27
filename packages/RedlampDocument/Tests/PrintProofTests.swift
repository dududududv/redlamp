import CoreGraphics
import Foundation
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
