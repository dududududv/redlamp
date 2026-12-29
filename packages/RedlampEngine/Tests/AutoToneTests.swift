import CoreGraphics
import Foundation
import ImageIO
import Metal
import RedlampEngineAPI
import Testing
@testable import RedlampEngine

/// Auto Settings (`ImageAnalysis.autoTone`): the exposure the midtones ask for, held back where
/// Highlights couldn't keep the brightest tones from clipping (#325).
struct AutoToneTests {
    @Test func `cropped RAW excludes the opposite half even when rotated`() {
        let dark = SIMD3<Float>(repeating: 0.04)
        let bright = SIMD3<Float>(repeating: 0.85)
        let image = AnalysisImage(width: 4, height: 2, pixels: [dark, dark, bright, bright, dark, dark, bright, bright])
        for orientation in [0, 6] {
            let size = orientation == 0 ? PixelSize(width: 4, height: 2) : PixelSize(width: 2, height: 4)
            var recipe = EditRecipe()
            recipe.crop = orientation == 0
                ? CropRect(left: 0, top: 0, right: 0.5, bottom: 1)
                : CropRect(left: 0, top: 0, right: 1, bottom: 0.5)
            let map = GeometryMap(recipe: recipe, imageSize: size, lens: nil)
            var metered: [SIMD3<Float>] = []
            ImageAnalysis.meter(image, orientation: orientation, geometry: map) { metered.append($0) }
            #expect(metered == Array(repeating: dark, count: 4))
        }
    }

    @Test func `blank RAW frames keep their existing edits`() {
        let black = Array(repeating: Float(1e-5), count: 999)
        #expect(ImageAnalysis.autoTone(luminances: black + [1], peaks: black + [1]).isEmpty)
    }

    /// A shaded foreground under a blue sky, whose blue channel is twice its luminance.
    @Test func `a sky the midtones would push past white keeps its detail`() throws {
        let values = ImageAnalysis.autoTone(
            luminances: Array(repeating: 0.03, count: 85) + Array(repeating: 0.4, count: 15),
            peaks: Array(repeating: 0.04, count: 85) + Array(repeating: 0.8, count: 15),
        )
        let exposure = try #require(values[.exposure])
        let highlights = try #require(values[.highlights])
        // The midtones alone ask for +1.48 EV, which takes the sky's blue to 2.2: past white.
        #expect(exposure < 1.48)
        #expect(highlights == -80)
        #expect(values[.contrast] == nil && values[.vibrance] == nil)
        let blue = 0.8 * pow(2, exposure + 1.25 * highlights / 100)
        #expect(blue <= 1.01, "the sky's blue reaches \(blue)")
    }

    @Test func `lights in a dark scene don't keep it dark`() throws {
        let values = ImageAnalysis.autoTone(
            luminances: Array(repeating: 0.004, count: 98) + Array(repeating: 3, count: 2),
            peaks: Array(repeating: 0.005, count: 98) + Array(repeating: 4, count: 2),
        )
        // The midtones ask for the most Auto gives, +3 EV; the lights take 1 EV of it back.
        #expect(try #require(values[.exposure]) == 2)
    }

    @Test func `with nothing bright the exposure is the midtones' own`() throws {
        let values = ImageAnalysis.autoTone(
            luminances: Array(repeating: 0.05, count: 100),
            peaks: Array(repeating: 0.07, count: 100),
        )
        #expect(try #require(values[.exposure]) == 1.34)
        #expect(try #require(values[.highlights]) == 0)
    }

