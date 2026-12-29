import RedlampDesign
import RedlampEngineAPI
import SwiftUI

@_spi(Harness) public struct BasicPanel: View {
    @Environment(EditorModel.self) private var model

    public init() {}

    public var body: some View {
        let supported = model.info?.supportsWhiteBalance ?? false
        PanelSection(panel: .basic) {
            ControlRow(label: String(localized: "Treatment")) { TreatmentPicker() }
            ControlRow(label: String(localized: "Base Look")) { BaseLookMenu() }
            BaseLookAmountRow()
            ReproductionStatusRow()
            ControlRow(label: String(localized: "White Balance")) { WhiteBalanceControls() }
            ParameterSlider(parameter: .temperature, enabled: supported)
            ParameterSlider(parameter: .tint, enabled: supported)

            SubsectionHeader(
                title: String(localized: "inspector.tone", defaultValue: "Tone"),
                parameters: [.exposure, .contrast, .highlights, .shadows, .whites, .blacks],
            ) {
                AutoToneButton()
            }
            ParameterSlider(parameter: .exposure)
            ParameterSlider(parameter: .contrast)
            Spacer().frame(height: 4)
            ParameterSlider(parameter: .highlights)
            ParameterSlider(parameter: .shadows)
            ParameterSlider(parameter: .whites)
            ParameterSlider(parameter: .blacks)

            SubsectionHeader(
                title: String(localized: "Presence"),
                parameters: [.texture, .clarity, .dehaze, .vibrance, .saturation],
            )
            ParameterSlider(parameter: .texture)
            ParameterSlider(parameter: .clarity)
            ParameterSlider(parameter: .dehaze)
            Spacer().frame(height: 4)
            ParameterSlider(parameter: .vibrance)
            ParameterSlider(parameter: .saturation)
        }
    }
}

// The Basic panel's native controls, shared by the SwiftUI panel and the AppKit port
// (which hosts each one on its own), so both show exactly the same controls.

struct TreatmentPicker: View {
    @Environment(EditorModel.self) private var model

    var body: some View {
        InspectorSegments(title: String(localized: "Treatment"), selection: Binding(
            get: { model.treatment },
            set: { model.setTreatment($0) },
        )) { choice in
            Text(choice == .color ? choice.name : String(localized: "Black & White"))
        }
    }
}

/// The Base Look popup (Lightroom's Profile): the photo's look first when it came from a recipe,
/// then the looks that aren't recipes of their own (DEC-74), plus the browser.
struct BaseLookMenu: View {
    @Environment(EditorModel.self) private var model
    @State private var browsing = false

    /// The photo's embedded camera profile look, when the edit's process version renders it.
    static func embeddedLook(in model: EditorModel) -> BaseLookReference? {
        guard let embedded = model.info?.embeddedBaseLook,
              model.processVersion >= model.info?.embeddedBaseLookProcess ?? 0 else { return nil }
        return embedded
    }

