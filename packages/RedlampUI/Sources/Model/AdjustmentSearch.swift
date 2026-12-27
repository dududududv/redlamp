import Foundation
import RedlampEngineAPI

/// Finds a Develop slider by its name, its panel, or the words people use for it (Lightroom's
/// older names among them). The command palette's slider rows, and ⌘F, search with it.
public enum AdjustmentSearch {
    public struct Result: Hashable, Identifiable, Sendable {
        public var parameter: ParameterID
        public var panel: PanelID

        public var id: ParameterID {
            parameter
        }

        /// Where the slider lives, for the second line.
        public var context: String {
            if let band = ColorBand.allCases.first(where: {
                [$0.hueParameter, $0.saturationParameter, $0.luminanceParameter].contains(parameter)
            }) {
                return "\(panel.title), \(band.name)"
            }
            if let range = GradingRange.allCases.first(where: {
                [$0.hueParameter, $0.saturationParameter, $0.luminanceParameter].contains(parameter)
            }) {
                return "\(panel.title), \(range.name)"
            }
            if let group = AdjustmentSearch.groups[parameter] {
                return "\(panel.title), \(group)"
            }
            return panel.title
        }
    }

    /// Live sliders in the Develop panels, in panel order.
    static let searchable: [Result] = PanelID.allCases.flatMap { panel in
        panel.parameters.filter(\.spec.availability.isLive).map { Result(parameter: $0, panel: panel) }
    }

    static func searchTerms(_ result: Result) -> [String] {
        [
            result.parameter.spec.label,
            result.parameter.displayName,
            result.context,
            result.parameter.rawValue.replacingOccurrences(of: ".", with: " "),
        ]
            + (synonyms[result.parameter] ?? [])
    }

    /// Groups within a panel, for the context line.
    static let groups: [ParameterID: String] = [
        .sharpenAmount: String(localized: "Sharpening"), .sharpenRadius: String(localized: "Sharpening"),
        .sharpenDetail: String(localized: "Sharpening"),
        .sharpenMasking: String(localized: "Sharpening"),
        .aiDenoise: String(localized: "Noise Reduction"),
        .noiseLuminance: String(localized: "Noise Reduction"),
        .noiseLuminanceDetail: String(localized: "Noise Reduction"),
        .noiseLuminanceContrast: String(localized: "Noise Reduction"),
        .noiseColor: String(localized: "Noise Reduction"),
        .noiseColorDetail: String(localized: "Noise Reduction"),
        .noiseColorSmoothness: String(localized: "Noise Reduction"),
        .vignetteAmount: String(localized: "Post-Crop Vignetting"),
        .vignetteMidpoint: String(localized: "Post-Crop Vignetting"),
        .vignetteRoundness: String(localized: "Post-Crop Vignetting"),
        .vignetteFeather: String(localized: "Post-Crop Vignetting"),
        .grainAmount: String(localized: "Grain"), .grainSize: String(localized: "Grain"),
        .grainRoughness: String(localized: "Grain"), .grainColor: String(localized: "Grain"),
        .halationAmount: String(localized: "Halation"), .halationSize: String(localized: "Halation"),
        .bloomAmount: String(localized: "Bloom"), .bloomSize: String(localized: "Bloom"),
        .leakAmount: String(localized: "Light Leak"), .leakWarmth: String(localized: "Light Leak"),
        .leakVariation: String(localized: "Light Leak"),
        .dustAmount: String(localized: "Dust & Scratches"), .scratchAmount: String(localized: "Dust & Scratches"),
        .frameStyle: String(localized: "Frame"), .frameSize: String(localized: "Frame"),
        .lensProfileDistortion: String(localized: "Profile"), .lensProfileVignetting: String(localized: "Profile"),
        .lensDistortion: String(localized: "Manual"),
        .lensVignetting: String(localized: "Manual"), .lensVignettingMidpoint: String(localized: "Manual"),
        .defringePurpleAmount: String(localized: "Defringe"), .defringePurpleHueLow: String(localized: "Defringe"),
        .defringePurpleHueHigh: String(localized: "Defringe"),
        .defringeGreenAmount: String(localized: "Defringe"), .defringeGreenHueLow: String(localized: "Defringe"),
        .defringeGreenHueHigh: String(localized: "Defringe"),
        .calibrationShadowsTint: String(localized: "Shadows"), .calibrationRedHue: String(localized: "Red Primary"),
        .calibrationRedSaturation: String(localized: "Red Primary"),
        .calibrationGreenHue: String(localized: "Green Primary"),
        .calibrationGreenSaturation: String(localized: "Green Primary"),
        .calibrationBlueHue: String(localized: "Blue Primary"),
        .calibrationBlueSaturation: String(localized: "Blue Primary"),
        .borderSize: String(localized: "Border"), .borderOffsetX: String(localized: "Border"),
        .borderOffsetY: String(localized: "Border"), .borderRatioWidth: String(localized: "Border"),
        .borderRatioHeight: String(localized: "Border"), .borderFrameNumber: String(localized: "Border"),
        .borderKeylineWidth: String(localized: "Keyline"),
        .borderKeylineGap: String(localized: "Keyline"),
    ]

