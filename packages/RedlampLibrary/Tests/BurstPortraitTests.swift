import CoreGraphics
import Foundation
import RedlampDocument
import Testing
@testable import RedlampLibrary

struct BurstPortraitTests {
    @Test func `overlapping portraits`() async throws {
        let url = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "tests/fixtures/cameras/Nikon_D810_sRAW.NEF")
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let preview = await BurstPortrait.preview(url, scheduler: WorkScheduler(canRunBackground: { true }))
        let image = try #require(preview)
        #expect(max(image.width, image.height) <= 1280)
        let result = BurstPortrait.inspect(image)
        #expect(result == .multiple)
    }

    @Test func conservative() {
        func check(
            _ left: Double?,
            _ right: Double?,
            yaw: Double = 0,
            width: Double = 120,
            mouth: Double? = nil,
        ) -> BurstPortrait {
            BurstPortrait.classify(width: width, confidence: 1, yaw: yaw, left: left, right: right, mouth: mouth)
        }
        #expect(check(0.08, 0.10) == .possibleBlink)
        #expect(check(0.08, 0.34) == .uncertain)
        #expect(check(0.08, 0.10, yaw: 0.79) == .uncertain)
        #expect(check(0.08, 0.10, width: 72) == .uncertain)
        #expect(check(nil, 0.12) == .uncertain)
        let first = check(0.3, 0.32, mouth: 0.06)
        #expect(first.expressionDiffers(from: check(0.31, 0.35, mouth: 0.4)))
        #expect(!first.expressionDiffers(from: check(0.31, 0.35, mouth: 0.2)))
        #expect(!first.expressionDiffers(from: .multiple))
    }

    @Test func `rotated eye`() throws {
        let points = [CGPoint(x: 0, y: 0), CGPoint(x: 12, y: 8), CGPoint(x: 20, y: 20), CGPoint(x: 8, y: 12)]
        let ratio = try #require(BurstPortrait.aperture(points))
        #expect(abs(ratio - 0.2) < 0.001)
        #expect(BurstPortrait.aperture(Array(repeating: .zero, count: 5)) == nil)
    }
}
