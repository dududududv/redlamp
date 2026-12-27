import AppKit
import RedlampDesign

/// Title-bar segments and the inspector share the same glass, foreground and capsule fills.
@MainActor
enum GlassStrip {
    static let spacing: CGFloat = 2

    static func configure(_ glass: NSGlassEffectView, height: CGFloat, content: NSView) {
        glass.cornerRadius = height / 2
        if #available(macOS 27.0, *) {
            glass.effectIsInteractive = true
        }
        glass.contentView = content
    }

    static func drawCell(_ rect: CGRect, selected: Bool, hovered: Bool, pressed: Bool = false) -> RGBA {
        guard selected || hovered || pressed else { return Palette.label }
        let opacity: Double = if pressed {
            0.24
        } else if selected {
            hovered ? 0.20 : 0.16
        } else {
            0.07
        }
        if let context = NSGraphicsContext.current?.cgContext {
            let radius = rect.height / 2
            context.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
            context.setFillColor(Palette.value.opacity(opacity).cgColor)
            context.fillPath()
        }
        return Palette.labelHover
    }
}

/// Crop, healing, red eye and masking tools, as in Lightroom's tool strip. Click a tool to
/// open it, click it again to go back to Edit.
final class ToolStripView: LayerDrawnView, NSViewToolTipOwner {
    private let model: EditorModel
    private var tracker: Tracker?
    private var active = EditTool.edit
    private static let tools = EditTool.allCases
    private static let padding: CGFloat = 4
    private static let cellHeight: CGFloat = 30
    static let height = cellHeight + padding * 2
    private var hovered: Int? {
        didSet {
            if hovered != oldValue {
                setNeedsContentDisplay()
            }
        }
    }

    private var hoverArea: NSTrackingArea?

    init(model: EditorModel) {
        self.model = model
        super.init(frame: .zero)
        setAccessibilityIdentifier("toolstrip")
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        tracker?.cancel()
        tracker = nil
        guard window != nil else { return }
        tracker = Tracker { [weak self] in
            guard let self else { return }
            active = model.activeTool
            setNeedsContentDisplay()
        }
    }

    override func layout() {
        super.layout()
        removeAllToolTips()
        for index in Self.tools.indices {
            addToolTip(cell(index), owner: self, userData: UnsafeMutableRawPointer(bitPattern: index + 1))
        }
    }

    /// The tools share the strip's width equally, like SwiftUI's `maxWidth: .infinity` cells.
    /// Backgrounds use the cell on the pixel grid; icons center on the exact cell, as the
    /// SwiftUI image frame does before it is rounded.
    private func exactCell(_ index: Int) -> CGRect {
        let count = CGFloat(Self.tools.count)
        let width = (bounds.width - Self.padding * 2 - GlassStrip.spacing * (count - 1)) / count
        return CGRect(
            x: Self.padding + CGFloat(index) * (width + GlassStrip.spacing),
            y: Self.padding,
            width: width,
            height: Self.cellHeight,
        )
    }

    private func cell(_ index: Int) -> CGRect {
        PixelGrid.snap(exactCell(index), scale: backingScale)
    }

    override func drawContent(in _: CGRect) {
        for (index, tool) in Self.tools.enumerated() {
            let rect = cell(index)
            let selected = tool == active
            let color = GlassStrip.drawCell(rect, selected: selected, hovered: hovered == index)
            let exact = exactCell(index)
            Symbol.draw(
                tool.symbol, pointSize: 15, weight: selected ? .semibold : .regular,
                color: color,
                centeredAt: CGPoint(x: exact.midX, y: exact.midY), scale: backingScale,
            )
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea {
            removeTrackingArea(hoverArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.activeInActiveApp, .inVisibleRect, .mouseMoved, .mouseEnteredAndExited],
            owner: self,
        )
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        hovered = Self.tools.indices.first { cell($0).contains(point) }
    }

    override func mouseExited(with _: NSEvent) {
        hovered = nil
    }

    override func mouseDown(with event: NSEvent) {
        let location = convert(event.locationInWindow, from: nil)
        guard let index = Self.tools.indices.first(where: { cell($0).contains(location) }) else { return }
        choose(Self.tools[index])
    }

    private func choose(_ tool: EditTool) {
        model.activeTool = model.activeTool == tool && tool != .edit ? .edit : tool
    }

    // MARK: - Accessibility

    /// One button per tool, at its cell, since the strip draws them all itself.
    override func accessibilityChildren() -> [Any]? {
        Self.tools.enumerated().map { index, tool in
            let element = ToolElement(tool: tool, selected: tool == active) { [weak self] in self?.choose(tool) }
            element.setAccessibilityParent(self)
            element.setAccessibilityFrameInParentSpace(cell(index))
            return element
        }
    }

    override func isAccessibilityElement() -> Bool {
        false
    }

    private final class ToolElement: NSAccessibilityElement {
        private let press: () -> Void

        init(tool: EditTool, selected: Bool, press: @escaping () -> Void) {
            self.press = press
            super.init()
            setAccessibilityRole(.button)
            setAccessibilityLabel(tool.title)
            setAccessibilityIdentifier("tool.\(tool.rawValue)")
            setAccessibilityValue(selected)
        }

        override func accessibilityPerformPress() -> Bool {
            press()
            return true
        }
    }

    func view(
        _: NSView,
        stringForToolTip _: NSView.ToolTipTag,
        point _: NSPoint,
        userData: UnsafeMutableRawPointer?,
    ) -> String {
        let tool = Self.tools[max(0, min(Int(bitPattern: userData) - 1, Self.tools.count - 1))]
        return tool.shortcut.isEmpty ? tool.title : "\(tool.title) (\(tool.shortcut))"
    }
}
