import Foundation

/// How a parameter's value is displayed.
public enum ValueFormat: Sendable, Hashable {
    /// `+25`, `0`, `-40`
    case signedInteger
    /// `25`
    case integer
    /// `+0.50` with the given number of fraction digits.
    case signedDecimal(Int)
    /// `1.0` with the given number of fraction digits.
    case decimal(Int)
    /// `5500`
    case kelvin
}

/// The visual style of a slider track. The UI renders these; the colors live here so
/// the engine and the UI agree on what a band looks like.
public enum TrackStyle: Sendable, Hashable {
    case plain
    case temperature
    case tint
    case hue(ColorBand)
    case saturation(ColorBand)
    case luminance(ColorBand)
    case gradingHue
    case monochrome
}

/// How slider position maps to value.
public enum SliderScale: Sendable, Hashable {
    case linear
    /// Linear in mireds (1e6 / kelvin), which is how color temperature is perceived.
    case mired
}

/// Whether the engine renders a parameter yet.
public enum Availability: Sendable, Hashable {
    case live
    /// Present in the UI for layout fidelity, rendered in a later phase.
    case planned(phase: String)

    public var isLive: Bool {
        if case .live = self {
            return true
        }
        return false
    }
}

public struct ParameterSpec: Sendable, Hashable, Identifiable {
    public let id: ParameterID
    public let label: String
    public let range: ClosedRange<Double>
    public let defaultValue: Double
    /// Keyboard step (arrow keys); Shift multiplies it by ten.
    public let step: Double
    public let format: ValueFormat
    public let track: TrackStyle
    public let scale: SliderScale
    public let availability: Availability

    public init(
        _ id: ParameterID,
        _ label: String,
        range: ClosedRange<Double> = -100 ... 100,
        default defaultValue: Double = 0,
        step: Double = 1,
        format: ValueFormat = .signedInteger,
        track: TrackStyle = .plain,
        scale: SliderScale = .linear,
        availability: Availability = .live,
    ) {
        self.id = id
        self.label = label
        self.range = range
        self.defaultValue = defaultValue
        self.step = step
        self.format = format
        self.track = track
        self.scale = scale
        self.availability = availability
    }

    /// Whether the slider is centred on zero, which draws a centre tick.
    public var isBipolar: Bool {
        range.lowerBound < 0 && range.upperBound > 0
    }

    public func clamp(_ value: Double) -> Double {
        min(max(value, range.lowerBound), range.upperBound)
    }

    /// Normalised slider position in 0...1 for a value.
    public func position(for value: Double) -> Double {
        switch scale {
        case .linear:
            return (clamp(value) - range.lowerBound) / (range.upperBound - range.lowerBound)
        case .mired:
            let lo = 1e6 / range.upperBound
            let hi = 1e6 / range.lowerBound
            let mired = 1e6 / clamp(value)
            return 1 - (mired - lo) / (hi - lo)
        }
    }

    /// The value at a normalised slider position in 0...1.
    public func value(atPosition position: Double) -> Double {
        let t = min(max(position, 0), 1)
        switch scale {
        case .linear:
            return range.lowerBound + t * (range.upperBound - range.lowerBound)
        case .mired:
            let lo = 1e6 / range.upperBound
            let hi = 1e6 / range.lowerBound
            return 1e6 / (hi - t * (hi - lo))
        }
    }

    /// Snaps a value to the parameter's display precision.
    public func quantize(_ value: Double) -> Double {
        let clamped = clamp(value)
        switch format {
        case .signedInteger, .integer: return clamped.rounded()
        case .kelvin: return (clamped / 50).rounded() * 50
        case let .signedDecimal(digits), let .decimal(digits):
            let scale = pow(10, Double(digits))
            return (clamped * scale).rounded() / scale
        }
    }

    public func formatted(_ value: Double) -> String {
        switch format {
        case .signedInteger:
            let rounded = Int(value.rounded())
            return rounded > 0 ? "+\(rounded)" : "\(rounded)"
        case .integer:
            return "\(Int(value.rounded()))"
        case let .signedDecimal(digits):
            let text = String(format: "%.\(digits)f", value)
            return value > 0.5 / pow(10, Double(digits)) ? "+\(text)" : text
        case let .decimal(digits):
            return String(format: "%.\(digits)f", value)
        case .kelvin:
            return "\(Int((value / 50).rounded() * 50))"
        }
    }

