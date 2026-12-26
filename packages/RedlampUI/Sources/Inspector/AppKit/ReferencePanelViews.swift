import AppKit
import RedlampDesign
import RedlampEngineAPI
import SwiftUI

/// Detail, Lens Corrections, Transform, Effects, Border and Calibration. Their sliders come from the
/// parameter schema, so any the engine doesn't render yet show dimmed with their phase.
@MainActor
@_spi(Harness) public enum ReferencePanelViews {
    public static func detail(model: EditorModel) -> PanelSectionView {
        let rows = PanelRows(model: model)
        let sharpening: [ParameterID] = [.sharpenAmount, .sharpenRadius, .sharpenDetail, .sharpenMasking]
        let luminance: [ParameterID] = [.noiseLuminance, .noiseLuminanceDetail, .noiseLuminanceContrast]
        return rows.panel(
            .detail,
            rows: [rows.header(String(localized: "Sharpening"), sharpening)]
                + rows.sliders(sharpening)
                + [rows.header(String(localized: "Noise Reduction"), luminance)]
                + rows.sliders(luminance)
                + [rows.gap()]
                + rows.sliders([.noiseColor, .noiseColorDetail, .noiseColorSmoothness]),
        )
    }

    public static func lens(model: EditorModel) -> PanelSectionView {
        let rows = PanelRows(model: model)
        let manual: [ParameterID] = [.lensDistortion, .lensVignetting, .lensVignettingMidpoint]
        let profile: [ParameterID] = [.lensProfileDistortion, .lensProfileVignetting]
        // In the panel's own stack SwiftUI leaves a point above the first checkbox (their
        // alignment insets) that a separately hosted one doesn't; the harness's Lens parity
        // scene checks it.
        return rows.panel(
            .lens,
            rows: [
                rows.native(ParameterToggle(
                    parameter: .lensRemoveChromaticAberration,
                    help: String(
                        localized: "Realign red and blue fringes at edges, from the lens profile or measured from the photo",
                    ),
                ).padding(.top, 1)),
                rows.native(ProfileCorrectionsToggle()),
                rows.header(String(localized: "Profile"), profile),
                rows.controls(String(localized: "Setup"), LensProfileSetupPicker()),
                rows.controls(String(localized: "Make"), LensProfilePicker(level: .make)),
                rows.controls(String(localized: "Model"), LensProfilePicker(level: .model)),
                rows.controls(String(localized: "Profile"), LensProfilePicker(level: .profile)),
            ] + rows.sliders(profile) + [rows.header(String(localized: "Defringe"), LensPanel.defringe)] + rows
                .sliders(LensPanel.defringe)
                + [rows.header(String(localized: "Manual"), manual)] + rows.sliders(manual),
        )
    }

    public static func transform(model: EditorModel) -> PanelSectionView {
        let rows = PanelRows(model: model)
        return rows.panel(.transform, rows: [
            rows.controls("Upright", UprightButtons()),
            rows.header(String(localized: "Manual"), PanelID.transform.parameters),
        ] + rows.sliders(PanelID.transform.parameters))
    }

    public static func effects(model: EditorModel) -> PanelSectionView {
        let rows = PanelRows(model: model)
        let vignette: [ParameterID] = [
            .vignetteAmount, .vignetteMidpoint, .vignetteRoundness, .vignetteFeather, .vignetteHighlights,
        ]
        let grain: [ParameterID] = [.grainAmount, .grainSize, .grainRoughness, .grainColor]
        let halation: [ParameterID] = [.halationAmount, .halationSize]
        let bloom: [ParameterID] = [.bloomAmount, .bloomSize]
        let leak: [ParameterID] = [.leakAmount, .leakWarmth, .leakVariation]
        let dust: [ParameterID] = [.dustAmount, .scratchAmount]
        return rows.panel(
            .effects,
            rows: [
                rows.header(String(localized: "Post-Crop Vignetting"), vignette),
                rows.controls(String(localized: "Style"), VignetteStylePicker()),
            ] + rows.sliders(vignette) + [rows.header(String(localized: "Grain"), grain)] + rows.sliders(grain)
                + [rows.header(String(localized: "Halation"), halation)] + rows.sliders(halation)
                + [rows.header(String(localized: "Bloom"), bloom)] + rows.sliders(bloom)
                + [rows.header(String(localized: "Light Leak"), leak)] + rows.sliders(leak)
                + [rows.header(String(localized: "Dust & Scratches"), dust)] + rows.sliders(dust)
                + [rows.native(FrameOverPhotoSection())]
                + [
                    rows.header(String(localized: "Camera Recipe"), PanelID.cameraRecipeParameters),
                    rows.native(FirmwareModelControls()),
                ]
                + rows.sliders(PanelID.cameraRecipeParameters),
        )
    }

    public static func border(model: EditorModel) -> PanelSectionView {
        let rows = PanelRows(model: model)
        return rows.panel(.border, rows: [
            rows.controls(String(localized: "Style"), BorderStylePicker()),
            rows.native(BorderOptions()),
        ])
    }

    public static func calibration(model: EditorModel) -> PanelSectionView {
        let rows = PanelRows(model: model)
        let primaries: [(String, [ParameterID])] = [
            (String(localized: "Red Primary"), [.calibrationRedHue, .calibrationRedSaturation]),
            (String(localized: "Green Primary"), [.calibrationGreenHue, .calibrationGreenSaturation]),
            (String(localized: "Blue Primary"), [.calibrationBlueHue, .calibrationBlueSaturation]),
        ]
        return rows.panel(.calibration, rows: [
            rows.controls(String(localized: "Process"), ProcessVersion()),
            rows.header(String(localized: "Shadows"), [.calibrationShadowsTint]),
            rows.slider(.calibrationShadowsTint),
        ] + primaries.flatMap { title, parameters in [rows.header(title, parameters)] + rows.sliders(parameters) })
    }
}
