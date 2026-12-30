import AppKit
import CoreImage
import IOSurface
import Metal
import Observation
import QuartzCore
import RedlampEngineAPI

/// The photo on screen. The main thread only publishes what to draw (the frame's texture and
/// where it goes); a dedicated render thread presents it, paced by `CAMetalDisplayLink`, so
/// waiting for a drawable never blocks input handling.
public final class CanvasMetalView: NSView {
    /// Neutral surround, linear. Matches Lightroom's default dark grey (#1f1f1f).
    public static let defaultSurround = 0.0137
    /// The colour-assessment surround (ISO 12646): middle grey, L* 50.
    public static let assessmentSurround = 0.184
    /// The colour-assessment view's white frame, as a fraction of the photo's shorter side.
    public static let assessmentFrame = 0.04

    let controller: CanvasController
    var clickAction: CanvasView.ClickAction = .zoom {
        didSet {
            if clickAction != oldValue {
                window?.invalidateCursorRects(for: self)
            }
        }
    }

    var controlsRect = CGRect.zero {
        didSet {
            if controlsRect != oldValue {
                window?.invalidateCursorRects(for: self)
            }
        }
    }

    var interactive = true {
        didSet {
            if interactive != oldValue {
                window?.invalidateCursorRects(for: self)
            }
            updateCoveredEventMonitor()
        }
    }

    /// Scrolling and pinching over views drawn on the canvas reach it too (CoveredEvents).
    var forwardsCoveredEvents = false {
        didSet { updateCoveredEventMonitor() }
    }

    var coveredEventMonitor: Any?
    var onSample: (CGPoint) -> Void = { _ in }
    /// The photo point under the pointer as it moves (normalised, as `onSample`'s), nil once it
    /// leaves the photo.
    var onHover: ((CGPoint?) -> Void)?
    private var hoverArea: NSTrackingArea?
    private var hovered: CGPoint?
    /// ⌘-scroll over the canvas, in notches (positive away from you), with Shift held or not.
    /// Returns whether it took the event; otherwise it zooms or pans as plain scrolling does.
    var onCommandScroll: ((Double, Bool) -> Bool)?
    var photoMenu: (() -> NSMenu?)?
    var surroundMenu: (() -> NSMenu?)?
    var surround = CanvasMetalView.defaultSurround {
        didSet {
            if surround != oldValue {
                setNeedsRedraw()
            }
        }
    }

    /// A white frame around the photo, as a fraction of its shorter side (0 for none).
    var whiteFrame = 0.0 {
        didSet {
            if whiteFrame != oldValue {
                setNeedsRedraw()
            }
        }
    }

