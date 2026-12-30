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
        if model.onShowAssistant != nil {
            host.translatesAutoresizingMaskIntoConstraints = false
            host.sizingOptions = [.intrinsicContentSize]
            root.view.addSubview(host)
            NSLayoutConstraint.activate([
                host.centerXAnchor.constraint(equalTo: root.view.centerXAnchor),
                host.topAnchor.constraint(equalTo: root.view.safeAreaLayoutGuide.topAnchor, constant: 12),
            ])
        }
        trackers = [
            Tracker { [weak self, weak host] in
                guard let self, let host else { return }
                let assistant = model.assistant
                host.isHidden = assistant.pending == nil && assistant.code == nil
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

private struct AssistantOverlay: View {
    @State private var expanded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let model: EditorModel
    private var session: DesktopSession {
        model.assistant
    }

    private var headline: String {
        if expanded, session.operation == nil, !session.review.rendering, session.review.draft == nil {
            return String(localized: "Connected")
        }
        return session.status
    }

    var body: some View {
        if let item = session.pending {
            AssistantInvitation(session: session, item: item)
                .id(item.id)
                .padding(18)
                .frame(width: 348)
                .modifier(AssistantSurface())
                .fixedSize()
        } else if session.code != nil {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Button {
                        if session.review.draft != nil {
                            model.onShowAssistant?()
                        } else {
                            withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) { expanded.toggle() }
                        }
                    } label: {
                        HStack(spacing: 8) {
                            if session.operation != nil || session.review.rendering {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: session.review.draft == nil ? "sparkles" : "checklist")
                                    .foregroundStyle(Color.accentColor)
                            }
                            Text(verbatim: session.service).fontWeight(.semibold)
                            Text(headline).foregroundStyle(.white.opacity(0.78))
                            Image(systemName: session.review.draft == nil ? "chevron.down" : "arrow.up.right")
                                .font(.caption)
                                .rotationEffect(.degrees(expanded && session.review.draft == nil ? 180 : 0))
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "View AI activity"))
                    .automationIdentifier("assistant.activity")
                    if expanded {
                        Spacer(minLength: 4)
                    }
                    Button { session.stop() } label: {
                        Image(systemName: "stop.fill").font(.caption)
                            .foregroundStyle(.white).frame(width: 26, height: 26)
                            .background(.white.opacity(0.14), in: .circle)
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "Disconnect"))
                    .accessibilityLabel(String(localized: "Disconnect"))
                    .automationIdentifier("assistant.stop")
                }
                .frame(width: expanded ? 258 : nil, alignment: .leading)
                .padding(.leading, 15).padding(.trailing, 6).padding(.vertical, 5)
                if expanded {
                    VStack(alignment: .leading, spacing: 10) {
                        let actions = session.recentActions
                        ForEach(actions.enumerated(), id: \.element.id) { index, event in
                            HStack(spacing: 8) {
                                Image(systemName: event.failed ? "exclamationmark.circle" : "checkmark")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(event.failed ? Color.orange : Color.white.opacity(0.65))
                                    .frame(width: 14)
                                    .accessibilityLabel(event
                                        .failed ? String(localized: "Blocked") : String(localized: "Done"))
                                Text(event.action).foregroundStyle(.white.opacity(0.9))
                                Spacer()
                                if index == 0 || !Calendar.current.isDate(
                                    event.time, equalTo: actions[actions.startIndex + index - 1].time,
                                    toGranularity: .second,
                                ) {
                                    Text(event.time, format: .dateTime.hour().minute().second())
                                        .monospacedDigit().font(.callout).foregroundStyle(.white.opacity(0.68))
                                }
                            }
                        }
                        HStack {
                            if let expiry = session.expires {
                                Text("Time left")
                                Text(timerInterval: min(Date(), expiry) ... expiry, countsDown: true)
                                    .monospacedDigit().fixedSize()
                            }
                            Spacer()
                            Button("View AI activity") { model.onShowAssistant?() }.buttonStyle(.plain)
                                .foregroundStyle(.white.opacity(0.9))
                                .automationIdentifier("assistant.details")
                        }
                        .font(.callout).foregroundStyle(.white.opacity(0.72))
                    }
                    .frame(width: 248).padding(.horizontal, 16).padding(.top, 6).padding(.bottom, 14)
                }
            }
            .modifier(AssistantSurface())
            .fixedSize()
            .onDisappear { expanded = false }
        }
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
    @State private var preview = false
    @State private var suggestions = false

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
            HStack(alignment: .firstTextBaseline) {
                Text("Local MCP client. Name supplied by the client, not verified.")
                Spacer()
                Text(verbatim: "PID " + String(item.pid)).monospacedDigit().fixedSize()
            }.font(.callout).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(verbatim: item.fileName).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Text("Selection").foregroundStyle(.secondary)
                    Text(item.count, format: .number)
                }
                Text(item.tool == "selection" ? String(localized: "Read selection IDs") :
                    String(localized: "Read current photo ID")).fontWeight(.medium)
                Text("Includes temporary IDs, current sliders and histogram. No original files or paths.")
                    .font(.callout).foregroundStyle(.secondary)
            }.padding(12).background(.primary.opacity(0.075), in: .rect(cornerRadius: 12))
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Allow a preview up to 768 pixels")
                    Spacer()
                    Toggle("Allow a preview up to 768 pixels", isOn: $preview).labelsHidden()
                }
                if preview {
                    Text("Preview may show faces and locations.").foregroundStyle(.secondary).font(.callout)
                }
                HStack {
                    Text("Allow adjustment suggestions")
                    Spacer()
                    Toggle("Allow adjustment suggestions", isOn: $suggestions).labelsHidden()
                        .automationIdentifier("assistant.suggestions")
                }.disabled(!item.canSuggest)
            }.toggleStyle(.switch).controlSize(.small)
            Text("Review changes before applying. Access ends after 15 minutes or when you switch photos.")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Button("Decline") { session.decline(item.id) }.buttonStyle(ConsentButtonStyle(primary: false))
                    .automationIdentifier("assistant.decline")
                Spacer()
                Button("Allow this session") { session.allow(item.id, preview: preview, suggestions: suggestions) }
                    .buttonStyle(ConsentButtonStyle(primary: true)).automationIdentifier("assistant.allow")
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}
