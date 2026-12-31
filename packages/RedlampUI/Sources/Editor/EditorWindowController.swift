import AppKit
import RedlampDesign
import SwiftUI

/// The editor window. It is AppKit rather than a SwiftUI scene for the macOS 26 split view
/// (see `EditorSplitViewController`): the panels overlay the canvas instead of squeezing
/// it, and the toolbar's tracking separators put each panel's buttons in its own titlebar
/// section, which SwiftUI's split views don't offer.
@MainActor
public final class EditorWindowController: NSWindowController, NSToolbarDelegate, NSWindowDelegate {
    /// The window sheets attach to: the one in front, or the editor's when Redlamp isn't the
    /// active app (scripted captures and the regression suite run it in the background).
    public static var frontWindow: NSWindow? {
        NSApp.keyWindow ?? NSApp.mainWindow ?? harnessWindow
            ?? NSApp.windows.first { $0.isVisible && $0.windowController is EditorWindowController }
    }

    /// The window the harness shows the library's sheets over while it runs in the background, with no key window.
    @_spi(Harness) public weak static var harnessWindow: NSWindow?

    private let model: EditorModel
    private let theme: ThemeSettings
    private let onExport: () -> Void
    private weak var assistantItem: NSToolbarItem?
    private var trackers: [Tracker] = []
    private var inputMonitor: Any?
    isolated deinit {
        if let inputMonitor {
            NSEvent.removeMonitor(inputMonitor)
        }
    }

    private weak var exportItem: NSToolbarItem?
    private weak var feedbackItem: NSToolbarItem?
    private lazy var themePopover = makeThemePopover()

