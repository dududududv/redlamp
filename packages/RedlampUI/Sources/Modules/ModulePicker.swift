import AppKit
import RedlampDesign

/// Keep the native button's action, tracking and accessibility, without the system accent bezel.
final class TitlebarSegment: NSButton {
    var symbol: String? {
        didSet { needsDisplay = true }
    }

    private var hovered = false {
        didSet { needsDisplay = true }
    }

    init(_ label: String, id: String, help: String, symbol: String? = nil) {
        self.symbol = symbol
        super.init(frame: .zero)
        title = label
        isBordered = false
        setButtonType(symbol == nil ? .momentaryChange : .toggle)
        toolTip = help
        setAccessibilityIdentifier(id)
        setAccessibilityLabel(label)
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.activeInActiveApp, .inVisibleRect, .mouseEnteredAndExited], owner: self,
        ))
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func mouseEntered(with _: NSEvent) {
        hovered = true
    }

    override func mouseExited(with _: NSEvent) {
        hovered = false
    }

    static let fontSize = NSFont.systemFontSize

    override func draw(_: NSRect) {
        let selected = state == .on
        let color = GlassStrip.drawCell(bounds, selected: selected, hovered: hovered, pressed: isHighlighted)
        let scale = window?.backingScaleFactor ?? 2
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        if let symbol {
            Symbol.draw(
                symbol,
                pointSize: 13,
                weight: selected ? .semibold : .regular,
                color: color,
                centeredAt: center,
                scale: scale,
            )
        } else {
            let font = NSFont.systemFont(ofSize: Self.fontSize, weight: selected ? .semibold : .medium)
            let text = NSAttributedString(string: title, attributes: [.font: font, .foregroundColor: color.nsColor])
            text.draw(at: PixelGrid.centered(text.size(), at: center, scale: scale).origin)
        }
    }
}

/// Compact counterpart to the inspector's 38 pt strip, with the same concentric ends.
class TitlebarStrip: NSView {
    static let height: CGFloat = 28
    private static let inset: CGFloat = 3
    let buttons: [TitlebarSegment]
    private let cellWidth: CGFloat
    private var tracker: Tracker?

