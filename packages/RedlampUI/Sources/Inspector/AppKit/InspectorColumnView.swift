import AppKit
import RedlampDesign
import SwiftUI

/// ColumnView lays out its children by frame. Give it the tool strip's
/// measured height without constraining the glass's initial zero frame.
private final class ToolStripGlass: NSGlassEffectView, HeightProviding {
    func height(forWidth _: CGFloat) -> CGFloat {
        ToolStripView.height
    }
}

/// The whole right-hand column in AppKit: histogram and tool strip, the active tool's
/// panels, and the Previous / Reset footer. SwiftUI lays out none of it; its native
/// controls are hosted one by one.
final class InspectorColumnView: NSView {
    private let model: EditorModel
    private let top: ColumnView
    private let footer: HostedControl
    private var panels: InspectorPanelsView
    private var shownTool: EditTool
    private var tracker: Tracker?

    init(model: EditorModel) {
        self.model = model
        let tools = ToolStripView(model: model)
        let glass = ToolStripGlass()
        glass.cornerRadius = ToolStripView.height / 2
        if #available(macOS 27.0, *) {
            glass.effectIsInteractive = true
        }
        glass.contentView = tools
        top = ColumnView(
            spacing: 10,
            insets: NSEdgeInsets(top: 10, left: Metrics.panelCardMargin, bottom: 5, right: Metrics.panelCardMargin),
            views: [HistogramGraphView(model: model), glass],
        )
        footer = HostedControl(model: model, InspectorFooter())
        shownTool = model.activeTool
        panels = InspectorPanelsView(model: model, tool: shownTool)
        super.init(frame: .zero)
        [top, panels, footer].forEach(addSubview)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var isFlipped: Bool {
        true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        tracker?.cancel()
        tracker = nil
        guard window != nil else { return }
        tracker = Tracker { [weak self] in
            guard let self else { return }
            let tool = model.activeTool
            guard tool != shownTool else { return }
            shownTool = tool
            let next = InspectorPanelsView(model: model, tool: tool)
            replaceSubview(panels, with: next)
            panels = next
            needsLayout = true
        }
    }

    override func layout() {
        super.layout()
        let width = bounds.width
        let topHeight = top.height(forWidth: width)
        top.frame = CGRect(x: 0, y: 0, width: width, height: topHeight)
        let footerHeight = footer.height(forWidth: width)
        footer.frame = CGRect(x: 0, y: bounds.height - footerHeight, width: width, height: footerHeight)
        panels.frame = CGRect(
            x: 0,
            y: topHeight,
            width: width,
            height: max(footer.frame.minY - topHeight, 0),
        )
    }
}

@_spi(Harness) public enum InspectorColumnViews {
    @MainActor public static func make(model: EditorModel) -> NSView {
        InspectorColumnView(model: model)
    }
}