    private func makeThemePopover() -> NSPopover {
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView: ThemePopover(theme: theme).focusEffectDisabled())
        return popover
    }

    public init(
        model: EditorModel, theme: ThemeSettings,
        onOpen: @escaping () -> Void, onExport: @escaping () -> Void,
        onExportWithPrevious: @escaping () -> Void,
    ) {
        self.model = model
        self.theme = theme
        self.onExport = onExport

        let develop = NSHostingController(rootView: EditorContentView(model: model, theme: theme, onOpen: onOpen)
            .focusEffectDisabled())
        develop.sizingOptions = []
        let content = ModuleContentController(model: model, theme: theme, develop: develop)
        let split = EditorSplitViewController(model: model, theme: theme, content: content)
        let root = EditorRootViewController(
            split: split,
            overlays: EditorOverlays(
                model: model, theme: theme,
                onOpen: onOpen, onExport: onExport, onExportWithPrevious: onExportWithPrevious,
            ),
        )

        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 1600, height: 1000),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false,
        )
        window.contentViewController = root
        window.contentMinSize = CGSize(width: 1100, height: 700)
        window.setContentSize(CGSize(width: 1600, height: 1000))
        window.toolbarStyle = .unifiedCompact
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.center()
        window.setFrameAutosaveName(String(localized: "Redlamp Editor"))
        super.init(window: window)
        window.delegate = self

        let toolbar = NSToolbar(identifier: "Editor")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar
        startTracking(root: root)

        // The window starts focused on its own content rather than the first toolbar button.
        window.initialFirstResponder = root.view
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    // MARK: - Closing

    /// The window is kept for reopening, without the photo's memory.
    public func windowWillClose(_: Notification) {
        model.assistant.stop()
        model.windowClosed()
    }

    override public func showWindow(_ sender: Any?) {
        if window?.isVisible == false {
            model.windowReopened()
        }
        super.showWindow(sender)
    }

    private func startTracking(root: EditorRootViewController) {
        let host = NSHostingView(rootView: AssistantOverlay(model: model).focusEffectDisabled())
        let bottom = host.bottomAnchor.constraint(equalTo: root.view.bottomAnchor, constant: -64)
        let center = host.centerXAnchor.constraint(equalTo: root.view.centerXAnchor)
        if model.onShowAssistant != nil {
            host.translatesAutoresizingMaskIntoConstraints = false
            host.sizingOptions = [.intrinsicContentSize]
            root.view.addSubview(host)
            NSLayoutConstraint.activate([center, bottom])
            inputMonitor = NSEvent.addLocalMonitorForEvents(matching: [
                .leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, .magnify, .smartMagnify, .scrollWheel,
            ]) { [weak self, weak host] event in
                guard let self, let host, let window, event.window === window,
                      model.assistant.driver != nil else { return event }
                if event.type == .keyDown {
                    if !(window.firstResponder is NSTextView), !model.isModalDialogOpen,
                       event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command {
                        if event.keyCode == 47, model.assistant.driver == .agent {
                            model.assistant.takeOver()
                            return nil
                        }
                        if event.keyCode == 36, model.assistant.driver != .agent {
                            model.assistant.handBack()
                            return nil
                        }
                    }
                } else {
                    if host.bounds.contains(host.convert(event.locationInWindow, from: nil)) {
                        return event
                    }
                    if event.type == .scrollWheel, !event.momentumPhase.isEmpty {
                        return event
                    }
                }
                // Pause before the editor handles this very same event. Don't swallow the first click.
                model.assistant.takeOver()
                return event
            }
        }
        trackers = [
            Tracker { [weak self, weak host] in
                guard let self, let host else { return }
                let assistant = model.assistant
                host.isHidden = assistant.pending == nil && assistant.code == nil && assistant
                    .ending == nil && !assistant.showsBatchResult(in: model)
                #if DEBUG || REDLAMP_PROFILING
                    let strip = model.makesRoomForFilmstrip || (model.filmstripVisible && model.keepsFilmstripShown)
                #else
                    let strip = model.makesRoomForFilmstrip
                #endif
                bottom.constant = -64 - (strip ? model.filmstripHeight + PanelMetrics.inset : 0)
                center.constant = ((model.leftPanelVisible ? PanelMetrics.sidebarNominal : 0)
                    - (model.rightPanelVisible ? PanelMetrics.inspectorNominal : 0)) / 2
                assistantItem?.badge = assistant.pending != nil || assistant.review.draft != nil ? .count(1) : nil
                assistantItem?.toolTip = String(localized: "Editing Assistant") + " · " + assistant.status
            },
            Tracker { [weak self] in
                guard let self, let window else { return }
                window.title = model.info?.fileName ?? "Redlamp"
                window.subtitle = model.info?.cameraName ?? ""
            },
            // The app has the theme's appearance too (`ThemeSettings.applyAppearance(to:)`), which a window built
            // without it, as tests build one, doesn't.
            Tracker { [weak self] in
                guard let self else { return }
                window?.appearance = NSAppearance(named: theme.appearanceName)
            },
            Tracker { [weak self] in
                guard let self else { return }
                exportItem?.isEnabled = model.canExport
            },
            Tracker { [weak self] in
                guard let self else { return }
                root.showsOverlays = model.showShortcuts || model.commandPalette != nil
            },
            Tracker { [weak self] in
                self?.feedbackItem?.badge = Self.feedbackBadge
            },
            // A batch export's photos still to write, seen with the filmstrip hidden too.
            Tracker { [weak self] in
                guard let self else { return }
                exportItem?.badge = model.batchExport.progress.map { .count($0.total - $0.done) }
            },
        ]
    }

    // MARK: - Toolbar

    public func toolbarDefaultItemIdentifiers(_: NSToolbar) -> [NSToolbarItem.Identifier] {
        [
            .flexibleSpace, .leftPanel, .sidebarTrackingSeparator,
            .modules, .export, .space, .view,
            .inspectorTrackingSeparator, .rightPanel, .flexibleSpace,
        ] + (model.onShowAssistant == nil ? [] : [.assistant]) + [
            .theme, .feedback,
        ]
    }

    public func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    public func toolbar(
        _: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar _: Bool,
    ) -> NSToolbarItem? {
        switch identifier {
        case .leftPanel, .rightPanel:
            let left = identifier == .leftPanel
            let label = left ? ShortcutAction.toggleLeftPanel.title : ShortcutAction.toggleRightPanel.title
            let action = left ? #selector(toggleSidebar(_:)) : #selector(toggleInspector(_:))
            let item = NSToolbarItem(itemIdentifier: identifier)
            item.label = label
            item.toolTip = label
            item.target = self
            item.action = action
            let control = PanelToggle(
                label: label, symbol: left ? "sidebar.left" : "sidebar.right",
                toggle: { [weak self] in self?.tryToPerform(action, with: nil) },
            )
            item.view = NSHostingView(rootView: control.focusEffectDisabled())
            item.isBordered = false
            return item
        case .modules:
            return ModulePicker.item(identifier, model: model)
        case .export:
            let item = button(
                identifier,
                String(localized: "Export"),
                "square.and.arrow.up",
                help: String(localized: "Export (⇧⌘E)"),
                action: #selector(export),
            )
            item.autovalidates = false
            item.isEnabled = model.canExport
            exportItem = item
            return item
        case .view:
            let item = NSToolbarItem(itemIdentifier: identifier)
            let strip = ViewToggleStrip(model: model)
            let glass = NSGlassEffectView(frame: strip.bounds)
            GlassStrip.configure(glass, height: TitlebarStrip.height, content: strip)
            NSLayoutConstraint.activate([
                glass.widthAnchor.constraint(equalToConstant: strip.intrinsicContentSize.width),
                glass.heightAnchor.constraint(equalToConstant: TitlebarStrip.height),
            ])
            item.view = glass
            item.isBordered = false
            return item
        case .assistant:
            let title = String(localized: "Editing Assistant")
            let item = button(identifier, title, "sparkles", help: title, action: #selector(showAssistant))
            assistantItem = item
            return item
        case .theme:
            return button(
                identifier,
                String(localized: "Theme"),
                "paintpalette",
                help: String(localized: "Theme"),
                action: #selector(showTheme(_:)),
            )
        case .feedback:
            let item = button(
                identifier, String(localized: "Feedback"), "exclamationmark.bubble",
                help: String(localized: "Report a Bug or Send Feedback"),
                action: #selector(sendFeedback),
            )
            item.badge = Self.feedbackBadge
            feedbackItem = item
            return item
        default:
            return nil
        }
    }

    private func button(
        _ identifier: NSToolbarItem.Identifier, _ label: String, _ symbol: String, help: String, action: Selector,
    ) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = label
        item.image = Self.symbol(symbol, label)
        item.toolTip = help
        item.isBordered = true
        item.target = self
        item.action = action
        return item
    }

    private static func symbol(_ name: String, _ description: String) -> NSImage {
        NSImage(systemSymbolName: name, accessibilityDescription: description) ?? NSImage()
    }

    @objc func toggleSidebar(_: Any?) {
        model.leftPanelVisible.toggle()
    }

    @objc func toggleInspector(_: Any?) {
        model.rightPanelVisible.toggle()
    }

    @objc private func export() {
        onExport()
    }

    /// Reports with a reply or a change of state since they were seen, and reports waiting to be sent.
    private static var feedbackBadge: NSItemBadge? {
        let count = FeedbackHistory.shared.newsCount + FeedbackHistory.shared.queued.count
        return count > 0 ? .count(count) : nil
    }

    @objc private func sendFeedback() {
        model.sendFeedback()
    }

    @objc private func showAssistant() {
        model.onShowAssistant?()
    }

    @objc private func showTheme(_ item: NSToolbarItem) {
        if themePopover.isShown {
            themePopover.close()
        } else {
            themePopover.show(relativeTo: item)
        }
    }
}

