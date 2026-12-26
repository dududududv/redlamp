import Foundation
import RedlampEngineAPI

public extension ParameterID {
    /// The slider's name where its panel isn't in view: "Exposure", "Orange Saturation",
    /// "Shadows Hue", "Grain Size". History steps and the command palette use it.
    var displayName: String {
        let label = spec.label
        if let band = ColorBand.allCases.first(where: { $0.hueParameter == self }) {
            return String(localized: "\(String(describing: band.name)) Hue")
        }
        if let band = ColorBand.allCases.first(where: { $0.saturationParameter == self }) {
            return String(localized: "\(String(describing: band.name)) Saturation")
        }
        if let band = ColorBand.allCases.first(where: { $0.luminanceParameter == self }) {
            return String(localized: "\(String(describing: band.name)) Luminance")
        }
        if let range = GradingRange.allCases.first(where: {
            [$0.hueParameter, $0.saturationParameter, $0.luminanceParameter].contains(self)
        }) {
            return "\(range.name) \(label)"
        }
        if let name = Self.names[self] {
            return name
        }
        if let group = AdjustmentSearch.groups[self] {
            return "\(group) \(label)"
        }
        if PanelID.toneCurve.parameters.contains(self) {
            return String(localized: "Curve \(String(describing: label))")
        }
        return label
    }

    /// Lightroom's own names where "group label" would read oddly.
    private static let names: [ParameterID: String] = [
        .noiseLuminance: String(localized: "Luminance Noise Reduction"),
        .noiseLuminanceDetail: String(localized: "Luminance Detail"),
        .noiseLuminanceContrast: String(localized: "Luminance Contrast"),
        .noiseColor: String(localized: "Color Noise Reduction"),
        .noiseColorDetail: String(localized: "Color Detail"),
        .noiseColorSmoothness: String(localized: "Color Smoothness"),
        .vignetteAmount: String(localized: "Vignette Amount"),
        .vignetteMidpoint: String(localized: "Vignette Midpoint"),
        .vignetteRoundness: String(localized: "Vignette Roundness"),
        .vignetteFeather: String(localized: "Vignette Feather"),
        .vignetteHighlights: String(localized: "Vignette Highlights"),
    ]
}
