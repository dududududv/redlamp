import CoreGraphics
import Foundation
import Testing
@testable import RedlampDocument

@Suite(.serialized) struct LocalEnlargementTests {
    @Test func memory() throws {
        #expect(try LocalEnlargement.factor(width: 3000, height: 2000, requested: 4, budget: 2_000_000_000) == 4)
        #expect(try LocalEnlargement.factor(width: 3000, height: 2000, requested: 4, budget: 900_000_000) == 2)
        #expect(throws: LocalEnlargement.Failure.memory) { try LocalEnlargement.factor(
            width: 9504,
            height: 6336,
            requested: 4,
            budget: 800_000_000,
        ) }
        #expect(throws: LocalEnlargement.Failure.invalid) { try LocalEnlargement.factor(
            width: Int.max,
            height: 1,
            requested: 4,
        ) }
    }

    private func ramp() throws -> CGImage {
        let ctx = try #require(CGContext(
            data: nil,
            width: 311,
            height: 293,
            bitsPerComponent: 8,
            bytesPerRow: 311 * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue,
        ))
        let p = try #require(ctx.data?.assumingMemoryBound(to: UInt8.self))
        for y in 0 ..< 293 {
            for x in 0 ..< 311 {
                let i = (y * 311 + x) * 4
                p[i] = UInt8(20 + x / 2)
                p[i + 1] = UInt8(15 + y / 2)
                p[i + 2] = 80
                p[i + 3] = 255
            }
        }
        return try #require(ctx.makeImage())
    }

    @Test func `joins and cancellation`() throws {
        let image = try ramp()
        do {
            for f in [2, 4] {
                let r = try LocalEnlargement.render(image, requested: f).image
                #expect(r.width == 311 * f && r.height == 293 * f)
                let data = try #require(r.dataProvider?.data)
                let p = try #require(CFDataGetBytePtr(data))
                let k = LocalEnlargement.stride * f
                var jump = 0
                for i in 0 ..< (293 * f) {
                    for c in 0 ..< 3 {
                        let a = i * r.bytesPerRow + k * 4 + c, b = k * r.bytesPerRow + i * 4 + c
                        jump = max(jump, abs(Int(p[a]) - Int(p[a - 4])), abs(Int(p[b]) - Int(p[b - r.bytesPerRow])))
                    }
                }
                print("Enlargement", f, "maximum join jump", jump)
                #expect(jump <= 4)
                #expect(abs(Int(p[0]) - 20) < 5 && abs(Int(p[1]) - 15) < 5)
                #expect(abs(Int(p[(r.height - 1) * r.bytesPerRow + (r.width - 1) * 4]) - 175) < 5)
            }
        } catch LocalEnlargement.Failure.unavailable { print("No installed VideoToolbox model") }
    }

    @Test func cancellation() async throws {
        let image = try ramp()
        let work = Task.detached {
            try LocalEnlargement.render(image, requested: 4) { _ in withUnsafeCurrentTask { $0?.cancel() }}
        }
        do { _ = try await work.value; Issue.record("Returned a cancelled image") }
        catch is CancellationError {}
        catch LocalEnlargement.Failure.unavailable {}
    }
}