private extension NSToolbarItem.Identifier {
    static let leftPanel = Self("leftPanel")
    static let rightPanel = Self("rightPanel")
    static let modules = Self("modules")
    static let export = Self("export")
    static let view = Self("view")
    static let assistant = Self("assistant")
    static let theme = Self("theme")
    static let feedback = Self("feedback")
}

/// The window's content: the split view, and the ⌘/ and ⌘K overlays above it, which must
/// cover the panels too. The overlays' view is only in the window while one is showing, so
/// it never takes clicks meant for the canvas or the panels.
private final class EditorRootViewController: NSViewController {
    private let split: NSSplitViewController
    private let overlays: NSView

    var showsOverlays = false {
        didSet {
            guard showsOverlays != oldValue else { return }
            if showsOverlays {
                overlays.frame = view.bounds
                view.addSubview(overlays)
            } else {
                overlays.removeFromSuperview()
                // The palette's field had focus: hand it back to the window's own view, so
                // single-key shortcuts work again straight away.
                view.window?.makeFirstResponder(view)
            }
        }
    }

    init(split: NSSplitViewController, overlays: EditorOverlays) {
        self.split = split
        let hosting = NSHostingView(rootView: overlays.focusEffectDisabled())
        hosting.autoresizingMask = [.width, .height]
        hosting.sizingOptions = []
        self.overlays = hosting
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func loadView() {
        view = FocusRootView(frame: CGRect(x: 0, y: 0, width: 1600, height: 1000))
        addChild(split)
        split.view.frame = view.bounds
        split.view.autoresizingMask = [.width, .height]
        view.addSubview(split.view)
    }
}

/// The window's own first responder at launch: it takes focus without drawing anything, so
/// no control starts out focused. Keys still reach the shortcut monitor and the menus.
private final class FocusRootView: NSView {
    override var acceptsFirstResponder: Bool {
        true
    }
}

private struct PanelToggle: View {
    let label: String
    let symbol: String
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            Image(systemName: symbol)
                .font(.system(size: 12))
                .foregroundStyle(Color.primary.opacity(0.76))
                .frame(width: 30, height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(CanvasControlStyle())
        .accessibilityLabel(label)
    }
}

private struct ThemePopover: View {
    @Bindable var theme: ThemeSettings