    /// The words people use: Lightroom's current and older names, and plain descriptions.
    static let synonyms: [ParameterID: [String]] = [
        .temperature: ["white balance", "wb", "kelvin", "warm", "cool", "warmth"],
        .tint: ["white balance", "wb", "magenta", "green"],
        .exposure: ["brightness", "ev", "brighten", "darken", "exposure"],
        .contrast: ["punch", "flat"],
        .highlights: ["recovery", "highlight recovery", "bright areas"],
        .shadows: ["fill light", "fill", "lift", "dark areas"],
        .whites: ["white point", "white clipping"],
        .blacks: ["black point", "black clipping", "crush"],
        .texture: ["detail", "fine detail", "skin", "smooth"],
        .clarity: ["local contrast", "midtone contrast", "punch", "soften"],
        .dehaze: ["haze", "fog", "mist", "atmosphere", "smog"],
        .vibrance: ["color", "intensity", "muted", "saturation"],
        .saturation: ["color", "intensity", "vivid", "desaturate", "black and white"],
        .borderSize: ["border", "frame", "mat", "margin", "padding", "instagram", "no crop"],
        .borderOffsetY: ["border", "mat", "bottom margin", "position"],
        .borderOffsetX: ["border", "mat", "position"],
        .borderKeylineWidth: ["border", "keyline", "stroke", "line"],
        .borderKeylineGap: ["border", "keyline", "stroke"],
        .borderFrameNumber: ["border", "film", "edge print", "frame number", "rebate"],
        .curveHighlights: ["curve", "tone curve", "parametric"],
        .curveLights: ["curve", "tone curve", "parametric"],
        .curveDarks: ["curve", "tone curve", "parametric"],
        .curveShadows: ["curve", "tone curve", "parametric"],
        .sharpenAmount: ["sharpening", "sharpen", "sharpness", "crisp"],
        .sharpenRadius: ["sharpening", "sharpen", "sharpness"],
        .sharpenDetail: ["sharpening", "sharpen", "halo"],
        .sharpenMasking: ["sharpening", "sharpen", "edge mask"],
        .aiDenoise: ["raw", "noise reduction", "denoise", "pmrid", "降噪"],
        .noiseLuminance: ["noise", "noise reduction", "nr", "denoise", "grainy", "luminance noise"],
        .noiseLuminanceDetail: ["noise", "noise reduction", "nr", "denoise"],
        .noiseLuminanceContrast: ["noise", "noise reduction", "nr", "denoise"],
        .noiseColor: ["noise", "noise reduction", "nr", "denoise", "color noise", "chroma noise"],
        .noiseColorDetail: ["noise", "noise reduction", "nr", "color noise"],
        .noiseColorSmoothness: ["noise", "noise reduction", "nr", "color noise", "mottling"],
        .vignetteAmount: ["vignette", "vignetting", "corners", "edges"],
        .vignetteMidpoint: ["vignette", "vignetting"],
        .vignetteRoundness: ["vignette", "vignetting"],
        .vignetteFeather: ["vignette", "vignetting", "soft"],
        .grainAmount: ["grain", "film grain", "film"],
        .grainSize: ["grain", "film grain"],
        .grainRoughness: ["grain", "film grain"],
        .grainColor: ["grain", "film grain", "color grain", "chroma grain"],
        .halationAmount: ["halation", "glow", "film", "cinestill", "red glow"],
        .halationSize: ["halation", "glow"],
        .bloomAmount: ["bloom", "glow", "diffusion", "mist", "pro-mist", "soft"],
        .bloomSize: ["bloom", "glow", "diffusion", "mist"],
        .leakAmount: ["light leak", "leak", "flare", "vintage", "lomo"],
        .leakWarmth: ["light leak", "leak"],
        .leakVariation: ["light leak", "leak"],
        .dustAmount: ["dust", "specks", "dirt", "vintage", "film"],
        .scratchAmount: ["scratches", "scratch", "vintage", "film", "projector"],
        .frameStyle: ["frame", "border", "rebate", "sprocket", "film border", "slide mount"],
        .frameSize: ["frame", "border"],
        .gradeBlending: ["split toning", "color grading", "toning"],
        .gradeBalance: ["split toning", "color grading", "toning"],
        .defringePurpleAmount: ["defringe", "fringe", "fringing", "purple fringe", "chromatic aberration", "ca"],
        .defringeGreenAmount: ["defringe", "fringe", "fringing", "green fringe", "chromatic aberration", "ca"],
        .calibrationShadowsTint: ["calibration", "camera calibration", "shadow tint", "shadows"],
        .calibrationRedHue: ["calibration", "camera calibration", "primaries", "red primary"],
        .calibrationRedSaturation: ["calibration", "camera calibration", "primaries", "red primary"],
        .calibrationGreenHue: ["calibration", "camera calibration", "primaries", "green primary"],
        .calibrationGreenSaturation: ["calibration", "camera calibration", "primaries", "green primary"],
        .calibrationBlueHue: ["calibration", "camera calibration", "primaries", "blue primary"],
        .calibrationBlueSaturation: ["calibration", "camera calibration", "primaries", "blue primary"],
    ].merging(mixerAndGradingSynonyms) { $0 + $1 }

    private static var mixerAndGradingSynonyms: [ParameterID: [String]] {
        var result: [ParameterID: [String]] = [:]
        for band in ColorBand.allCases {
            result[band.hueParameter] = ["hsl", String(localized: "color mixer"), "hue"]
            result[band.saturationParameter] = ["hsl", String(localized: "color mixer"), "saturation"]
            result[band.luminanceParameter] = ["hsl", String(localized: "color mixer"), "luminance"]
        }
        for range in GradingRange.allCases {
            for parameter in [range.hueParameter, range.saturationParameter, range.luminanceParameter] {
                result[parameter] = [
                    String(localized: "split toning"),
                    String(localized: "color grading"),
                    "toning",
                    String(localized: "color wheels"),
                ]
            }
        }
        return result
    }
}
