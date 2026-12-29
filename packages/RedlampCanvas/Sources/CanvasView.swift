import AppKit
import RedlampEngineAPI
import SwiftUI

/// Hands engine frames straight to the Metal views showing them. A new frame redraws the
/// canvas without re-evaluating any SwiftUI view, so rendering at display rate costs the
/// main thread one draw call rather than a view-graph update.
@MainActor
public final class FrameFeed {
    public private(set) var current: RenderedFrame?
    private let views = NSHashTable<CanvasMetalView>.weakObjects()
    private var waiters: [CheckedContinuation<RenderedFrame, Never>] = []

    public init() {}

    public func show(_ frame: RenderedFrame?) {
        current = frame
        for view in views.allObjects {
            view.display(frame)
        }
        if let frame {
            let resumed = waiters
            waiters.removeAll()
            for waiter in resumed {
                waiter.resume(returning: frame)
            }
        }
    }

    /// Called only once Develop has been hidden for an extended Library visit.
    public func releaseHiddenDrawables() {
        guard current == nil else { return }
        for view in views.allObjects {
            view.releaseHiddenDrawables()
        }
    }

    /// The next frame shown (for diagnostics that time frame arrival).
    public func nextFrame() async -> RenderedFrame {
        await withCheckedContinuation { waiters.append($0) }
    }

    /// A canvas showing this feed's frames, for AppKit layouts (SwiftUI uses `CanvasView`).
    public func makeView(controller: CanvasController, interactive: Bool = true) -> CanvasMetalView {
        let view = CanvasMetalView(controller: controller)
        view.interactive = interactive
        view.clickAction = interactive ? .zoom : .none
        attach(view)
        return view
    }

    func attach(_ view: CanvasMetalView) {
        views.add(view)
        view.display(current)
    }
}

/// Displays engine frames. The frame's IOSurface is sampled directly — no pixel copies.
public struct CanvasView: NSViewRepresentable {
    public enum ClickAction {
        case zoom
        case sample
        case none
    }

    let feed: FrameFeed
    let controller: CanvasController
    let clickAction: ClickAction
    let interactive: Bool
    let previewHDR: Bool
    /// Linear grey level around the photo (Lightroom's Lights Out dims it to black).
    let surround: Double
    /// A white frame around the photo, as a fraction of its shorter side (0 for none).
    let whiteFrame: Double
    /// Scrolling and pinching over views drawn on the canvas (a tool's overlay) zoom and pan it.
    let forwardsCoveredEvents: Bool
    /// Floating controls in the flipped canvas coordinate space, excluding outer stage padding.
    let controlsRect: CGRect
    /// The photo menu is independent of the background colour menu.
    let photoMenu: (() -> NSMenu?)?
    /// The menu a right-click on the surround, outside the photo, opens.
    let surroundMenu: (() -> NSMenu?)?
    let onSample: (CGPoint) -> Void
    let onHover: ((CGPoint?) -> Void)?
    let onCommandScroll: ((Double, Bool) -> Bool)?

    public init(
        feed: FrameFeed,
        controller: CanvasController,
        clickAction: ClickAction = .zoom,
        interactive: Bool = true,
        previewHDR: Bool = false,
        surround: Double = CanvasMetalView.defaultSurround,
        whiteFrame: Double = 0,
        forwardsCoveredEvents: Bool = false,
        controlsRect: CGRect = .zero,
        photoMenu: (() -> NSMenu?)? = nil,
        surroundMenu: (() -> NSMenu?)? = nil,
        onSample: @escaping (CGPoint) -> Void = { _ in },
        onHover: ((CGPoint?) -> Void)? = nil,
        onCommandScroll: ((Double, Bool) -> Bool)? = nil,
    ) {
        self.onHover = onHover
        self.surround = surround
        self.whiteFrame = whiteFrame
        self.forwardsCoveredEvents = forwardsCoveredEvents
        self.controlsRect = controlsRect
        self.photoMenu = photoMenu
        self.surroundMenu = surroundMenu
        self.feed = feed
        self.controller = controller
        self.clickAction = clickAction
        self.interactive = interactive
        self.previewHDR = previewHDR
        self.onSample = onSample
        self.onCommandScroll = onCommandScroll
    }

    public func makeNSView(context _: Context) -> CanvasMetalView {
        let view = CanvasMetalView(controller: controller)
        feed.attach(view)
        return view
    }

    /// Runs only when the view's inputs change (tool, surround); the canvas redraws itself for
    /// new frames, which arrive through the feed, and for pans and zooms.
    public func updateNSView(_ view: CanvasMetalView, context _: Context) {
        view.previewHDR = previewHDR
        view.clickAction = clickAction
        view.interactive = interactive
        view.surround = surround
        view.whiteFrame = whiteFrame
        view.forwardsCoveredEvents = forwardsCoveredEvents
        view.controlsRect = controlsRect
        view.photoMenu = photoMenu
        view.surroundMenu = surroundMenu
        view.onSample = onSample
        view.onHover = onHover
        view.onCommandScroll = onCommandScroll
    }
}