    var body: some View {
        ThemeControls(theme: $theme.selection, transparency: $theme.panelTransparency)
            .padding(14)
            .frame(width: 260)
    }
}

/// A non-modal, content-sized overlay. Connecting never brings the editor to the front.
private struct AssistantSurface: ViewModifier {
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        content
            .foregroundStyle(.white)
            .background(Color(white: 0.16).opacity(0.91), in: shape)
            .glassEffect(.regular, in: shape)
            .shadow(color: .black.opacity(0.18), radius: 14, y: 5)
            .environment(\.colorScheme, .dark)
    }
}

private struct AgentBatchCard: View {
    let session: DesktopSession
    let plan: DesktopSession.SelectionPlan

    var body: some View {
        let batch = plan.batch
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "photo.stack")
                Text(verbatim: session.service).bold()
                Text("Batch preview · \(plan.count) photos")
                Spacer()
                Button { session.stop() } label: { Image(systemName: "stop.fill").frame(width: 22, height: 22) }
                    .buttonStyle(.plain).help(String(localized: "Stop")).automationIdentifier("assistant.stop")
            }
            if batch.preparing {
                ProgressView(value: Double(batch.completed), total: Double(plan.count))
                Text("Preparing comparison…").foregroundStyle(.secondary)
            } else if batch.items.isEmpty {
                Text(session.batchError ? "Preview failed. No changes were made." :
                    "Compare locally before writing. You can exclude individual photos.")
                    .fixedSize(horizontal: false, vertical: true)
                Text(verbatim: plan.keys.map { "\($0.spec.label) \($0.spec.formatted(plan.target[$0]))" }
                    .joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Before and after · Choose photos to include").font(.caption).foregroundStyle(.secondary)
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(batch.items) { item in
                            Toggle(isOn: Binding(
                                get: { batch.included.contains(item.id) },
                                set: { batch.include(item, $0) },
                            )) {
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 5) {
                                        Image(decorative: item.before, scale: 1).resizable().scaledToFit()
                                        Image(decorative: item.after, scale: 1).resizable().scaledToFit()
                                    }.frame(height: 78)
                                    HStack {
                                        Text(verbatim: item.id.url.lastPathComponent).lineLimit(1)
                                            .truncationMode(.middle)
                                        if item.edited {
                                            Image(systemName: "slider.horizontal.3")
                                        }
                                        if item.clipping || item
                                            .outlier {
                                            Image(systemName: "exclamationmark.triangle")
                                        }
                                    }.font(.caption).foregroundStyle(.secondary)
                                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                            }.toggleStyle(.checkbox).disabled(item.fields.isEmpty)
                        }
                    }
                }.frame(height: 218)
            }
            HStack {
                Button("Cancel") { session.cancelSelection(plan.id) }
                    .buttonStyle(ConsentButtonStyle(primary: false)).automationIdentifier("assistant.batch.cancel")
                Spacer()
                if batch.items.isEmpty {
                    Button("Preview selected photos") { Task { await session.previewSelection(plan.id) } }
                        .buttonStyle(ConsentButtonStyle(primary: true)).disabled(batch.preparing)
                        .automationIdentifier("assistant.batch.preview")
                } else {
                    Button("Apply to \(batch.included.count) photos") { session.applySelection(plan.id) }
                        .buttonStyle(ConsentButtonStyle(primary: true)).disabled(batch.included.isEmpty)
                        .automationIdentifier("assistant.batch.apply")
                }
            }
        }
    }
}

private struct AssistantOverlay: View {
    @State private var expanded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let model: EditorModel
    private var session: DesktopSession {
        model.assistant
    }

