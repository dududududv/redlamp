import AppKit
import CoreGraphics
import Foundation
import ImageIO
import RedlampEngineAPI
import RedlampLibrary
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import RedlampCanvas
@_spi(Harness) @testable import RedlampUI

/// The Library loupe's zoom (LIB-14): fit and 1:1, by Z and by a click, from the preview and then the
/// photo itself, with the photo's name shown.
@MainActor
struct LibraryLoupeTests {
    /// Photos 1200 by 800 pixels: their previews at most 2048, so the same.
    private nonisolated static func photo(_ size: Int) -> CGImage? {
        ModuleFixture.image(min(size, 1200))
    }

    /// A photo `size` pixels high and two thirds as wide, as the engine decodes a portrait photo, upright.
    private nonisolated static func portrait(_ size: Int) -> CGImage? {
        blank(width: size * 2 / 3, height: size)
    }

    private nonisolated static func blank(width: Int, height: Int) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB), let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue,
        ) else { return nil }
        return context.makeImage()
    }

    /// A JPEG `width` by `height` pixels as stored, which its EXIF `orientation` turns.
    private nonisolated static func writeJPEG(_ url: URL, width: Int, height: Int, orientation: Int) throws {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue,
        ))
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(
            data,
            UTType.jpeg.identifier as CFString,
            1,
            nil,
        ))
        let properties = [kCGImagePropertyOrientation: orientation] as CFDictionary
        try CGImageDestinationAddImage(destination, #require(context.makeImage()), properties)
        #expect(CGImageDestinationFinalize(destination))
        try (data as Data).write(to: url)
    }

    /// Opens a folder of one JPEG, `width` by `height` pixels as stored and turned by `orientation`, listed from the
    /// disk, so the loupe reads its size from its header.
    private func open(_ fixture: ModuleFixture, width: Int, height: Int, orientation: Int) async throws -> URL {
        try FileManager.default.createDirectory(at: fixture.folder, withIntermediateDirectories: true)
        let photo = fixture.folder.appending(path: "IMG_00001.JPG")
        try Self.writeJPEG(photo, width: width, height: height, orientation: orientation)
        fixture.model.open([fixture.folder])
        try await fixture.eventually { fixture.model.library.count == 1 && fixture.model.info?.url == photo }
        return photo
    }

    private func click(_ loupe: LibraryLoupeView, at point: CGPoint) throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(
                with: type, location: loupe.convert(point, to: nil), modifierFlags: [], timestamp: 0,
                windowNumber: loupe.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1,
                pressure: type == .leftMouseUp ? 0 : 1,
            ))
            if type == .leftMouseDown {
                loupe.mouseDown(with: event)
            } else {
                loupe.mouseUp(with: event)
            }
        }
    }

    /// The synthetic files are complete. A delayed filesystem notification
    /// must not start a two-second copy wait during the callback assertions.
    private func settledRAWFixture() -> ModuleFixture {
        let fixture = ModuleFixture()
        fixture.model.library.clock = { Date().addingTimeInterval(60) }
        return fixture
    }

    @Test func `only the selected RAW replaces its placeholder and 1 to 1 uses sensor pixels`() async throws {
        let fixture = settledRAWFixture()
        defer { fixture.cleanUp() }
        let worker = StubEngine()
        let model = fixture.model
        fixture.engine.decodedThumbnail = { _, _ in ModuleFixture.image(960) }
        model.editRenders.makeEngine = { worker }
        try await fixture.open(count: 3)
        let loupe = fixture.showModules().content.library.loupe
        model.showLibrary(.loupe)
        try await fixture.eventually { loupe.showsRawPreview }
        #expect(loupe.showsPreview && !loupe.showsFullPhoto && !loupe.showsUneditedPreview)
        #expect(loupe.pixelSize == CGSize(width: 600, height: 400))
        #expect(worker.stills.map(\.source) == [fixture.photos[0]])
        #expect(worker.stills.first?.maxLongEdge == PhotoPreviews.pixelSize)
        let fit = try #require(loupe.image)
        #expect(model.previews.cached(fixture.photos[0]) === fit)
        model.setLoupeZoom(.actual)
        try await fixture.eventually { loupe.showsFullPhoto }
        #expect(worker.stills.count == 1)
        #expect(fixture.engine.stills.last?.source == fixture.photos[0])
        #expect(fixture.engine.stills.last?.maxLongEdge == nil)
        model.setLoupeZoom(.fit)
        try await fixture.eventually { !loupe.showsFullPhoto && loupe.showsRawPreview && loupe.image === fit }
        #expect(worker.stills.count == 1)
        model.select(fixture.photos[1])
        try await fixture.eventually { worker.stills.last?.source == fixture.photos[1] && loupe.showsRawPreview }
        model.setLoupeZoom(.actual)
        try await fixture.eventually { loupe.showsFullPhoto }
        #expect(worker.stills.last?.source == fixture.photos[1] && worker.stills.last?.maxLongEdge == nil)
        #expect(fixture.engine.stills.last?.source == fixture.photos[0])
        model.showLibrary(.grid)
        try await fixture.eventually { loupe.image == nil }
        model.previews.dropUnused()
        #expect(model.previews.developed == nil)
    }

    @Test func `the native RAW loupe borrows a live edit but reopens a parked one`() async throws {
        let fixture = settledRAWFixture()
        defer { fixture.cleanUp() }
        let model = fixture.model
        let worker = StubEngine()
        model.editRenders.makeEngine = { worker }
        try await fixture.open(count: 1)
        let item = try #require(model.library.items.row(0))
        model.setValue(.exposure, 0.5)
        model.showLibrary(.loupe)
        let first = await model.fullPhoto(for: item, expectedSize: nil, space: nil)
        #expect(first != nil && worker.stills.isEmpty)
        #expect(fixture.engine.stills.last?.recipe[.exposure] == 0.5)
        model.libraryIdleDelay = .milliseconds(10)
        model.showLibrary(.grid)
        try await fixture.eventually { model.parkedPhoto == item.url }
        model.showLibrary(.loupe)
        let second = await model.fullPhoto(for: item, expectedSize: nil, space: nil)
        #expect(second != nil && worker.stills.last?.source == item.url)
        #expect(worker.stills.last?.recipe[.exposure] == 0.5)
    }

    @Test func `provisional raw is transient and late delivery cannot replace another photo`() async throws {
        let fixture = settledRAWFixture()
        defer { fixture.cleanUp() }
        let model = fixture.model
        let worker = StubEngine()
        let provisional = try #require(ModuleFixture.image(800))
        let stream = AsyncStream<@Sendable (CGImage) -> Void>.makeStream()
        defer { stream.continuation.finish() }
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        try await fixture.open(count: 3)
        let first = fixture.photos[0]
        worker.onPreview = { url, show in
            guard url == first else { return }
            stream.continuation.yield(show)
            show(provisional)
            for await _ in gate.stream {
                break
            }
        }
        model.editRenders.makeEngine = { worker }
        let loupe = fixture.showModules().content.library.loupe
        model.showLibrary(.loupe)
        try await fixture.eventually { loupe.image === provisional }
        #expect(!loupe.showsRawPreview && model.previews.developed == nil)
        gate.continuation.finish()
        try await fixture.eventually { loupe.showsRawPreview && loupe.image !== provisional }
        model.select(fixture.photos[1])
        try await fixture.eventually {
            loupe.showsRawPreview && loupe.accessibilityLabel() == fixture.photos[1].lastPathComponent &&
                model.previews.developed?.key.source.photo.url == fixture.photos[1] &&
                model.previews.cached(fixture.photos[1]) === loupe.image
        }
        let current = try #require(loupe.image)
        stream.continuation.finish()
        for await show in stream.stream {
            show(provisional)
        }
        try await Task.sleep(for: .milliseconds(25))
        #expect(loupe.image === current)
        #expect(loupe.image !== provisional)
        #expect(model.previews.developed?.result.image === current)
        #expect(model.previews.cached(fixture.photos[1]) === current)
    }

    @Test func `a delayed RAW open cannot cover the new selection or a closed loupe`() async throws {
        let fixture = settledRAWFixture()
        defer { fixture.cleanUp() }
        let started = ModuleFixture.Counter()
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let slow = StubEngine()
        let fast = StubEngine()
        fixture.engine.decodedThumbnail = { _, _ in ModuleFixture.image(960) }
        let model = fixture.model
        model.editRenders.makeEngine = {
            started.increment()
            if started.value == 1 {
                _ = release.wait(timeout: .now() + 10)
                return slow
            }
            return fast
        }
        try await fixture.open(count: 3)
        let loupe = fixture.showModules().content.library.loupe
        model.showLibrary(.loupe)
        try await fixture.eventually { started.value == 1 && loupe.showsPreview }
        #expect(loupe.showsUneditedPreview && !loupe.showsRawPreview)
        model.select(fixture.photos[1])
        try await fixture.eventually { loupe.showsRawPreview }
        release.signal()
        try await fixture.settle()
        #expect(slow.stills.isEmpty)
        #expect(fast.stills.map(\.source) == [fixture.photos[1]])
        #expect(loupe.accessibilityLabel() == fixture.photos[1].lastPathComponent)
        model.select(fixture.photos[2])
        model.showLibrary(.grid)
        try await fixture.eventually { loupe.image == nil }
        try await Task.sleep(for: .milliseconds(100))
        #expect(!loupe.showsRawPreview && fast.stills.count == 1)
    }

    @Test func `a RAW revisited after undo cannot reuse the adjusted fit render`() async throws {
        let fixture = settledRAWFixture()
        defer { fixture.cleanUp() }
        let worker = StubEngine()
        let model = fixture.model
        model.editRenders.makeEngine = { worker }
        try await fixture.open(count: 1)
        let loupe = fixture.showModules().content.library.loupe
        let url = try #require(fixture.photos.first)
        model.setValue(.exposure, 1)
        model.saveNow()
        await model.saves.wait(for: url)
        model.showLibrary(.loupe)
        try await fixture.eventually { loupe.showsRawPreview }
        #expect(worker.stills.last?.recipe[.exposure] == 1)
        let adjusted = try #require(loupe.image)
        model.showModule(.develop)
        try await fixture.eventually { loupe.image == nil && model.info?.url == url && !model.isLoading }
        model.undo()
        #expect(model.recipe[.exposure] == 0)
        model.saveNow()
        await model.saves.wait(for: url)
        model.showLibrary(.loupe)
        try await fixture.eventually { loupe.showsRawPreview }
        #expect(worker.stills.last?.recipe[.exposure] == 0)
        #expect(loupe.image !== adjusted)
    }

    @Test func `RAW preview identity includes revision recipe file and version`() throws {
        var item = LibraryItem(url: URL(fileURLWithPath: "/photo.ARW"))
        let source = try #require(PhotoPreviews.RawSource(item))
        var recipe = EditRecipe()
        let digest = try #require(EditDigest(rendering: recipe))
        let key = PhotoPreviews.RawKey(source: source, recipe: digest, edge: 2048)
        #expect(key != PhotoPreviews.RawKey(source: source, recipe: digest, edge: 1024))
        recipe[.exposure] = 1
        let edited = try #require(EditDigest(rendering: recipe))
        #expect(key != PhotoPreviews.RawKey(source: source, recipe: edited, edge: 2048))
        recipe = EditRecipe()
        recipe.processVersion -= 1
        let older = try #require(EditDigest(rendering: recipe))
        #expect(key != PhotoPreviews.RawKey(source: source, recipe: older, edge: 2048))
        item.version = UUID()
        #expect(PhotoPreviews.RawSource(item) != source)
        item.version = nil
        item.sidecarModified = Date()
        #expect(PhotoPreviews.RawSource(item) != source)
        item.sidecarModified = nil
        item.size = 1
        #expect(PhotoPreviews.RawSource(item) != source)
        item.isLocal = false
        #expect(PhotoPreviews.RawSource(item) == nil)
    }

    @Test func `fit replaces a full image and a hidden loupe drops its pixels`() async throws {
        let fixture = ModuleFixture()
        defer { fixture.cleanUp() }
        fixture.engine.decodedThumbnail = { _, edge in ModuleFixture.image(edge > 2048 ? 2400 : 960) }
        try await fixture.open(count: 1)
        let loupe = fixture.showModules().content.library.loupe
        let model = fixture.model
        model.showLibrary(.loupe)
        try await fixture.eventually { loupe.showsPreview }
        model.setLoupeZoom(.actual)
        try await fixture.eventually { loupe.showsFullPhoto && loupe.image?.width == 2400 }
        model.setLoupeZoom(.fit)
        try await fixture.eventually { !loupe.showsFullPhoto && loupe.image?.width == 960 }
        model.setLoupeZoom(.actual)
        try await fixture.eventually { loupe.showsFullPhoto }
        model.showLibrary(.grid)
        try await fixture.eventually { !loupe.showsFullPhoto && loupe.image == nil }
        model.showLibrary(.loupe)
        try await fixture.eventually { loupe.image != nil }
    }

    @Test func `the Z key and a click zoom the loupe to 1:1 from the photo itself and fit it again`() async throws {
        let fixture = ModuleFixture()
        defer { fixture.cleanUp() }
        fixture.engine.decodedThumbnail = { _, size in Self.photo(size) }
        try await fixture.open(count: 5)
        let modules = fixture.showModules()
        let model = fixture.model
        let loupe = modules.content.library.loupe
        model.showLibrary(.loupe)
        try await fixture.settle()
        loupe.layoutSubtreeIfNeeded()
        try await fixture.eventually { loupe.showsPreview }
        #expect(loupe.accessibilityLabel() == fixture.photos[0].lastPathComponent, "the photo's name is shown")
        let fitted = loupe.photoFrame
        let scale = loupe.window?.backingScaleFactor ?? 2
        #expect(model.libraryViews.loupeZoom == .fit && fitted.width > 0 && fitted.height > 0)
        #expect(abs(fitted.width / fitted.height - 1.5) < 0.01, "the photo keeps its shape")

        let toolbar = modules.content.library.toolbar
        toolbar.layoutSubtreeIfNeeded()
        let fit = try #require(toolbar.subviews.first { $0.accessibilityIdentifier() == "library.toolbar.fit" })
        let control = try #require(fit as? ToolbarButton)
        let actual = try #require(toolbar.subviews.first { $0.accessibilityIdentifier() == "library.toolbar.actual" })
        #expect(control.frame.width >= control.titleWidth + 14)
        #expect(actual.frame.minX - control.frame.maxX == 2)
        control.updateTrackingAreas()
        control.updateTrackingAreas()
        #expect(control.trackingAreas.filter { $0.owner as? ToolbarButton === control }.count == 1)
        let pointer = try #require(NSEvent.enterExitEvent(
            with: .mouseEntered,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            trackingNumber: 0,
            userData: nil,
        ))
        control.mouseEntered(with: pointer)
        #expect(control.hovered && control.isOn)
        control.mouseExited(with: pointer)
        #expect(!control.hovered && control.isOn)
        control.isEnabled = false
        control.mouseEntered(with: pointer)
        #expect(!control.hovered && !control.accessibilityPerformPress())
        control.isEnabled = true
        let middle = toolbar.convert(CGPoint(x: fit.frame.midX, y: fit.frame.midY), to: toolbar.superview)
        #expect(toolbar.hitTest(middle) === fit, "the grid's buttons, hidden in the loupe, take no clicks")

        #expect(model.canPerform(.toggleZoom) && model.perform(.toggleZoom))
        #expect(model.libraryViews.loupeZoom == .actual)
        try await fixture.eventually { loupe.showsFullPhoto }
        #expect(loupe.showsFullPhoto, "1:1 decodes the photo itself")
        #expect(loupe.image?.width == 1200)
        #expect(abs(loupe.photoFrame.width - 1200 / scale) < 0.5, "one of the photo's pixels to one of the screen's")

        try click(loupe, at: CGPoint(x: loupe.bounds.midX, y: loupe.bounds.midY))
        #expect(model.libraryViews.loupeZoom == .fit, "a click fits it again")
        #expect(loupe.photoFrame == fitted)
        try click(loupe, at: CGPoint(x: fitted.minX + fitted.width / 4, y: fitted.midY))
        #expect(model.libraryViews.loupeZoom == .actual, "a click zooms where it lands")
        #expect(abs(loupe.focus.x - 0.25) < 0.02 && abs(loupe.focus.y - 0.5) < 0.02)
        try await fixture.settle()
        #expect(abs(loupe.photoFrame.width - 1200 / scale) < 0.5)

        model.perform(.nextPhoto)
        try await fixture.eventually { loupe.accessibilityLabel() == fixture.photos[1].lastPathComponent }
        #expect(model.libraryViews.loupeZoom == .actual, "the next photo is shown at the same zoom")
        model.showLibrary(.grid)
        #expect(!model.canPerform(.toggleZoom) && !model.perform(.toggleZoom), "Space and Z go on to the grid")
        model.showModule(.develop)
        #expect(model.perform(.toggleZoom) && model.libraryViews.loupeZoom == .actual, "Develop's Z zooms its canvas")
    }

    @Test func `pinch continues below fit after keyboard zoom out`() {
        let view = CGRect(x: 0, y: 0, width: 800, height: 600)
        let pixels = CGSize(width: 3200, height: 2400)
        func shrink(_ width: CGFloat, factor: CGFloat) -> LoupeZoom? {
            let frame = view.insetBy(dx: (800 - width) / 2, dy: (600 - width * 0.75) / 2)
            return LoupeGesture.zoom(
                frame: frame, bounds: view, fitArea: view, pixels: pixels, backing: 2,
                factor: factor, at: CGPoint(x: 400, y: 300), knownSize: true,
            )?.zoom
        }
        #expect(shrink(400, factor: 0.75) == .scale(0.1875))
        #expect(shrink(400, factor: 0.2) == .scale(0.125))
        #expect(shrink(200, factor: 0.9) == nil)
        #expect(shrink(900, factor: 0.8) == .fit)
    }

    @Test func `pan uses the viewport origin and ignores invalid scroll events`() {
        let view = CGRect(x: 60, y: 40, width: 400, height: 300)
        let frame = view.insetBy(dx: -200, dy: -150)
        let result = LoupeGesture.pan(frame: frame, bounds: view, by: CGPoint(x: 80, y: -60))
        #expect(result == CGPoint(x: 0.4, y: 0.6))
        #expect(LoupeGesture.pan(frame: frame, bounds: view, by: CGPoint(x: CGFloat.nan, y: 0)) == nil)
    }

    private final class TrackpadEvent: NSEvent {
        var point = CGPoint.zero
        override var locationInWindow: CGPoint {
            point
        }

        override var magnification: CGFloat {
            1
        }

        override var hasPreciseScrollingDeltas: Bool {
            true
        }

        override var scrollingDeltaX: CGFloat {
            20
        }

        override var scrollingDeltaY: CGFloat {
            -15
        }
    }

    @Test func `the mounted Develop canvas releases gestures to Library and takes them back`() async throws {
        let fixture = ModuleFixture()
        defer { fixture.cleanUp() }
        fixture.engine.decodedThumbnail = { _, size in Self.photo(size) }
        try await fixture.open(count: 1)
        let model = fixture.model
        model.showModule(.develop)
        let modules = fixture.showModules()
        let host = NSHostingView(rootView: CanvasArea(onOpen: {}).environment(model).environment(ThemeSettings()))
        let develop = modules.content.developView
        host.frame = develop.bounds
        develop.addSubview(host)
        host.layoutSubtreeIfNeeded()
        func canvas(in view: NSView) -> CanvasMetalView? {
            if let metal = view as? CanvasMetalView {
                return metal
            }
            for child in view.subviews {
                if let match = canvas(in: child) {
                    return match
                }
            }
            return nil
        }
        try await fixture.eventually { canvas(in: host)?.coveredEventMonitor != nil }
        let metal = try #require(canvas(in: host))
        let loupe = modules.content.library.loupe
        model.showLibrary(.loupe)
        try await fixture.eventually { loupe.showsPreview && metal.coveredEventMonitor == nil }
        loupe.layoutSubtreeIfNeeded()
        let fit = loupe.photoFrame
        let event = TrackpadEvent()
        event.point = loupe.convert(CGPoint(x: fit.midX, y: fit.midY), to: nil)
        let root = modules.content.view
        let parent = try #require(root.superview)
        let hit = try #require(root.hitTest(parent.convert(event.point, from: nil)))
        #expect(hit === loupe || hit.isDescendant(of: loupe))
        hit.magnify(with: event)
        let enlarged = loupe.photoFrame
        #expect(enlarged.width > fit.width)
        let center = event.point
        for frame in [loupe.judgingBar.frame, loupe.autoAdvance.frame] {
            event.point = loupe.convert(CGPoint(x: frame.midX, y: frame.midY), to: nil)
            loupe.scrollWheel(with: event)
            #expect(loupe.photoFrame == enlarged)
            loupe.magnify(with: event)
            #expect(loupe.photoFrame == enlarged)
            loupe.smartMagnify(with: event)
            #expect(loupe.photoFrame == enlarged)
        }
        event.point = center
        hit.scrollWheel(with: event)
        #expect(loupe.photoFrame.minX > enlarged.minX)
        #expect(loupe.photoFrame.minY < enlarged.minY)
        hit.smartMagnify(with: event)
        #expect(model.libraryViews.loupeZoom == .fit)
        model.showModule(.develop)
        try await fixture.eventually { metal.coveredEventMonitor != nil }
    }

    @Test func `pinch and pan`() async throws {
        let fixture = ModuleFixture()
        defer { fixture.cleanUp() }
        fixture.engine.decodedThumbnail = { _, size in Self.photo(size) }
        try await fixture.open(count: 1)
        let modules = fixture.showModules()
        let loupe = modules.content.library.loupe
        let model = fixture.model
        model.showLibrary(.loupe)
        try await fixture.eventually { loupe.showsPreview }
        loupe.layoutSubtreeIfNeeded()
        let fit = loupe.photoFrame
        let point = CGPoint(x: fit.midX + 52, y: fit.midY - 36)
        func anchor(_ rect: CGRect) -> CGPoint {
            CGPoint(x: (point.x - rect.minX) / rect.width, y: (point.y - rect.minY) / rect.height)
        }
        loupe.magnify(by: 1.001, at: point)
        #expect(abs(loupe.photoFrame.midY - fit.midY) < 0.01)
        loupe.magnify(by: 2 / 1.001, at: point)
        try await fixture.eventually { loupe.showsFullPhoto }
        let enlarged = loupe.photoFrame
        #expect(abs(enlarged.width - fit.width * 2) < 0.01)
        #expect(abs(anchor(enlarged).x - anchor(fit).x) < 0.0001)
        #expect(abs(anchor(enlarged).y - anchor(fit).y) < 0.0001)
        let toolbar = modules.content.library.toolbar
        let percent = try #require(toolbar.subviews
            .first { $0.accessibilityIdentifier() == "library.toolbar.zoomPercent" } as? NSTextField)
        try await fixture.eventually { !percent.isHidden }
        #expect(percent.stringValue == model.libraryViews.loupeZoom.title)
        loupe.pan(by: CGPoint(x: 20, y: -30))
        #expect(abs(loupe.photoFrame.minX - enlarged.minX - 20) < 0.01)
        #expect(abs(loupe.photoFrame.minY - enlarged.minY + 30) < 0.01)
        loupe.pan(by: CGPoint(x: 100_000, y: 100_000))
        #expect(abs(loupe.photoFrame.minX) < 0.01 && abs(loupe.photoFrame.minY) < 0.01)
        loupe.pan(by: CGPoint(x: -2, y: -3))
        #expect(abs(loupe.photoFrame.minX + 2) < 0.01 && abs(loupe.photoFrame.minY + 3) < 0.01)
        loupe.magnify(by: 0.1, at: point)
        #expect(model.libraryViews.loupeZoom == .fit && loupe.photoFrame == fit)
        loupe.magnify(by: 1.6, at: point)
        #expect(model.perform(.toggleZoom) && model.libraryViews.loupeZoom == .fit)
        try await fixture.settle()
        #expect(percent.isHidden)

        // Only the location is read by the smart magnification responder.
        let tap = try #require(NSEvent.mouseEvent(
            with: .leftMouseUp, location: loupe.convert(point, to: nil), modifierFlags: [], timestamp: 0,
            windowNumber: loupe.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 0,
        ))
        loupe.smartMagnify(with: tap)
        #expect(model.libraryViews.loupeZoom == .actual)
        let actualWidth = loupe.photoFrame.width
        loupe.magnify(by: 0.9, at: point)
        #expect(loupe.photoFrame.width <= actualWidth)
        loupe.smartMagnify(with: tap)
        #expect(model.libraryViews.loupeZoom == .fit)
    }

    @Test func `a photo read from its header has its size upright, turned by its EXIF orientation`() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "loupe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for (orientation, width, height) in [(1, 120, 80), (3, 120, 80), (6, 80, 120), (8, 80, 120)] {
            let url = folder.appending(path: "\(orientation).jpg")
            try Self.writeJPEG(url, width: 120, height: 80, orientation: orientation)
            let details = try #require(PhotoDetails(reading: url))
            #expect(details.width == width && details.height == height, "orientation \(orientation)")
        }
    }

    @Test func `a portrait photo turned by its EXIF orientation keeps its shape in the loupe, fitted and at 1:1`(
    ) async throws {
        let fixture = ModuleFixture()
        defer { fixture.cleanUp() }
        fixture.engine.decodedThumbnail = { _, size in Self.portrait(min(size, 1200)) }
        _ = try await open(fixture, width: 1200, height: 800, orientation: 6)
        let modules = fixture.showModules()
        let model = fixture.model
        let loupe = modules.content.library.loupe
        model.showLibrary(.loupe)
        try await fixture.settle()
        loupe.layoutSubtreeIfNeeded()
        try await fixture.eventually { loupe.showsPreview && loupe.pixelSize != nil }
        #expect(loupe.pixelSize == CGSize(width: 800, height: 1200), "its size from its header, upright")
        let fitted = loupe.photoFrame
        #expect(abs(fitted.width / fitted.height - 2.0 / 3) < 0.01, "fitted, it keeps its shape: \(fitted.size)")

        #expect(model.perform(.toggleZoom))
        try await fixture.eventually { loupe.showsFullPhoto }
        let scale = loupe.window?.backingScaleFactor ?? 2
        let actual = loupe.photoFrame.size
        #expect(
            abs(actual.width - 800 / scale) < 0.5 && abs(actual.height - 1200 / scale) < 0.5,
            "at 1:1, one of its pixels to one of the screen's, upright: \(actual)",
        )
    }

    @Test func `a photo is laid out at its size, or in the shape of an image an edit crops or turns, at its long edge`(
    ) throws {
        let photo = CGSize(width: 1200, height: 800)
        func laidOut(_ width: Int, _ height: Int) throws -> CGSize? {
            let image = try #require(Self.blank(width: width, height: height))
            return LibraryLoupeView.laidOut(photo, image: image)
        }
        #expect(try laidOut(300, 200) == photo, "an image of its shape")
        #expect(try laidOut(1203, 800) == photo, "within a hundredth of it")
        #expect(try laidOut(200, 300) == CGSize(width: 800, height: 1200), "a quarter turn")
        #expect(try laidOut(500, 500) == CGSize(width: 1200, height: 1200), "a square crop")
        #expect(try laidOut(400, 100) == CGSize(width: 1200, height: 300), "a panoramic crop")
        let image = try #require(Self.blank(width: 200, height: 300))
        #expect(LibraryLoupeView.laidOut(nil, image: image) == CGSize(width: 200, height: 300), "the image's own size")
        #expect(LibraryLoupeView.laidOut(photo, image: nil) == photo, "the photo's, with no image yet")
    }

    @Test func `an image of another shape, as an edit's crop or turn makes it, keeps its own shape in the loupe`(
    ) async throws {
        let fixture = ModuleFixture()
        defer { fixture.cleanUp() }
        fixture.engine.decodedThumbnail = { _, size in Self.blank(width: min(size, 800), height: min(size, 800)) }
        _ = try await open(fixture, width: 1200, height: 800, orientation: 1)
        let modules = fixture.showModules()
        let loupe = modules.content.library.loupe
        fixture.model.showLibrary(.loupe)
        try await fixture.settle()
        loupe.layoutSubtreeIfNeeded()
        try await fixture.eventually { loupe.showsPreview && loupe.pixelSize != nil }
        #expect(loupe.pixelSize == CGSize(width: 1200, height: 800), "its size from its header")
        let fitted = loupe.photoFrame
        #expect(abs(fitted.width / fitted.height - 1) < 0.01, "fitted, it keeps the image's shape: \(fitted.size)")
    }

    @Test func `the caption shows the date and settings in whole fields, as many as its width does, never part of one`(
    ) throws {
        var details = PhotoDetails()
        details.captured = Date(timeIntervalSinceReferenceDate: 542_652_000)
        details.shutter = 1.0 / 50
        details.aperture = 4
        details.iso = 400
        details.focal = 32
        let fields = ["1/50 s", "ƒ/4", "ISO 400", "32 mm"]
        let steps = [""] + (0 ... fields.count).map { count in
            [details.date, fields.prefix(count).joined(separator: "  ")].filter { !$0.isEmpty }
                .joined(separator: "  ·  ")
        }
        func width(_ text: String) -> CGFloat {
            let label = NSTextField(labelWithString: text)
            label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            return label.intrinsicContentSize.width
        }
        var shown: Set<String> = []
        for room in stride(from: CGFloat(0), through: 420, by: 3) {
            let caption = LibraryLoupeView.caption(details, width: room)
            let step = try #require(steps.firstIndex(of: caption), "\(room): “\(caption)” is whole fields")
            #expect(caption.isEmpty || width(caption) <= room, "\(room): the caption shows all of “\(caption)”")
            #expect(step == steps.count - 1 || width(steps[step + 1]) > room, "\(room): and a field more doesn't fit")
            shown.insert(caption)
        }
        #expect(shown == Set(steps), "from nothing to the whole caption")
    }
}