    /// Parses user-typed text back into a value: a number or arithmetic (`+ - * /`, parentheses),
    /// where `x` is `current`, so "x+10" or "x/2" adjust what's there. A trailing unit (K, %, EV)
    /// is ignored.
    public func parse(_ text: String, current: Double? = nil) -> Double? {
        Self.evaluate(text, current: current).map(clamp)
    }

    /// The number typed text stands for, by `parse`'s rules, before it is clamped to a range.
    public static func evaluate(_ text: String, current: Double? = nil) -> Double? {
        var expression = text.lowercased().filter { !$0.isWhitespace }
        for unit in ["ev", "k", "%", "°", "px"] where expression.hasSuffix(unit) {
            expression.removeLast(unit.count)
        }
        var parser = ExpressionParser(characters: Array(expression), variable: current)
        guard let value = parser.parse(), value.isFinite else { return nil }
        return value
    }
}

/// A small recursive-descent parser for value fields.
private struct ExpressionParser {
    let characters: [Character]
    let variable: Double?
    var index = 0

    mutating func parse() -> Double? {
        guard let value = sum(), index == characters.count else { return nil }
        return value
    }

    private var next: Character? {
        index < characters.count ? characters[index] : nil
    }

    private mutating func sum() -> Double? {
        guard var value = product() else { return nil }
        while let op = next, op == "+" || op == "-" {
            index += 1
            guard let right = product() else { return nil }
            value = op == "+" ? value + right : value - right
        }
        return value
    }

    private mutating func product() -> Double? {
        guard var value = unary() else { return nil }
        while let op = next, op == "*" || op == "/" || op == "×" || op == "÷" {
            index += 1
            guard let right = unary() else { return nil }
            value = op == "*" || op == "×" ? value * right : value / right
        }
        return value
    }

    private mutating func unary() -> Double? {
        if let sign = next, sign == "+" || sign == "-" {
            index += 1
            return unary().map { sign == "-" ? -$0 : $0 }
        }
        return primary()
    }

    private mutating func primary() -> Double? {
        if next == "(" {
            index += 1
            guard let value = sum(), next == ")" else { return nil }
            index += 1
            return value
        }
        if next == "x" {
            index += 1
            return variable
        }
        let start = index
        while let c = next, c.isNumber || c == "." || c == "," {
            index += 1
        }
        return Double(String(characters[start ..< index]).replacingOccurrences(of: ",", with: "."))
    }
}

public extension ParameterID {
    var spec: ParameterSpec {
        ParameterCatalog.specs[self]!
    }
}

public enum ParameterCatalog {
    public static let all: [ParameterSpec] = basic + colorBands + gradingRanges + others

    private static let basic: [ParameterSpec] = [
        ParameterSpec(
            .temperature, String(localized: "Temp"), range: 2000 ... 50000, default: 5500, step: 50,
            format: .kelvin, track: .temperature, scale: .mired,
        ),
        ParameterSpec(.tint, String(localized: "Tint"), range: -150 ... 150, track: .tint),
        ParameterSpec(.wbShiftRed, String(localized: "Red Shift")),
        ParameterSpec(.wbShiftBlue, String(localized: "Blue Shift")),

        ParameterSpec(
            .exposure, String(localized: "Exposure"), range: -5 ... 5, step: 0.05, format: .signedDecimal(2),
            track: .monochrome,
        ),
        ParameterSpec(.contrast, String(localized: "Contrast")),
        ParameterSpec(.highlights, String(localized: "Highlights")),
        ParameterSpec(.shadows, String(localized: "Shadows")),
        ParameterSpec(.whites, String(localized: "Whites")),
        ParameterSpec(.blacks, String(localized: "Blacks")),
        ParameterSpec(
            .dynamicRange, String(localized: "Dynamic Range"), range: 100 ... 400, default: 100, step: 100,
            format: .integer,
        ),

        ParameterSpec(.texture, String(localized: "Texture")),
        ParameterSpec(.clarity, String(localized: "Clarity")),
        ParameterSpec(.dehaze, String(localized: "Dehaze")),
        ParameterSpec(.vibrance, String(localized: "Vibrance")),
        ParameterSpec(.saturation, String(localized: "Saturation")),

        ParameterSpec(.curveHighlights, String(localized: "Highlights")),
        ParameterSpec(.curveLights, String(localized: "Lights")),
        ParameterSpec(.curveDarks, String(localized: "Darks")),
        ParameterSpec(.curveShadows, String(localized: "Shadows")),
        ParameterSpec(
            .curveSplitShadows,
            String(localized: "Shadows split"),
            range: 10 ... 40,
            default: 25,
            format: .integer,
        ),
        ParameterSpec(
            .curveSplitMidtones,
            String(localized: "Midtones split"),
            range: 30 ... 70,
            default: 50,
            format: .integer,
        ),
        ParameterSpec(
            .curveSplitHighlights,
            String(localized: "Highlights split"),
            range: 60 ... 90,
            default: 75,
            format: .integer,
        ),
    ]

