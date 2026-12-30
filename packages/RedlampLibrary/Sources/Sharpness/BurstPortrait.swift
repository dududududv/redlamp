import CoreGraphics
import Foundation
import RedlampDocument
import RedlampEngineAPI
import Vision

/// A transient hint for two frames the photographer is comparing. No face
/// coordinates, identifiers, or biometric information go into the index.
public enum BurstPortrait: Equatable, Sendable {
    case unknown, multiple, uncertain, possibleBlink
    case visible(mouthOpen: Bool?)

    public func expressionDiffers(from other: Self) -> Bool {
        guard case let .visible(a?) = self, case let .visible(b?) = other else { return false }
        return a != b
    }

    /// Only the upright review preview. Never develop a RAW for the popover.
    public static func preview(_ url: URL, scheduler: WorkScheduler) async -> CGImage? {
        guard url.isFileURL, !Task.isCancelled else { return nil }
        let edge = 1280
        if SupportedFormats.isRaw(url) {
            guard let data = try? NSData(contentsOf: url, options: .alwaysMapped), !Task.isCancelled else { return nil }
            let jpeg = await LargestPreview.largestJPEG(in: data)
            return try? await scheduler.run(.background) {
                guard !Task.isCancelled else { return nil }
                if let jpeg {
                    return EmbeddedPreviews.thumbnail(
                        ofJPEG: jpeg,
                        edge: edge,
                        orientation: PhotoMetadataReader.read(url: url)?.orientation,
                    )
                }
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
                return CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: edge,
                ] as CFDictionary)
            }
        }
        return try? await scheduler.run(.background) { StoreThumbnailMaker.imageIO(url, nil, edge) }
    }

    public static func inspect(_ image: CGImage) -> Self {
        let request = VNDetectFaceLandmarksRequest()
        do { try VNImageRequestHandler(cgImage: image).perform([request]) } catch { return .unknown }
        guard let faces = request.results, let face = faces.first else { return .unknown }
        guard faces.count == 1 else { return .multiple }
        let size = CGSize(width: image.width, height: image.height)
        func aspect(_ region: VNFaceLandmarkRegion2D?) -> Double? {
            guard let points = region?.pointsInImage(imageSize: size) else { return nil }
            return aperture(points)
        }
        return classify(
            width: face.boundingBox.width * size.width,
            confidence: face.confidence,
            yaw: face.yaw?.doubleValue,
            left: aspect(face.landmarks?.leftEye),
            right: aspect(face.landmarks?.rightEye),
            mouth: aspect(face.landmarks?.innerLips),
        )
    }

    static func classify(
        width: Double,
        confidence: Float,
        yaw: Double?,
        left: Double?,
        right: Double?,
        mouth: Double?,
    ) -> Self {
        guard width >= 96, confidence >= 0.9, let yaw, abs(yaw) <= 0.45, let left, let right,
              (0 ... 0.65).contains(left), (0 ... 0.65).contains(right) else { return .uncertain }
        if max(left, right) < 0.16 {
            return .possibleBlink
        }
        guard min(left, right) >= 0.23 else { return .uncertain }
        guard let mouth, (0 ... 0.85).contains(mouth) else { return .visible(mouthOpen: nil) }
        return .visible(mouthOpen: mouth >= 0.30 ? true : mouth <= 0.12 ? false : nil)
    }

    /// Span perpendicular to the longest chord. Unlike an axis-aligned
    /// bounding box it doesn't turn an inclined, closed eye into an open one.
    static func aperture(_ points: [CGPoint]) -> Double? {
        guard points.count >= 4 else { return nil }
        var length = 0.0, height = 0.0
        for p in points {
            for q in points {
                let dx = q.x - p.x, dy = q.y - p.y
                let span = hypot(dx, dy)
                guard span > length else { continue }
                length = span
                let offsets = points.map { ($0.x - p.x) * dy - ($0.y - p.y) * dx }
                height = ((offsets.max() ?? 0) - (offsets.min() ?? 0)) / span
            }
        }
        return length >= 10 ? height / length : nil
    }
}