    private var manual: Bool {
        session.driver == .user || session.driver == .input
    }

    private var symbol: String {
        switch session.ending {
        case .finished: "checkmark"
        case .stopped: "stop.fill"
        case .expired, .interrupted, .switched: "exclamationmark.circle"
        case nil: manual ? "hand.raised.fill" : "sparkles"
        }
    }

    @State private var comparing = false

    private func compare(_ held: Bool) {
        guard held != comparing else { return }
        comparing = held
        if held, let before = session.before {
            model.preview(before.withGeometry(of: model.recipe))
        } else if !held {
            model.preview(nil)
        }
    }

    var body: some View {
        if let item = session.pending {
            AssistantInvitation(session: session, item: item)
                .id(item.id).padding(16).frame(width: 348)
                .modifier(AssistantSurface()).fixedSize()
        } else if session.showsBatchResult(in: model) {
            let sync = model.settingsSync
            HStack(spacing: 10) {
                if let progress = sync.progress {
                    ProgressView(value: Double(progress.done), total: Double(max(1, progress.total))).frame(width: 85)
                    Text(verbatim: "\(progress.done) / \(progress.total)").monospacedDigit()
                } else {
                    Text(sync.report ?? String(localized: "Applied to \(sync.changedCount) photos")).lineLimit(2)
                        .frame(maxWidth: 188).help(sync.report ?? "")
                    if sync.canUndoAssistantBatch {
                        Button("Undo assistant batch") {
                            session.dismissBatchResult()
                            model.undoSync()
                        }.buttonStyle(DriverAction(manual: false)).automationIdentifier("assistant.batch.restore")
                    }
                }
                Button { session.dismissBatchResult() } label: {
                    Image(systemName: "xmark").frame(width: 24, height: 26)
                }.buttonStyle(.plain).accessibilityLabel("Dismiss")
            }.padding(8).modifier(AssistantSurface()).fixedSize()
        } else if let plan = session.selectionPlan {
            AgentBatchCard(session: session, plan: plan)
                .id(plan.id).padding(16).frame(width: 368)
                .modifier(AssistantSurface()).fixedSize()
        } else if session.code != nil || session.ending != nil {
            VStack(alignment: .leading, spacing: 0) {
                if let message = session.instruction {
                    Text(verbatim: message)
                        .font(.body).lineSpacing(3).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(width: 332, alignment: .leading)
                        .padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 6)
                } else if expanded, !manual {
                    VStack(spacing: 8) {
                        if !session.rounds.isEmpty {
                            AssistantRounds(rounds: session.rounds)
                        } else {
                            ForEach(session.recentActions) { event in
                                HStack {
                                    Image(systemName: event.failed ? "exclamationmark.circle" : "checkmark")
                                    Text(event.action)
                                    Spacer()
                                    Text(event.time, style: .time).monospacedDigit().foregroundStyle(.secondary)
                                }
                            }
                        }
                        Button("View AI activity") { model.onShowAssistant?() }
                            .buttonStyle(.plain).automationIdentifier("assistant.details")
                    }.font(.callout).padding(12).frame(width: 356)
                }
                HStack(spacing: 8) {
                    Button {
                        if !manual, session.ending == nil || !session.rounds.isEmpty {
                            expanded.toggle()
                        }
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: symbol)
                                .font(.system(size: 12, weight: .medium)).frame(width: 16)
                            if session.driver != .user {
                                Text(verbatim: session.service).fontWeight(.semibold)
                            }
                            if !manual, let round = session.rounds.first {
                                Text("Round \(round.id)").monospacedDigit().foregroundStyle(.secondary)
                            }
                            Text(session.status).opacity(manual ? 1 : 0.85)
                                .contentTransition(.opacity)
                                .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: session.status)
                            if !manual, session.ending == nil || !session.rounds.isEmpty {
                                Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption2)
                            }
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain).automationIdentifier("assistant.activity")
                    if manual, !session.protected.isEmpty {
                        Label("Keep \(session.protected.count) manual", systemImage: "lock.fill")
                            .font(.caption).opacity(0.78)
                            .help(String(localized: "Unlock individual sliders in the editor"))
                    }
                    if session.instruction != nil || expanded && !manual {
                        Spacer(minLength: 0)
                    }
                    if session.before != nil {
                        Text("Hold to compare")
                            .opacity(comparing ? 0 : 1)
                            .overlay {
                                if comparing {
                                    Text("Before")
                                }
                            }
                            .padding(.horizontal, 7).frame(height: 26)
                            .background(.white.opacity(comparing ? 0.22 : 0.08), in: .rect(cornerRadius: 8))
                            .contentShape(Rectangle())
                            .overlay { ComparisonPress(press: compare) }
                            .automationIdentifier("assistant.compare")
                            .accessibilityAddTraits(.isButton)
                            .accessibilityAction { compare(!comparing) }
                            .onReceive(NotificationCenter.default
                                .publisher(for: NSApplication.didResignActiveNotification)) { _ in compare(false) }
                            .onDisappear { compare(false) }
                    }
                    if session.canRestore {
                        Button("Restore") { session.restore(model) }
                            .buttonStyle(DriverAction(manual: false))
                            .help(String(localized: "Undo this agent’s changes and keep your edits"))
                            .automationIdentifier("assistant.restore")
                    } else if session.driver == .agent {
                        Button("Take over") { session.takeOver() }
                            .buttonStyle(DriverAction(manual: false))
                            .automationIdentifier("assistant.takeover")
                    } else if manual {
                        Button(session
                            .driver == .input ? String(localized: "Done") : String(localized: "Hand back to Agent")) {
                                session.handBack()
                            }.buttonStyle(DriverAction(manual: true))
                            .automationIdentifier("assistant.handback")
                    }
                    if session.ending != nil {
                        Button {
                            session.dismissDelivery()
                        } label: {
                            Image(systemName: "xmark").font(.system(size: 10, weight: .semibold))
                                .frame(width: 24, height: 26).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                            .help(String(localized: "Dismiss · Find agent edits in History"))
                            .accessibilityLabel(String(localized: "Close"))
                            .automationIdentifier("assistant.dismiss")
                    } else {
                        Button(session.driver == nil ? String(localized: "Disconnect") : String(localized: "Stop")) {
                            session.stop()
                        }
                        .buttonStyle(.plain).padding(.horizontal, 6).frame(height: 26)
                        .help(String(localized: "End access and keep current adjustments"))
                        .automationIdentifier("assistant.stop")
                    }
                }
                .font(.system(size: 12)).lineLimit(1)
                .padding(.leading, 8).frame(height: 28)
                .frame(minWidth: session.instruction != nil || expanded && !manual ? 356 : nil)
            }
            .padding(4)
            .foregroundStyle(manual ? Color(white: 0.12) : .white)
            // Cross-fade the plate without moving the hit targets mid-click.
            .background {
                RoundedRectangle(cornerRadius: 13)
                    .fill(manual ? Color(white: 0.94) : Color(white: 0.13).opacity(0.96))
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: manual)
            }
            .shadow(color: .black.opacity(0.21), radius: 10, y: 3)
            .fixedSize()
            .onChange(of: session.driver, initial: true) { _, driver in
                expanded = false
                guard let driver, NSWorkspace.shared.isVoiceOverEnabled else { return }
                let announcement: String = switch driver {
                case .agent: session.service + " · " + String(localized: "Editing photo")
                case .user: String(localized: "You’re in control")
                case .input: session.instruction ?? String(localized: "Needs your input")
                }
                AccessibilityNotification.Announcement(announcement).post()
            }
            .onDisappear { expanded = false; compare(false) }
        }
    }
}

