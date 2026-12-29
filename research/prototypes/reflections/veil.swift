// Offline glass experiment. Estimate a soft, neutral reflected layer from
// local dark pixels. Sharp reflections are deliberately left in the scene.
import CoreGraphics
import Foundation
import ImageIO

struct GlassPreview {
    let original: [UInt8]
    let width: Int
    let height: Int
    private let floor: [Float]
    private let columns: Int
    private let pitch = 36
    private(set) var amount: Float = 0
    private var history = [Float]()
    private static let linear = (0 ... 255).map { i -> Float in
        let s = Float(i) / 255
        return s <= 0.04045 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4)
    }

    init(_ rgba: [UInt8], width w: Int, height h: Int) {
        original = rgba
        width = w
        height = h
        let nx = (w - 1) / pitch + 2, ny = (h - 1) / pitch + 2
        columns = nx
        var grid = [Float]()
        for y in 0 ..< ny {
            for x in 0 ..< nx {
                let cx = min(w - 1, x * pitch), cy = min(h - 1, y * pitch)
                var histogram = [Int](repeating: 0, count: 256)
                var count = 0
                for v in max(0, cy - pitch) ... min(h - 1, cy + pitch) {
                    for u in max(0, cx - pitch) ... min(w - 1, cx + pitch) {
                        let i = (v * w + u) * 4
                        histogram[Int(min(rgba[i], rgba[i + 1], rgba[i + 2]))] += 1
                        count += 1
                    }
                }
                var k = 0, total = histogram[0]
                while k < 255, total * 20 < count {
                    k += 1; total += histogram[k]
                }
                grid.append(min(0.12, Self.linear[k] * 0.78))
            }
        }
        floor = grid
    }

    mutating func adjust(_ value: Float) {
        guard value.isFinite else { return }
        let next = min(1, max(0, value))
        guard next != amount else { return }
        history.append(amount)
        amount = next
    }

    mutating func undo() {
        if let last = history.popLast() {
            amount = last
        }
    }

    func pixels() -> [UInt8] {
        if amount == 0 {
            return original
        }
        var out = original
        for y in 0 ..< height {
            for x in 0 ..< width {
                let i = (y * width + x) * 4
                let k = y / pitch * columns + x / pitch
                let u = Float(x % pitch) / Float(pitch), v = Float(y % pitch) / Float(pitch)
                let a = floor[k] * (1 - u) + floor[k + 1] * u
                let b = floor[k + columns] * (1 - u) + floor[k + columns + 1] * u
                let veil = (a * (1 - v) + b * v) * amount
                let black = Self.linear[Int(min(original[i], original[i + 1], original[i + 2]))]
                let removal = veil * black / (black + veil + 0.0001)
                for c in 0 ... 2 {
                    let value = (Self.linear[Int(original[i + c])] - removal) / (1 - removal)
                    let code = value <= 0.0031308 ? value * 12.92 : 1.055 * pow(value, 1 / 2.4) - 0.055
                    out[i + c] = UInt8((min(1, max(0, code)) * 255).rounded())
                }
            }
        }
        return out
    }
}

enum Failure: Error { case invalidInput, save }
func check(_ url: URL) throws {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let flags = CGImageAlphaInfo.noneSkipLast.rawValue
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
              kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
              kCGImageSourceThumbnailMaxPixelSize: 900,
          ] as CFDictionary) else { throw Failure.invalidInput }
    let w = image.width, h = image.height
    guard let ctx = CGContext(
        data: nil,
        width: w,
        height: h,
        bitsPerComponent: 8,
        bytesPerRow: w * 4,
        space: space,
        bitmapInfo: flags,
    ) else { throw Failure.invalidInput }
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    let input = Array(UnsafeBufferPointer(start: ctx.data!.assumingMemoryBound(to: UInt8.self), count: w * h * 4))
    var preview = GlassPreview(input, width: w, height: h)
    for level: Float in [0, 0.5, 1] {
        preview.adjust(level)
        let data = preview.pixels()
        var added = 0, lost = 0, edges = 0
        for y in 1 ..< h {
            for x in 1 ..< w {
                let i = (y * w + x) * 4 + 1
                for j in [i - 4, i - 4 * w] {
                    let a = Int(input[i]) - Int(input[j]), b = Int(data[i]) - Int(data[j])
                    if abs(a) >= 40 {
                        edges += 1; if a * b <= 0 || abs(b) < 20 {
                            lost += 1
                        }
                    }
                    if abs(a) <= 2, abs(b) >= 15 {
                        added += 1
                    }
                }
            }
        }
        print(url.lastPathComponent, level, edges, lost, added)
        let path = url.deletingPathExtension().appendingPathExtension("\(Int(level * 100)).png")
        let bytes = NSMutableData()
        guard let provider = CGDataProvider(data: Data(data) as CFData),
              let output = CGImage(
                  width: w,
                  height: h,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: w * 4,
                  space: space,
                  bitmapInfo: CGBitmapInfo(rawValue: flags),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent,
              ),
              let dest = CGImageDestinationCreateWithData(bytes, "public.png" as CFString, 1, nil)
        else { throw Failure.save }
        CGImageDestinationAddImage(dest, output, nil)
        guard CGImageDestinationFinalize(dest) else { throw Failure.save }
        try (bytes as Data).write(to: path, options: .withoutOverwriting)
    }
    preview.undo()
    precondition(preview.amount == 0.5)
    preview.undo()
    precondition(preview.pixels() == input)
}

for path in CommandLine.arguments.dropFirst() {
    try check(URL(fileURLWithPath: path))
}
