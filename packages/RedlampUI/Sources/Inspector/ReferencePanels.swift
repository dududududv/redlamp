import RedlampDesign
import RedlampEngineAPI
import SwiftUI

// Detail, Lens Corrections, Transform, Effects and Calibration. Their sliders come straight from
// the parameter schema, so any the engine doesn't render yet show dimmed with their phase.

enum DetailAction {
    case balance, noise

    var title: String {
        switch self {
        case .balance: String(localized: "Balance")
        case .noise: String(localized: "By ISO")
        }
    }

    var identifier: String {
        switch self {
        case .balance: "detail.balanceSharpening"
        case .noise: "detail.noiseByISO"
        }
    }

    var help: String {
        switch self {
        case .balance:
            String(
                localized: "Set Radius to 1.0, Detail to 20 and Masking to 50 for this RAW. Keep Amount and noise reduction.",
            )
        case .noise:
            String(localized: "Set luminance and color noise reduction for this RAW photo using its ISO.")
        }
    }

    @MainActor func canApply(to model: EditorModel) -> Bool {
        switch self {
        case .balance: return model.balancedSharpening != nil
        case .noise:
            guard !model.manualNoiseReductionPaused, model.currentVisit != nil, !model.isReadOnly,
                  let levels = model.info?.suggestedNoiseReduction else { return false }
            return !model.recipe.isOn(.detail) || model.recipe[.noiseLuminance] != levels.luminance
                || model.recipe[.noiseColor] != levels.color
        }
    }

    @MainActor func apply(to model: EditorModel) {
        switch self {
        case .balance: model.applyBalancedSharpening()
        case .noise: model.applyISONoiseReduction()
        }
    }
}

private struct DetailActionButton: View {
    @Environment(EditorModel.self) private var model
    let action: DetailAction

    var body: some View {
        Button(action.title) { action.apply(to: model) }
            .buttonStyle(.glass)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .disabled(!action.canApply(to: model))
            .help(action.help)
            .accessibilityIdentifier(action.identifier)
    }
}

struct DenoiseNotice: View {
    @Environment(EditorModel.self) private var model