    /// A dark track, a saturated car and isolated specular reflections. All rows in
    /// the synthetic preview are the same so JPEG subsampling doesn't dominate the test.
    private func preview(track: UInt8, red: UInt8, glint: Bool = true) throws -> CGImage {
        var row: [UInt8] = []
        for x in 0 ..< 1000 {
            if glint, x == 999 {
                row += [255, 255, 255, 255]
            } else if x < 50 {
                row += [red, track / 2, 0, 255]
            } else {
                row += [track, track, track, 255]
            }
        }
        let data = Data(Array(repeating: row, count: 128).joined())
        let provider = try #require(CGDataProvider(data: data as CFData))
        return try #require(CGImage(
            width: 1000, height: 128, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: row.count,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false,
            intent: .defaultIntent,
        ))
    }

    @Test func `display meter respects the brightest channel and ignores glints`() throws {
        let photo = try preview(track: 37, red: 228)
        let values = ImageAnalysis.autoTone(preview: photo, recipe: EditRecipe())
        let exposure = try #require(values[.exposure])
        #expect(exposure > 0 && exposure < 0.3)
        #expect(values.count == 1)
        let dim = try preview(track: 37, red: 70)
        let lift = ImageAnalysis.autoTone(preview: dim, recipe: EditRecipe())
        #expect(try #require(lift[.exposure]) >= 1)
        let black = try preview(track: 0, red: 0, glint: false)
        #expect(ImageAnalysis.autoTone(preview: black, recipe: EditRecipe()).isEmpty)
    }

    @Test func `backlit photos keep the whites and existing shadow edits`() throws {
        let photo = try preview(track: 50, red: 255)
        var edit = EditRecipe()
        let values = ImageAnalysis.autoTone(preview: photo, recipe: edit)
        #expect(values[.exposure] == 0)
        #expect(try #require(values[.shadows]) > 0)
        edit[.shadows] = -35
        #expect(ImageAnalysis.autoTone(preview: photo, recipe: edit)[.shadows] == nil)
    }

    @Test(.enabled(if: MTLCreateSystemDefaultDevice() != nil))
    func `jpeg meter preserves converted tones and does not compound`() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".jpg")
        defer { try? FileManager.default.removeItem(at: url) }
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil))
        try CGImageDestinationAddImage(destination, preview(track: 64, red: 239), nil)
        try #require(CGImageDestinationFinalize(destination))
        let engine = try RedlampEngine()
        _ = try await engine.open(url)
        var edit = EditRecipe()
        edit[.highlights] = 3
        edit[.shadows] = -35
        edit[.whites] = -44
        edit[.blacks] = -25
        edit[.curveDarks] = -14
        let first = await engine.autoTone(for: edit)
        #expect(first.count == 1)
        edit[.exposure] = try #require(first[.exposure])
        #expect(await engine.autoTone(for: edit) == first)
    }

    @Test func `subject metering follows the cropped image and ignores invalid boxes`() throws {
        // Top right is the dark subject. Vision coordinates start at bottom left.
        let width = 80, height = 60
        var pixels = [UInt16]()
        for y in 0 ..< height {
            for x in 0 ..< width {
                let v: UInt16 = y < height / 2 && x >= width / 2 ? 12000 : 40000
                pixels += [v, v, v, 65535]
            }
        }
        let data = pixels.withUnsafeBytes { Data($0) }
        let provider = try #require(CGDataProvider(data: data as CFData))
        let image = try #require(CGImage(
            width: width,
            height: height,
            bitsPerComponent: 16,
            bitsPerPixel: 64,
            bytesPerRow: width * 8,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
                .union(.byteOrder16Little),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent,
        ))
        let all = try #require(ToneReading(image))
        let portrait = try #require(ToneReading(
            image,
            attention: CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.5),
            face: true,
        ))
        let outside = try #require(ToneReading(
            image,
            attention: CGRect(x: 2, y: 1, width: 0.5, height: 0.5),
            face: true,
        ))
        #expect(outside.subject == nil && !outside.face)
        #expect(outside.proposal(raw: [:]) == all.proposal(raw: [:]))
        #expect(abs((portrait.subject ?? 1) - 12000.0 / 65535) < 0.001)
        #expect(try #require(portrait.proposal(raw: [:])[.exposure]) > 0)
        #expect(try #require(all.proposal(raw: [:])[.exposure]) < 0)
    }

    @Test func `low key recovery respects black level, faces and highlights`() throws {
        func reading(
            _ level: UInt16,
            floor: UInt16 = 1600,
            peak: UInt16 = 61000,
            face: Bool = false,
        ) throws -> ToneReading {
            let pixels = (0 ..< 100).flatMap { i -> [UInt16] in
                let value = i < 10 ? floor : i == 99 ? peak : level
                return [value, value, value, UInt16.max]
            }
            let data = pixels.withUnsafeBytes { Data($0) }
            let provider = try #require(CGDataProvider(data: data as CFData))
            let image = try #require(CGImage(
                width: 10, height: 10, bitsPerComponent: 16, bitsPerPixel: 64, bytesPerRow: 80,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue).union(.byteOrder16Little),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent,
            ))
            return try #require(ToneReading(image, attention: CGRect(x: 0, y: 0, width: 1, height: 1), face: face))
        }
        let dark = try reading(10000)
        let current = try reading(11000)
        let next = try #require(dark.lowKeyLift(over: current, settings: [.exposure: 0.25, .shadows: 10]))
        #expect(try #require(next[.shadows]) > 10)
        #expect(next[.exposure] == 0.25)
        #expect(try dark.acceptsLowKey(reading(12000), over: current))
        #expect(try !dark.acceptsLowKey(reading(12000, floor: 4500), over: current))
        #expect(try !dark.acceptsLowKey(reading(12000, peak: .max), over: current))
        #expect(try reading(10000, face: true).lowKeyLift(over: current, settings: [:]) == nil)
        #expect(try reading(39000).lowKeyLift(over: current, settings: [:]) == nil)
    }

    /// The samples' skies clipped after Auto: the X-T5 (the X-T50's sensor, as in #325) 1.6% of
    /// the photo, the Z 8 9.8%, where the camera's exposure clipped none.
    static let skies = ["Fujifilm_X-T5.RAF", "Nikon_Z-8.NEF"]
        .map { CameraGoldenTests.root.appending(path: "tests/fixtures/cameras/\($0)") }
        .filter { FileManager.default.fileExists(atPath: $0.path) }

    @Test(.enabled(if: EngineSmokeTests.canRender && !skies.isEmpty), .serialized, arguments: skies)
    func `Auto Settings doesn't blow out a bright sky`(sample: URL) async throws {
        let engine = try RedlampEngine()
        _ = try await engine.open(sample)
        var auto = EditRecipe()
        for (parameter, value) in await engine.autoTone(for: auto) {
            auto[parameter] = value
        }
        let before = try await Self.clippedShare(engine, EditRecipe())
        let after = try await Self.clippedShare(engine, auto)
        #expect(
            after <= before + 0.001,
            "\(sample.lastPathComponent): \(after * 100)% clipped, \(before * 100)% before",
        )
    }

    /// The share of the photo the clipping warning marks: a channel at 0.998 or more, in Display P3.
    static func clippedShare(_ engine: RedlampEngine, _ recipe: EditRecipe) async throws -> Double {
        let image = try await engine.renderStill(StillRequest(
            recipe: recipe, maxLongEdge: 512, colorSpace: .displayP3, bitsPerComponent: 16,
        ))
        let data = try #require(image.dataProvider?.data as Data?)
        let count = image.width * image.height
        let clipped = data.withUnsafeBytes { bytes in
            let channels = bytes.assumingMemoryBound(to: UInt16.self)
            return (0 ..< count).count { index in
                max(channels[index * 4], channels[index * 4 + 1], channels[index * 4 + 2]) >= UInt16(0.998 * 65535)
            }
        }
        return Double(clipped) / Double(count)
    }
}
