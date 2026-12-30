import AppKit
import RedlampCanvas
import RedlampEngineAPI
import SwiftUI
import UniformTypeIdentifiers

/// The photo with everything drawn over it: the tools' overlays, the status pill, the canvas
/// controls. The harness hosts it beside panels it is building.
@_spi(Harness) public struct CanvasArea: View {
    let onOpen: () -> Void
    @Environment(EditorModel.self) private var model
    @Environment(ThemeSettings.self) private var theme
    @State private var dropTargeted = false
    @Namespace private var canvasSpace
    @State private var controlsRect = CGRect.zero

    public init(onOpen: @escaping () -> Void) {
        self.onOpen = onOpen
    }

    public var body: some View {
        @Bindable var model = model
        let showsControls = model.info != nil && model.lightsOut == 0 && !model.isPresenting
        ZStack {
            Color(white: 0.12)

            if model.selection != nil {
                CanvasView(
                    feed: model.frames,
                    controller: model.canvas,
                    clickAction: model.isSpacePanning ? .zoom
                        : [.masking, .crop, .heal].contains(model.activeTool) || model.isPlacingGuides
                        ? .none
                        : (model.eyedropperActive || model.pointColorEyedropperActive || model.calibrationTargetActive
                            ? .sample : .zoom),
                    previewHDR: model.canvas.previewHDR && model.info?.isRaw == true && model.module == .develop &&
                        !model.showClipping && !model.showRawClipping,
                    surround: model.colorAssessment
                        ? CanvasMetalView.assessmentSurround
                        : model.lightsOut == 0 ? model.developBackground.level
                        : PhotoSurround.level(lightsOut: model.lightsOut),
                    whiteFrame: model.colorAssessment ? CanvasMetalView.assessmentFrame : 0,
                    // Library covers this still-mounted canvas. Its loupe and Compare must
                    // receive their own pinch and two-finger scroll events.
                    forwardsCoveredEvents: model.module == .develop && model.commandPalette == nil,
                    controlsRect: showsControls ? controlsRect : .zero,
                    photoMenu: { FilmstripMenu.canvasMenu(model: model) },
                    surroundMenu: { DevelopBackgroundPreference.shared.menu() },
                    onSample: { model.sampleEyedropper(at: $0) },
                    onHover: { model.hoverReadout(at: $0) },
                    onCommandScroll: { model.scrollSizedBrush(by: $0, feather: $1) },
                )
            }
        }
        // Everything drawn over the photo lives in overlays: they render above the Metal
        // layer, whereas ZStack siblings of the canvas would be hidden beneath it.
        // The chrome over the photo is rebuilt for a new theme; the Metal canvas is not.
        .overlay {
            statusLayer
                .padding(stagePadding)
                .id(theme.selection)
        }
        .overlay {
            // Full canvas: mask geometry uses the same coordinates as the Metal view.
            if model.activeTool == .masking, model.info != nil, !model.isShowingOriginal {
                MaskOverlayView()
                    .allowsHitTesting(!model.isSpacePanning)
            }
        }
        .overlay {
            if model.activeTool == .crop, model.info != nil, !model.isShowingOriginal {
                CropOverlayView()
                    .allowsHitTesting(!model.isSpacePanning)
            }
        }
        .overlay {
            if model.activeTool == .heal, model.info != nil, !model.isShowingOriginal {
                HealOverlayView()
                    .allowsHitTesting(!model.isSpacePanning)
            }
        }
        .overlay {
            if model.isPlacingGuides, model.activeTool == .edit, model.info != nil, !model.isShowingOriginal {
                GuidesOverlayView()
                    .allowsHitTesting(!model.isSpacePanning)
            }
        }
        .overlay {
            if model.isComparing, model.hasFrame {
                CompareOverlay()
            }
        }
        .overlay {
            if let target = model.calibrationTarget, model.info != nil {
                CalibrationTargetAnchor(target: target)
            }
        }
        .overlay(alignment: .topLeading) {
            if model.infoOverlay > 0, model.lightsOut == 0, let info = model.info {
                InfoOverlay(info: info, detailed: model.infoOverlay == 2)
                    .padding(16)
                    .padding(stagePadding)
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .top) {
            VStack(spacing: 8) {
                // The command palette says what it's previewing beside its own hint bar.
                if model.lightsOut == 0, model.commandPalette == nil,
                   model.exportStatus != nil || model.currentProfileWarning != nil
                   || model.isShowingOriginal || model.previewingRecipe != nil || model.previewingLook != nil
                   || model.previewingEdit != nil
                   || model.eyedropperActive || model.pointColorEyedropperActive || model.calibrationTargetActive
                   || model.drawingKind != nil
                   || (model.notice != nil && !model.canStartOver)
                   || (model.info != nil && model.isBaseLookMissing) {
                    StatusPill(text: statusText)
                }
                if model.canStartOver, let notice = model.notice {
                    DamagedEditBanner(notice: notice)
                }
                SaveErrorBanner(module: .develop)
                IncidentBanner(module: .develop)
                if model.lightsOut == 0, !model.isPresenting {
                    ProvenanceBanner()
                }
            }
            .padding(.top, 14)
            .padding(stagePadding)
            .id(theme.selection)
        }
        .sheet(isPresented: $model.showingSoftProof) {
            PrintProofSheet().environment(model)
        }
        .overlay(alignment: .bottom) {
            if showsControls {
                CanvasControls()
                    .contentShape(Rectangle())
                    .pointerStyle(.default)
                    .onGeometryChange(for: CGRect.self) { [canvasSpace] proxy in
                        proxy.frame(in: .named(canvasSpace))
                    } action: { frame in
                        controlsRect = frame
                    }
                    .padding(.bottom, 14)
                    .padding(stagePadding)
                    .id(theme.selection)
            }
        }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(Color.white.opacity(0.6), style: StrokeStyle(lineWidth: 2, dash: [8, 6]))
                    .padding(12)
                    .padding(stagePadding)
                    .allowsHitTesting(false)
            }
        }
        .coordinateSpace(name: canvasSpace)
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            Task {
                var urls: [URL] = []
                for provider in providers {
                    if let url = try? await provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier) as? Data,
                       let fileURL = URL(dataRepresentation: url, relativeTo: nil) {
                        urls.append(fileURL)
                    }
                }
                model.open(urls)
            }
            return true
        }
    }

    /// Chrome over the photo is laid out on the stage (the canvas minus the panels' space).
    private var stagePadding: EdgeInsets {
        let insets = model.canvas.stageInsets
        return EdgeInsets(top: insets.top, leading: insets.leading, bottom: insets.bottom, trailing: insets.trailing)
    }

    private var statusLayer: some View {
        let developed = model.sensorPreviewURL != nil && model.sensorPreviewURL == model.selection
        return ZStack {
            if !model.hasFrame, let thumbnail = model.selectionThumbnail {
                Image(decorative: thumbnail, scale: 1)
                    .resizable()
                    .scaledToFit()
                    .opacity(developed ? 1 : 0.85)
                    .allowsHitTesting(false)
            }

            if model.isLoading, !developed {
                ProgressView()
                    .controlSize(.large)
                    .padding(18)
                    .glassEffect(.regular, in: .circle)
            }

            if let download = model.download {
                OriginalDownloadStatus(download: download, cancel: model.cancelDownload, again: model.downloadAgain)
            }

            if let message = model.errorMessage {
                HStack(spacing: 10) {
                    Label(message, systemImage: "exclamationmark.triangle")
                    Button(model
                        .formatNotSupportedYet ? String(localized: "Send Feedback…") : String(localized: "Report…")) {
                            model.sendFeedback(model.openErrorReport)
                        }
                        .buttonStyle(.borderless)
                        .help(model.formatNotSupportedYet
                            ?
                            String(
                                localized: "Ask for these files to be supported. You can follow the reply in Your Reports.",
                            )
                            : String(localized: "Report a Bug about this photo not opening"))
                }
                .font(.callout)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .glassEffect(.regular, in: .capsule)
            }

            if model.library.count == 0, model.selection == nil {
                EmptyStateView(onOpen: onOpen)
            }
        }
    }

    private var statusText: String {
        if let status = model.exportStatus ?? model.currentProfileWarning {
            return status
        }
        if let kind = model.drawingKind {
            return String(localized: "Drag on the photo to draw a \(String(describing: kind.name))  ·  Esc to cancel")
        }
        if model.eyedropperActive {
            return String(localized: "Click a neutral area to set white balance  ·  Esc to cancel")
        }
        if model.pointColorEyedropperActive {
            return String(localized: "Click a colour to add a Point Color swatch  ·  Esc to cancel")
        }
        if model.calibrationTargetActive {
            return String(localized: "Click the target's grey patch to calibrate  ·  Esc to cancel")
        }
        if let recipe = model.previewingRecipe {
            return String(localized: "Preview: \(String(describing: recipe.displayName))")
        }
        if let look = model.previewingLook {
            return String(localized: "Preview: \(String(describing: look.look.name))")
        }
        if model.previewingEdit != nil {
            return String(localized: "Preview")
        }
        if model.isShowingOriginal {
            return String(localized: "Before")
        }
        if let notice = model.notice, !model.canStartOver {
            return notice
        }
        if let standIn = model.cameraProfileStandIn {
            return String(
                localized: "\(String(describing: model.baseLook.name)) is unavailable for this photo  ·  \(String(describing: standIn.name)) stands in",
            )
        }
        return String(
            localized: "Base Look “\(String(describing: model.baseLook.name))” isn't installed  ·  Showing the photo without it",
        )
    }
}

