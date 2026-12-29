import CoreGraphics
import Foundation
import RedlampEngineAPI
import Testing
@testable import RedlampEngine

struct LensBlurTests {
    @Test func planes() throws {
        var depth = try LensDepth(width: 3, height: 2, values: [0, 128, 255, 10, 120, 235])
        #expect(depth.layer(at: 0) == .far && depth.layer(at: 1) == .subject && depth.layer(at: 2) == .near)
        for layer in [LensDepth.Layer.near, .subject, .far] {
            #expect(depth.mask(layer) != nil)
        }
        depth.reverse()
        #expect(depth.layer(at: 0) == .near && depth.layer(at: 2) == .far)
        depth.pick(x: 1, y: 1)
        #expect(depth.plane == 235)
        depth.pick(x: 0, y: 0)
        #expect(depth.plane == 0)
        depth.pick(x: .nan, y: 0)
        depth.undo()
        #expect(depth.plane == 235)
        depth.undo()
        #expect(depth.plane == 120 && !depth.canUndo)
        #expect(throws: LensDepth.Failure.missing) { try LensDepth(width: 2, height: 2, values: [0, 2, 1, 1]) }
        #expect(throws: LensDepth.Failure.missing) { try LensDepth(width: 1, height: 1, values: []) }
    }
}

extension LensBlurTests {
    @Test func aperture() async throws {
        let engine = try RedlampEngine()
        let w = 517, h = 233
        var depths = [UInt8](repeating: 0, count: w * h)
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0 ..< h {
            for x in 0 ..< w {
                let i = y * w + x
                let hair = x == 32 + y / 6
                let hole = abs(x - 140) < 6 && abs(y - 107) < 6
                let window = (96 ... 280).contains(x) && (58 ... 154).contains(y) && !hole && !(180 ..< 243).contains(x)
                let sharp = hair || window
                depths[i] = sharp ? 255 : 0
                pixels[i * 4] = sharp ? 255 : 0
                pixels[i * 4 + 1] = y == 110 && x == 384 ? 255 : 0
                pixels[i * 4 + 2] = sharp ? 0 : 120
                pixels[i * 4 + 3] = 255
            }
        }
        let map = try LensDepth(width: w, height: h, values: depths)
        #expect(map.focus == 1)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let image = try #require(CGImage(
            width: w,
            height: h,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: w * 4,
            space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: CGDataProvider(data: Data(pixels) as CFData)!,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent,
        ))
        let zero = try await engine.lensBlur(image, depth: map, radius: 0)
        #expect(zero === image)
        let blurred = try await engine.lensBlur(image, depth: map, radius: 9)
        let data = try #require(blurred.dataProvider?.data)
        let p = try #require(CFDataGetBytePtr(data))
        var worst = 0, disc = 0
        for i in depths.indices {
            let j = i / w * blurred.bytesPerRow + i % w * 4
            worst = max(worst, abs(Int(p[j]) - Int(pixels[i * 4])), abs(Int(p[j + 2]) - Int(pixels[i * 4 + 2])))
            if p[j + 1] > 0 {
                disc += 1
            }
        }
        print("Lens blur edge error", worst, "aperture area", disc)
        #expect(worst <= 1)
        #expect((230 ... 300).contains(disc))
        #expect(p[110 * blurred.bytesPerRow + 384 * 4 + 1] == p[116 * blurred.bytesPerRow + 384 * 4 + 1])
    }
}
