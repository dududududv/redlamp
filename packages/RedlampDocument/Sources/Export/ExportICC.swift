import CoreGraphics
import Foundation

/// A final output transform, applied exactly once before ImageIO encoding.
/// The profile travels with a local preset, never as a path to read on import.
public enum ExportICC: Sendable, Hashable, Codable {
    case adobeRGB
    case proPhoto
    case custom(name: String, profile: Data)

    public var name: String {
        switch self {
        case .adobeRGB: "Adobe RGB (1998)"
        case .proPhoto: "ProPhoto RGB"
        case let .custom(name, _): name
        }
    }

    public static func load(_ url: URL) throws -> ExportICC {
        let bytes = try PrintProof.readProfile(url)
        let profile = ExportICC.custom(name: url.lastPathComponent, profile: bytes)
        _ = try profile.space()
        return profile
    }

    func space() throws -> CGColorSpace {
        let selected: CGColorSpace?
        switch self {
        case .adobeRGB: selected = CGColorSpace(name: CGColorSpace.adobeRGB1998)
        case .proPhoto: selected = CGColorSpace(name: CGColorSpace.rommrgb)
        case let .custom(_, bytes):
            guard bytes.count <= 16 << 20 else { throw PrintProof.Failure.invalidProfile }
            selected = CGColorSpace(iccData: bytes as CFData)
        }
        guard let selected, selected.model == .rgb,
              selected.supportsOutput else { throw PrintProof.Failure.invalidProfile }
        return selected
    }

    func convert(_ image: CGImage, bits: Int) throws -> CGImage {
        let output = try space()
        let alpha: CGImageAlphaInfo = switch image.alphaInfo {
        case .first, .last, .premultipliedFirst, .premultipliedLast: .premultipliedLast
        default: .noneSkipLast
        }
        let order = bits == 16 ? CGImageByteOrderInfo.order16Little.rawValue : 0
        guard let ctx = CGContext(
            data: nil,
            width: image.width,
            height: image.height,
            bitsPerComponent: bits,
            bytesPerRow: 0,
            space: output,
            bitmapInfo: alpha.rawValue | order,
        ) else { throw PrintProof.Failure.conversion }
        ctx.setBlendMode(.copy)
        ctx.setRenderingIntent(.relativeColorimetric)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let result = ctx.makeImage() else { throw PrintProof.Failure.conversion }
        return result
    }
}