/// Lightroom's loupe info overlay (`I`): file and camera, then capture details.
private struct InfoOverlay: View {
    let info: ImageInfo
    let detailed: Bool
    @Environment(EditorModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(info.fileName)
                .font(.system(size: 14, weight: .semibold))
            Text([
                "\(info.pixelSize.width) × \(info.pixelSize.height)",
                info.cameraName,
                info.formatDescription,
            ].compactMap(\.self).joined(separator: "  ·  "))
            if detailed {
                Text(info.exposureSummary.joined(separator: "   "))
                if let lens = info.lens {
                    Text(lens)
                }
                if let date = info.captureDate {
                    Text(date.formatted(date: .abbreviated, time: .standard))
                }
                let metadata = model.currentMetadata
                if metadata.rating > 0 || metadata.flag != nil {
                    Text([
                        metadata.rating > 0 ? String(repeating: "★", count: metadata.rating) : nil,
                        metadata.flag.map { $0 == .pick ? String(localized: "Pick") : String(localized: "Rejected") },
                    ].compactMap(\.self).joined(separator: "  "))
                }
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(Color.white.opacity(0.92))
        .shadow(color: .black.opacity(0.8), radius: 2)
    }
}

/// A damaged edit can't be shown or saved over; Start Over keeps it in the sidecar and begins again.
private struct DamagedEditBanner: View {
    let notice: String
    @Environment(EditorModel.self) private var model