    init(buttons: [TitlebarSegment], cellWidth: CGFloat) {
        self.buttons = buttons
        self.cellWidth = cellWidth
        super.init(frame: .zero)
        buttons.forEach(addSubview)
        setFrameSize(intrinsicContentSize)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var intrinsicContentSize: NSSize {
        let count = CGFloat(buttons.count)
        return NSSize(width: cellWidth * count + GlassStrip.spacing * (count - 1) + 2 * Self.inset, height: Self.height)
    }

    override func layout() {
        super.layout()
        var x = Self.inset
        for button in buttons {
            button.frame = CGRect(x: x, y: Self.inset, width: cellWidth, height: bounds.height - Self.inset * 2)
            x += cellWidth + GlassStrip.spacing
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        tracker?.cancel()
        tracker = nil
        guard window != nil else { return }
        tracker = Tracker { [weak self] in self?.refresh() }
    }

    func refresh() {}
}

/// The module picker takes the press immediately, including the padding around the labels.
final class ModulePickerView: TitlebarStrip {
    private let model: EditorModel

    init(model: EditorModel) {
        self.model = model
        let buttons = AppModule.allCases.map { module in
            TitlebarSegment(
                module.title,
                id: "module.\(module.rawValue)",
                help: "\(module.title) (\(module.action.combos.first?.display ?? ""))",
            )
        }
        let font = NSFont.systemFont(ofSize: TitlebarSegment.fontSize, weight: .semibold)
        let width = buttons.map { ($0.title as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
        super.init(buttons: buttons, cellWidth: ceil(width) + 16)
        for button in buttons {
            button.target = self
            button.action = #selector(choose(_:))
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(String(localized: "Module"))
    }

    override func refresh() {
        for (module, button) in zip(AppModule.allCases, buttons) {
            let selected = module == model.module
            button.state = selected ? .on : .off
            button.setAccessibilityValue(selected ? String(localized: "shown") : nil)
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        frame.contains(point) ? self : nil
    }

    override func acceptsFirstMouse(for _: NSEvent?) -> Bool {
        true
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let button = buttons.first(where: { $0.frame.insetBy(dx: -1, dy: -3).contains(point) }) else { return }
        choose(button)
    }

    @objc private func choose(_ sender: NSButton) {
        guard let index = buttons.firstIndex(where: { $0 === sender }) else { return }
        model.perform(AppModule.allCases[index].action)
    }
}

/// Independent toggles, unlike the mutually exclusive module picker.
final class ViewToggleStrip: TitlebarStrip {
    private let model: EditorModel
    private let before: TitlebarSegment
    private let filmstrip: TitlebarSegment

    init(model: EditorModel) {
        self.model = model
        before = TitlebarSegment(
            String(localized: "Before / After"),
            id: "view.beforeAfter",
            help: String(localized: "Before / After (\\)"),
            symbol: model.compareLayout.symbol,
        )
        filmstrip = TitlebarSegment(
            String(localized: "Filmstrip"),
            id: "view.filmstrip",
            help: ShortcutAction.toggleFilmstrip.title,
            symbol: "film",
        )
        super.init(buttons: [before, filmstrip], cellWidth: 38)
        before.target = self
        before.action = #selector(toggleBefore)
        filmstrip.target = self
        filmstrip.action = #selector(toggleFilmstrip)
    }

    override func refresh() {
        before.symbol = model.compareLayout.symbol
        before.state = model.showBefore ? .on : .off
        filmstrip.state = model.filmstripVisible ? .on : .off
    }

    @objc private func toggleBefore() {
        model.showBefore.toggle()
    }

    @objc private func toggleFilmstrip() {
        model.filmstripVisible.toggle()
    }
}

/// The picker's place in the toolbar: all the room between the window's title and the buttons after it, with the
/// picker in the middle of the window, or as near it as that room allows. The toolbar's sections follow the panels,
/// so the middle of the picker's section is the window's only while neither panel shows. The toolbar's glass would
/// span the whole slot, so the slot draws its own behind the picker, as the toolbar draws it behind an item.
final class ModulePickerSlot: NSView {
    private let picker: ModulePickerView
    private let platter = NSGlassEffectView()

    init(picker: ModulePickerView) {
        self.picker = picker
        let width = picker.intrinsicContentSize.width
        super.init(frame: CGRect(x: 0, y: 0, width: width, height: TitlebarStrip.height))
        GlassStrip.configure(platter, height: TitlebarStrip.height, content: picker)
        addSubview(platter)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(greaterThanOrEqualToConstant: width),
            widthAnchor.constraint(lessThanOrEqualToConstant: 4000),
            heightAnchor.constraint(equalToConstant: TitlebarStrip.height),
        ])
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// Where the picker goes depends on where the slot is in the window, not only on its size.
    override func setFrameOrigin(_ newOrigin: NSPoint) {
        super.setFrameOrigin(newOrigin)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let width = picker.intrinsicContentSize.width
        let middle = window.map { convert(CGPoint(x: $0.frame.width / 2, y: 0), from: nil).x } ?? bounds.midX
        let x = min(max(middle - width / 2, 0), max(bounds.width - width, 0))
        platter.frame = CGRect(x: x.rounded(), y: 0, width: width, height: bounds.height)
    }

    /// Clicks beside the picker reach the toolbar, which moves the window, as they would on an empty part of it.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit?.isDescendant(of: picker) == true ? hit : nil
    }
}

@MainActor
enum ModulePicker {
    static func item(_ identifier: NSToolbarItem.Identifier, model: EditorModel) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = String(localized: "Module")
        let picker = ModulePickerView(model: model)
        picker.toolTip = String(localized: "Library (⌥⌘1) or Develop (⌥⌘2)")
        item.view = ModulePickerSlot(picker: picker)
        item.isBordered = false
        return item
    }
}