    var body: some View {
        let current = model.baseLook
        let sections = BaseLookGroups.shown(in: model.recipes, photoLook: current)
        Menu {
            if let embedded = Self.embeddedLook(in: model) {
                Section(String(localized: "In This Photo")) {
                    Button {
                        model.setBaseLook(embedded)
                    } label: {
                        if embedded.isSameLook(as: current) {
                            Label(embedded.name, systemImage: "checkmark")
                        } else {
                            Text(embedded.name)
                        }
                    }
                    .help(String(localized: "The look of the camera profile embedded in this file"))
                }
            }
            cameraProfiles(current: current)
            if !model.unavailableProfiles.isEmpty {
                Menu(String(localized: "Unavailable profiles")) {
                    ForEach(model.unavailableProfiles, id: \.self) { profile in
                        Text(profile.detail)
                    }
                }
            }
            ForEach(sections, id: \.name) { section in
                Section(BaseLookGroups.displayName(section.name)) {
                    ForEach(section.looks, id: \.self) { look in
                        Button {
                            model.setBaseLook(look.reference)
                        } label: {
                            if look.matches(current) {
                                Label(look.reference.displayTitle, systemImage: "checkmark")
                            } else if let icon = LookIconImage.image(for: look.id, points: 18) {
                                Label { Text(look.reference.displayTitle) } icon: { Image(nsImage: icon) }
                            } else {
                                Text(look.reference.displayTitle)
                            }
                        }
                    }
                }
            }
            Divider()
            Button(String(localized: "Browse Base Looks…")) { browsing = true }
            Button(String(localized: "Choose Camera Profiles…")) { CameraProfileChooser.choose(model: model) }
                .help(
                    String(
                        localized: "Adobe .dcp and .xmp profiles, or folders of them, read where they are on this Mac",
                    ),
                )
        } label: {
            InspectorMenuLabel(value: current.displayTitle)
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .accessibilityIdentifier("baseLook.menu")
        .help(
            String(
                localized: "The look under every slider (Lightroom: Profile). Every look, film stock and LUT is in the Base Looks panel, with search.",
            ),
        )
        .popover(isPresented: $browsing, arrowEdge: .leading) {
            BaseLookBrowser()
                .environment(model)
        }
        .alert(
            String(localized: "Some files can't be used as camera profiles"),
            isPresented: Binding(
                get: { !model.cameraProfileIssues.isEmpty },
                set: {
                    if !$0 {
                        model.cameraProfileIssues = []
                    }
                },
            ),
        ) {
            Button(String(localized: "OK")) { model.cameraProfileIssues = [] }
        } message: {
            Text(model.cameraProfileIssues.joined(separator: "\n"))
        }
    }

    /// The photographer's Adobe profiles for the photo's camera: Adobe Raw, Camera Matching and
    /// their own as sections, Adobe's creative groups as submenus (TON-51, TON-52).
    @ViewBuilder private func cameraProfiles(current: BaseLookReference) -> some View {
        let sections = model.cameraProfileSections
        let creative = sections.filter { section in
            section.looks.allSatisfy {
                if case .creative = $0.group {
                    true
                } else {
                    false
                }
            }
        }
        ForEach(sections.filter { section in !creative.contains { $0.name == section.name } }, id: \.name) { section in
            Section(BaseLookGroups.displayName(section.name)) {
                ForEach(section.looks) { look in profileButton(look, current: current) }
            }
        }
        if !creative.isEmpty {
            Section(String(localized: "Creative")) {
                ForEach(creative, id: \.name) { section in
                    Menu(BaseLookGroups.displayName(section.name)) {
                        ForEach(section.looks) { look in profileButton(look, current: current) }
                    }
                }
            }
        }
    }

    private func profileButton(_ look: CameraProfileLook, current: BaseLookReference) -> some View {
        Button {
            model.setBaseLook(look.reference)
        } label: {
            if look.matches(current) {
                Label(look.menuTitle, systemImage: "checkmark")
            } else {
                Text(look.menuTitle)
            }
        }
        .help(look.supportDetail)
    }
}

/// The Base Look's strength, as Lightroom's profile Amount, drawn as `ParameterSlider` draws a
/// parameter's row. The AppKit port draws it with a `SliderRowView` of its own (`BasicPanelView`).
struct BaseLookAmountRow: View {
    static let amountSpec = FieldSpec(range: BaseLookReference.amountRange)
    static let defaultAmount: Double = 100
    static let help =
        String(localized: "Base Look Amount: 0 turns the look off, 200 doubles it. Double-click to reset.")

    @Environment(EditorModel.self) private var model
    @Environment(\.valueColumnWidth) private var column
    @State private var isHovering = false

    /// In Basic's value column, beside its slider rows.
    private var amountFieldWidth: CGFloat {
        max(column ?? 0, ValueFieldView.columnTextWidth(for: [Self.amountSpec])) + 2 * ValueFieldView.wellPadding
    }

