import CoreGraphics
import Foundation
import Synchronization
import VideoToolbox

/// SDR, display-encoded sRGB. One independent still per tile, with a discarded
/// border so that model padding cannot appear at the join.
public enum LocalEnlargement {
    public enum Failure: LocalizedError {
        case unavailable, memory, invalid
        public var errorDescription: String? {
            switch self {
            case .unavailable: String(localized: "The local enlargement model is unavailable on this Mac.")
            case .memory: String(localized: "Not enough memory for a 2× copy. Try a smaller image.")
            case .invalid: String(localized: "The enlargement did not produce a usable image.")
            }
        }
    }

    public struct Result: Sendable {
        public let image: CGImage
        public let factor: Int
    }

    /// Reserve memory for conversion, a retained output, PNG encoding and model scratch.
    public static func factor(
        width: Int,
        height: Int,
        requested: Int,
        budget: Int = Int(ProcessInfo.processInfo.physicalMemory / 8),
    ) throws -> Int {
        guard (1 ... 32768).contains(width), (1 ... 32768).contains(height),
              [2, 4].contains(requested) else { throw Failure.invalid }
        for f in [4, 2] where f <= requested {
            let count = width * height * f * f
            if max(width, height) * f <= 32768, count <= 256_000_000,
               count * 12 + width * height * 4 + 256 * 1024 * 1024 <= budget {
                return f
            }
        }
        throw Failure.memory
    }

    static let side = 384
    static let halo = 48
    static let stride = side - 2 * halo
}

// The simulator SDK does not include the hardware super-resolution scaler.
#if targetEnvironment(simulator)
    public extension LocalEnlargement {
        static func render(_: CGImage, requested _: Int, progress _: @Sendable (Double) -> Void = { _ in
        }) throws -> Result {
            try Task.checkCancellation()
            throw Failure.unavailable
        }
    }