/// A stationary press must work without a drag, including in an inactive editor.
/// Never let the mouse-up bubble to the photo below the floating controls.
private struct ComparisonPress: NSViewRepresentable {
    let press: @MainActor (Bool) -> Void

    final class Surface: NSView {
        var press: (@MainActor (Bool) -> Void)?
        override func mouseDown(with _: NSEvent) {
            press?(true)
        }

        override func mouseUp(with _: NSEvent) {
            press?(false)
        }

        override func mouseDragged(with _: NSEvent) {}
    }

    func makeNSView(context _: Context) -> Surface {
        let surface = Surface()
        surface.setAccessibilityElement(false)
        return surface
    }

    func updateNSView(_ view: Surface, context _: Context) {
        view.press = press
    }
}

private struct DriverAction: ButtonStyle {
    let manual: Bool
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.fontWeight(.medium)
            .padding(.horizontal, 11).frame(height: 28)
            .foregroundStyle(manual ? .white : Color(white: 0.11))
            .background(manual ? Color(white: 0.16) : Color(white: 0.94), in: .rect(cornerRadius: 9))
            .opacity(configuration.isPressed ? 0.68 : 1)
    }
}

private struct AssistantRounds: View {
    let rounds: [DesktopSession.Round]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(rounds) { round in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Round \(round.id)").fontWeight(.semibold)
                            Text(round.title)
                            Spacer()
                            if let measurement = round.measurement {
                                Text(measurement).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Text(verbatim: round.changes.joined(separator: "  ·  "))
                            .monospacedDigit().foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.scrollBounceBehavior(.basedOnSize).frame(height: rounds.count == 1 ? 94 : 170)
    }
}

public struct AssistantEventRow: View {
    let event: DesktopSession.Event
    public init(event: DesktopSession.Event) {
        self.event = event
    }