    private static let colorBands: [ParameterSpec] = ColorBand.allCases.flatMap { band in
        [
            ParameterSpec(band.hueParameter, band.name, track: .hue(band)),
            ParameterSpec(band.saturationParameter, band.name, track: .saturation(band)),
            ParameterSpec(band.luminanceParameter, band.name, track: .luminance(band)),
        ]
    }

    private static let gradingRanges: [ParameterSpec] = GradingRange.allCases.flatMap { range in
        [
            ParameterSpec(
                range.hueParameter, String(localized: "Hue"), range: 0 ... 360, format: .integer, track: .gradingHue,
            ),
            ParameterSpec(
                range.saturationParameter,
                String(localized: "Saturation"),
                range: 0 ... 100,
                format: .integer,
            ),
            ParameterSpec(range.luminanceParameter, String(localized: "Luminance"), track: .monochrome),
        ]
    }

    private static let others: [ParameterSpec] = [
        ParameterSpec(.gradeBlending, String(localized: "Blending"), range: 0 ... 100, default: 50, format: .integer),
        ParameterSpec(.gradeBalance, String(localized: "Balance")),

        ParameterSpec(
            .sharpenAmount, String(localized: "Amount"), range: 0 ... 150, default: 40, format: .integer,
        ),
        ParameterSpec(
            .sharpenRadius, String(localized: "Radius"), range: 0.5 ... 3, default: 1, step: 0.1, format: .decimal(1),
        ),
        ParameterSpec(
            .sharpenDetail, String(localized: "Detail"), range: 0 ... 100, default: 25, format: .integer,
        ),
        ParameterSpec(.sharpenMasking, String(localized: "Masking"), range: 0 ... 100, format: .integer),
        ParameterSpec(.aiDenoise, String(localized: "AI Denoise"), range: 0 ... 100, format: .integer),
        ParameterSpec(.noiseLuminance, String(localized: "Luminance"), range: 0 ... 100, format: .integer),
        ParameterSpec(
            .noiseLuminanceDetail, String(localized: "Detail"), range: 0 ... 100, default: 50, format: .integer,
        ),
        ParameterSpec(
            .noiseLuminanceContrast, String(localized: "Contrast"), range: 0 ... 100, format: .integer,
        ),
        ParameterSpec(
            .noiseColor, String(localized: "Color"), range: 0 ... 100, default: 25, format: .integer,
        ),
        ParameterSpec(
            .noiseColorDetail, String(localized: "Detail"), range: 0 ... 100, default: 50, format: .integer,
        ),
        ParameterSpec(
            .noiseColorSmoothness, String(localized: "Smoothness"), range: 0 ... 100, default: 50, format: .integer,
        ),

        ParameterSpec(.lensDistortion, String(localized: "Distortion")),
        ParameterSpec(.lensVignetting, String(localized: "Vignetting")),
        ParameterSpec(
            .lensVignettingMidpoint,
            String(localized: "Midpoint"),
            range: 0 ... 100,
            default: 50,
            format: .integer,
        ),
        ParameterSpec(
            .lensProfile,
            String(localized: "Enable Profile Corrections"),
            range: 0 ... 1,
            default: 1,
            format: .integer,
        ),
        ParameterSpec(
            .lensProfileDistortion,
            String(localized: "Distortion"),
            range: 0 ... 200,
            default: 100,
            format: .integer,
        ),
        ParameterSpec(
            .lensProfileVignetting,
            String(localized: "Vignetting"),
            range: 0 ... 200,
            default: 100,
            format: .integer,
        ),
        ParameterSpec(
            .lensRemoveChromaticAberration,
            String(localized: "Remove Chromatic Aberration"),
            range: 0 ... 1,
            format: .integer,
        ),
        ParameterSpec(.defringePurpleAmount, String(localized: "Purple Amount"), range: 0 ... 20, format: .integer),
        ParameterSpec(
            .defringePurpleHueLow,
            String(localized: "Purple Hue Low"),
            range: 0 ... 100,
            default: 30,
            format: .integer,
        ),
        ParameterSpec(
            .defringePurpleHueHigh,
            String(localized: "Purple Hue High"),
            range: 0 ... 100,
            default: 70,
            format: .integer,
        ),
        ParameterSpec(.defringeGreenAmount, String(localized: "Green Amount"), range: 0 ... 20, format: .integer),
        ParameterSpec(
            .defringeGreenHueLow,
            String(localized: "Green Hue Low"),
            range: 0 ... 100,
            default: 40,
            format: .integer,
        ),
        ParameterSpec(
            .defringeGreenHueHigh,
            String(localized: "Green Hue High"),
            range: 0 ... 100,
            default: 60,
            format: .integer,
        ),

        ParameterSpec(
            .cropAngle, String(localized: "Angle"), range: -45 ... 45, step: 0.01, format: .signedDecimal(2),
        ),

        ParameterSpec(.transformVertical, String(localized: "Vertical")),
        ParameterSpec(.transformHorizontal, String(localized: "Horizontal")),
        ParameterSpec(
            .transformRotate, String(localized: "Rotate"), range: -10 ... 10, step: 0.1, format: .signedDecimal(1),
        ),
        ParameterSpec(.transformAspect, String(localized: "Aspect")),
        ParameterSpec(
            .transformScale, String(localized: "Scale"), range: 50 ... 150, default: 100, format: .integer,
        ),
        ParameterSpec(
            .transformOffsetX, String(localized: "X Offset"), range: -100 ... 100, step: 0.1, format: .signedDecimal(1),
        ),
        ParameterSpec(
            .transformOffsetY, String(localized: "Y Offset"), range: -100 ... 100, step: 0.1, format: .signedDecimal(1),
        ),

        ParameterSpec(.vignetteAmount, String(localized: "Amount"), track: .monochrome),
        ParameterSpec(
            .vignetteMidpoint,
            String(localized: "Midpoint"),
            range: 0 ... 100,
            default: 50,
            format: .integer,
        ),
        ParameterSpec(.vignetteRoundness, String(localized: "Roundness")),
        ParameterSpec(.vignetteFeather, String(localized: "Feather"), range: 0 ... 100, default: 50, format: .integer),
        ParameterSpec(.vignetteHighlights, String(localized: "Highlights"), range: 0 ... 100, format: .integer),
        ParameterSpec(.grainAmount, String(localized: "Amount"), range: 0 ... 100, format: .integer),
        ParameterSpec(.grainSize, String(localized: "Size"), range: 0 ... 100, default: 25, format: .integer),
        ParameterSpec(.grainRoughness, String(localized: "Roughness"), range: 0 ... 100, default: 50, format: .integer),
        ParameterSpec(.grainColor, String(localized: "Color"), range: 0 ... 100, format: .integer),
        ParameterSpec(.halationAmount, String(localized: "Amount"), range: 0 ... 100, format: .integer),
        ParameterSpec(.halationSize, String(localized: "Size"), range: 0 ... 100, default: 50, format: .integer),
        ParameterSpec(.bloomAmount, String(localized: "Amount"), range: 0 ... 100, format: .integer),
        ParameterSpec(.bloomSize, String(localized: "Size"), range: 0 ... 100, default: 50, format: .integer),
        ParameterSpec(.leakAmount, String(localized: "Amount"), range: 0 ... 100, format: .integer),
        ParameterSpec(
            .leakWarmth,
            String(localized: "Warmth"),
            range: -100 ... 100,
            default: 60,
            format: .integer,
            track: .temperature,
        ),
        ParameterSpec(.leakVariation, String(localized: "Variation"), range: 0 ... 100, format: .integer),
        ParameterSpec(.dustAmount, String(localized: "Dust"), range: 0 ... 100, format: .integer),
        ParameterSpec(.scratchAmount, String(localized: "Scratches"), range: 0 ... 100, format: .integer),
        ParameterSpec(.frameStyle, String(localized: "Style"), range: 0 ... 4, format: .integer),
        ParameterSpec(.frameSize, String(localized: "Size"), range: 0 ... 100, default: 50, format: .integer),
        ParameterSpec(.colorChrome, String(localized: "Color Chrome"), range: 0 ... 100, format: .integer),
        ParameterSpec(.colorChromeBlue, String(localized: "Chrome FX Blue"), range: 0 ... 100, format: .integer),

        ParameterSpec(
            .borderStyle,
            String(localized: "Style"),
            range: 0 ... Double(BorderStyle.allCases.count - 1),
            format: .integer,
        ),
        ParameterSpec(
            .borderShape,
            String(localized: "Shape"),
            range: 0 ... Double(BorderShape.allCases.count - 1),
            format: .integer,
        ),
        ParameterSpec(.borderOrientation, String(localized: "Orientation"), range: 0 ... 2, format: .integer),
        ParameterSpec(.borderRatioWidth, String(localized: "Width"), range: 1 ... 100, default: 4, format: .integer),
        ParameterSpec(.borderRatioHeight, String(localized: "Height"), range: 1 ... 100, default: 5, format: .integer),
        ParameterSpec(
            .borderSize,
            String(localized: "Size"),
            range: 0 ... 20,
            default: 4,
            step: 0.1,
            format: .decimal(1),
        ),
        ParameterSpec(.borderOffsetX, String(localized: "Horizontal")),
        ParameterSpec(.borderOffsetY, String(localized: "Vertical")),
        ParameterSpec(.borderRed, String(localized: "Red"), range: 0 ... 255, default: 255, format: .integer),
        ParameterSpec(.borderGreen, String(localized: "Green"), range: 0 ... 255, default: 255, format: .integer),
        ParameterSpec(.borderBlue, String(localized: "Blue"), range: 0 ... 255, default: 255, format: .integer),
        ParameterSpec(.borderKeylineWidth, String(localized: "Width"), range: 0 ... 2, step: 0.05, format: .decimal(2)),
        ParameterSpec(.borderKeylineGap, String(localized: "Gap"), range: 0 ... 5, step: 0.1, format: .decimal(1)),
        ParameterSpec(.borderKeylineRed, String(localized: "Red"), range: 0 ... 255, format: .integer),
        ParameterSpec(.borderKeylineGreen, String(localized: "Green"), range: 0 ... 255, format: .integer),
        ParameterSpec(.borderKeylineBlue, String(localized: "Blue"), range: 0 ... 255, format: .integer),
        ParameterSpec(.borderEdgePrint, String(localized: "Edge Print"), range: 0 ... 1, default: 1, format: .integer),
        ParameterSpec(.borderFrameNumber, String(localized: "Frame"), range: 0 ... 36, format: .integer),

        ParameterSpec(.calibrationShadowsTint, String(localized: "Tint"), track: .tint),
        ParameterSpec(.calibrationRedHue, String(localized: "Hue"), track: .hue(.red)),
        ParameterSpec(.calibrationRedSaturation, String(localized: "Saturation"), track: .saturation(.red)),
        ParameterSpec(.calibrationGreenHue, String(localized: "Hue"), track: .hue(.green)),
        ParameterSpec(.calibrationGreenSaturation, String(localized: "Saturation"), track: .saturation(.green)),
        ParameterSpec(.calibrationBlueHue, String(localized: "Hue"), track: .hue(.blue)),
        ParameterSpec(.calibrationBlueSaturation, String(localized: "Saturation"), track: .saturation(.blue)),

        ParameterSpec(.localTemperature, String(localized: "Temp"), track: .temperature),
        ParameterSpec(.localTint, String(localized: "Tint"), track: .tint),
        ParameterSpec(
            .localExposure, String(localized: "Exposure"), range: -4 ... 4, step: 0.05, format: .signedDecimal(2),
            track: .monochrome,
        ),
        ParameterSpec(.localContrast, String(localized: "Contrast")),
        ParameterSpec(.localHighlights, String(localized: "Highlights")),
        ParameterSpec(.localShadows, String(localized: "Shadows")),
        ParameterSpec(.localWhites, String(localized: "Whites")),
        ParameterSpec(.localBlacks, String(localized: "Blacks")),
        ParameterSpec(.localTexture, String(localized: "Texture")),
        ParameterSpec(.localClarity, String(localized: "Clarity")),
        ParameterSpec(.localDehaze, String(localized: "Dehaze")),
        ParameterSpec(
            .localHue,
            String(localized: "Hue"),
            range: -180 ... 180,
            step: 0.5,
            format: .signedDecimal(1),
            track: .gradingHue,
        ),
        ParameterSpec(.localSaturation, String(localized: "Saturation")),
        ParameterSpec(.localSharpness, String(localized: "Sharpness")),
        ParameterSpec(.localNoise, String(localized: "Noise")),
        ParameterSpec(.localMoire, String(localized: "Moiré"), range: 0 ... 100, format: .integer),
        ParameterSpec(.localDefringe, String(localized: "Defringe"), range: -100 ... 100),
        ParameterSpec(.localHalation, String(localized: "Halation")),
        ParameterSpec(.localBloom, String(localized: "Bloom")),
        ParameterSpec(
            .localColorHue,
            String(localized: "Color Hue"),
            range: 0 ... 360,
            format: .integer,
            track: .gradingHue,
        ),
        ParameterSpec(.localColorSaturation, String(localized: "Color Saturation"), range: 0 ... 100, format: .integer),
        ParameterSpec(.maskAmount, String(localized: "Amount"), range: 0 ... 200, default: 100, format: .integer),
        ParameterSpec(.maskFeather, String(localized: "Feather"), range: 0 ... 100, default: 50, format: .integer),
        ParameterSpec(.maskBrushSize, String(localized: "Size"), range: 1 ... 100, default: 25, format: .integer),
        ParameterSpec(.maskBrushFeather, String(localized: "Feather"), range: 0 ... 100, default: 50, format: .integer),
        ParameterSpec(.maskBrushFlow, String(localized: "Flow"), range: 1 ... 100, default: 100, format: .integer),
        ParameterSpec(
            .maskBrushDensity,
            String(localized: "Density"),
            range: 1 ... 100,
            default: 100,
            format: .integer,
        ),
        ParameterSpec(.maskDetail, String(localized: "Detail"), range: -100 ... 100),
        ParameterSpec(.maskColorRefine, String(localized: "Refine"), range: 0 ... 100, default: 50, format: .integer),
        ParameterSpec(.maskAIFeather, String(localized: "Feather"), range: 0 ... 100, format: .integer),
        ParameterSpec(.maskAIEdge, String(localized: "Edge"), range: -100 ... 100, format: .integer),
        ParameterSpec(.spotSize, String(localized: "Size"), range: 1 ... 100, default: 20, format: .integer),
        ParameterSpec(.spotFeather, String(localized: "Feather"), range: 0 ... 100, default: 50, format: .integer),
        ParameterSpec(.spotOpacity, String(localized: "Opacity"), range: 0 ... 100, default: 100, format: .integer),
        ParameterSpec(.spotVisualize, String(localized: "Visualize"), range: 1 ... 100, default: 50, format: .integer),
        ParameterSpec(.pointColorHueShift, String(localized: "Hue Shift")),
        ParameterSpec(.pointColorSaturationShift, String(localized: "Saturation Shift")),
        ParameterSpec(.pointColorLuminanceShift, String(localized: "Luminance Shift")),
        ParameterSpec(.pointColorHueUniformity, String(localized: "Hue Uniformity")),
        ParameterSpec(.pointColorSaturationUniformity, String(localized: "Saturation Uniformity")),
        ParameterSpec(.pointColorLuminanceUniformity, String(localized: "Luminance Uniformity")),
        ParameterSpec(
            .pointColorHueRange,
            String(localized: "Hue Range"),
            range: 0 ... 100,
            default: 50,
            format: .integer,
        ),
        ParameterSpec(
            .pointColorSaturationRange,
            String(localized: "Saturation Range"),
            range: 0 ... 100,
            default: 50,
            format: .integer,
        ),
        ParameterSpec(
            .pointColorLuminanceRange,
            String(localized: "Luminance Range"),
            range: 0 ... 100,
            default: 50,
            format: .integer,
        ),
        ParameterSpec(
            .pointColorSmoothness,
            String(localized: "Smoothness"),
            range: 0 ... 100,
            default: 50,
            format: .integer,
        ),
    ]

    public static let specs: [ParameterID: ParameterSpec] = Dictionary(
        uniqueKeysWithValues: all.map { ($0.id, $0) },
    )
}
