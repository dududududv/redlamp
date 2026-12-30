#if DEBUG || REDLAMP_PROFILING
    import AppKit
    import ImageIO
    import RedlampDesign
    import RedlampEngineAPI
    @_spi(Harness) import RedlampUI
    import UniformTypeIdentifiers

    /// A photo's shape in the Library's loupe, Compare and Survey (#481), on a scratch folder of three JPEGs stored
    /// 1500 by 1000 pixels: one turned upright to portrait by its EXIF orientation, whose size each view reads from its
    /// header, as for a folder the library hasn't indexed yet; then one turned a quarter and one cropped square in
    /// Develop, shown from the library's renders of their edits.
    enum PhotoShapeScenarios {
        static let all: [Scenario] = [shapes, canvasWalk, singleDisplayWalk]

        /// The photos in the order they were taken, each with the EXIF orientation it's written with.
        private static let photos = [("Portrait.jpg", 6), ("Turned.jpg", 1), ("Square.jpg", 1)]
        /// Their size in pixels as stored, and turned upright.
        private static let stored = CGSize(width: 1500, height: 1000)
        private static let upright = CGSize(width: 1000, height: 1500)

        /// How a view should draw a photo: at `aspect`, width over height, from the library's render of its edit
        /// when `edited`, with `pixels` as the photo's own size.
        private struct Expected: Sendable, CustomStringConvertible {
            var aspect: Double
            var edited = false
            var pixels: CGSize

            var description: String {
                String(format: "%.3f", aspect) + (edited ? " from its edit" : "")
                    + ", the photo \(Int(pixels.width)) × \(Int(pixels.height))"
            }
        }

        static let shapes = Scenario(
            "library.photo-shapes",
            "A photo turned to portrait by its EXIF orientation, and edits turned a quarter and cropped square, keep "
                + "their shapes in the loupe, fitted and at 1:1, in Compare and in Survey",
            claims: [.feature("library.loupe"), .action(.loupeView), .action(.compareView), .action(.surveyView)],
        ) { app in
            let scratch = try SourcesScratch(app, photos: [])
            defer { app.removeScratch(scratch) }
            for (index, (name, orientation)) in photos.enumerated() {
                try jpeg(orientation: orientation, taken: "2026:10:2\(index + 1) 10:00:00")
                    .write(to: scratch.photo(name))
            }
            try scratch.index(app)
            let folder = scratch.folder
            try app.main { _ in LibraryPhotoFrames.readsHeaders = true }
            defer { try? app.main { _ in LibraryPhotoFrames.readsHeaders = false } }
            try checkViews(app, app.main { $0.items.map(\.url.lastPathComponent) }, [
                "Portrait.jpg": Expected(aspect: 2.0 / 3, pixels: upright),
                "Turned.jpg": Expected(aspect: 1.5, pixels: stored),
                "Square.jpg": Expected(aspect: 1.5, pixels: stored),
            ], zooming: "Portrait.jpg")
            try app.main { _ in LibraryPhotoFrames.readsHeaders = false }

            // A quarter turn and a square crop, each as a person makes them in Develop.
            try selectAlone(app, "Turned.jpg")
            try app.press(.editTool)
            try app.wait("D: Develop on Turned.jpg") { model in
                model.module == .develop && model.selection?.lastPathComponent == "Turned.jpg"
            }
            try app.settle()
            try app.choose(.rotateLeft)
            try app.wait("Turned.jpg turned a quarter") { model in
                model.recipe.orientation != .identity && model.history.last?.title == String(localized: "Rotate Left")
            }
            try app.open("Square.jpg")
            try app.press(.cropTool)
            try app.wait("R: the Crop tool") { $0.activeTool == .crop }
            // The Aspect menu is SwiftUI's, which takes no click while the app isn't active.
            try app.main { $0.setCropAspect(.square) }
            try app.wait("Square.jpg cropped square") { model in
                abs(model.pixelAspect(of: model.recipe.crop) - 1) < 0.01
            }
            try app.press(.editTool)
            try app.wait("D: the Edit tool") { $0.activeTool == .edit }

            try app.press(.gridView)
            try app.wait("G: the folder's grid") { model in model.module == .library && model.folder == folder }
            try checkViews(app, app.main { $0.items.map(\.url.lastPathComponent) }, [
                "Portrait.jpg": Expected(aspect: 2.0 / 3, pixels: upright),
                "Turned.jpg": Expected(aspect: 2.0 / 3, edited: true, pixels: stored),
                "Square.jpg": Expected(aspect: 1, edited: true, pixels: stored),
            ])
            app.covered(.feature("library.loupe"), via: .key)
        }

        /// Shows each photo in the loupe, then the first beside each of the others in Compare, then all of them in
        /// Survey, in the grid's `order`, and checks each is drawn as `expected` says; `zooming` is also checked at 1:1
        /// in the loupe.
        private static func checkViews(
            _ app: RunningApp, _ order: [String], _ expected: [String: Expected], zooming: String? = nil,
        ) throws {
            func check(_ identifier: String, _ name: String) throws {
                guard let shape = expected[name] else { throw ScenarioFailure("No shape is expected for \(name)") }
                try expectShape(app, identifier, name, shape)
            }

            try selectAlone(app, order[0])
            try app.press(.loupeView)
            try app.wait("E: the loupe") { $0.libraryView == .loupe }
            for (index, name) in order.enumerated() {
                if index > 0 {
                    try app.press(.nextPhoto)
                }
                try app.wait("the loupe on \(name)") { $0.selection?.lastPathComponent == name }
                try check("library.loupe", name)
                if name == zooming, let shape = expected[name] {
                    try expectActualSize(app, name, shape.pixels)
                }
            }

            try app.press(.gridView)
            try app.wait("G: the grid") { $0.libraryView == .grid }
            try selectAlone(app, order[0])
            try app.press(.compareView)
            for (index, name) in order.enumerated().dropFirst() {
                if index > 1 {
                    try app.press(.nextPhoto)
                }
                try app.wait("Compare: \(order[0]) beside \(name)") { model in
                    [model.libraryCompare.select, model.libraryCompare.candidate]
                        .map { $0?.url.lastPathComponent ?? "-" }
                        == [order[0], name]
                }
                if index == 1 {
                    try check("library.compare.select", order[0])
                }
                try check("library.compare.candidate", name)
            }

            try app.press(.gridView)
            try app.wait("G: the grid") { $0.libraryView == .grid }
            try selectAlone(app, order[0])
            for _ in order.dropFirst() {
                try app.press(KeyCombo(.right, shift: true))
            }
            try app.wait("every photo selected") { Set($0.selectedPhotos.map(\.lastPathComponent)) == Set(order) }
            try app.press(.surveyView)
            try app.wait("N: Survey of every photo") { model in
                model.libraryView == .survey && Set(model.surveyPhotos.map(\.url.lastPathComponent)) == Set(order)
            }
            for name in order {
                try check("survey.\(name)", name)
            }
            try app.press(KeyCombo(.escape))
            try app.wait("Esc: the grid") { $0.libraryView == .grid }
        }

        /// Clicks `name`'s cell in the grid, and waits until it alone is selected.
        private static func selectAlone(_ app: RunningApp, _ name: String) throws {
            try app.wait("\(name)'s cell in the grid") { _ in
                Views.editorWindow.flatMap { Views.find("grid.\(name)", in: $0) } != nil
            }
            try app.click(.identifier("grid.\(name)"))
            try app.wait("\(name) alone selected") { $0.selectedPhotos.map(\.lastPathComponent) == [name] }
        }

        @MainActor private static func shown(_ identifier: String) -> LibraryPhotoFrames.Shown? {
            Views.editorWindow.flatMap { LibraryPhotoFrames.shown(identifier, in: $0) }
        }

        /// Whether `shown` is drawn as `expected`, its image the same shape: within a fiftieth, where the views tell
        /// shapes apart by a hundredth (`LibraryLoupeView.laidOut`) and a thumbnail's rounding takes some of it.
        private static func matches(_ shown: LibraryPhotoFrames.Shown, _ expected: Expected) -> Bool {
            guard let image = shown.image, image.width > 0, image.height > 0, shown.frame.width > 0,
                  shown.frame.height > 0, shown.pixelSize == expected.pixels, shown.showsEdit == expected.edited
            else { return false }
            return abs(shown.frame.width / shown.frame.height / expected.aspect - 1) < 0.02
                && abs(image.width / image.height / expected.aspect - 1) < 0.02
        }

        /// Waits until the view carrying `identifier` draws `name` as `expected`.
        private static func expectShape(
            _ app: RunningApp, _ identifier: String, _ name: String, _ expected: Expected,
        ) throws {
            do {
                try app.wait("\(name) drawn at its shape by \(identifier)", timeout: expected.edited ? 60 : 30) { _ in
                    shown(identifier).map { matches($0, expected) } ?? false
                }
            } catch {
                let state = try app.main { _ in shown(identifier).map(String.init(describing:)) ?? "nothing" }
                throw ScenarioFailure("\(error): \(identifier) shows \(state), not \(expected)")
            }
        }

        /// Z: at 1:1, one of the photo's pixels to one of the screen's, upright; Z again fits it.
        private static func expectActualSize(_ app: RunningApp, _ name: String, _ pixels: CGSize) throws {
            try app.press(.toggleZoom)
            try app.wait("Z: 1:1") { $0.libraryViews.loupeZoom == .actual }
            do {
                try app.wait("\(name) itself at 1:1", timeout: 30) { _ in
                    guard let shown = shown("library.loupe"), shown.showsFullPhoto else { return false }
                    let scale = Views.editorWindow?.backingScaleFactor ?? 2
                    return abs(shown.frame.width - pixels.width / scale) < 0.5
                        && abs(shown.frame.height - pixels.height / scale) < 0.5
                }
            } catch {
                let state = try app.main { _ in shown("library.loupe").map(String.init(describing:)) ?? "nothing" }
                throw ScenarioFailure("\(error): the loupe shows \(state)")
            }
            try app.press(.toggleZoom)
            try app.wait("Z: fit") { $0.libraryViews.loupeZoom == .fit }
        }

        /// A JPEG `stored` pixels, with a pale band along its stored top edge so a turn shows, turned by its EXIF
        /// `orientation` and taken at `taken`.
        private static func jpeg(orientation: Int, taken: String) throws -> Data {
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(
                      data: nil, width: Int(stored.width), height: Int(stored.height), bitsPerComponent: 8,
                      bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue,
                  )
            else { throw ScenarioFailure("No bitmap context") }
            context.setFillColor(red: 0.35, green: 0.3, blue: 0.25, alpha: 1)
            context.fill(CGRect(origin: .zero, size: stored))
            context.setFillColor(red: 0.85, green: 0.85, blue: 0.8, alpha: 1)
            context.fill(CGRect(x: 0, y: stored.height * 0.8, width: stored.width, height: stored.height * 0.2))
            let data = NSMutableData()
            guard let image = context.makeImage(),
                  let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
            else { throw ScenarioFailure("No JPEG encoder") }
            let properties: [CFString: Any] = [
                kCGImagePropertyOrientation: orientation,
                kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: taken],
            ]
            CGImageDestinationAddImage(destination, image, properties as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { throw ScenarioFailure("The JPEG wasn't written") }
            return data as Data
        }
    }

    private extension PhotoShapeScenarios {
        static let canvasWalk = Scenario(
            "diagnostics.canvas-walk", "Walk 101 photos on two displays in a narrow window, with trackpad gestures",
            tiers: [], claims: [],
        ) { app in
            try walk(app, single: false)
        }

        static let singleDisplayWalk = Scenario(
            "diagnostics.canvas-single-display", "Check 101 frames, colors, readout and window motion on one display",
            tiers: [], claims: [],
        ) { app in
            try walk(app, single: true)
        }

        static func walk(_ app: RunningApp, single: Bool) throws {
            guard let root = ProcessInfo.processInfo.environment["REDLAMP_CANVAS_FIXTURES"] else {
                throw ScenarioSkip("Set REDLAMP_CANVAS_FIXTURES to a folder of 101 JPEG/ARW files")
            }
            let files = try FileManager.default.contentsOfDirectory(
                at: URL(fileURLWithPath: root), includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles],
            ).filter { file in
                let attrs = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                return attrs.isRegularFile == true && attrs.isSymbolicLink == false &&
                    ["jpg", "jpeg", "arw"].contains(file.pathExtension.lowercased())
            }
            try app.expect(files.count == 101, "Expected 101 photos, got \(files.count)")
            let scratch = try SourcesScratch(app, photos: [])
            defer { app.removeScratch(scratch) }
            for file in files {
                try FileManager.default.copyItem(at: file, to: scratch.photo(file.lastPathComponent))
            }
            let initial = try app.main { _ in Views.editorWindow?.frame }
            defer {
                if let initial {
                    try? app.main { _ in Views.editorWindow?.setFrame(initial, display: true) }
                }
            }
            try moveWindow(app, to: 0)
            let references = try files.map { try reference(scratch.photo($0.lastPathComponent)) }
            try scratch.index(app)
            try app.wait("101 indexed photos", timeout: 60) { $0.items.count == 101 }
            let first = try app.main { $0.items.prefix(3).map(\.url.lastPathComponent) }
            try selectAlone(app, first[0])
            try shot(app, "grid")
            try inspectViews(
                app,
                first,
                rawCount: files.filter { $0.pathExtension.lowercased() == "arw" }.count,
            )
            // A burst can bring nonadjacent filenames together. The arrow keys follow visible cells.
            if try app.main({ ($0.gridStacks.list?.stacksShown.closed ?? 0) > 0 }) {
                try app.choose(.openAllStacks)
                try app.wait("all burst frames visible") { $0.gridStacks.list?.count == files.count }
            }
            let order = try app.main { model in
                guard let list = model.gridStacks.list else { return model.items.map(\.url.lastPathComponent) }
                return list.compactMap { model.library.url(ofPhoto: $0)?.lastPathComponent }
            }
            try app.expect(
                order.count == files.count && Set(order) == Set(files.map(\.lastPathComponent)),
                "Grid lost photos",
            )
            try selectAlone(app, order[0])
            try app.press(.loupeView)
            try app.wait("loupe") { $0.libraryView == .loupe }
            for (index, name) in order.enumerated() {
                if index > 0 {
                    try app.press(.nextPhoto)
                }
                try waitForPhoto(app, name)
                try verifyContents(app, name, references)
                if index.isMultiple(of: 10) || name.lowercased().hasSuffix(".arw") {
                    try exerciseLoupe(app, name, index, single: single)
                    if index.isMultiple(of: 20) || name.lowercased().hasSuffix(".arw") {
                        try exerciseEditor(app, name, index, single: single)
                    }
                    app.step("Checked \(index) transitions, \(name)")
                }
            }
            // Change selection again before the outstanding decode finishes.
            for _ in 0 ..< 10 {
                try app.press(.previousPhoto)
            }
            try waitForPhoto(app, order[90])
            try verifyContents(app, order[90], references)
            for _ in 0 ..< 10 {
                try app.press(.nextPhoto)
            }
            try waitForPhoto(app, order[100])
            try verifyContents(app, order[100], references)
        }

        /// Read the input independently of the Library cache. Compare small luminance maps rather
        /// than file names alone: a stale texture can arrive after the caption has already changed.
        private struct Reference {
            let name: String
            let pixels: [UInt8]
        }

        private static func sample(_ image: CGImage?) throws -> [UInt8] {
            let side = 24
            guard let image, let context = CGContext(
                data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue,
            ), let data = context.data else { throw ScenarioFailure("Cannot sample the image") }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: side * side))
        }

        private static func reference(_ url: URL) throws -> Reference {
            // A JPEG's EXIF thumbnail may predate a crop or other edits baked into the file.
            let sourceKey = url.pathExtension.lowercased() == "arw"
                ? kCGImageSourceCreateThumbnailFromImageIfAbsent : kCGImageSourceCreateThumbnailFromImageAlways
            let options: [CFString: Any] = [
                sourceKey: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 512,
            ]
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
                throw ScenarioFailure("Cannot read \(url.lastPathComponent)")
            }
            let pixels = try sample(CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary))
            return Reference(name: url.lastPathComponent, pixels: pixels)
        }

        private static func verifyContents(_ app: RunningApp, _ name: String, _ references: [Reference]) throws {
            let image = try app.main { _ in shown("library.loupe")?.contents }
            let pixels = try sample(image)
            var closest = ""
            var best = Int.max
            for reference in references {
                var difference = 0
                for i in pixels.indices {
                    difference += abs(Int(pixels[i]) - Int(reference.pixels[i]))
                }
                if difference < best {
                    best = difference
                    closest = reference.name
                }
            }
            if name != closest {
                try shot(app, "unexpected-preview")
            }
            try app.expect(name == closest, "The loupe for \(name) most resembles \(closest)")
        }

        static func inspectViews(_ app: RunningApp, _ names: [String], rawCount: Int) throws {
            try app.clickButton("library.filter.attribute")
            try app.wait("attribute filters open") { $0.libraryFilters?.filter.sections.contains(.attribute) == true }
            try shot(app, "filters")
            try app.clickButton("library.filter.kind.raw")
            try app.wait("RAW filter narrows the grid", timeout: 20) { $0.items.count == rawCount }
            try app.clickButton("library.filter.kind.raw")
            try app.wait("all photos after clearing RAW filter") { $0.items.count == 101 }
            try app.press(.toggleFilterBar)
            // Clearing the filter keeps the active RAW in view, potentially far down the grid.
            try app.press(.firstPhoto)
            try selectAlone(app, names[0])
            try app.press(.compareView)
            for name in names.dropFirst() {
                if name != names[1] {
                    try app.press(.nextPhoto)
                }
                try app.wait("Compare \(names[0]) and \(name)") { _ in
                    let a = shown("library.compare.select")
                    let b = shown("library.compare.candidate")
                    return a?.filename == names[0] && a?.ready == true && b?.filename == name && b?.ready == true
                }
            }
            try shot(app, "compare")
            try zoomTile(app, "library.compare.candidate")
            try app.press(.gridView)
            try selectAlone(app, names[0])
            for _ in names.dropFirst() {
                try app.press(KeyCombo(.right, shift: true))
            }
            try app.press(.surveyView)
            try app.wait("Survey of three previews") { _ in
                names.allSatisfy { name in
                    let photo = shown("survey.\(name)")
                    return photo?.filename == name && photo?.ready == true
                }
            }
            try shot(app, "survey")
            try zoomTile(app, "survey.\(names[2])")
            try app.press(KeyCombo(.escape))
            try app.wait("back in grid") { $0.libraryView == .grid }
        }

        static func zoomTile(_ app: RunningApp, _ id: String) throws {
            let target = Target.identifier(id)
            let fit = try app.main { _ in shown(id)?.frame }
            try app.pinch(target, by: [0.35, 0.35, 0.35])
            try app.wait("full size in \(id)", timeout: 30) { _ in shown(id)?.showsFullPhoto == true }
            let before = try app.main { _ in shown(id)?.frame.origin }
            try pan(app, target)
            try app.wait("pan in \(id)") { _ in shown(id)?.frame.origin != before }
            try app.click(.identifier("library.toolbar.fit"))
            try app.wait("reset \(id)") { _ in shown(id)?.frame == fit }
        }

        static func waitForPhoto(_ app: RunningApp, _ name: String) throws {
            try app.wait("preview of \(name)", timeout: 30) { model in
                guard model.module == .library, model.libraryView == .loupe, model.selection?.lastPathComponent == name,
                      let frame = shown("library.loupe") else { return false }
                return frame.filename == name && frame.ready && frame.image != nil && !frame.frame.isEmpty
            }
            try app.main { _ in
                guard !NSApp.isActive, let responder = Views.editorWindow?.firstResponder,
                      ["LibraryModuleView", "LibraryLoupeView"].contains(String(describing: type(of: responder)))
                else {
                    throw ScenarioFailure(
                        "Loupe focus on \(name): \(String(describing: Views.editorWindow?.firstResponder)) active \(NSApp.isActive)",
                    )
                }
            }
        }

        static func moveWindow(_ app: RunningApp, to index: Int, offset: CGFloat = 0) throws {
            let screen = try app.main { _ -> String in
                guard let window = Views.editorWindow, NSScreen.screens.indices.contains(index) else {
                    throw ScenarioFailure("Need a window and two displays")
                }
                let screen = NSScreen.screens[index]
                let area = screen.visibleFrame
                window.setFrame(
                    CGRect(x: area.midX - 512 + offset, y: area.midY - 360, width: 1024, height: 720),
                    display: true,
                )
                return "Display \(index) \(screen.frame), \(window.frame.size), \(window.backingScaleFactor)x"
            }
            try app.wait("window on \(screen)") { _ in
                NSScreen.screens.indices.contains(index) && Views.editorWindow?.screen == NSScreen.screens[index]
            }
            app.step(screen)
        }

        static func shot(_ app: RunningApp, _ name: String) throws {
            app.pause(0.3)
            let url = app.runDirectory.appending(path: "\(name).png")
            let written = try app.main { _ in Views.editorWindow.map { Snapshot.capture($0, to: url) } ?? false }
            try app.expect(written, "Failed to capture \(name)")
        }

        static func pan(_ app: RunningApp, _ target: Target) throws {
            let frame = try app.frame(of: target)
            let point = CGPoint(x: frame.midX, y: frame.midY)
            try app.main { _ in
                guard let view = Views.editorWindow?.contentView?.superview?.hitTest(point),
                      let cg = CGEvent(
                          scrollWheelEvent2Source: nil,
                          units: .pixel,
                          wheelCount: 2,
                          wheel1: -55,
                          wheel2: 36,
                          wheel3: 0,
                      ),
                      let event = NSEvent(cgEvent: cg), event.hasPreciseScrollingDeltas else {
                    throw ScenarioFailure("No precise scrolling over \(target)")
                }
                view.scrollWheel(with: event)
            }
        }

        static func inspectReadout(_ app: RunningApp) throws {
            guard let host = app.host else { throw ScenarioFailure("Theme unavailable") }
            let original = try app.main { _ in host.theme.selection }
            defer { try? app.main { _ in host.theme.selection = original }}
            let summary = try app.main { $0.info?.exposureSummary }
            try app.expect(summary?.isEmpty == false, "First control photo needs exposure metadata")
            for appearance in [ThemeAppearance.dark, .light] {
                try app.main { _ in host.theme.selection.appearance = appearance }
                try app.waitForCanvas()
                try app.hover(.canvas, at: CGPoint(x: appearance == .dark ? 0.45 : 0.55, y: 0.5))
                try app
                    .wait("RGB sample and retained camera settings") {
                        $0.pixelReadout != nil && $0.info?.exposureSummary == summary
                    }
                try shot(app, "sample-" + appearance.rawValue)
                try app.main { $0.hoverReadout(at: nil) }
            }
        }

        /// Start above Fit and away from clamping edges. A zoom can succeed
        /// while the point of interest drifts towards the wrong screen.
        static func checkAnchor(_ app: RunningApp, target: Target, editor: Bool) throws {
            let unit = CGPoint(x: 0.58, y: 0.46)
            let size = try app.frame(of: target).size
            let point = CGPoint(x: unit.x * size.width, y: unit.y * size.height)
            func frame() throws -> CGRect {
                try app.main { model in
                    if editor {
                        return model.canvas.imageRect(in: model.canvas.viewSize)
                    }
                    guard let rect = shown("library.loupe")?.frame else { throw ScenarioFailure("Missing loupe") }
                    return rect
                }
            }
            let before = try frame()
            try app.pinch(target, by: [0.16, 0.14], at: unit)
            let after = try frame()
            let ratio = after.width / before.width
            let drift = hypot(
                after.minX + (point.x - before.minX) * ratio - point.x,
                after.minY + (point.y - before.minY) * ratio - point.y,
            )
            try app.expect(
                ratio > 1.1 && drift <= 1.5,
                "Off-center pinch \(target) drift \(drift) pt, \(before) → \(after) at \(point)",
            )
        }

        static func exerciseLoupe(_ app: RunningApp, _ name: String, _ index: Int, single: Bool) throws {
            let target = Target.identifier("library.loupe")
            if index == 0 {
                try shot(app, "loupe")
            }
            try app.pinch(target, by: [0.35, 0.35, 0.35])
            try app.wait("full photo after pinch \(name)", timeout: 30) { model in
                model.libraryViews.loupeZoom != .fit && shown("library.loupe")?.showsFullPhoto == true
            }
            if index % 20 == 10 {
                try moveWindow(app, to: single ? 0 : 1, offset: single ? 90 : 0)
            }
            try checkAnchor(app, target: target, editor: false)
            let before = try app.main { _ in shown("library.loupe")?.frame.origin }
            try pan(app, target)
            try app.wait("loupe pan") { _ in shown("library.loupe")?.frame.origin != before }
            try app.press(.toggleZoom)
            try app.wait("fit after loupe pan") { $0.libraryViews.loupeZoom == .fit }
            try waitForPhoto(app, name)
        }

        static func exerciseEditor(_ app: RunningApp, _ name: String, _ index: Int, single: Bool) throws {
            try app.press(.editTool)
            try app.wait("Develop \(name)", timeout: 45) { model in
                model.module == .develop && model.info?.url.lastPathComponent == name && model.hasFrame
            }
            try app.settle()
            try app.waitForCanvas()
            if try app.main({ $0.canvas.supportsHDR && $0.info?.isRaw == true }) {
                let zoom = try app.main { $0.canvas.zoomPercent }
                try app.click(.identifier("canvas.hdr"))
                try app.wait("HDR preview") { $0.canvas.previewHDR }
                try app.click(.identifier("canvas.hdr"))
                try app.wait("restore SDR") { !$0.canvas.previewHDR && $0.canvas.zoomPercent == zoom }
            }
            if index == 0 || index == 60 || name.lowercased().hasSuffix(".arw") {
                try shot(app, "develop\(index)")
            }
            let focus = try app.main { _ in Views.editorWindow?.firstResponder.map { ObjectIdentifier($0) } }
            try app.pinch(.canvas, by: [0.35, 0.35, 0.35])
            try app.wait("canvas pinch") { $0.canvas.zoom != .fit }
            if single {
                let state = try app.main { model in (
                    model.canvas.center,
                    model.canvas.zoomPercent,
                    Views.editorWindow?.frame,
                ) }
                try moveWindow(app, to: 0, offset: -90)
                app.pause(0.1)
                try app.main { model in
                    guard let frame = Views.editorWindow?.frame, frame.origin != state.2?.origin,
                          frame.size == state.2?.size, model.canvas.center == state.0,
                          model.canvas.zoomPercent == state.1 else {
                        throw ScenarioFailure("Moving a zoomed window changed the photo or did not move the window")
                    }
                }
                if index == 0 || name.lowercased().hasSuffix(".arw") {
                    try inspectReadout(app)
                }
            }
            try moveWindow(app, to: 0)
            try app.main { _ in
                guard !NSApp.isActive, let responder = Views.editorWindow?.firstResponder,
                      !(responder is NSTextView), ObjectIdentifier(responder) == focus else {
                    throw ScenarioFailure("Develop lost focus while zooming or moving the window")
                }
            }
            try checkAnchor(app, target: .canvas, editor: true)
            let before = try app.main { "\($0.canvas.center)" }
            try pan(app, .canvas)
            try app.wait("canvas pan") { before != "\($0.canvas.center)" }
            try app.press(.toggleZoom)
            try app.wait("fit after canvas pan") { $0.canvas.zoom == .fit && $0.hasFrame }
            try app.press(.loupeView)
            try waitForPhoto(app, name)
        }
    }

    extension RunningApp {
        func checkCompactWindow(_ name: String, _ window: @escaping @MainActor () -> NSWindow?) throws {
            guard let host else { throw ScenarioFailure("Theme unavailable") }
            let original = try main { _ in host.theme.selection }
            defer { try? main { _ in host.theme.selection = original } }
            for theme in [ThemeAppearance.light, .dark] {
                try main { _ in host.theme.selection.appearance = theme }
                pause(0.35)
                let url = runDirectory.appending(path: "\(name)-\(theme.rawValue).png")
                try main { _ in
                    guard let target = window(), let root = target.contentView,
                          Snapshot.capture(target, to: url) else { throw ScenarioFailure("Cannot inspect " + name) }
                    for button in Views.all(NSButton.self, in: root)
                        where button.isDrawn && !button.title.isEmpty && button.isEnabled && button
                        .enclosingScrollView == nil {
                        let frame = button.convert(button.bounds, to: root)
                        guard root.bounds.insetBy(dx: -2, dy: -2).contains(frame) else {
                            throw ScenarioFailure("Button outside " + name + ": " + button.title)
                        }
                    }
                }
            }
        }
    }
#endif
