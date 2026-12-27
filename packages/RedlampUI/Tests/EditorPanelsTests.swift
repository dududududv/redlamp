import AppKit
import Foundation
import RedlampEngineAPI
import SwiftUI
import Testing
@testable import RedlampCanvas
@_spi(Harness) @testable import RedlampUI

/// The editor's panel columns, as its split view lays them out from the model's visibility.
@MainActor
struct EditorPanelsTests {
    /// Hidden and shown again while the window can't be seen (behind another window, or on a display
    /// that sleeps), the panels are back on the window, not left where they slide in from.
    @Test func `panels hidden and shown again while the window is covered come back onto it`() async throws {
        _ = NSApplication.shared
        let model = EditorModel(engine: StubEngine())
        let controller = EditorWindowController(
            model: model, theme: ThemeSettings(), onOpen: {}, onExport: {}, onExportWithPrevious: {},
        )
        let window = try #require(controller.window)
        window.orderFront(nil)
        let cover = NSWindow(contentRect: window.frame, styleMask: .borderless, backing: .buffered, defer: false)
        cover.level = .floating
        cover.backgroundColor = .black
        cover.orderFrontRegardless()
        defer {
            cover.orderOut(nil)
            window.orderOut(nil)
        }
        // Where the window server doesn't report the window covered, the panels slide as on screen.
        for _ in 0 ..< 300 where window.occlusionState.contains(.visible) {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(300))

        // As the regression suite's checks of Tab and F7 do: both panels hidden and shown, then the left.
        model.leftPanelVisible = false
        model.rightPanelVisible = false
        try await Task.sleep(for: .milliseconds(100))
        model.leftPanelVisible = true
        model.rightPanelVisible = true
        try await Task.sleep(for: .milliseconds(500))
        model.leftPanelVisible = false
        try await Task.sleep(for: .milliseconds(100))
        model.leftPanelVisible = true
        try await Task.sleep(for: .milliseconds(1000))

        let bounds = try #require(window.contentView?.bounds)
        let panels = try splitItems(of: window).filter { $0.behavior != .default }
        #expect(panels.count == 2)
        for item in panels {
            let view = item.viewController.view
            let frame = view.convert(view.bounds, to: nil)
            #expect(!item.isCollapsed)
            #expect(
                bounds.contains(frame),
                "\(item.behavior == .sidebar ? "the sidebar" : "the inspector") at \(frame)",
            )
        }
        #expect(model.leftPanelVisible && model.rightPanelVisible)
    }

    /// A slide the window stops drawing (covered, on a display that sleeps, or going to or from full screen) can stop
    /// part of the way, AppKit's slide width holding each panel across the window's edge while its item says it's
    /// shown: three quarters of the way in, the sidebar's first letters and the inspector's values are cut off. As the
    /// window's occlusion changes, a panel left part of the way is put where its item says, at its width.
    @Test func `panels a slide leaves part of the way are put back as the window's occlusion changes`() async throws {
        _ = NSApplication.shared
        let model = EditorModel(engine: StubEngine())
        let controller = EditorWindowController(
            model: model, theme: ThemeSettings(), onOpen: {}, onExport: {}, onExportWithPrevious: {},
        )
        let window = try #require(controller.window)
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        let bounds = try #require(window.contentView?.bounds)
        let panels = try splitItems(of: window).filter { $0.behavior != .default }
        try #require(panels.count == 2)
        let widths = panels.map(\.viewController.view.bounds.width)
        func frame(_ item: NSSplitViewItem) -> CGRect {
            let view = item.viewController.view
            return view.convert(view.bounds, to: nil)
        }
        model.leftPanelVisible = false
        model.rightPanelVisible = false
        for _ in 0 ..< 100 where panels.contains(where: { !$0.isCollapsed }) {
            try await Task.sleep(for: .milliseconds(10))
        }

        // As the split view slides them back in while the window can be seen.
        for item in panels {
            item.animator().isCollapsed = false
        }
        for _ in 0 ..< 50 where panels.allSatisfy({ bounds.contains(frame($0)) }) {
            try await Task.sleep(for: .milliseconds(2))
        }
        try #require(panels.contains { !bounds.contains(frame($0)) }, "the panels part of the way in")
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)

        for item in panels {
            #expect(
                bounds.contains(frame(item)),
                "\(item.behavior == .sidebar ? "the sidebar" : "the inspector") at \(frame(item))",
            )
        }
        try await Task.sleep(for: .milliseconds(600))
        for (item, width) in zip(panels, widths) {
            #expect(!item.isCollapsed && bounds.contains(frame(item)), "after the slide's time, at \(frame(item))")
            #expect(item.viewController.view.bounds.width == width)
        }
        #expect(model.leftPanelVisible && model.rightPanelVisible)
    }

    /// The Library and Develop picker sits in the middle of the window, whichever panels show and whichever module is
    /// shown, rather than after the window's title; the toolbar has no Open Folder button (the Folders panel's +
    /// adds folders, and File › Open Folder… and ⌘O open one).
    @Test func `the module picker is centred on the window, with or without either panel`() async throws {
        _ = NSApplication.shared
        let model = EditorModel(engine: StubEngine())
        let controller = EditorWindowController(
            model: model, theme: ThemeSettings(), onOpen: {}, onExport: {}, onExportWithPrevious: {},
        )
        let window = try #require(controller.window)
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        // Sized once it's shown, since showing it narrows it to its screen as far as its smallest (CI's runner's
        // screen is 1,024 points wide); it keeps its frame by name, and other tests leave it at its smallest.
        window.setContentSize(CGSize(width: 1600, height: 1000))
        let toolbar = try #require(window.toolbar)
        #expect(!toolbar.items.contains { $0.itemIdentifier.rawValue == "openFolder" || $0.label == "Open Folder" })
        func views(in view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap(views)
        }
        let item = try #require(toolbar.items.first { $0.itemIdentifier.rawValue == "modules" }?.view)
        let picker = try #require(views(in: item).first { $0 is ModulePickerView })
        for (left, right, module) in [
            (true, true, AppModule.develop), (false, true, .develop), (true, false, .develop), (false, false, .develop),
            (true, true, .library), (false, false, .library),
        ] {
            model.module = module
            model.leftPanelVisible = left
            model.rightPanelVisible = right
            try await Task.sleep(for: .milliseconds(150))
            window.layoutIfNeeded()
            let middle = picker.convert(picker.bounds, to: nil).midX
            #expect(
                abs(middle - window.frame.width / 2) <= 1,
                "\(module), sidebar \(left), inspector \(right): the picker's middle at \(middle)",
            )
        }
    }

    /// #358: Tab hides the side panels for a bigger view of the photo, as in Lightroom. At Fit the photo
    /// grows into the room they leave and is rendered again at its new size; F7 and F8 give one side's.
    @Test func `hiding the side panels gives the photo their room, rendered again at its new size`() async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let engine = StubEngine()
        engine.pixelSize = PixelSize(width: 6000, height: 4000)
        let model = EditorModel(engine: engine)
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 1400, height: 640), styleMask: [.titled],
            backing: .buffered, defer: false,
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(
            rootView: EditorContentView(model: model, theme: ThemeSettings(), onOpen: {}),
        )
        defer { window.contentView = nil }
        model.select(folder.appending(path: "IMG_0001.ARW"))
        let canvas = model.canvas
        func eventually(_ condition: () -> Bool) async throws {
            for _ in 0 ..< 400 where !condition() {
                window.contentView?.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        /// At Fit, rendered at the size the stage needs.
        func rendered() -> Bool {
            engine.lastRender?.targetSize == canvas.renderTarget.size
        }

        try await eventually {
            canvas.imageSize == engine.pixelSize && canvas.viewSize.width > 0 && canvas.stageInsets.leading > 0
                && rendered()
        }
        let shown = canvas.stageInsets
        let fit = canvas.imageRect(in: canvas.viewSize)
        let size = canvas.renderTarget.size
        #expect(shown.leading == PanelMetrics.inset + PanelMetrics.sidebarNominal + PanelMetrics.inset)
        #expect(shown.trailing == PanelMetrics.inspectorNominal + PanelMetrics.inset)

        #expect(model.perform(.toggleSidePanels))
        try await eventually { canvas.stageInsets != shown && rendered() }
        #expect(!model.leftPanelVisible && !model.rightPanelVisible)
        #expect(canvas.stageInsets == StageInsets(
            leading: PanelMetrics.inset, trailing: PanelMetrics.inset, top: shown.top, bottom: shown.bottom,
        ))
        let grown = canvas.imageRect(in: canvas.viewSize)
        let stage = canvas.stage(in: canvas.viewSize)
        #expect(grown.width > fit.width && grown.height > fit.height, "\(grown.size), from \(fit.size)")
        #expect(abs(grown.width - stage.width) < 0.5 || abs(grown.height - stage.height) < 0.5, "it fills the stage")
        #expect(rendered() && canvas.renderTarget.size.width > size.width, "rendered at \(canvas.renderTarget.size)")

        #expect(model.perform(.toggleSidePanels))
        try await eventually { canvas.stageInsets == shown && rendered() }
        #expect(canvas.imageRect(in: canvas.viewSize) == fit, "Tab again gives the panels their room back")
        #expect(canvas.renderTarget.size == size)

        #expect(model.perform(.toggleLeftPanel))
        try await eventually { canvas.stageInsets != shown }
        #expect(canvas.stageInsets.leading == PanelMetrics.inset && canvas.stageInsets.trailing == shown.trailing)
        #expect(model.perform(.toggleLeftPanel))
        #expect(model.perform(.toggleRightPanel))
        try await eventually { canvas.stageInsets.trailing != shown.trailing }
        #expect(canvas.stageInsets.leading == shown.leading && canvas.stageInsets.trailing == PanelMetrics.inset)
    }

    private func splitItems(of window: NSWindow) throws -> [NSSplitViewItem] {
        func controllers(_ controller: NSViewController) -> [NSViewController] {
            [controller] + controller.children.flatMap(controllers)
        }
        let root = try #require(window.contentViewController)
        let split = try #require(controllers(root).lazy.compactMap { $0 as? NSSplitViewController }.first)
        return split.splitViewItems
    }
}

