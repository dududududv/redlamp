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
    private var trackers: [Tracker] = []
    private weak var exportItem: NSToolbarItem?
    private weak var viewGroup: NSToolbarItemGroup?
    private weak var feedbackItem: NSToolbarItem?
    private lazy var themePopover: NSPopover = {
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView: ThemePopover(theme: theme).focusEffectDisabled())
        return popover
    }()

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
        window.toolbarStyle = .unified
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
        model.windowClosed()
    }

    override public func showWindow(_ sender: Any?) {
        if window?.isVisible == false {
            model.windowReopened()
        }
        super.showWindow(sender)
    }

    private func startTracking(root: EditorRootViewController) {
        trackers = [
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
                viewGroup?.setSelected(model.showBefore, at: 0)
                viewGroup?.setSelected(model.filmstripVisible, at: 1)
                viewGroup?.subitems.first?.image = Self.symbol(
                    model.compareLayout.symbol,
                    String(localized: "Before / After"),
                )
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
            .leftPanel, .sidebarTrackingSeparator, .modules, .export, .space, .view,
            .inspectorTrackingSeparator,
            .theme, .feedback, .flexibleSpace, .rightPanel,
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
            ).focusEffectDisabled()
            if left {
                item.view = SidebarToggleHost(rootView: control)
            } else {
                item.view = NSHostingView(rootView: control)
            }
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
            let group = NSToolbarItemGroup(
                itemIdentifier: identifier,
                images: [
                    Self.symbol(model.compareLayout.symbol, String(localized: "Before / After")),
                    Self.symbol("film.stack", String(localized: "Filmstrip")),
                ],
                selectionMode: .selectAny,
                labels: [String(localized: "Before / After"), String(localized: "Filmstrip")],
                target: self,
                action: #selector(viewGroupChanged(_:)),
            )
            group.subitems[0].toolTip = String(localized: "Before / After (\\)")
            group.subitems[1].toolTip = String(localized: "Show Filmstrip")
            group.setSelected(model.showBefore, at: 0)
            group.setSelected(model.filmstripVisible, at: 1)
            viewGroup = group
            return group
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

    @objc private func viewGroupChanged(_ group: NSToolbarItemGroup) {
        model.showBefore = group.isSelected(at: 0)
        model.filmstripVisible = group.isSelected(at: 1)
    }

    /// Reports with a reply or a change of state since they were seen, and reports waiting to be sent.
    private static var feedbackBadge: NSItemBadge? {
        let count = FeedbackHistory.shared.newsCount + FeedbackHistory.shared.queued.count
        return count > 0 ? .count(count) : nil
    }

    @objc private func sendFeedback() {
        model.sendFeedback()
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

/// AppKit leaves room for a glass bezel beside the window controls. Move the whole
/// borderless button into that space so the hover and click areas stay centered.
private final class SidebarToggleHost<Content: View>: NSHostingView<Content> {
    override var alignmentRectInsets: NSEdgeInsets {
        NSEdgeInsets(top: 0, left: 10, bottom: 0, right: -10)
    }
}

/// A quiet titlebar control with the same hit area as a standard toolbar button.
private struct PanelToggle: View {
    let label: String
    let symbol: String
    let toggle: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: toggle) {
            Image(systemName: symbol)
                .font(.system(size: 15))
                .foregroundStyle(Color.primary.opacity(hovered ? 0.94 : 0.68))
                .frame(width: 36, height: 36)
                .background(Color.primary.opacity(hovered ? 0.08 : 0), in: Circle())
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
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
