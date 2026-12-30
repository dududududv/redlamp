import AppKit
import IOSurface
import Metal
import RedlampEngineAPI
import Testing
@testable import RedlampCanvas

/// What a canvas keeps of the surfaces it has shown: the engine rebuilds its rings when the render
/// size changes, and a surface the canvas still holds stays in memory.
@MainActor
struct CanvasMetalViewTests {
    @Test func `floating controls exclude the pan and sample cursors without losing the photo around them`() {
        let controller = CanvasController()
        let canvas = CanvasMetalView(controller: controller)
        let host = NSView(frame: CGRect(x: 0, y: 0, width: 800, height: 500))
        host.addSubview(canvas)
        canvas.frame = CGRect(x: 80, y: 20, width: 640, height: 440)
        controller.imageSize = PixelSize(width: 4000, height: 3000)
        controller.zoom = .twoToOne
        #expect(controller.isZoomedIn)
        var point: CGPoint?
        canvas.onHover = { point = $0 }
        for rect in [
            CGRect(x: 140, y: 396, width: 360, height: 30),
            CGRect(x: 210, y: 358, width: 220, height: 68),
            CGRect(x: -12, y: 424, width: 200, height: 30),
        ] {
            canvas.controlsRect = rect
            let clipped = rect.intersection(canvas.bounds)
            let outside = CGPoint(x: 320, y: 150)
            let inside = CGPoint(x: clipped.midX, y: clipped.midY)
            let regions = canvas.photoCursorRects
            #expect(regions.allSatisfy { $0.intersection(clipped).isEmpty })
            let area = regions.reduce(CGFloat.zero) { $0 + $1.width * $1.height }
            #expect(area + clipped.width * clipped.height == canvas.bounds.width * canvas.bounds.height)
            #expect(canvas.hitTest(canvas.convert(inside, to: host)) == nil)
            #expect(canvas.hitTest(canvas.convert(outside, to: host)) === canvas)
            canvas.hover(at: outside)
            #expect(point != nil)
            canvas.hover(at: inside)
            #expect(point == nil)
        }
        canvas.controlsRect = .zero
        #expect(canvas.photoCursorRects == [canvas.bounds])
        canvas.controlsRect = canvas.bounds
        #expect(canvas.photoCursorRects.isEmpty)
    }

    /// Three surfaces, as the engine's `SurfacePool` makes for one size.
    private func ring(_ width: Int, _ height: Int) throws -> [IOSurfaceRef] {
        try (0 ..< 3).map { _ in
            let properties: [CFString: Any] = [
                kIOSurfaceWidth: width, kIOSurfaceHeight: height, kIOSurfaceBytesPerElement: 8,
                kIOSurfacePixelFormat: 0x5247_6841,
            ]
            return try #require(IOSurfaceCreate(properties as CFDictionary))
        }
    }

    private func size(_ surface: IOSurfaceRef) -> PixelSize {
        PixelSize(width: IOSurfaceGetWidth(surface), height: IOSurfaceGetHeight(surface))
    }

    private func frame(
        _ surface: IOSurfaceRef, overview: IOSurfaceRef? = nil, comparison: IOSurfaceRef? = nil,
        comparisonOverview: IOSurfaceRef? = nil,
    ) -> RenderedFrame {
        let region = overview == nil ? ImageRect.full : ImageRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
        return RenderedFrame(
            surface: surface, size: size(surface), region: region, overview: overview,
            overviewSize: overview.map(size) ?? .zero, comparison: comparison,
            comparisonOverview: comparisonOverview, histogram: .empty, generation: 0, renderDuration: .zero,
        )
    }

    @Test func `a canvas lets go of the full-size ring once it shows frames from the next one`() throws {
        let view = CanvasMetalView(controller: CanvasController())
        // A 24 MP photo at 1:1, panned so each of the ring's surfaces is shown, then back to Fit.
        let oneToOne = try ring(6024, 4024)
        let fit = try ring(2395, 1600)
        for surface in oneToOne + fit.prefix(2) {
            view.display(frame(surface))
        }
        #expect(Set(view.textures.keys) == Set(fit.prefix(2).map(IOSurfaceGetID)))
    }

    @Test func `a canvas holds the surfaces of two frames at most`() throws {
        let view = CanvasMetalView(controller: CanvasController())
        let (surfaces, overviews) = try (ring(1200, 800), ring(600, 400))
        let (comparisons, comparisonOverviews) = try (ring(1200, 800), ring(600, 400))
        for index in 0 ..< 6 {
            view.display(frame(
                surfaces[index % 3], overview: overviews[index % 3], comparison: comparisons[index % 3],
                comparisonOverview: comparisonOverviews[index % 3],
            ))
        }
        #expect(view.textures.count <= 8)
        view.display(nil)
        #expect(view.textures.isEmpty)
    }

