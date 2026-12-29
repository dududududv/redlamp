import CoreGraphics
import Foundation

/// Normalised inverse depth. A stack can run either direction, a camera
/// disparity map is already white-near. Keep the source samples immutable.
public struct LensDepth: Sendable {
    public enum Layer: Int, CaseIterable, Sendable { case image, near, subject, far }
    public enum Failure: LocalizedError {
        case missing
        public var errorDescription: String? {
            String(
                localized: "No usable depth. Choose a photo with embedded depth, a focus stack, or install a depth model in Settings.",
            )
        }
    }

    public let width: Int
    public let height: Int
    public let values: [UInt8]
    public private(set) var plane: UInt8
    public private(set) var reversed: Bool
    private var undoStack: [UInt8] = []
    public var canUndo: Bool {
        !undoStack.isEmpty
    }

    public var focus: Float {
        Float(reversed ? 255 - plane : plane) / 255
    }

    public init(image: CGImage, reversed: Bool = false) throws {
        let w = image.width, h = image.height
        guard (1 ... 8192).contains(w), (1 ... 8192).contains(h), w * h <= 16_777_216,
              let ctx = CGContext(
                  data: nil,
                  width: w,
                  height: h,
                  bitsPerComponent: 8,
                  bytesPerRow: w,
                  space: CGColorSpaceCreateDeviceGray(),
                  bitmapInfo: CGImageAlphaInfo.none.rawValue,
              ) else { throw Failure.missing }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let raw = ctx.data?.assumingMemoryBound(to: UInt8.self) else { throw Failure.missing }
        try self.init(
            width: w,
            height: h,
            values: Array(UnsafeBufferPointer(start: raw, count: w * h)),
            reversed: reversed,
        )
    }

    public init(width: Int, height: Int, values: [UInt8], reversed: Bool = false) throws {
        guard (1 ... 8192).contains(width), (1 ... 8192).contains(height), width * height == values.count,
              let lo = values.min(), let hi = values.max(), hi - lo >= 8 else { throw Failure.missing }
        self.width = width
        self.height = height
        self.values = values
        self.reversed = reversed
        plane = values[height / 2 * width + width / 2]
    }

    public mutating func pick(x: Double, y: Double) {
        guard (0 ... 1).contains(x), (0 ... 1).contains(y) else { return }
        let next = values[min(height - 1, Int(y * Double(height))) * width + min(width - 1, Int(x * Double(width)))]
        if next != plane {
            undoStack.append(plane)
            plane = next
        }
    }

    public mutating func undo() {
        if let last = undoStack.popLast() {
            plane = last
        }
    }

    public mutating func reverse() {
        reversed.toggle()
    }

    public func layer(at index: Int) -> Layer {
        let d = (Int(values[index]) - Int(plane)) * (reversed ? -1 : 1)
        if abs(d) <= 18 {
            return .subject
        }
        return d > 0 ? .near : .far
    }

    public func mask(_ layer: Layer) -> CGImage? {
        guard layer != .image else { return nil }
        let bytes = values.indices.map { self.layer(at: $0) == layer ? UInt8.max : 0 }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 8,
            bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent,
        )
    }
}

public protocol LensBlurRendering: Sendable {
    func lensBlur(_ photo: CGImage, depth: LensDepth, radius: Float) async throws -> CGImage
}
