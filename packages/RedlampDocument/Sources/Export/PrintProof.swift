@preconcurrency import ColorSync
import CoreGraphics
import Foundation

/// Convert a bounded preview through the paper profile. The result is never an
/// edit or an input to export. Colour conversion and the gamut estimate both
/// use the embedded source space.
public enum PrintProof {
    public enum Failure: Error, LocalizedError {
        case invalidProfile, conversion
        public var errorDescription: String? {
            switch self {
            case .invalidProfile: String(localized: "Choose a valid RGB or CMYK ICC profile.")
            case .conversion: String(localized: "Could not convert this image using the selected profile.")
            }
        }
    }

    public enum Intent: String, CaseIterable, Sendable {
        case relative, perceptual, absolute
        public var name: String {
            switch self {
            case .relative: String(localized: "Relative Colorimetric")
            case .perceptual: String(localized: "Perceptual")
            case .absolute: String(localized: "Absolute Colorimetric")
            }
        }

        var rendering: String {
            switch self {
            case .relative: kColorSyncRenderingIntentRelative.takeUnretainedValue() as String
            case .perceptual: kColorSyncRenderingIntentPerceptual.takeUnretainedValue() as String
            case .absolute: kColorSyncRenderingIntentAbsolute.takeUnretainedValue() as String
            }
        }
    }

    public static func readProfile(_ url: URL) throws -> Data {
        let access = url.startAccessingSecurityScopedResource()
        defer {
            if access {
                url.stopAccessingSecurityScopedResource()
            }
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let limit = 16 << 20
        guard let bytes = try handle.read(upToCount: limit + 1), bytes.count <= limit,
              let space = CGColorSpace(iccData: bytes as CFData), [.rgb, .cmyk].contains(space.model) else {
            throw Failure.invalidProfile
        }
        return bytes
    }

    private static func draw(
        _ image: CGImage,
        space: CGColorSpace,
        intent: CGColorRenderingIntent,
    ) throws -> CGContext {
        let alpha: CGImageAlphaInfo = space.model == .cmyk ? .none : .noneSkipLast
        guard let context = CGContext(
            data: nil,
            width: image.width,
            height: image.height,
            bitsPerComponent: 8,
            bytesPerRow: image.width * 4,
            space: space,
            bitmapInfo: alpha.rawValue,
        ) else { throw Failure.conversion }
        context.setRenderingIntent(intent)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context
    }

    /// Highlight large colour changes on the relative round trip. This is a
    /// warning threshold in encoded Display P3, not a printer's gamut tag.
    public static func render(_ image: CGImage, paper: Data, intent: Intent, warnings: Bool) throws -> CGImage {
        guard let space = CGColorSpace(iccData: paper as CFData), [.cmyk, .rgb].contains(space.model),
              let display = CGColorSpace(name: CGColorSpace.displayP3) else { throw Failure.invalidProfile }
        guard let rgb = display.copyICCData(),
              let screen = ColorSyncProfileCreate(rgb, nil)?.takeRetainedValue(),
              let output = ColorSyncProfileCreate(paper as CFData, nil)?.takeRetainedValue()
        else { throw Failure.invalidProfile }
        let original = try draw(image, space: display, intent: .relativeColorimetric)
        func step(_ profile: ColorSyncProfile, _ toPCS: Bool, _ intent: Intent) -> [String: Any] {
            let direction = toPCS ? kColorSyncTransformDeviceToPCS : kColorSyncTransformPCSToDevice
            return [
                kColorSyncProfile.takeUnretainedValue() as String: profile,
                kColorSyncRenderingIntent.takeUnretainedValue() as String: intent.rendering,
                kColorSyncTransformTag.takeUnretainedValue() as String: direction!.takeUnretainedValue() as String,
            ]
        }
        func throughPaper(_ forward: Intent, _ backward: Intent) throws -> CGContext {
            let sequence = [
                step(screen, true, .relative),
                step(output, false, forward),
                step(output, true, backward),
                step(screen, false, .relative),
            ]
            let layout = UInt32(kColorSyncAlphaNoneSkipLast.rawValue)
            guard let transform = ColorSyncTransformCreate(sequence as CFArray, nil)?.takeRetainedValue(),
                  let result = CGContext(
                      data: nil,
                      width: image.width,
                      height: image.height,
                      bitsPerComponent: 8,
                      bytesPerRow: image.width * 4,
                      space: display,
                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue,
                  ),
                  let dst = result.data, let src = original.data,
                  ColorSyncTransformConvert(
                      transform,
                      image.width,
                      image.height,
                      dst,
                      kColorSync8BitInteger,
                      layout,
                      result.bytesPerRow,
                      src,
                      kColorSync8BitInteger,
                      layout,
                      original.bytesPerRow,
                      nil,
                  )
            else { throw Failure.conversion }
            return result
        }
        let result = try throughPaper(intent, .absolute)
        if warnings {
            let relative = try throughPaper(.relative, .relative)
            guard let pixels = result.data?.assumingMemoryBound(to: UInt8.self),
                  let a = original.data?.assumingMemoryBound(to: UInt8.self),
                  let b = relative.data?.assumingMemoryBound(to: UInt8.self) else { throw Failure.conversion }
            try withExtendedLifetime((original, relative)) {
                for row in 0 ..< image.height {
                    try Task.checkCancellation()
                    for x in 0 ..< image.width {
                        let i = (row * image.width + x) * 4
                        if abs(Int(a[i]) - Int(b[i])) > 10 || abs(Int(a[i + 1]) - Int(b[i + 1])) > 10 ||
                            abs(Int(a[i + 2]) - Int(b[i + 2])) > 10 {
                            pixels[i] = 255
                            pixels[i + 1] = 0
                            pixels[i + 2] = 190
                        }
                    }
                }
            }
        }
        guard let proof = result.makeImage() else { throw Failure.conversion }
        return proof
    }
}
