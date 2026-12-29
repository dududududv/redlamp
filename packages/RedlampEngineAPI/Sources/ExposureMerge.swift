import CoreGraphics
import Foundation

/// A worker owns the source sessions, leaving the editor and its edit history untouched.
public protocol ExposureMerging: EditingEngine {
    func panorama(_ sources: [URL]) async throws -> ExposureComposite
    func mergeExposures(_ sources: [URL], reference: Int?) async throws -> ExposureComposite
}

public struct ExposureComposite: Sendable {
    public let image: CGImage
    public let hdr: CGImage
    public let reference: Int
    public let stops: [Double]
    public let correlations: [Double]

    public init(image: CGImage, hdr: CGImage, reference: Int, stops: [Double], correlations: [Double]) {
        self.image = image
        self.hdr = hdr
        self.reference = reference
        self.stops = stops
        self.correlations = correlations
    }
}
