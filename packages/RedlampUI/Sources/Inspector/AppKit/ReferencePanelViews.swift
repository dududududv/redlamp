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
        func manual(_ parameters: [ParameterID]) -> [NSView] {
            parameters.map { rows.slider($0, enabled: { !model.manualNoiseReductionPaused }) }
        }
        func header(_ title: String, _ parameters: [ParameterID], _ action: DetailAction) -> SubsectionHeaderView {
            let button = ActionButton(title: action.title) { action.apply(to: model) }
            button.controlSize = .small
            button.bezelStyle = .push
            button.toolTip = action.help
            button.setAccessibilityIdentifier(action.identifier)
            return SubsectionHeaderView(title: title, parameters: parameters, editor: model, accessory: button) {
                button.isEnabled = action.canApply(to: model)
            }
        }
        return rows.panel(
            .detail,
            rows: [header(String(localized: "Sharpening"), sharpening, .balance)]
                + rows.sliders(sharpening)
                + [header(String(localized: "Noise Reduction"), [.aiDenoise] + luminance, .noise)]
                + [rows.slider(.aiDenoise, enabled: { model.info?.aiDenoise == .ready }), rows.native(DenoiseNotice())]
                + manual(luminance)
                + [rows.gap()]
                + manual([.noiseColor, .noiseColorDetail, .noiseColorSmoothness]),
        )
    }

    public static func lens(model: EditorModel) -> PanelSectionView {
        let rows = PanelRows(model: model)
        let manual: [ParameterID] = [.lensDistortion, .lensVignetting, .lensVignettingMidpoint]
        // In the panel's own stack SwiftUI leaves a point above the first checkbox (their
        // alignment insets) that a separately hosted one doesn't; the harness's Lens parity
        // scene checks it.
        return rows.panel(
            .lens,
            rows: [
                rows.native(ProfileCorrectionsToggle()),
                LensProfileRows(model: model),
                rows.native(ParameterToggle(
                    parameter: .lensRemoveChromaticAberration, help: ProfileCorrectionsToggle.fringeHelp,
                ).padding(.top, 1)),
            ] + [rows.header(String(localized: "Defringe"), LensPanel.defringe)] + LensPanel.defringe.map {
                rows.slider($0, label: LensPanel.shortLabel($0))
            }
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

/// Keep the native sliders and shared value column, but only for corrections
/// available on this photo. A JPEG has no profile amounts.
@MainActor
private final class LensProfileRows: ColumnView {
    private let model: EditorModel
    private var tracker: Tracker?
    private let sliders: [(ParameterID, SliderRowView)]
    private var parameters: [ParameterID]?
    private var manual = false

    init(model: EditorModel) {
        self.model = model
        // Include both rows in the card's initial measurement, even if the
        // first photo is a JPEG. Preserve their value widths across visits.
        let rows = PanelRows(model: model)
        sliders = [ParameterID.lensProfileDistortion, .lensProfileVignetting].map { parameter in
            (parameter, rows.slider(parameter, enabled: { ProfileCorrectionsToggle.isOn(in: model) }))
        }
        super.init(spacing: Metrics.panelRowSpacing)
        refresh()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        tracker?.cancel()
        tracker = window == nil ? nil : Tracker { [weak self] in self?.refresh() }
    }

    private func refresh() {
        let next = ProfileCorrectionsToggle.amounts(in: model)
        let showMenus = model.info?.isRaw == true && model.showsLensDetails
        isHidden = next.isEmpty && !showMenus
        guard parameters != next || manual != showMenus else { return }
        parameters = next
        manual = showMenus
        let rows = PanelRows(model: model)
        var controls: [NSView] = []
        if manual {
            let menus = [
                rows.controls(String(localized: "Setup"), LensProfileSetupPicker()),
                rows.controls(String(localized: "Make"), LensProfilePicker(level: .make)),
                rows.controls(String(localized: "Model"), LensProfilePicker(level: .model)),
                rows.controls(String(localized: "Profile"), LensProfilePicker(level: .profile)),
            ]
            for (key, view) in zip(["Setup", "Make", "Model", "Profile"], menus) {
                view.setAccessibilityIdentifier("lens.manual." + key)
                controls.append(view)
            }
        }
        for (parameter, slider) in sliders {
            slider.isHidden = !next.contains(parameter)
            controls.append(slider)
        }
        setArrangedViews(controls)
    }
}