    private lazy var white: (any MTLTexture)? = {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float, width: 1, height: 1, mipmapped: false,
        )
        descriptor.usage = .shaderRead
        guard let texture = device?.makeTexture(descriptor: descriptor) else { return nil }
        var one = [Float16](repeating: 1, count: 4)
        texture.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &one, bytesPerRow: 8)
        return texture
    }()

    private let metalLayer: CAMetalLayer
    private var drawablesReleased = false
    private let device: (any MTLDevice)?
    private let renderer: CanvasRenderer?
    private var texture: (any MTLTexture)?
    /// The part of the photo `texture` shows.
    private var region = ImageRect.full
    /// With a region frame, the whole photo at low resolution, drawn underneath.
    private var overview: (any MTLTexture)?
    /// The frame's comparison ("before") render and its overview, laid out by the
    /// controller's `comparison`.
    private var comparison: (any MTLTexture)?
    private var comparisonOverview: (any MTLTexture)?
    /// Textures for the surfaces of the frame shown and the one before, which the engine's rings
    /// bring back. A texture holds its surface, so one kept after the engine rebuilt its ring
    /// would keep that surface in memory.
    private(set) var textures: [IOSurfaceID: any MTLTexture] = [:]
    /// The surfaces of the frame shown.
    private var shownSurfaces: Set<IOSurfaceID> = []
    private var dragOrigin: CGPoint?
    private var didDrag = false
    var wheelZoom = WheelZoom()
    /// A pinch's hold at Fit, which starts again with each pinch.
    var pinchHold = FitHold.pinch

    init(controller: CanvasController) {
        self.controller = controller
        let device = MTLCreateSystemDefaultDevice()
        let layer = CAMetalLayer()
        layer.device = device
        layer.pixelFormat = .rgba16Float
        layer.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
        layer.wantsExtendedDynamicRangeContent = false
        layer.framebufferOnly = true
        layer.isOpaque = true
        self.device = device
        metalLayer = layer
        renderer = device.flatMap { CanvasRenderer(device: $0, layer: layer) }
        super.init(frame: .zero)
        setAccessibilityIdentifier("canvas")
        wantsLayer = true
        // The drawable already holds the photo. AppKit should move it with the
        // window, not redraw its backing store as the visible screen area changes.
        layerContentsRedrawPolicy = .never
        trackController()
    }

    /// Redraws for each change to the controller (a pan, a zoom, the stage) without a SwiftUI
    /// update. Observation reports a change before it is stored, so the redraw waits a turn, and
    /// a burst of changes redraws once.
    private func trackController() {
        let zoomed = controller.isZoomedIn
        withObservationTracking { _ = controller.revision } onChange: { [weak self] in
            Task { @MainActor in
                guard let view = self else { return }
                if zoomed != view.controller.isZoomedIn {
                    view.window?.invalidateCursorRects(for: view)
                }
                // Layout or a newly arrived frame may already have published this revision.
                if view.publishedRevision != view.controller.revision {
                    view.setNeedsRedraw()
                }
                view.trackController()
            }
        }
    }

    @available(*, unavailable)
    required init(coder _: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    deinit {
        edrUpdates?.cancel()
        renderer?.shutdown()
    }

    override public func makeBackingLayer() -> CALayer {
        metalLayer
    }

    override public var isOpaque: Bool {
        true
    }

    override public var isFlipped: Bool {
        true
    }

    /// Only a hidden, empty canvas can surrender the display link's full-size drawables.
    /// Keep the controller's geometry intact for the next actual render.
    func releaseHiddenDrawables() {
        guard texture == nil, !drawablesReleased else { return }
        drawablesReleased = true
        metalLayer.drawableSize = CGSize(width: 1, height: 1)
        setNeedsRedraw()
    }

    func display(_ frame: RenderedFrame?) {
        defer { setNeedsRedraw() }
        guard let frame else {
            texture = nil
            overview = nil
            comparison = nil
            comparisonOverview = nil
            textures.removeAll()
            shownSurfaces = []
            return
        }
        if drawablesReleased {
            drawablesReleased = false
            metalLayer.drawableSize = drawableSize(at: metalLayer.contentsScale)
        }
        let surfaces = [frame.surface, frame.overview, frame.comparison, frame.comparisonOverview]
        let shown = Set(surfaces.compactMap { $0.map(IOSurfaceGetID) })
        textures = textures.filter { shown.contains($0.key) || shownSurfaces.contains($0.key) }
        shownSurfaces = shown
        texture = makeTexture(frame.surface, size: frame.size)
        region = frame.region
        overview = frame.overview.flatMap { makeTexture($0, size: frame.overviewSize) }
        comparison = frame.comparison.flatMap { makeTexture($0, size: frame.size) }
        comparisonOverview = frame.comparisonOverview.flatMap { makeTexture($0, size: frame.overviewSize) }
    }

    private func makeTexture(_ surface: IOSurfaceRef, size: PixelSize) -> (any MTLTexture)? {
        guard let device else { return nil }
        let id = IOSurfaceGetID(surface)
        if let cached = textures[id], cached.width == size.width, cached.height == size.height {
            return cached
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float, width: size.width, height: size.height, mipmapped: false,
        )
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        let texture = device.makeTexture(descriptor: descriptor, iosurface: surface, plane: 0)
        textures[id] = texture
        return texture
    }

    /// The current textures, geometry and surround, for a drawable `scale` pixels per point.
    private func scene(scale: Double) -> CanvasRenderer.Scene {
        let nearest = controller.pixelScale >= 2
        var placed = layers()
        if whiteFrame > 0, !placed.isEmpty, let white {
            let image = controller.imageRect(in: bounds.size)
            let border = max(6, whiteFrame * min(image.width, image.height))
            placed.insert(
                PlacedLayer(texture: white, rect: image.insetBy(dx: -border, dy: -border), isOverview: true),
                at: 0,
            )
        }
        let layers = placed.map { layer in
            CanvasRenderer.Layer(
                texture: layer.texture,
                rect: SIMD4<Float>(
                    Float(layer.rect.minX / bounds.width * 2 - 1),
                    Float(1 - layer.rect.minY / bounds.height * 2),
                    Float(layer.rect.maxX / bounds.width * 2 - 1),
                    Float(1 - layer.rect.maxY / bounds.height * 2),
                ),
                nearest: nearest && !layer.isOverview,
                clip: SIMD4<Float>(Float(layer.clip.x / scale), Float(layer.clip.y / scale), Float(layer.clip.z), 0),
            )
        }
        return CanvasRenderer.Scene(
            layers: layers,
            clearColor: MTLClearColor(red: surround, green: surround, blue: surround, alpha: 1),
            headroom: displayHeadroom,
        )
    }

    /// Where the last scene published put each layer, in NDC.
    private(set) var publishedRects: [SIMD4<Float>] = []
    private var publishedRevision: Int?

    /// Publishes the current textures, geometry and surround to the render thread.
    func setNeedsRedraw() {
        guard let renderer else { return }
        let scene = scene(scale: metalLayer.contentsScale)
        publishedRevision = controller.revision
        publishedRects = scene.layers.map(\.rect)
        renderer.publish(scene)
    }

    /// The view's current contents (surround + image) as an sRGB image, for snapshots.
    public func snapshotImage() -> CGImage? {
        let scale = window?.backingScaleFactor ?? 2
        let width = Int(bounds.width * scale)
        let height = Int(bounds.height * scale)
        guard width > 0, height > 0, let device, let renderer,
              let linearP3 = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3),
              let sRGB = CGColorSpace(name: CGColorSpace.sRGB)
        else { return nil }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false,
        )
        descriptor.usage = [.renderTarget, .shaderRead]
        guard let target = device.makeTexture(descriptor: descriptor) else { return nil }
        var snapshot = scene(scale: scale)
        snapshot.headroom = 1
        renderer.render(snapshot, into: target)
        guard let image = CIImage(mtlTexture: target, options: [.colorSpace: linearP3]) else { return nil }
        // Metal textures are top-down; Core Image is bottom-up.
        let flipped = image.transformed(by: CGAffineTransform(scaleX: 1, y: -1).translatedBy(
            x: 0,
            y: -image.extent.height,
        ))
        return CIContext().createCGImage(flipped, from: flipped.extent, format: .RGBA8, colorSpace: sRGB)
    }

    // MARK: - Layout

    override public func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        syncGeometry()
    }

    override public func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        syncGeometry()
    }

    var previewHDR = false {
        didSet {
            if oldValue != previewHDR {
                refreshDisplay()
            }
        }
    }

    private var displayHeadroom: Float = 1
    private var edrUpdates: Task<Void, Never>?

    /// Potential headroom determines whether to offer HDR. Current headroom varies with
    /// brightness and can stay at one until the layer actually requests EDR.
    @objc private func refreshDisplay() {
        edrUpdates?.cancel()
        let capable = (window?.screen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1) > 1
        if interactive, window != nil {
            Task { @MainActor [weak self] in
                guard let self, let screen = window?.screen, interactive else { return }
                let supported = screen.maximumPotentialExtendedDynamicRangeColorComponentValue > 1
                if controller.supportsHDR != supported {
                    controller.supportsHDR = supported
                }
            }
        }
        guard capable, interactive, previewHDR || displayHeadroom > 1 else {
            metalLayer.wantsExtendedDynamicRangeContent = false
            if displayHeadroom != 1 {
                displayHeadroom = 1
                setNeedsRedraw()
            }
            return
        }
        metalLayer.wantsExtendedDynamicRangeContent = true
        edrUpdates = Task { @MainActor [weak self] in
            while !Task.isCancelled, let delay = self?.advanceHeadroom() {
                try? await Task.sleep(for: delay)
            }
        }
    }

    private func advanceHeadroom() -> Duration? {
        let available = Float(window?.screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1)
        let limit = available.isFinite ? min(4, max(1, available)) : 1
        let target = previewHDR ? limit : 1
        let step: Float = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 3 : 0.25
        let next = min(limit, min(displayHeadroom + step, max(displayHeadroom - step, target)))
        if displayHeadroom != next {
            displayHeadroom = next
            setNeedsRedraw()
        }
        if next != target {
            return .milliseconds(16)
        }
        if previewHDR {
            return .milliseconds(400)
        }
        metalLayer.wantsExtendedDynamicRangeContent = false
        return nil
    }

    override public func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateCoveredEventMonitor()
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.willMoveNotification, object: nil)
        center.removeObserver(self, name: NSWindow.didChangeScreenNotification, object: nil)
        center.removeObserver(self, name: NSApplication.didChangeScreenParametersNotification, object: nil)
        refreshDisplay()
        guard let window else { return }
        center.addObserver(
            self,
            selector: #selector(refreshDisplay),
            name: NSWindow.didChangeScreenNotification,
            object: window,
        )
        center.addObserver(
            self,
            selector: #selector(refreshDisplay),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil,
        )
        center.addObserver(
            self,
            selector: #selector(windowWillMove(_:)),
            name: NSWindow.willMoveNotification,
            object: window,
        )
        syncGeometry()
    }

    /// A title-bar drag belongs to the window, even if a previous wheel zoom
    /// was still easing or a canvas drag lost its mouse-up.
    @objc private func windowWillMove(_: Notification) {
        dragOrigin = nil
        stopWheelZoom()
    }

    private func drawableSize(at scale: CGFloat) -> CGSize {
        drawablesReleased
            ? CGSize(width: 1, height: 1)
            : CGSize(width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
    }

    private func syncGeometry() {
        let scale = window?.backingScaleFactor ?? 2
        let size = drawableSize(at: scale)
        // A new screen origin or colour profile alone doesn't change the
        // canvas's local coordinates. Keep the last presented drawable intact.
        guard bounds.size != controller.viewSize || scale != controller.backingScale
            || scale != metalLayer.contentsScale || metalLayer.drawableSize != size else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if metalLayer.contentsScale != scale {
            metalLayer.contentsScale = scale
        }
        if metalLayer.drawableSize != size {
            metalLayer.drawableSize = size
        }
        CATransaction.commit()
        controller.updateView(size: bounds.size, backingScale: scale)
        setNeedsRedraw()
    }

    // MARK: - Events

    /// AppKit cursor rectangles remain active underneath SwiftUI overlays. Keep them
    /// disjoint so hitting a button never depends on cursor registration order.
    var photoCursorRects: [CGRect] {
        let cut = bounds.intersection(controlsRect)
        guard !cut.isEmpty else { return [bounds] }
        return [
            CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: cut.minY - bounds.minY),
            CGRect(x: bounds.minX, y: cut.maxY, width: bounds.width, height: bounds.maxY - cut.maxY),
            CGRect(x: bounds.minX, y: cut.minY, width: cut.minX - bounds.minX, height: cut.height),
            CGRect(x: cut.maxX, y: cut.minY, width: bounds.maxX - cut.maxX, height: cut.height),
        ].filter { !$0.isEmpty }
    }

    override public func resetCursorRects() {
        guard interactive else { return }
        let cut = bounds.intersection(controlsRect)
        if !cut.isEmpty {
            addCursorRect(cut, cursor: .arrow)
        }
        let cursor: NSCursor
        switch clickAction {
        case .sample: cursor = .crosshair
        case .zoom: cursor = controller.isZoomedIn ? .openHand : .arrow
        case .none: return
        }
        for rect in photoCursorRects {
            addCursorRect(rect, cursor: cursor)
        }
    }

    override public func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea {
            removeTrackingArea(hoverArea)
        }
        let area = NSTrackingArea(
            rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
        )
        addTrackingArea(area)
        hoverArea = area
    }

    override public func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        hover(at: convert(event.locationInWindow, from: nil))
    }

    override public func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        hover(at: nil)
    }

    /// Reports the photo point under `location` (in view points) to `onHover` when it changes.
    func hover(at location: CGPoint?) {
        guard interactive, let onHover else { return }
        let point = location.flatMap { controlsRect.contains($0) ? nil : controller.imagePoint(for: $0) }
        guard point != hovered else { return }
        hovered = point
        onHover(point)
    }

    override public func menu(for event: NSEvent) -> NSMenu? {
        guard interactive else { return super.menu(for: event) }
        let point = convert(event.locationInWindow, from: nil)
        let provider = controller.imagePoint(for: point) == nil ? surroundMenu : photoMenu
        return provider?() ?? super.menu(for: event)
    }

    /// A non-interactive canvas (the Navigator) leaves clicks to the SwiftUI views over it.
    override public func hitTest(_ point: NSPoint) -> NSView? {
        guard interactive, !controlsRect.contains(convert(point, from: superview)) else { return nil }
        return super.hitTest(point)
    }

    override public func mouseDown(with event: NSEvent) {
        guard interactive else { return }
        controller.onPointerDown?()
        stopWheelZoom()
        dragOrigin = convert(event.locationInWindow, from: nil)
        didDrag = false
    }

    override public func mouseDragged(with event: NSEvent) {
        guard interactive, let origin = dragOrigin, controller.isZoomedIn else { return }
        let location = convert(event.locationInWindow, from: nil)
        if !didDrag, hypot(location.x - origin.x, location.y - origin.y) < 3 {
            return
        }
        if !didDrag {
            NSCursor.closedHand.set()
        }
        didDrag = true
        controller.pan(byPoints: CGSize(width: location.x - origin.x, height: location.y - origin.y))
        dragOrigin = location
    }

    override public func mouseUp(with event: NSEvent) {
        defer {
            dragOrigin = nil
            window?.invalidateCursorRects(for: self)
        }
        guard interactive, dragOrigin != nil, !didDrag else { return }
        let location = convert(event.locationInWindow, from: nil)
        switch clickAction {
        case .zoom:
            controller.toggleZoom(at: location)
        case .sample:
            if let point = controller.imagePoint(for: location) {
                onSample(point)
            }
        case .none:
            break
        }
    }

    override public func magnify(with event: NSEvent) {
        guard interactive, !controlsRect.contains(convert(event.locationInWindow, from: nil)) else { return }
        stopWheelZoom()
        if event.phase == .began {
            pinchHold.restart()
        }
        controller.magnify(
            by: 1 + event.magnification, at: convert(event.locationInWindow, from: nil), holding: &pinchHold,
        )
    }
}

