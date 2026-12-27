import CoreGraphics
import CoreText
import Foundation
import ImageIO

/// Single-line credit or transparent logo in final, post-crop coordinates.
/// Presets embed the logo so re-export never needs to reopen a source file.
public struct ExportWatermark: Codable, Hashable, Sendable {
    public enum Corner: String, Codable, CaseIterable, Sendable {
        case topLeft, topRight, bottomLeft, bottomRight
        public var name: String {
            switch self {
            case .topLeft: String(localized: "Top Left")
            case .topRight: String(localized: "Top Right")
            case .bottomLeft: String(localized: "Bottom Left")
            case .bottomRight: String(localized: "Bottom Right")
            }
        }
    }

    public var text = "©"
    public var font = "Helvetica"
    public var logo: Data?
    public var corner = Corner.bottomRight
    public var opacity = 0.8
    public var width = 0.22
    public init() {}

    public enum Failure: LocalizedError {
        case invalidLogo, invalidText, missingDate, rendering
        public var errorDescription: String? {
            switch self {
            case .invalidLogo: String(localized: "Choose a PNG up to 1 MB and 4096 pixels per side.")
            case .invalidText: String(localized: "Enter a credit of up to 160 characters.")
            case .missingDate: String(localized: "This photo has no capture date for the watermark.")
            case .rendering: String(localized: "Could not render the watermark.")
            }
        }
    }

    public mutating func loadLogo(_ url: URL) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let bytes = try handle.read(upToCount: 1_048_577) else { throw Failure.invalidLogo }
        _ = try Self.image(bytes)
        logo = bytes
    }

    private static func image(_ bytes: Data) throws -> CGImage {
        guard bytes.count <= 1_048_576,
              let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              CGImageSourceGetType(source) as String? == "public.png",
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int,
              (1 ... 4096).contains(w), (1 ... 4096).contains(h),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { throw Failure.invalidLogo }
        return image
    }

    public var usesFallback: Bool {
        logo == nil && !(CTFontManagerCopyAvailablePostScriptNames() as? [String] ?? []).contains(font)
    }

    func credit(_ captureDate: Date?) throws -> String {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.count <= 160, !value.contains(where: \.isNewline) else { throw Failure.invalidText }
        guard value.contains("{date}") else { return value }
        guard let captureDate else { throw Failure.missingDate }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy年M月d日"
        return value.replacingOccurrences(of: "{date}", with: formatter.string(from: captureDate))
    }

    func placement(in canvas: CGSize, aspect: CGFloat) -> CGRect {
        let inset = min(canvas.width, canvas.height) * 0.035
        let w = min(canvas.width * max(0.05, min(width, 0.8)), canvas.height * 0.32 * aspect)
        let h = w / aspect
        return CGRect(
            x: corner == .topLeft || corner == .bottomLeft ? inset : canvas.width - w - inset,
            y: corner == .bottomLeft || corner == .bottomRight ? inset : canvas.height - h - inset,
            width: w,
            height: h,
        )
    }

    /// A transparent placement proof and the file share this exact drawing path.
    private func draw(in context: CGContext, date: Date?) throws {
        let canvas = CGSize(width: context.width, height: context.height)
        context.setAlpha(max(0, min(opacity, 1)))
        context.interpolationQuality = .high
        if let logo {
            let stamp = try Self.image(logo)
            context.draw(stamp, in: placement(in: canvas, aspect: CGFloat(stamp.width) / CGFloat(stamp.height)))
            return
        }
        let type = CTFontCreateWithName((usesFallback ? "Helvetica" : font) as CFString, 100, nil)
        let string = try NSAttributedString(string: credit(date), attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): type,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1),
        ])
        let line = CTLineCreateWithAttributedString(string)
        let ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        guard ink.width > 0, ink.height > 0 else { throw Failure.invalidText }
        let rect = placement(in: canvas, aspect: ink.width / ink.height)
        context.translateBy(x: rect.minX, y: rect.minY)
        context.scaleBy(x: rect.width / ink.width, y: rect.height / ink.height)
        context.textPosition = CGPoint(x: -ink.minX, y: -ink.minY)
        CTLineDraw(line, context)
    }

    public func preview(size: CGSize, date: Date?) throws -> CGImage {
        guard let ctx = CGContext(
            data: nil,
            width: max(1, Int(size.width)),
            height: max(1, Int(size.height)),
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
        )
        else { throw Failure.rendering }
        try draw(in: ctx, date: date)
        guard let result = ctx.makeImage() else { throw Failure.rendering }
        return result
    }

    func apply(to image: CGImage, date: Date?) throws -> CGImage {
        guard let space = image.colorSpace,
              let ctx = CGContext(
                  data: nil,
                  width: image.width,
                  height: image.height,
                  bitsPerComponent: image.bitsPerComponent,
                  bytesPerRow: 0,
                  space: space,
                  bitmapInfo: image.bitmapInfo.rawValue,
              )
        else { throw Failure.rendering }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        try draw(in: ctx, date: date)
        guard let result = ctx.makeImage() else { throw Failure.rendering }
        return result
    }
}
