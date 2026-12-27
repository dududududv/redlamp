import AppKit
import RedlampServices

/// The offline prototype owns a single view. One backing pixel is one developed pixel.
/// Keep drawing the last frame at the pointer offset until its replacement is ready.
@MainActor final class PreviewCanvas: NSView, NSWindowDelegate {
    let queue: PreviewQueue
    private let size: CGSize
    private var center: CGPoint
    private var lastPoint: CGPoint?
    private(set) var requested: SensorRegion?
    private(set) var visible: PreviewFrame?
    private(set) var updates = 0

    init(session: DenoiseSession, raw: DecodedImage, center: CGPoint, frame: NSRect) {
        queue = PreviewQueue(session: session)
        size = CGSize(width: raw.width, height: raw.height)
        self.center = center
        super.init(frame: frame)
        queue.display = { [weak self] response in
            guard let self else { return }
            switch response {
            case let .success(frame):
                visible = frame
                updates += 1
                window?.title = frame.fallback ? "1:1 · 传统降噪" : "1:1 · AI 降噪"
                needsDisplay = true
            case let .failure(error):
                window?.title = "无法生成预览 · \(error)"
                requested = nil
            }
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    private var scale: CGFloat {
        window?.backingScaleFactor ?? 1
    }

    func refresh() {
        func range(_ coordinate: CGFloat, _ length: CGFloat, _ limit: CGFloat) -> Range<Int> {
            let count = min(Int(limit), max(1, Int((length * scale).rounded())))
            let start = max(0, min(Int(limit) - count, Int((coordinate - CGFloat(count) / 2).rounded())))
            return start ..< start + count
        }
        let region = SensorRegion(
            range(center.x, bounds.width, size.width),
            range(center.y, bounds.height, size.height),
        )
        guard region != requested else { return }
        requested = region
        queue.request(region)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.setFill()
        dirtyRect.fill()
        guard let requested, let visible, let context = NSGraphicsContext.current?.cgContext else { return }
        let x = visible.viewport.x.lowerBound - requested.x.lowerBound
        let y = requested.y.upperBound - visible.viewport.y.upperBound
        context.interpolationQuality = .none
        context.draw(visible.image, in: CGRect(
            x: CGFloat(x) / scale,
            y: CGFloat(y) / scale,
            width: CGFloat(visible.image.width) / scale,
            height: CGFloat(visible.image.height) / scale,
        ))
    }

    func move(dx: CGFloat, dy: CGFloat) {
        let halfWidth = min(size.width, bounds.width * scale) / 2
        let halfHeight = min(size.height, bounds.height * scale) / 2
        center.x = min(size.width - halfWidth, max(halfWidth, center.x - dx * scale))
        center.y = min(size.height - halfHeight, max(halfHeight, center.y + dy * scale))
        refresh()
    }

    override func mouseDown(with event: NSEvent) {
        lastPoint = event.locationInWindow
    }

    override func mouseDragged(with event: NSEvent) {
        let p = event.locationInWindow
        if let lastPoint {
            move(dx: p.x - lastPoint.x, dy: p.y - lastPoint.y)
        }
        lastPoint = p
    }

    override func mouseUp(with _: NSEvent) {
        lastPoint = nil
    }

    override func scrollWheel(with event: NSEvent) {
        let unit: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 16
        move(dx: event.scrollingDeltaX * unit, dy: -event.scrollingDeltaY * unit)
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .openHand)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties(); refresh()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if window != nil {
            refresh()
        }
    }

    func windowWillClose(_: Notification) {
        queue.cancel()
        NSApplication.shared.stop(nil)
    }

    static func show(raw: DecodedImage, model: URL, center: CGPoint) {
        let app = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 520),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false,
        )
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 360, height: 240)
        let canvas = PreviewCanvas(
            session: DenoiseSession(raw: raw, modelURL: model),
            raw: raw,
            center: center,
            frame: window.contentLayoutRect,
        )
        window.contentView = canvas
        window.delegate = canvas
        window.title = "1:1 · 正在生成预览"
        window.center()
        window.makeKeyAndOrderFront(nil)
        canvas.refresh()
        app.run()
    }
}