    var body: some View {
        HStack(spacing: 10) {
            Label(notice, systemImage: "exclamationmark.triangle.fill")
                .symbolRenderingMode(.multicolor)
            Button(String(localized: "Start Over")) { model.startOver() }
                .buttonStyle(.borderless)
                .help(String(localized: "Start a new edit. The damaged file is kept in the photo's sidecar."))
        }
        .font(.system(size: 12, weight: .medium))
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .glassEffect(.regular, in: .capsule)
    }
}

private struct StatusPill: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .glassEffect(.regular, in: .capsule)
    }
}

/// Floating Liquid Glass controls. Glass lives only on floating chrome, never behind
/// the photo's editing surface.
struct CanvasControls: View {
    private let controlHeight: CGFloat = 22
    private let inset: CGFloat = 4
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @Environment(EditorModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ViewThatFits(in: .horizontal) {
            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) { groups }
            }
            GlassEffectContainer(spacing: 8) {
                VStack(spacing: 8) { groups }
            }
        }
    }

    /// Keep each glass group at its natural width. A narrow stage can wrap
    /// between groups without shrinking the selection or the hit targets.
    @ViewBuilder private var groups: some View {
        @Bindable var model = model
        HStack(spacing: 2) {
            zoomButton(String(localized: "Fit"), .fit)
            zoomButton(String(localized: "Fill"), .fill)
            zoomButton("1:1", .oneToOne)
            zoomButton("2:1", .twoToOne)
            Text("\(model.canvas.zoomPercent)%")
                .font(Theme.captionFont.monospacedDigit())
                .foregroundStyle(Theme.secondaryLabel)
                .frame(minWidth: 38)
                .padding(.trailing, 2)
                .fixedSize()
        }
        .fixedSize()
        .padding(inset)
        .background(Color(nsColor: .windowBackgroundColor).opacity(opaque ? 1 : 0.60), in: .capsule)
        .glassEffect(.regular, in: .capsule)

        HStack(spacing: 4) {
            HStack(spacing: 0) {
                iconToggle(
                    model.compareLayout.symbol,
                    isOn: $model.showBefore,
                    help: String(localized: "Before / After (\\)"),
                )
                Menu {
                    CompareLayoutPicker()
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(Theme.label)
                        .frame(width: 18, height: controlHeight)
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
                .modifier(CanvasControlFeedback(pressed: false))
                .accessibilityLabel(String(localized: "Before / After Layout (Y)"))
                .help(String(localized: "Before / After Layout (Y)"))
            }
            if model.canvas.supportsHDR, model.info?.isRaw == true {
                Button { model.canvas.previewHDR.toggle() } label: {
                    CanvasZoomLabel(title: "HDR", selected: model.canvas.previewHDR)
                }
                .buttonStyle(CanvasControlStyle())
                .disabled(model.showClipping || model.showRawClipping)
                .accessibilityAddTraits(model.canvas.previewHDR ? .isSelected : [])
                .help(String(localized: "Preview RAW highlights in HDR. Clipping warnings use SDR."))
                .automationIdentifier("canvas.hdr")
            }
            iconToggle(
                "exclamationmark.triangle",
                isOn: $model.showClipping,
                help: String(localized: "Show Clipping (J)"),
            )
            iconToggle(
                "camera.aperture",
                isOn: $model.showRawClipping,
                help: String(localized: "Show Sensor Clipping (⌥J)"),
            )
            Button { model.perform(.softProof) } label: {
                Image(systemName: "printer").font(.system(size: 12))
                    .frame(width: 26, height: controlHeight).contentShape(Rectangle()).foregroundStyle(Theme.label)
            }
            .buttonStyle(CanvasControlStyle())
            .accessibilityLabel(String(localized: "Soft Proof…"))
            .help(String(localized: "Soft Proof…"))
            .automationIdentifier("canvas.softProof")
            iconToggle(
                "square.dashed",
                isOn: $model.colorAssessment,
                help: String(localized: "Color Assessment View (⇧L)"),
            )
        }
        .fixedSize()
        .padding(inset)
        .background(Color(nsColor: .windowBackgroundColor).opacity(opaque ? 1 : 0.60), in: .capsule)
        .glassEffect(.regular, in: .capsule)
    }

    private func zoomButton(_ title: String, _ zoom: CanvasController.Zoom) -> some View {
        let selected = model.canvas.zoom == zoom
        return Button {
            withAnimation(reduceMotion ? nil : .snappy) { model.canvas.zoom = zoom }
        } label: {
            CanvasZoomLabel(title: title, selected: selected)
        }
        .buttonStyle(CanvasControlStyle())
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func iconToggle(_ symbol: String, isOn: Binding<Bool>, help: String) -> some View {
        Button {
            isOn.wrappedValue.toggle()
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 12))
                .frame(width: 26, height: controlHeight)
                .contentShape(Rectangle())
                .foregroundStyle(isOn.wrappedValue ? Color.accentColor : Theme.label)
                .background(Capsule().fill(isOn.wrappedValue ? Theme.selection : .clear))
        }
        .buttonStyle(CanvasControlStyle())
        .accessibilityAddTraits(isOn.wrappedValue ? .isSelected : [])
        .accessibilityLabel(help)
        .help(help)
    }
}