    var body: some View {
        let amount = model.baseLook.amount
        HStack(spacing: 6) {
            Text(String(localized: "Amount"))
                .font(Theme.labelFont)
                .foregroundStyle(isHovering ? Theme.labelHover : Theme.label)
                .lineLimit(1)
                .frame(width: Theme.labelWidth, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { model.setBaseLookAmount(Self.defaultAmount) }
            SliderTrack(
                spec: Self.amountSpec,
                value: amount,
                onBegin: { model.beginEdit() },
                onChange: { model.setBaseLookAmount($0) },
                onEnd: { model.endEdit(
                    .baseLook,
                    String(localized: "Base Look Amount"),
                    value: EditorModel.baseLookAmountText,
                ) },
                onReset: { model.setBaseLookAmount(Self.defaultAmount) },
            )
            ValueFieldControl(
                spec: Self.amountSpec, value: amount, identifier: "baseLook.amount.value",
                onBegin: { model.beginEdit() },
                onChange: { model.setBaseLookAmount($0) },
                onEnd: { model.endEdit(
                    .baseLook,
                    String(localized: "Base Look Amount"),
                    value: EditorModel.baseLookAmountText,
                ) },
            )
            .frame(width: amountFieldWidth, height: Metrics.rowHeight)
            .padding(.trailing, -ValueFieldView.wellPadding)
        }
        .frame(height: Theme.rowHeight)
        .onHover { isHovering = $0 }
        .help(Self.help)
    }
}

/// Under Redlamp Reproduction: how the camera's exposure is calibrated, what bends the rendering
/// away from the scene's own values, and Calibrate from Target with what follows it (TON-39, CAM-28).
struct ReproductionStatusRow: View {
    @Environment(EditorModel.self) private var model

    var body: some View {
        if model.baseLook.isReproduction {
            VStack(alignment: .leading, spacing: 5) {
                Text(model.calibrationStatus)
                    .accessibilityIdentifier("reproduction.calibration")
                if let changes = model.reproductionChanges {
                    Label(changes, systemImage: "exclamationmark.triangle")
                        .accessibilityIdentifier("reproduction.changes")
                }
                if let message = model.calibrationMessage {
                    Text(message).foregroundStyle(Theme.label)
                }
                HStack(spacing: 6) {
                    Button(String(localized: "Calibrate from Target…")) { _ = model.perform(.calibrateFromTarget) }
                        .disabled(!model.canCalibrateFromTarget)
                        .accessibilityIdentifier("reproduction.calibrate")
                        .help(
                            String(
                                localized: "Click a target's grey patch to calibrate this camera's exposure, after white balancing on it",
                            ),
                        )
                    if model.canUpdateCalibration {
                        Button(String(localized: "Update Calibration")) { model.updateCalibration() }
                            .help(String(localized: "Give this photo the camera's calibration as it is now"))
                    }
                    if let entry = model.cameraCalibration {
                        Button(String(localized: "Forget")) { model.forgetCalibration() }
                            .help(
                                String(
                                    localized: "Forget the calibration for \(String(describing: entry.camera)); edits keep the exposure they have",
                                ),
                            )
                    }
                }
                .controlSize(.small)
            }
            .font(Theme.labelFont)
            .foregroundStyle(Theme.secondaryLabel)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// The eyedropper and the white balance preset menu.
struct WhiteBalanceControls: View {
    @Environment(EditorModel.self) private var model

    var body: some View {
        let supported = model.info?.supportsWhiteBalance ?? false
        @Bindable var model = model
        HStack(spacing: 6) {
            Menu {
                Picker(String(localized: "White Balance"), selection: Binding(
                    get: { model.whiteBalanceMode },
                    set: { model.setWhiteBalanceMode($0) },
                )) {
                    ForEach(WhiteBalanceMode.allCases, id: \.self) { Text($0.name).tag($0) }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } label: {
                InspectorMenuLabel(value: model.whiteBalanceMode.name)
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "White Balance"))
            .accessibilityValue(model.whiteBalanceMode.name)
            .disabled(!supported)
            Button {
                model.eyedropperActive.toggle()
            } label: {
                Image(systemName: "eyedropper")
                    .font(.system(size: 13))
                    .foregroundStyle(model.eyedropperActive ? Theme.accent : Theme.value)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .controlSize(.regular)
            .accessibilityLabel(String(localized: "White Balance Selector (W): click a neutral area of the photo"))
            .accessibilityAddTraits(model.eyedropperActive ? .isSelected : [])
            .disabled(!supported)
            .help(String(localized: "White Balance Selector (W): click a neutral area of the photo"))
        }
    }
}

struct AutoToneButton: View {
    @Environment(EditorModel.self) private var model

    var body: some View {
        Button { model.autoTone() } label: {
            Label(String(localized: "Auto"), systemImage: "wand.and.stars")
                .foregroundStyle(Theme.value)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.capsule)
        .controlSize(.small)
        .disabled(model.info == nil)
        .help(String(localized: "Auto tone (⌘U)"))
    }
}
