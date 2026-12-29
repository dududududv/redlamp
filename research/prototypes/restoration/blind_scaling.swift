// A synthetic held-out chart keeps the original pixel grid and the glyphs known.
// Run once with "prepare", run vt_superres.swift, then run with "shuffle".
import Accelerate
import CoreGraphics
import CoreText
import Foundation
import ImageIO

let root = URL(fileURLWithPath: CommandLine.arguments[2])
let width = 768, height = 384
let space = CGColorSpace(name: CGColorSpace.sRGB)!
let flags = CGImageAlphaInfo.noneSkipLast.rawValue
func chart() -> [UInt8] {
    let ctx = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: space,
        bitmapInfo: flags,
    )!
    func box(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ color: CGColor) {
        ctx.setFillColor(color)
        ctx.fill(CGRect(x: x, y: y, width: w, height: h))
    }
    let ink = CGColor(red: 0.08, green: 0.095, blue: 0.12, alpha: 1)
    let white = CGColor(gray: 0.96, alpha: 1)
    let orange = CGColor(red: 1, green: 0.42, blue: 0.07, alpha: 1)
    func line(_ text: String, _ x: CGFloat, _ y: CGFloat, _ size: CGFloat, _ color: CGColor, _ bold: Bool = false) {
        let font = CTFontCreateWithName((bold ? "HelveticaNeue-BoldItalic" : "HelveticaNeue") as CFString, size, nil)
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
        ]
        ctx.textPosition = CGPoint(x: x, y: y)
        CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes)), ctx)
    }
    box(0, 0, width, height, ink)
    box(14, 263, 740, 106, orange)
    line("81", 30, 277, 92, ink, true)
    line("04   63   27   99", 185, 295, 52, ink, true)
    line("33  68  88  11", 593, 318, 19, ink, true)
    line("8 0 6 9 3 5 2 7", 605, 288, 13, ink, true)
    box(14, 128, 740, 128, white)
    for (i, size) in [24, 18, 14, 11, 9].enumerated() {
        line(
            "A7CR   |   100–400 mm   /   1/1600   /   ISO 800   /   PIT LANE",
            29,
            221 - CGFloat(i * 21),
            CGFloat(size),
            ink,
        )
    }
    for (k, period) in [2, 3, 4, 5, 6, 8, 12].enumerated() {
        for y in 14 ..< 114 {
            for x in 0 ..< 96 where (x + y / 4) % period < period / 2 {
                box(14 + k * 107 + x, y, 1, 1, white)
            }
        }
    }
    return Array(UnsafeBufferPointer(start: ctx.data!.assumingMemoryBound(to: UInt8.self), count: width * height * 4))
}

func scale(_ input: [UInt8], _ w: Int, _ h: Int, _ dw: Int, _ dh: Int) -> [UInt8] {
    var out = [UInt8](repeating: 0, count: dw * dh * 4)
    input.withUnsafeBytes { src in
        out.withUnsafeMutableBytes { dst in
            var a = vImage_Buffer(
                data: UnsafeMutableRawPointer(mutating: src.baseAddress!),
                height: vImagePixelCount(h),
                width: vImagePixelCount(w),
                rowBytes: w * 4,
            )
            var b = vImage_Buffer(
                data: dst.baseAddress!,
                height: vImagePixelCount(dh),
                width: vImagePixelCount(dw),
                rowBytes: dw * 4,
            )
            precondition(vImageScale_ARGB8888(&a, &b, nil, vImage_Flags(kvImageHighQualityResampling)) ==
                kvImageNoError)
        }
    }
    return out
}

func write(_ pixels: [UInt8], _ name: String) {
    let image = CGImage(
        width: width,
        height: height,
        bitsPerComponent: 8,
        bitsPerPixel: 32,
        bytesPerRow: width * 4,
        space: space,
        bitmapInfo: CGBitmapInfo(rawValue: flags),
        provider: CGDataProvider(data: Data(pixels) as CFData)!,
        decode: nil,
        shouldInterpolate: false,
        intent: .defaultIntent,
    )!
    let dest = CGImageDestinationCreateWithURL(
        root.appendingPathComponent(name + ".png") as CFURL,
        "public.png" as CFString,
        1,
        nil,
    )!
    CGImageDestinationAddImage(dest, image, nil)
    precondition(CGImageDestinationFinalize(dest))
}

let reference = chart()
let low = scale(reference, width, height, width / 2, height / 2)
if CommandLine.arguments[1] == "prepare" {
    let samples = low.enumerated().compactMap { i, x in i % 4 == 3 ? nil : Float(x) / 255 }
    var data = [UInt32(width / 2), UInt32(height / 2)].withUnsafeBytes { Data($0) }
    data.append(samples.withUnsafeBytes { Data($0) })
    try data.write(to: root.appendingPathComponent("input/chart.bin"))
} else {
    let start = Date()
    let ordinary = scale(low, width / 2, height / 2, width, height)
    let elapsed = Date().timeIntervalSince(start)
    let vt = try Data(contentsOf: root.appendingPathComponent("out/chart.bin"))
    precondition(vt.count == 8 + 4 * width * height * 3 * 4)
    let rgb = vt.withUnsafeBytes { Array($0.bindMemory(to: Float.self).dropFirst(2)) }
    var enhanced = [UInt8](repeating: 255, count: width * height * 4)
    for y in 0 ..< height {
        for x in 0 ..< width {
            for c in 0 ..< 3 {
                let i = (y * width * 4 + x * 2) * 3 + c
                let j = i + width * 6
                let average = (rgb[i] + rgb[i + 3] + rgb[j] + rgb[j + 3]) / 4
                precondition(average.isFinite)
                enhanced[(y * width + x) * 4 + c] = UInt8((max(0, min(1, average)) * 255).rounded())
            }
        }
    }
    var reveal = "vImage seconds \(elapsed)\n"
    for (i, entry) in [("Original", reference), ("VideoToolbox", enhanced), ("vImage", ordinary)].shuffled()
        .enumerated() {
        let label = ["A", "B", "C"][i]
        write(entry.1, label)
        reveal += "\(label) \(entry.0)"
        for range in [0 ..< 128, 128 ..< 256, 256 ..< 384] {
            var error = 0.0
            for p in range.lowerBound * width ..< range.upperBound * width {
                for c in 0 ..< 3 {
                    let d = Double(entry.1[p * 4 + c]) - Double(reference[p * 4 + c])
                    error += d * d
                }
            }
            reveal += String(format: " %.2f", 10 * log10(Double(range.count * width * 3) * 255 * 255 / error))
        }
        reveal += "\n"
    }
    try reveal.write(to: root.appendingPathComponent("key.txt"), atomically: true, encoding: .utf8)
}