struct CanvasControlStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.modifier(CanvasControlFeedback(pressed: configuration.isPressed))
    }
}

/// Overlay the selection fill so even the active control responds to the pointer.
struct CanvasControlFeedback: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State var hovered = false
    let pressed: Bool

    func body(content: Content) -> some View {
        content
            .overlay {
                Capsule()
                    .fill(.primary.opacity(pressed ? 0.19 : hovered ? 0.11 : 0))
                    .allowsHitTesting(false)
            }
            .scaleEffect(pressed && !reduceMotion ? 0.95 : 1)
            .contentShape(Rectangle())
            .onHover { hovered = $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hovered)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.09), value: pressed)
    }
}

struct CanvasZoomLabel: View {
    let title: String
    let selected: Bool

    var body: some View {
        Text(verbatim: title)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(selected ? Theme.labelHover : Theme.label)
            .lineLimit(1)
            .padding(.horizontal, 7)
            .frame(minWidth: 30, minHeight: 22)
            .fixedSize()
            .background(.primary.opacity(selected ? 0.18 : 0), in: .capsule)
            .contentShape(Rectangle())
    }
}

/// The Before / After layouts, checked by the current one. Choosing one also shows it.
public struct CompareLayoutPicker: View {
    @Environment(EditorModel.self) private var model

    public init() {}

    public var body: some View {
        Picker(String(localized: "Before / After Layout"), selection: Binding(
            get: { model.compareLayout },
            set: { model.showComparison(in: $0) },
        )) {
            ForEach(CompareLayout.allCases) { layout in
                Label(layout.title, systemImage: layout.symbol).tag(layout)
            }
        }
        .pickerStyle(.inline)
        .labelsHidden()
    }
}

private struct EmptyStateView: View {
    let onOpen: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "photo.stack")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(Theme.secondaryLabel)
            Text(String(localized: "Open a folder of photos to start editing"))
                .font(.title3)
                .foregroundStyle(Theme.value)
            Text(
                String(
                    localized: "RAW from most cameras (ARW, CR3, NEF, RAF, DNG…), plus JPEG, HEIC and TIFF.\nOr drop files and folders here.",
                ),
            )
            .multilineTextAlignment(.center)
            .font(.callout)
            .foregroundStyle(Theme.secondaryLabel)
            Button(String(localized: "Open Folder…"), action: onOpen)
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                .keyboardShortcut("o")
        }
        .padding(40)
    }
}
