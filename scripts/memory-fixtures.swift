import CoreGraphics
import Foundation
import ImageIO

// Reproduce the engine-only pressure test. Each synthetic frame has distinct colour values.
// Pass a new, empty directory. Never overwrite photographs or an earlier fixture set.
guard CommandLine.arguments.count == 2 else { exit(2) }
let target = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
for (count, width, height, folder) in [(100, 6192, 4128, "large"), (1000, 1024, 684, "small")] {
    let directory = target.appending(path: folder)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    for index in 0 ..< count {
        try autoreleasepool {
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(
                      data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue,
                  )
            else { throw CocoaError(.fileWriteUnknown) }
            for stripe in 0 ..< 128 {
                context.setFillColor(
                    red: CGFloat((stripe * 13 + index) % 256) / 255,
                    green: CGFloat((stripe * 33 + index / 4) % 256) / 255,
                    blue: CGFloat((41 * stripe + index / 255) % 256) / 255, alpha: 1,
                )
                context.fill(CGRect(x: stripe * width / 128, y: 0, width: width / 128 + 1, height: height))
            }
            let url = directory.appending(path: String(format: "%04d.jpg", index))
            guard let output = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil),
                  let image = context.makeImage() else { throw CocoaError(.fileWriteUnknown) }
            CGImageDestinationAddImage(output, image, nil)
            guard CGImageDestinationFinalize(output) else { throw CocoaError(.fileWriteUnknown) }
        }
    }
}