#else
    public extension LocalEnlargement {
        static func render(_ image: CGImage, requested: Int, progress: @Sendable (Double) -> Void = { _ in
        }) throws -> Result {
            try Task.checkCancellation()
            let w = image.width, h = image.height
            let f = try factor(width: w, height: h, requested: requested)
            guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { throw Failure.invalid }
            func context(_ width: Int, _ height: Int) throws -> CGContext {
                guard let ctx = CGContext(
                    data: nil,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width * 4,
                    space: space,
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue,
                ) else { throw Failure.memory }
                return ctx
            }
            let src = try context(w, h)
            src.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            let dst = try context(w * f, h * f)
            guard let s = src.data?.assumingMemoryBound(to: UInt8.self),
                  let d = dst.data?.assumingMemoryBound(to: UInt8.self) else { throw Failure.memory }
            let monitor = DispatchSource.makeMemoryPressureSource(eventMask: [.critical], queue: .global())
            let critical = Mutex(false)
            monitor.setEventHandler { critical.withLock { $0 = true }}
            monitor.resume()
            defer { monitor.cancel() }
            var session = try Session()
            let total = ((w + stride - 1) / stride) * ((h + stride - 1) / stride)
            var completed = 0
            for y in Swift.stride(from: 0, to: h, by: stride) {
                for x in Swift.stride(from: 0, to: w, by: stride) {
                    try Task.checkCancellation()
                    guard !critical.withLock({ $0 }) else { throw Failure.memory }
                    try autoreleasepool {
                        for attempt in 0 ... 1 {
                            do {
                                try session.tile(x, y, w, h, s, d, f)
                                break
                            } catch
                                where attempt == 0 && (error as NSError)
                                .domain == "VTFrameProcessorErrorDomain" && (error as NSError).code == -19730 {
                                try Task.checkCancellation()
                                session = try Session()
                            }
                        }
                    }
                    completed += 1
                    progress(Double(completed) / Double(total))
                }
            }
            try Task.checkCancellation()
            guard let result = dst.makeImage() else { throw Failure.memory }
            return Result(image: result, factor: f)
        }

        private final class Session {
            let processor = VTFrameProcessor()
            let src: CVPixelBuffer
            let dst: CVPixelBuffer

            init() throws {
                guard let config = VTSuperResolutionScalerConfiguration(
                    frameWidth: side,
                    frameHeight: side,
                    scaleFactor: 4,
                    inputType: .image,
                    usePrecomputedFlow: false,
                    qualityPrioritization: .normal,
                    revision: .revision1,
                ),
                    config.configurationModelStatus == .ready else { throw Failure.unavailable }
                func buffer(_ size: Int, _ attributes: [String: Any]) throws -> CVPixelBuffer {
                    var attrs = attributes
                    attrs[kCVPixelBufferWidthKey as String] = size
                    attrs[kCVPixelBufferHeightKey as String] = size
                    var pixel: CVPixelBuffer?
                    guard CVPixelBufferCreate(
                        nil,
                        size,
                        size,
                        kCVPixelFormatType_64RGBAHalf,
                        attrs as CFDictionary,
                        &pixel,
                    ) == kCVReturnSuccess, let pixel else { throw Failure.memory }
                    return pixel
                }
                src = try buffer(side, config.sourcePixelBufferAttributes)
                dst = try buffer(side * 4, config.destinationPixelBufferAttributes)
                try processor.startSession(configuration: config)
            }

            deinit { processor.endSession() }

            func tile(
                _ x: Int,
                _ y: Int,
                _ w: Int,
                _ h: Int,
                _ s: UnsafePointer<UInt8>,
                _ d: UnsafeMutablePointer<UInt8>,
                _ f: Int,
            ) throws {
                guard CVPixelBufferLockBaseAddress(src, []) == kCVReturnSuccess else { throw Failure.memory }
                do {
                    defer { CVPixelBufferUnlockBaseAddress(src, []) }
                    guard let base = CVPixelBufferGetBaseAddress(src) else { throw Failure.memory }
                    for i in 0 ..< side {
                        let row = (base + i * CVPixelBufferGetBytesPerRow(src)).assumingMemoryBound(to: Float16.self)
                        let v = min(h - 1, max(0, y + i - halo))
                        for j in 0 ..< side {
                            let u = min(w - 1, max(0, x + j - halo))
                            for c in 0 ..< 3 {
                                row[j * 4 + c] = Float16(s[(v * w + u) * 4 + c]) / 255
                            }
                            row[j * 4 + 3] = 1
                        }
                    }
                }
                guard let source = VTFrameProcessorFrame(buffer: src, presentationTimeStamp: .zero),
                      let target = VTFrameProcessorFrame(buffer: dst, presentationTimeStamp: .zero),
                      let params = VTSuperResolutionScalerParameters(
                          sourceFrame: source,
                          previousFrame: nil,
                          previousOutputFrame: nil,
                          opticalFlow: nil,
                          submissionMode: .random,
                          destinationFrame: target,
                      ) else { throw Failure.invalid }
                let done = DispatchSemaphore(value: 0)
                let failure = Mutex<Error?>(nil)
                processor.process(parameters: params) { _, error in
                    failure.withLock { $0 = error }
                    done.signal()
                }
                done.wait()
                if let error = failure.withLock({ $0 }) {
                    throw error
                }
                try Task.checkCancellation()
                guard CVPixelBufferLockBaseAddress(dst, .readOnly) == kCVReturnSuccess else { throw Failure.memory }
                defer { CVPixelBufferUnlockBaseAddress(dst, .readOnly) }
                guard let base = CVPixelBufferGetBaseAddress(dst)?.assumingMemoryBound(to: Float16.self)
                else { throw Failure.memory }
                let pitch = CVPixelBufferGetBytesPerRow(dst) / 2
                let step = 4 / f
                for i in 0 ..< (min(stride, h - y) * f) {
                    let row = base + (halo * 4 + i * step) * pitch
                    for j in 0 ..< (min(stride, w - x) * f) {
                        let p = row + (halo * 4 + j * step) * 4
                        let q = d + ((y * f + i) * w * f + x * f + j) * 4
                        for c in 0 ..< 3 {
                            var value = Float(p[c])
                            if step ==
                                2 {
                                value = (value + Float(p[c + 4]) + Float(p[c + pitch]) + Float(p[c + pitch + 4])) * 0.25
                            }
                            guard value.isFinite else { throw Failure.invalid }
                            q[c] = UInt8((min(1, max(0, value)) * 255).rounded())
                        }
                        q[3] = 255
                    }
                }
            }
        }
    }
#endif