/// Offscreen layout checks, without ordering a window above other applications.
@MainActor
struct EditorChromeTests {
    @Test func `the zoom selection encloses a localized label under compression`() throws {
        _ = NSApplication.shared
        let title = "适合窗口"
        for selected in [true, false] {
            let view = CanvasZoomLabel(title: title, selected: selected)
            let renderer = ImageRenderer(content: view)
            renderer.proposedSize = ProposedViewSize(width: 30, height: 22)
            let image = try #require(renderer.cgImage)
            let font = NSFont.systemFont(ofSize: 11, weight: .medium)
            let width = (title as NSString).size(withAttributes: [.font: font]).width
            #expect(CGFloat(image.width) >= width + 13)
            #expect(image.height == 22)
        }
    }

    @Test func `hover and press change the pixels without shifting controls`() throws {
        _ = NSApplication.shared
        func check(_ label: some View) throws {
            func render(hovered: Bool, pressed: Bool) throws -> CGImage {
                let view = label.modifier(CanvasControlFeedback(hovered: hovered, pressed: pressed))
                return try #require(ImageRenderer(content: view).cgImage)
            }
            let idle = try render(hovered: false, pressed: false)
            let hover = try render(hovered: true, pressed: false)
            let press = try render(hovered: true, pressed: true)
            for (from, to) in [(idle, hover), (hover, press)] {
                #expect(from.width == to.width && from.height == to.height)
                let before = try #require(from.dataProvider?.data)
                let after = try #require(to.dataProvider?.data)
                #expect(!CFEqual(before, after))
            }
        }
        try check(CanvasZoomLabel(title: "适合窗口", selected: true))
        try check(CanvasZoomLabel(title: "填充", selected: false))
        try check(Image(systemName: "chevron.down").frame(width: 18, height: 22))
    }