    public var body: some View {
        HStack(spacing: 8) {
            Image(systemName: event.failed ? "xmark.circle" : "checkmark.circle")
                .foregroundStyle(event.failed ? Color.orange : Color.secondary)
                .accessibilityLabel(event.failed ? String(localized: "Blocked") : String(localized: "Done"))
            Text(verbatim: event.client).fontWeight(.medium)
            Text(event.action)
            Spacer()
            Text(event.time, format: .dateTime.hour().minute().second())
                .monospacedDigit().foregroundStyle(.secondary)
        }
    }
}

private struct ConsentButtonStyle: ButtonStyle {
    let primary: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.fontWeight(.medium)
            .foregroundStyle(primary ? Color(white: 0.10) : Color(white: 0.98))
            .padding(.horizontal, 16).frame(height: 30)
            .background(Color(white: primary ? 0.94 : 0.29), in: .capsule)
            .opacity(configuration.isPressed ? 0.7 : 1)
            .contentShape(.capsule)
    }
}

public struct AssistantInvitation: View {
    let session: DesktopSession
    let item: DesktopSession.Invitation

    public init(session: DesktopSession, item: DesktopSession.Invitation) {
        self.session = session
        self.item = item
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "hand.raised.fill").foregroundStyle(Color.accentColor)
                Text(verbatim: item.service).font(.headline)
                Text("Access request").font(.headline)
                Spacer()
                Text(item.deadline, style: .timer).monospacedDigit().foregroundStyle(.secondary)
            }
            HStack {
                Image(systemName: "photo")
                Text(verbatim: item.fileName).lineLimit(1).truncationMode(.middle).fontWeight(.medium)
                Spacer()
                Text("This photo only").foregroundStyle(.secondary)
            }.padding(10).background(.primary.opacity(0.075), in: .rect(cornerRadius: 10))
            if item.canSuggest {
                Text(
                    "Allow editing lets the agent adjust this photo directly and may send previews up to 768 px to the cloud. Auto Sync pauses. Take over anytime.",
                )
                .fixedSize(horizontal: false, vertical: true).lineSpacing(2)
            }
            Text(
                "Read only shares slider values, histogram and temporary IDs, without previews. Access ends on selection change or after 15 minutes.",
            )
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if item.canSuggest, !session.canGrantControl {
                Text("Editing is unavailable. Wait for the current operation to finish or allow parameters only.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            DisclosureGroup("Unverified client · Access details") {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(verbatim: "PID " + String(item.pid))
                        Spacer()
                        Text("Selection")
                        Text(item.count, format: .number)
                    }
                    Text(item
                        .tool == "selection" ? String(localized: "Read selection IDs") :
                        String(localized: "Read current photo ID"))
                    Text("Includes temporary IDs, current sliders and histogram. No original files or paths.")
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 4)
            }.font(.callout).opacity(0.8)
            HStack(spacing: 6) {
                Button("Decline") { session.decline(item.id) }.buttonStyle(.plain)
                    .automationIdentifier("assistant.decline")
                Spacer()
                Button("Parameters only") { session.allow(item.id, preview: false, control: false) }
                    .buttonStyle(ConsentButtonStyle(primary: false)).automationIdentifier("assistant.allow")
                if item.canSuggest {
                    Button("Allow editing") { session.allow(item.id, preview: true, control: true) }
                        .buttonStyle(ConsentButtonStyle(primary: true)).automationIdentifier("assistant.edit")
                        .disabled(!session.canGrantControl)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}