    var body: some View {
        if model.manualNoiseReductionPaused {
            Text("Set AI Denoise to zero to restore luminance and color noise reduction.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else if model.info?.aiDenoise != .ready {
            let active = model.recipe.isOn(.detail) && model.recipe[.aiDenoise] > 0
            VStack(alignment: .leading, spacing: 4) {
                if model.info?.aiDenoise == .missingModel {
                    Text("PMRID v1 is missing or invalid. Install the local model and reopen the photo.")
                        .help(Text(verbatim: "~/Library/Application Support/Redlamp/Models/PMRID-v1.mlmodelc"))
                } else {
                    Text("Requires a supported A7 V, A7CR or A6700 Bayer RAW.")
                }
                if active {
                    Text("Preview skips AI Denoise. Export is paused for this photo.")
                    Button("Turn Off AI Denoise") { model.reset(.aiDenoise) }
                        .controlSize(.small)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

@_spi(Harness) public struct DetailPanel: View {
    @Environment(EditorModel.self) private var model
    public init() {}

    public var body: some View {
        PanelSection(panel: .detail) {
            SubsectionHeader(
                title: String(localized: "Sharpening"),
                parameters: [.sharpenAmount, .sharpenRadius, .sharpenDetail, .sharpenMasking],
            ) {
                DetailActionButton(action: .balance)
            }
            ParameterSlider(parameter: .sharpenAmount)
            ParameterSlider(parameter: .sharpenRadius)
            ParameterSlider(parameter: .sharpenDetail)
            ParameterSlider(parameter: .sharpenMasking)
            SubsectionHeader(
                title: String(localized: "Noise Reduction"),
                parameters: [.aiDenoise, .noiseLuminance, .noiseLuminanceDetail, .noiseLuminanceContrast],
            ) {
                DetailActionButton(action: .noise)
            }
            ParameterSlider(parameter: .aiDenoise)
                .disabled(model.info?.aiDenoise != .ready)
            DenoiseNotice()
            Group {
                ParameterSlider(parameter: .noiseLuminance)
                ParameterSlider(parameter: .noiseLuminanceDetail)
                ParameterSlider(parameter: .noiseLuminanceContrast)
                Spacer().frame(height: 4)
                ParameterSlider(parameter: .noiseColor)
                ParameterSlider(parameter: .noiseColorDetail)
                ParameterSlider(parameter: .noiseColorSmoothness)
            }
            .disabled(model.manualNoiseReductionPaused)
        }
    }
}

@_spi(Harness) public struct LensPanel: View {
    @Environment(EditorModel.self) private var model
    public init() {}

    static func shortLabel(_ id: ParameterID) -> String {
        switch id {
        case .defringePurpleAmount: String(localized: "Purple")
        case .defringePurpleHueLow: String(localized: "Purple low")
        case .defringePurpleHueHigh: String(localized: "Purple high")
        case .defringeGreenAmount: String(localized: "Green")
        case .defringeGreenHueLow: String(localized: "Green low")
        case .defringeGreenHueHigh: String(localized: "Green high")
        default: id.spec.label
        }
    }

    static let defringe: [ParameterID] = [
        .defringePurpleAmount, .defringePurpleHueLow, .defringePurpleHueHigh, .defringeGreenAmount,
        .defringeGreenHueLow, .defringeGreenHueHigh,
    ]

    public var body: some View {
        PanelSection(panel: .lens) {
            ProfileCorrectionsToggle()
            if model.info?.isRaw == true, model.showsLensDetails {
                ControlRow(label: String(localized: "Setup")) { LensProfileSetupPicker() }
                ControlRow(label: String(localized: "Make")) { LensProfilePicker(level: .make) }
                ControlRow(label: String(localized: "Model")) { LensProfilePicker(level: .model) }
                ControlRow(label: String(localized: "Profile")) { LensProfilePicker(level: .profile) }
            }
            if ProfileCorrectionsToggle.applies(in: model) {
                ForEach(ProfileCorrectionsToggle.amounts(in: model), id: \.self) { parameter in
                    ParameterSlider(parameter: parameter, enabled: ProfileCorrectionsToggle.isOn(in: model))
                }
            }
            ParameterToggle(parameter: .lensRemoveChromaticAberration, help: ProfileCorrectionsToggle.fringeHelp)
            SubsectionHeader(title: String(localized: "Defringe"), parameters: Self.defringe)
            ForEach(Self.defringe, id: \.self) { ParameterSlider(parameter: $0, label: Self.shortLabel($0)) }
            SubsectionHeader(
                title: String(localized: "Manual"),
                parameters: [.lensDistortion, .lensVignetting, .lensVignettingMidpoint],
            )
            ParameterSlider(parameter: .lensDistortion)
            ParameterSlider(parameter: .lensVignetting)
            ParameterSlider(parameter: .lensVignettingMidpoint)
        }
    }
}

// The reference panels' native controls, shared with the AppKit panels.

/// A checkbox for an on/off parameter (0 or 1).
struct ParameterToggle: View {
    @Environment(EditorModel.self) private var model
    let parameter: ParameterID
    let help: String

    static func isOn(_ parameter: ParameterID, in model: EditorModel) -> Bool {
        model.value(parameter) > 0.5
    }

    var body: some View {
        Toggle(parameter.spec.label, isOn: Binding(
            get: { Self.isOn(parameter, in: model) },
            set: { model.setValue(parameter, $0 ? 1 : 0) },
        ))
        .disabled(model.info == nil)
        .help(help)
        .font(Theme.labelFont)
        .toggleStyle(.checkbox)
        .controlSize(.small)
    }
}

/// The lens profiles in the user's Lens Profiles folder that couldn't be read, by file, with the
/// reasons. The app supplies them from the engine's profile library, which RedlampUI can't see;
/// the Lens panel reads them as it updates for each photo.
@MainActor public enum LensProfileIssues {
    public static var current: () -> [URL: [String]] = { [:] }
}

/// Enable Profile Corrections: the lens correction the photo carries (DNG opcodes, the maker's
/// tags) or a lens profile from the user's folder, on by default from process 5. Under it, the
/// matched profile's lens, and how many profiles couldn't be read.
struct ProfileCorrectionsToggle: View {
    @Environment(EditorModel.self) private var model

    /// Whether the edit's lens correction applies at its process version.
    static func applies(in model: EditorModel) -> Bool {
        model.lensCorrection.map { model.processVersion >= $0.process } ?? false
    }

    static func isOn(in model: EditorModel) -> Bool {
        applies(in: model) && model.value(.lensProfile) > 0.5
    }

    static let fringeHelp = String(
        localized: "Realign red and blue fringes at edges, from the lens profile or measured from the photo",
    )

    static func amounts(in model: EditorModel) -> [ParameterID] {
        guard applies(in: model), let lens = model.lensCorrection else { return [] }
        var amounts: [ParameterID] = []
        if !lens.distortion.isEmpty {
            amounts.append(.lensProfileDistortion)
        }
        if !lens.vignetting.isEmpty {
            amounts.append(.lensProfileVignetting)
        }
        return amounts
    }

    var body: some View {
        if let info = model.info {
            let lens = model.lensCorrection
            VStack(alignment: .leading, spacing: 6) {
                Text(info.lens ?? lens?.profileName ?? String(localized: "Unknown lens"))
                    .font(Theme.labelFont.weight(.medium))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                let manual = model.lensProfileSetup == .custom && model.usesNamedLensProfile
                let status = LensPanelText.status(
                    info, lens: lens, enabled: Self.isOn(in: model) && model.isOn(.lens),
                    loading: model.lensProfileOptions == nil, manual: manual,
                )
                HStack(spacing: 5) {
                    LensSourceMenu(status: status)
                        .help(LensPanelText.sourceHelp(
                            info,
                            lens: lens,
                            applies: Self.applies(in: model),
                            manual: manual,
                        ))
                    Spacer(minLength: 0)
                    LensCompareButton()
                }
                if info.isRaw {
                    if lens != nil {
                        toggle(lens, applies: Self.applies(in: model))
                    }
                    if !(model.lensProfileOptions ?? []).isEmpty || model.lensProfileChoice != nil {
                        Button { model.showsLensDetails.toggle() } label: {
                            HStack(spacing: 5) {
                                Image(systemName: model.showsLensDetails ? "chevron.down" : "chevron.right")
                                    .font(.system(size: 9, weight: .medium)).frame(width: 11)
                                Text(String(localized: "Choose profile manually"))
                            }
                            .font(Theme.labelFont)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 20, alignment: .leading)
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("lens.manual")
                    }
                    let notes = [model.missingLensProfile, LensPanelText.issues(LensProfileIssues.current())]
                    ForEach(notes.compactMap(\.self), id: \.text) { note in
                        Text(note.text).font(Theme.captionFont).foregroundStyle(.secondary)
                            .lineLimit(2).help(note.help)
                    }
                }
            }
            .padding(.vertical, 4)
        }
    }

    private func toggle(_ lens: LensCorrection?, applies: Bool) -> some View {
        Toggle(String(localized: "Enable Profile Corrections"), isOn: Binding(
            get: { Self.isOn(in: model) },
            set: { model.setValue(.lensProfile, $0 ? 1 : 0) },
        ))
        .disabled(!applies)
        .help(LensPanelText.help(lens, applies: applies))
        .font(Theme.labelFont)
        .toggleStyle(.checkbox)
        .controlSize(.small)
    }
}

/// What the Lens panel says about the photo's lens correction and the user's lens profiles.
enum LensPanelText {
    static func status(
        _ info: ImageInfo,
        lens: LensCorrection?,
        enabled: Bool,
        loading: Bool,
        manual: Bool = false,
    ) -> String {
        guard info.isRaw else {
            return info.recordedLensProfile == nil
                ? String(localized: "Rendered image · Manual corrections only")
                : String(localized: "XMP records lens corrections · Not reapplied")
        }
        guard let lens else {
            return loading ? String(localized: "Looking for a profile…") : String(localized: "No profile applied")
        }
        let origin: String
        if lens.source == .profile {
            let folder = lens.profileFolder ?? .redlamp
            let source = folder == .lensfun ? folder.shortName : folder.shortName + " LCP"
            origin = source + " · " + (manual ? String(localized: "Manual") : String(localized: "Auto"))
        } else {
            origin = lens.source.name + " " + String(localized: "Embedded profile")
        }
        let state = enabled ? String(localized: "Applied") : String(localized: "Not applied")
        return origin + " · " + state
    }

    static func sourceHelp(_ info: ImageInfo, lens: LensCorrection?, applies: Bool, manual: Bool) -> String {
        guard info.isRaw else {
            return [info.recordedLensProfile, String(localized: "Rendered images use manual corrections only.")]
                .compactMap(\.self).joined(separator: "\n")
        }
        guard let lens else {
            return String(localized: "No automatic correction is active. Choose a compatible profile to apply it.")
        }
        let detail = help(lens, applies: applies)
        guard applies else { return detail }
        let reason = if lens.source != .profile {
            String(localized: "The correction embedded in this RAW takes priority over automatic matches.")
        } else if manual {
            String(localized: "The selected profile replaces automatic and embedded corrections.")
        } else {
            String(localized: "This profile matches the camera and lens. Only one profile is used.")
        }
        return reason + "\n" + detail
    }

    struct Note: Equatable {
        var text: String
        var help: String
    }

    /// Enable Profile Corrections' help: where the correction comes from, or why there is none.
    static func help(_ lens: LensCorrection?, applies: Bool) -> String {
        guard let lens else { return String(localized: "This photo carries no lens correction") }
        guard applies else {
            return String(
                localized: "Edits made before process \(String(describing: lens.process)) render without this lens correction",
            )
        }
        let folder = (lens.profileFolder ?? .redlamp).name
        let origin = switch (lens.source, lens.profileName) {
        case let (
            .profile,
            name?,
        ): String(localized: "the lens profile for \(String(describing: name)) in \(String(describing: folder))") +
            madeOn(lens)
        case (.profile, nil): String(localized: "a lens profile in \(String(describing: folder))") + madeOn(lens)
        default: String(localized: "the \(String(describing: lens.source.name)) file itself")
        }
        return String(localized: "Distortion and vignetting corrections from \(String(describing: origin))")
            + (lens.correctsColorFringes ? String(localized: ", with its colour fringe correction") : "")
    }

    /// The lens a matched profile is for, and the folder it's in when that isn't Redlamp's; nil
    /// for a correction the file carries.
    static func profile(_ lens: LensCorrection?) -> Note? {
        guard let lens, lens.source == .profile, let name = lens.profileName else { return nil }
        let folder = lens.profileFolder ?? .redlamp
        return Note(
            text: String(localized: "Profile: \(String(describing: name))") +
                (folder == .redlamp ? "" : " (\(folder.shortName))"),
            help: String(
                localized: "The lens profile in \(String(describing: folder.name)) for \(String(describing: name))",
            ) +
                madeOn(lens),
        )
    }

    /// The profile an edit names that it can't use, and what stands in for it (LNS-15).
    static func missing(_ choice: LensProfileChoice, onMac: Bool, standIn: LensCorrection?) -> Note {
        let name = choice.name ?? choice.fileName ?? String(localized: "the lens profile")
        let using = switch standIn {
        case nil: String(localized: "no lens correction")
        case let lens?
            where lens
            .source ==
            .profile: String(
                localized: "the lens profile for \(String(describing: lens.profileName ?? String(localized: "its lens")))",
            )
        case let lens?: String(
                localized: "the lens correction the \(String(describing: lens.source.name)) file carries",
            )
        }
        return Note(
            text: onMac ? String(localized: "Profile can't be used: \(String(describing: name))") :
                String(localized: "Profile not on this Mac: \(String(describing: name))"),
            help: String(localized: "The lens profile “\(String(describing: name))” ") +
                (onMac ? String(localized: "can't be used on this photo") : String(localized: "isn't on this Mac"))
                + String(localized: "; using \(String(describing: using))"),
        )
    }

    /// ", made on a Canon EOS 5D Mark III" for a profile made on another body than the photo's.
    private static func madeOn(_ lens: LensCorrection) -> String {
        lens.profileCamera.map { camera in
            String(localized: ", made on ") +
                ("AEIOU".contains(camera.prefix(1).uppercased()) ? String(localized: "an ") : "a ") + camera
        } ?? ""
    }

    /// How many profiles couldn't be read, with each file and its reasons in the help.
    static func issues(_ issues: [URL: [String]]) -> Note? {
        guard !issues.isEmpty else { return nil }
        let files = issues.map { url, reasons in "\(url.lastPathComponent): \(reasons.joined(separator: "; "))" }
        return Note(
            text: issues
                .count == 1 ? String(localized: "1 lens profile couldn't be read") :
                String(localized: "\(String(describing: issues.count)) lens profiles couldn't be read"),
            help: ([String(localized: "In your Lens Profiles folder:")] + files.sorted()).joined(separator: "\n"),
        )
    }
}

/// Upright: Off, the automatic modes from the photo's own edges, and Guided.
struct UprightButtons: View {
    @Environment(EditorModel.self) private var model

    /// Two rows of three equal buttons, in Lightroom's order: six don't fit beside the label at
    /// the inspector's width without truncating.
    var body: some View {
        Grid(horizontalSpacing: 4, verticalSpacing: 4) {
            GridRow {
                button(String(localized: "Off"), String(localized: "Remove Upright's perspective and rotation")) {
                    model.clearUpright()
                }
                mode(
                    .auto,
                    String(localized: "Level, verticals and perspective, balanced so the result still looks natural"),
                )
                button(
                    String(localized: "Guided"),
                    String(localized: "Draw up to four guides along edges that should be vertical or horizontal"),
                ) {
                    model.isPlacingGuides.toggle()
                }
                .tint(model.isPlacingGuides ? Color.accentColor : nil)
            }
            GridRow {
                mode(.level, String(localized: "Level the photo by its horizontal and vertical edges"))
                mode(.vertical, String(localized: "Level the photo and make converging verticals parallel"))
                mode(.full, String(localized: "Level the photo, make verticals parallel and horizontals level"))
            }
        }
    }

    private func mode(_ mode: UprightMode, _ help: String) -> some View {
        button(mode.name, help) { model.applyUpright(mode) }
            .disabled(model.info == nil)
    }

    private func button(_ title: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).lineLimit(1).frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
        .help(help)
    }
}

struct VignetteStylePicker: View {
    var body: some View {
        Picker(String(localized: "Style"), selection: .constant(0)) {
            Text(String(localized: "Highlight Priority")).tag(0)
        }
        .labelsHidden()
        .controlSize(.small)
        .disabled(true)
    }
}

/// The Frame border (`ParameterID.frameStyle`), as a menu of its styles.
struct FrameStylePicker: View {
    @Environment(EditorModel.self) private var model

    static func style(in model: EditorModel) -> Int {
        Int(model.value(.frameStyle).rounded())
    }

    var body: some View {
        Picker(String(localized: "Style"), selection: Binding(
            get: { Self.style(in: model) },
            set: { model.setValue(.frameStyle, Double($0)) },
        )) {
            ForEach(FrameStyle.allCases, id: \.rawValue) { Text($0.name).tag($0.rawValue) }
        }
        .labelsHidden()
        .controlSize(.small)
    }
}

/// The edit's process version (Lightroom's Process): newer ones render better, and edits keep
/// the one they were made with until moved on here.
struct ProcessVersion: View {
    @Environment(EditorModel.self) private var model

    static func version(in model: EditorModel) -> Int {
        model.processVersion
    }

    var body: some View {
        let current = EditRecipe.currentProcessVersion
        let version = Self.version(in: model)
        if version > current {
            Text(String(localized: "Version \(String(describing: version)) (newer Redlamp)")).font(Theme.labelFont)
                .foregroundStyle(Theme.value)
        } else {
            Picker(
                String(localized: "Process"),
                selection: Binding(get: { version }, set: { model.setProcessVersion($0) }),
            ) {
                ForEach((1 ... current).reversed(), id: \.self) { number in
                    Text(number == current ? String(localized: "Version \(String(describing: number)) (Current)") :
                        String(localized: "Version \(String(describing: number))")).tag(number)
                }
            }
            .labelsHidden()
            .controlSize(.small)
            .disabled(model.info == nil)
            .help(
                String(
                    localized: "How the photo renders. Edits keep the version they were made with; newer versions render better",
                ),
            )
        }
    }
}

@_spi(Harness) public struct TransformPanel: View {
    public init() {}

    public var body: some View {
        PanelSection(panel: .transform) {
            ControlRow(label: "Upright") { UprightButtons() }
            SubsectionHeader(title: String(localized: "Manual"), parameters: PanelID.transform.parameters)
            ForEach(PanelID.transform.parameters, id: \.self) { ParameterSlider(parameter: $0) }
        }
    }
}

@_spi(Harness) public struct EffectsPanel: View {
    public init() {}

    public var body: some View {
        PanelSection(panel: .effects) {
            SubsectionHeader(title: String(localized: "Post-Crop Vignetting"), parameters: [
                .vignetteAmount, .vignetteMidpoint, .vignetteRoundness, .vignetteFeather, .vignetteHighlights,
            ])
            ControlRow(label: String(localized: "Style")) { VignetteStylePicker() }
            ParameterSlider(parameter: .vignetteAmount)
            ParameterSlider(parameter: .vignetteMidpoint)
            ParameterSlider(parameter: .vignetteRoundness)
            ParameterSlider(parameter: .vignetteFeather)
            ParameterSlider(parameter: .vignetteHighlights)
            SubsectionHeader(
                title: String(localized: "Grain"),
                parameters: [.grainAmount, .grainSize, .grainRoughness, .grainColor],
            )
            ParameterSlider(parameter: .grainAmount)
            ParameterSlider(parameter: .grainSize)
            ParameterSlider(parameter: .grainRoughness)
            ParameterSlider(parameter: .grainColor)
            SubsectionHeader(title: String(localized: "Halation"), parameters: [.halationAmount, .halationSize])
            ParameterSlider(parameter: .halationAmount)
            ParameterSlider(parameter: .halationSize)
            SubsectionHeader(title: String(localized: "Bloom"), parameters: [.bloomAmount, .bloomSize])
            ParameterSlider(parameter: .bloomAmount)
            ParameterSlider(parameter: .bloomSize)
            SubsectionHeader(
                title: String(localized: "Light Leak"),
                parameters: [.leakAmount, .leakWarmth, .leakVariation],
            )
            ParameterSlider(parameter: .leakAmount)
            ParameterSlider(parameter: .leakWarmth)
            ParameterSlider(parameter: .leakVariation)
            SubsectionHeader(title: String(localized: "Dust & Scratches"), parameters: [.dustAmount, .scratchAmount])
            ParameterSlider(parameter: .dustAmount)
            ParameterSlider(parameter: .scratchAmount)
            FrameOverPhotoSection()
            SubsectionHeader(title: String(localized: "Camera Recipe"), parameters: PanelID.cameraRecipeParameters)
            FirmwareModelControls()
            ForEach(PanelID.cameraRecipeParameters, id: \.self) { ParameterSlider(parameter: $0) }
        }
    }
}

@_spi(Harness) public struct CalibrationPanel: View {
    public init() {}

    public var body: some View {
        PanelSection(panel: .calibration) {
            ControlRow(label: String(localized: "Process")) { ProcessVersion() }
            SubsectionHeader(title: String(localized: "Shadows"), parameters: [.calibrationShadowsTint])
            ParameterSlider(parameter: .calibrationShadowsTint)
            SubsectionHeader(
                title: String(localized: "Red Primary"),
                parameters: [.calibrationRedHue, .calibrationRedSaturation],
            )
            ParameterSlider(parameter: .calibrationRedHue)
            ParameterSlider(parameter: .calibrationRedSaturation)
            SubsectionHeader(
                title: String(localized: "Green Primary"),
                parameters: [.calibrationGreenHue, .calibrationGreenSaturation],
            )
            ParameterSlider(parameter: .calibrationGreenHue)
            ParameterSlider(parameter: .calibrationGreenSaturation)
            SubsectionHeader(
                title: String(localized: "Blue Primary"),
                parameters: [.calibrationBlueHue, .calibrationBlueSaturation],
            )
            ParameterSlider(parameter: .calibrationBlueHue)
            ParameterSlider(parameter: .calibrationBlueSaturation)
        }
    }
}

@_spi(Harness) public enum DevelopPanels {
    /// Shows the SwiftUI panels instead of the AppKit ones, for side-by-side measurements.
    /// Set before the window appears.
    @MainActor public static var usesSwiftUI = false
}

/// The Develop panels as SwiftUI views: the reference the AppKit panels are matched
/// against, pixel for pixel, in the harness.
@_spi(Harness) public struct SwiftUIDevelopPanels: View {
    public init() {}

    public var body: some View {
        LazyVStack(spacing: Theme.panelCardGap) {
            BasicPanel()
            ToneCurvePanel()
            ColorMixerPanel()
            ColorGradingPanel()
            DetailPanel()
            LensPanel()
            TransformPanel()
            EffectsPanel()
            CalibrationPanel()
            BorderPanel()
        }
        .padding(.horizontal, Theme.panelCardMargin)
        .padding(.top, Theme.panelCardGap)
        .padding(.bottom, Theme.panelCardMargin)
    }
}

/// The right-hand column in SwiftUI: the reference the AppKit column (`InspectorColumnView`)
/// is checked against.
@_spi(Harness) public struct InspectorView: View {
    @Environment(EditorModel.self) private var model

    public init() {}

    public var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 10) {
                HistogramView()
                ToolStrip()
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 10)

            Rectangle().fill(Theme.divider).frame(height: 1)

            ScrollView {
                if model.activeTool == .edit {
                    SwiftUIDevelopPanels()
                } else if model.activeTool == .masking {
                    MasksPanel()
                } else if model.activeTool == .crop {
                    CropToolPanel()
                    ParameterSlider(parameter: .cropAngle)
                        .padding(.horizontal, Theme.panelPadding)
                } else {
                    PlannedToolCard(tool: model.activeTool)
                }
            }
            .overlayScrollers()
            .scrollIndicators(.automatic)

            Rectangle().fill(Theme.divider).frame(height: 1)
            InspectorFooter()
        }
    }
}

/// Previous and Reset, under the panels.
struct InspectorFooter: View {
    @Environment(EditorModel.self) private var model

    var body: some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 10) {
                Button { model.pasteFromPrevious() } label: {
                    Label(String(localized: "Previous"), systemImage: "arrow.left.square")
                        .foregroundStyle(Theme.value)
                        .frame(maxWidth: .infinity)
                }
                .disabled(model.previousSelection == nil || model.info == nil)
                .help(String(localized: "Apply the previously viewed photo's settings (⌥⌘V)"))
                Button { model.resetAll() } label: {
                    Label(String(localized: "Reset"), systemImage: "arrow.counterclockwise")
                        .foregroundStyle(Theme.value)
                        .frame(maxWidth: .infinity)
                }
                .disabled(model.info == nil)
                .help(String(localized: "Reset all settings (⇧⌘R)"))
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.capsule)
            .controlSize(.regular)
        }
        .padding(.horizontal, Metrics.panelCardMargin)
        .padding(.vertical, 10)
    }
}
