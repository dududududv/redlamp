import CoreGraphics
import Foundation
import ImageIO
import RedlampEngineAPI
import Testing
@testable import RedlampDocument

struct ExportWatermarkTests {
    private func bitmap(_ w: Int, _ h: Int) throws -> CGContext {
        try #require(CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
        ))
    }

    @Test func `logo alpha and placement`() throws {
        let logo = try bitmap(40, 20)
        logo.setFillColor(CGColor(gray: 1, alpha: 0.5))
        logo.fill(CGRect(x: 0, y: 0, width: 40, height: 20))
        let data = NSMutableData()
        let dest = try #require(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        try CGImageDestinationAddImage(dest, #require(logo.makeImage()), nil)
        #expect(CGImageDestinationFinalize(dest))
        var mark = ExportWatermark()
        mark.logo = data as Data
        mark.opacity = 0.5
        for (w, h) in [(640, 400), (400, 640), (640, 120)] {
            for corner in ExportWatermark.Corner.allCases {
                mark.corner = corner
                let size = CGSize(width: w, height: h)
                let rect = mark.placement(in: size, aspect: 2)
                #expect(CGRect(origin: .zero, size: size).contains(rect))
                let proof = try mark.preview(size: size, date: nil)
                let blank = try #require(bitmap(w, h).makeImage())
                let file = try mark.apply(to: blank, date: nil)
                let a = try #require(proof.dataProvider?.data) as Data
                let b = try #require(file.dataProvider?.data) as Data
                #expect(a == b)
                let centre = (h - 1 - Int(rect.midY)) * file.bytesPerRow + Int(rect.midX) * 4
                #expect((62 ... 66).contains(Int(b[centre + 3])))
            }
        }
    }

    @Test func `date and crop`() throws {
        var recipe = EditRecipe()
        recipe.crop = CropRect(left: 0.25, top: 0, right: 0.75, bottom: 1)
        var settings = ExportSettings()
        let cropped = settings.sizingSource(recipe: recipe, size: PixelSize(width: 800, height: 600))
        #expect(cropped == PixelSize(width: 400, height: 600))
        var mark = ExportWatermark()
        mark.text = "摄影 {date}"
        let date = Date(timeIntervalSince1970: 43200)
        #expect(try mark.credit(date) == "摄影 1970年1月1日")
        #expect(throws: ExportWatermark.Failure.self) { try mark.credit(nil) }
        settings.watermark = mark
        settings.setFormat(.png)
        let blank = try #require(bitmap(400, 600).makeImage())
        let encoded = try ImageExporter.encode(blank, settings: settings, captureDate: date)
        let input = try #require(CGImageSourceCreateWithData(encoded as CFData, nil))
        let output = try #require(CGImageSourceCreateImageAtIndex(input, 0, nil))
        let ctx = try bitmap(400, 600)
        ctx.draw(output, in: CGRect(x: 0, y: 0, width: 400, height: 600))
        let rgba = try #require(ctx.data).assumingMemoryBound(to: UInt8.self)
        var ink = 0
        for index in 0 ..< 400 * 600 where rgba[index * 4 + 3] > 0 {
            ink += 1
            #expect(index % 400 > 280 && index % 400 < 395 && index / 400 > 540 && index / 400 < 595)
        }
        #expect(ink > 10)
        mark.logo = Data([1, 2, 3])
        #expect(throws: ExportWatermark.Failure.self) {
            try mark.preview(size: CGSize(width: 20, height: 20), date: nil)
        }
    }
}