    @Test func `a narrow stage wraps whole control groups`() throws {
        _ = NSApplication.shared
        let model = EditorModel(engine: StubEngine())
        let controls = CanvasControls().environment(model)
        func rendered(width: CGFloat) throws -> CGImage {
            let renderer = ImageRenderer(content: controls)
            renderer.proposedSize = ProposedViewSize(width: width, height: 200)
            return try #require(renderer.cgImage)
        }
        let wide = try rendered(width: 600)
        let narrow = try rendered(width: 274)
        #expect(wide.height == 30)
        #expect(narrow.height == wide.height * 2 + 8)
        #expect(narrow.width <= 274)
    }

    @Test func `the glass controls move their cursor exclusion with the stage and release it in Lights Out`(
    ) async throws {
        let fixture = ModuleFixture()
        defer { fixture.cleanUp() }
        try await fixture.open(count: 1)
        let model = fixture.model
        model.showModule(.develop)
        model.canvas.zoom = .twoToOne
        let root = CanvasArea(onOpen: {}).environment(model).environment(ThemeSettings())
        let host = NSHostingView(rootView: root.focusEffectDisabled())
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 700, height: 400),
            styleMask: .borderless, backing: .buffered, defer: false,
        )
        host.sizingOptions = []
        window.contentView = host
        defer { window.contentView = nil }
        func canvas(in view: NSView) -> CanvasMetalView? {
            if let canvas = view as? CanvasMetalView {
                return canvas
            }
            for child in view.subviews {
                if let found = canvas(in: child) {
                    return found
                }
            }
            return nil
        }
        host.layoutSubtreeIfNeeded()
        let metal = try #require(canvas(in: host))
        try await fixture.eventually { !metal.controlsRect.isEmpty }
        let wide = metal.controlsRect
        #expect(wide.height == 30)
        #expect(abs(wide.midX - metal.bounds.midX) <= 1)
        #expect(abs(metal.bounds.maxY - wide.maxY - 14) <= 1)
        model.canvas.stageInsets = StageInsets(leading: 280, trailing: 150, bottom: 56)
        try await fixture.eventually {
            host.layoutSubtreeIfNeeded()
            return metal.controlsRect != wide
        }
        let wrapped = metal.controlsRect
        #expect(wrapped.height == 68)
        #expect(abs(wrapped.midX - metal.bounds.midX - 65) <= 1)
        #expect(abs(metal.bounds.maxY - wrapped.maxY - 70) <= 1)
        model.lightsOut = 1
        try await fixture.eventually { metal.controlsRect.isEmpty }
        model.lightsOut = 0
        try await fixture.eventually { metal.controlsRect == wrapped }
        #expect(!window.isVisible)
    }

    @Test func `title bar glass strips align and keep the two view toggles independent`() async throws {
        let fixture = ModuleFixture()
        defer { fixture.cleanUp() }
        try await fixture.open(count: 1)
        let model = fixture.model
        model.showModule(.develop)
        model.filmstripVisible = true
        let controller = EditorWindowController(
            model: model, theme: ThemeSettings(), onOpen: {}, onExport: {}, onExportWithPrevious: {},
        )
        let window = try #require(controller.window)
        window.contentView?.superview?.layoutSubtreeIfNeeded()
        let items = try #require(window.toolbar?.items)
        let slot = try #require(items.first { $0.itemIdentifier.rawValue == "modules" }?.view)
        let modules = try #require(slot.subviews.compactMap { $0 as? NSGlassEffectView }.first)
        let views = try #require(items.first { $0.itemIdentifier.rawValue == "view" }?.view as? NSGlassEffectView)
        let toggles = try #require(views.contentView as? ViewToggleStrip)
        let picker = try #require(modules.contentView as? ModulePickerView)
        #expect(modules.cornerRadius == views.cornerRadius)
        #expect(modules.bounds.height == views.bounds.height)
        #expect(abs(modules.convert(modules.bounds, to: nil).midY - views.convert(views.bounds, to: nil).midY) <= 1)
        for strip in [picker as TitlebarStrip, toggles] {
            strip.layoutSubtreeIfNeeded()
            let left = strip.buttons[0].frame
            let right = strip.buttons[1].frame
            #expect(left.size == right.size && left.height == 22)
            #expect(left.minX == left.minY && strip.bounds.maxX - right.maxX == right.minY)
            #expect(right.minX - left.maxX == 2)
            /// Sample the fill clear of the symbol and the curved end, before glass compositing.
            func fill(_ rect: CGRect) throws -> NSColor {
                let bitmap = try #require(strip.bitmapImageRepForCachingDisplay(in: strip.bounds))
                strip.cacheDisplay(in: strip.bounds, to: bitmap)
                let scale = CGFloat(bitmap.pixelsWide) / strip.bounds.width
                let x = Int((rect.minX + 4) * scale)
                return try #require(bitmap.colorAt(x: x, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB))
            }
            let selected = try fill(right)
            #expect(try fill(left).alphaComponent == 0)
            #expect((0.10 ... 0.17).contains(selected.alphaComponent))
            #expect(abs(selected.blueComponent - selected.redComponent) < 0.05)
            let event = try #require(NSEvent.enterExitEvent(
                with: .mouseEntered, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil,
            ))
            strip.buttons[1].mouseEntered(with: event)
            #expect(try fill(right).alphaComponent > selected.alphaComponent)
            strip.buttons[1].mouseExited(with: event)
            #expect(try fill(right).alphaComponent == selected.alphaComponent)
        }
        let before = toggles.buttons[0], film = toggles.buttons[1]
        #expect(before.state == .off && film.state == .on)
        before.performClick(nil)
        #expect(model.showBefore && model.filmstripVisible)
        film.performClick(nil)
        #expect(model.showBefore && !model.filmstripVisible)
        model.compareLayout = .split
        model.filmstripVisible = true
        try await fixture.eventually {
            before.symbol == CompareLayout.split.symbol && before.state == .on && film.state == .on
        }
        model.showModule(.library)
        try await fixture.eventually { picker.buttons[0].state == .on && picker.buttons[1].state == .off }
        #expect(!window.isVisible)
    }

    @Test func `moving a window keeps the photo fixed relative to its stage`() async throws {
        let fixture = ModuleFixture()
        defer { fixture.cleanUp() }
        fixture.engine.pixelSize = PixelSize(width: 6000, height: 4000)
        try await fixture.open(count: 1)
        let model = fixture.model
        model.showModule(.develop)
        let controller = EditorWindowController(
            model: model, theme: ThemeSettings(), onOpen: {}, onExport: {}, onExportWithPrevious: {},
        )
        let window = try #require(controller.window)
        window.setFrameAutosaveName("")
        window.setContentSize(CGSize(width: 1170, height: 730))
        let root = try #require(window.contentViewController)
        let split = try #require(root.children.compactMap { $0 as? NSSplitViewController }.first)
        let content = try #require(split.splitViewItems[1].viewController as? ModuleContentController)
        let canvas = model.canvas
        window.layoutIfNeeded()
        try await fixture.eventually { canvas.viewSize.width > 500 && canvas.stageInsets.top > 0 }
        let origin = window.frame.origin
        for zoom in [CanvasController.Zoom.fit, .twoToOne] {
            canvas.zoom = zoom
            try await fixture.settle()
            let revision = canvas.revision
            let renders = fixture.engine.renders.count
            let image = canvas.imageRect(in: canvas.viewSize)
            let stage = content.developView.convert(content.developView.bounds, to: nil)
            let target = canvas.renderTarget
            for offset in [0.5, 1, 7.5, 32, 9, 0] {
                window.setFrameOrigin(CGPoint(x: origin.x + offset, y: origin.y - offset))
                window.layoutIfNeeded()
                await Task.yield()
                #expect(canvas.imageRect(in: canvas.viewSize) == image)
                #expect(content.developView.convert(content.developView.bounds, to: nil) == stage)
                #expect(canvas.renderTarget == target)
            }
            try await fixture.settle()
            #expect(canvas.revision == revision)
            #expect(fixture.engine.renders.count == renders)
        }
        #expect(!window.isVisible)
    }

    @Test func `the compact title bar keeps native window controls and sidebar toggle aligned`() throws {
        _ = NSApplication.shared
        let controller = EditorWindowController(
            model: EditorModel(engine: StubEngine()), theme: ThemeSettings(),
            onOpen: {}, onExport: {}, onExportWithPrevious: {},
        )
        let window = try #require(controller.window)
        window.contentView?.superview?.layoutSubtreeIfNeeded()
        let green = try #require(window.standardWindowButton(.zoomButton))
        let items = try #require(window.toolbar?.items)
        let toggle = try #require(items.first { $0.itemIdentifier.rawValue == "leftPanel" }?.view)
        let inspector = try #require(items.first { $0.itemIdentifier.rawValue == "rightPanel" }?.view)
        let root = try #require(window.contentViewController)
        let split = try #require(root.children.compactMap { $0 as? NSSplitViewController }.first)
        let left = try #require(split.splitViewItems.first?.viewController.view)
        let right = try #require(split.splitViewItems.last?.viewController.view)
        let leftEdge = left.convert(left.bounds, to: nil).maxX
        let rightEdge = right.convert(right.bounds, to: nil).minX
        let inspectorFrame = inspector.convert(inspector.bounds, to: nil)
        let greenFrame = green.convert(green.bounds, to: nil)
        let toggleFrame = toggle.convert(toggle.bounds, to: nil)
        #expect(window.toolbarStyle == .unifiedCompact)
        #expect(abs(greenFrame.midY - toggleFrame.midY) <= 1)
        #expect(toggleFrame.minX > greenFrame.maxX)
        #expect((0 ... 40).contains(leftEdge - toggleFrame.midX))
        #expect((0 ... 40).contains(inspectorFrame.midX - rightEdge))
        #expect(window.frame.height - greenFrame.midY <= 24)
    }
}