    @Test func `a hidden canvas gives back its drawables and resumes at the new backing size`() throws {
        let (view, controller) = fittedView()
        let layer = try #require(view.layer as? CAMetalLayer)
        let photo = try frame(ring(600, 400)[0])
        view.display(photo)
        let original = layer.drawableSize
        view.releaseHiddenDrawables()
        #expect(layer.drawableSize == original)
        view.display(nil)
        view.releaseHiddenDrawables()
        view.setFrameSize(CGSize(width: 800, height: 600))
        #expect(layer.drawableSize == CGSize(width: 1, height: 1))
        #expect(controller.viewSize == view.bounds.size)
        view.display(photo)
        #expect(layer.drawableSize == CGSize(width: 800 * layer.contentsScale, height: 600 * layer.contentsScale))
    }

    /// A 6000×4000 photo at Fit in a 1000×800 pt view.
    private func fittedView() -> (CanvasMetalView, CanvasController) {
        let controller = CanvasController()
        controller.imageSize = PixelSize(width: 6000, height: 4000)
        let view = CanvasMetalView(controller: controller)
        view.setFrameSize(NSSize(width: 1000, height: 800))
        return (view, controller)
    }

    @Test func `a title bar move cancels pending canvas input without moving the photo`() throws {
        let (view, controller) = fittedView()
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        defer { window.contentView = nil }
        let layer = try #require(view.layer as? CAMetalLayer)
        let photo = try frame(ring(600, 400)[0])
        controller.zoom = .twoToOne
        view.display(photo)
        let original = view.publishedRects
        let center = controller.center
        let revision = controller.revision
        let size = layer.drawableSize
        #expect(!original.isEmpty)
        func mouse(_ type: NSEvent.EventType, _ x: CGFloat) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(
                with: type, location: CGPoint(x: x, y: 310), modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1,
            ))
        }
        try view.mouseDown(with: mouse(.leftMouseDown, 400))
        view.wheelZoom.target = 3
        NotificationCenter.default.post(name: NSWindow.willMoveNotification, object: window)
        #expect(view.wheelZoom.target == nil)
        try view.mouseDragged(with: mouse(.leftMouseDragged, 440))
        try view.mouseUp(with: mouse(.leftMouseUp, 440))
        try view.mouseUp(with: mouse(.leftMouseUp, 450))
        view.setFrameSize(view.frame.size)
        view.viewDidChangeBackingProperties()
        #expect(controller.revision == revision)
        #expect(controller.center == center)
        #expect(view.publishedRects == original)
        #expect(layer.drawableSize == size)
        #expect(view.layerContentsRedrawPolicy == .never)
        try view.mouseDown(with: mouse(.leftMouseDown, 450))
        try view.mouseUp(with: mouse(.leftMouseUp, 450))
        #expect(controller.zoom == .fit)
    }

    @Test func `right-click distinguishes the photo from the surround at the current zoom`() throws {
        let (view, controller) = fittedView()
        let photo = NSMenu()
        let background = NSMenu()
        view.photoMenu = { photo }
        view.surroundMenu = { background }
        func menu(at point: CGPoint) throws -> NSMenu? {
            let event = try #require(NSEvent.mouseEvent(
                with: .rightMouseDown, location: view.convert(point, to: nil), modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1,
            ))
            return view.menu(for: event)
        }
        let edge = CGPoint(x: 500, y: 18)
        #expect(try menu(at: CGPoint(x: 500, y: 400)) === photo)
        #expect(try menu(at: edge) === background)
        controller.zoom = .fill
        #expect(try menu(at: edge) === photo)
        view.interactive = false
        #expect(try menu(at: edge) == nil)
    }

    /// A notch of a mouse wheel, rolled away from you or towards you, whatever the scrolling
    /// direction setting, at least `rest` seconds after now.
    private func notch(away: Bool, restingFor rest: Double = 0) throws -> NSEvent {
        func event(_ lines: Int32) throws -> NSEvent {
            let cgEvent = try #require(CGEvent(
                scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: lines, wheel2: 0, wheel3: 0,
            ))
            cgEvent.flags = []
            cgEvent.timestamp += UInt64(rest * 1e9)
            return try #require(NSEvent(cgEvent: cgEvent))
        }
        let rolled = try event(1)
        return try (CanvasMetalView.notches(of: rolled) > 0) == away ? rolled : event(-1)
    }

    /// A trackpad pinch's event as the trackpad makes one: a gesture (type 29) of the magnify kind
    /// (8, in field 110), `magnification` in field 113, and its phase in field 132 (1 began, 2
    /// changed, 4 ended).
    private func pinch(_ magnification: Double, phase: Int64) throws -> NSEvent {
        let cgEvent = try #require(CGEvent(source: nil))
        cgEvent.type = try #require(CGEventType(rawValue: 29))
        try cgEvent.setIntegerValueField(#require(CGEventField(rawValue: 110)), value: 8)
        try cgEvent.setDoubleValueField(#require(CGEventField(rawValue: 113)), value: magnification)
        try cgEvent.setIntegerValueField(#require(CGEventField(rawValue: 132)), value: phase)
        let event = try #require(NSEvent(cgEvent: cgEvent))
        try #require(event.type == .magnify)
        return event
    }

    @Test func `the wheel holds at Fit for six notches, through each notch's easing, until it rests`() throws {
        let (view, controller) = fittedView()
        defer { view.stopWheelZoom() }
        let fit = controller.fitScale
        for _ in 0 ..< 6 {
            try view.scrollWheel(with: notch(away: false))
            #expect(view.wheelZoom.target == fit)
            // At Fit, each notch's easing ends at once.
            view.stopWheelZoom()
        }
        // After a rest the hold starts again: this is its first notch.
        try view.scrollWheel(with: notch(away: false, restingFor: 10))
        #expect(view.wheelZoom.target == fit)
        view.stopWheelZoom()
        for _ in 0 ..< 5 {
            try view.scrollWheel(with: notch(away: false))
            view.stopWheelZoom()
        }
        try view.scrollWheel(with: notch(away: false))
        let target = try #require(view.wheelZoom.target)
        let notchBelow = fit * pow(2, -0.25)
        #expect(abs(target - notchBelow) < 1e-12)
    }

    @Test func `the wheel coming up to Fit holds there for six notches, and from Fit it zooms in at once`() throws {
        let (view, controller) = fittedView()
        defer { view.stopWheelZoom() }
        let fit = controller.fitScale
        let notchAbove = fit * pow(2, 0.25)
        controller.zoom = .scale(fit * pow(2, -0.25))
        // A notch in reaches Fit, and the next six hold there.
        for _ in 0 ..< 7 {
            try view.scrollWheel(with: notch(away: true))
            #expect(view.wheelZoom.target == fit)
        }
        try view.scrollWheel(with: notch(away: true))
        var target = try #require(view.wheelZoom.target)
        #expect(abs(target - notchAbove) < 1e-12)
        // Coming up to Fit and resting there, the wheel then starts from Fit.
        view.stopWheelZoom()
        controller.zoom = .scale(fit * pow(2, -0.25))
        try view.scrollWheel(with: notch(away: true))
        #expect(view.wheelZoom.target == fit)
        view.stopWheelZoom()
        controller.zoom = .fit
        try view.scrollWheel(with: notch(away: true, restingFor: 10))
        target = try #require(view.wheelZoom.target)
        #expect(abs(target - notchAbove) < 1e-12)
    }

    @Test func `forwarded gestures over floating controls leave the photo alone`() throws {
        let (view, controller) = fittedView()
        let event = try pinch(0.5, phase: 1)
        let wheel = try notch(away: true)
        for input in [event, wheel] {
            let point = view.convert(input.locationInWindow, from: nil)
            view.controlsRect = CGRect(origin: point, size: CGSize(width: 8, height: 8)).insetBy(dx: -4, dy: -4)
            if input === event {
                view.magnify(with: input)
            } else {
                view.scrollWheel(with: input)
            }
            #expect(controller.zoom == .fit)
            #expect(view.wheelZoom.target == nil)
        }
    }

    @Test func `each pinch meets the hold at Fit again, and a pinch in holds only coming up to Fit`() throws {
        let (view, controller) = fittedView()
        // Each 5% step spends about 0.3 of the pinch's one notch.
        for phase: Int64 in [1, 2, 2] {
            try view.magnify(with: pinch(-0.05, phase: phase))
        }
        try view.magnify(with: pinch(0, phase: 4))
        #expect(controller.zoom == .fit)
        try view.magnify(with: pinch(-0.05, phase: 1))
        #expect(controller.zoom == .fit, "a new pinch starts the hold again")
        for _ in 0 ..< 3 {
            try view.magnify(with: pinch(-0.05, phase: 2))
        }
        #expect(controller.pixelScale < controller.fitScale)
        // Back in, the pinch reaches Fit and holds there for a notch (a 10% step is 0.55 of one).
        try view.magnify(with: pinch(0.1, phase: 2))
        #expect(abs(controller.pixelScale - controller.fitScale) < 1e-12)
        try view.magnify(with: pinch(0.1, phase: 2))
        #expect(abs(controller.pixelScale - controller.fitScale) < 1e-12)
        try view.magnify(with: pinch(0.3, phase: 2))
        #expect(controller.isZoomedIn)
        try view.magnify(with: pinch(0, phase: 4))
        // A pinch that starts at Fit zooms in at once.
        controller.zoom = .fit
        try view.magnify(with: pinch(0.05, phase: 1))
        #expect(controller.isZoomedIn)
        try view.magnify(with: pinch(0, phase: 4))
    }

    @Test func `panning a zoomed-in canvas redraws it without a SwiftUI update`() async throws {
        let controller = CanvasController()
        controller.imageSize = PixelSize(width: 6000, height: 4000)
        let view = CanvasMetalView(controller: controller)
        view.setFrameSize(NSSize(width: 1000, height: 800))
        controller.zoom = .oneToOne
        try view.display(frame(ring(1200, 800)[0]))
        let before = try #require(view.publishedRects.first)
        controller.pan(byPoints: CGSize(width: 50, height: 0))
        try await Task.sleep(for: .milliseconds(50))
        let after = try #require(view.publishedRects.first)
        #expect(after != before)
    }
}