private extension CanvasMetalView {
    struct PlacedLayer {
        let texture: any MTLTexture
        let rect: CGRect
        let isOverview: Bool
        /// Keeps the half-plane where `x * clip.x + y * clip.y + clip.z <= 0`, in view points.
        var clip = SIMD3<Double>(0, 0, -1)
    }

    /// Where the current frame's layers go, in view points: the overview (if any) under the
    /// rendered region, then the comparison's, as the controller lays it out.
    func layers() -> [PlacedLayer] {
        guard let texture, bounds.width > 0, bounds.height > 0 else { return [] }
        let image = controller.imageRect(in: bounds.size)
        let edited = placed(texture, overview: overview, in: image)
        guard let comparison else { return edited }
        switch controller.comparison {
        case .none:
            return edited
        case .sideBySide:
            guard let pane = controller.comparisonStage(in: bounds.size),
                  let before = controller.comparisonImageRect(in: bounds.size)
            else { return edited }
            // Each side stops at the gap, so a zoomed-in photo doesn't spill into the other pane.
            let after = controller.stage(in: bounds.size)
            let (beforeClip, afterClip): (SIMD3<Double>, SIMD3<Double>) = switch controller.paneAxis(in: bounds.size) {
            case .horizontal: (SIMD3(1, 0, -Double(pane.maxX)), SIMD3(-1, 0, Double(after.minX)))
            case .vertical: (SIMD3(0, 1, -Double(pane.maxY)), SIMD3(0, -1, Double(after.minY)))
            }
            return placed(texture, overview: overview, in: image, clip: afterClip)
                + placed(comparison, overview: comparisonOverview, in: before, clip: beforeClip)
        case let .split(position):
            let frame = controller.visibleImageFrame(in: bounds.size)
            guard !frame.isNull, frame.width > 0, frame.height > 0 else { return edited }
            // Before is the side where u + v < 2 * position, u and v normalised to the frame.
            let clip = SIMD3<Double>(
                1 / frame.width,
                1 / frame.height,
                -(frame.minX / frame.width + frame.minY / frame.height + 2 * position),
            )
            return edited + placed(comparison, overview: comparisonOverview, in: image, clip: clip)
        }
    }

    func placed(
        _ texture: any MTLTexture,
        overview: (any MTLTexture)?,
        in image: CGRect,
        clip: SIMD3<Double> = SIMD3(0, 0, -1),
    ) -> [PlacedLayer] {
        let part = CGRect(
            x: image.minX + region.x * image.width,
            y: image.minY + region.y * image.height,
            width: region.width * image.width,
            height: region.height * image.height,
        )
        return (overview.map { [PlacedLayer(texture: $0, rect: image, isOverview: true, clip: clip)] } ?? [])
            + [PlacedLayer(texture: texture, rect: part, isOverview: false, clip: clip)]
    }
}
