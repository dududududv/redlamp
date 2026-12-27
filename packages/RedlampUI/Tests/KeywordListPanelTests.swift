import AppKit
import RedlampDesign
import RedlampLibrary
import Testing
@_spi(Harness) @testable import RedlampUI

/// The Keyword List panel as its keywords change (LIB-21): a keyword that appears in the list or leaves it, as a
/// painter's stroke or its Undo makes one, is put in or taken out of the outline where it goes, the rows open staying
/// open, the column laid out again only when the panel's height changes, within a frame at thousands of keywords.
@MainActor
@Suite(.serialized)
struct KeywordListPanelTests {
    /// The top of a column, counting the times its content asks to be laid out again.
    final class Host: NSView, ColumnHost {
        var laidOut = 0

        func columnContentDidChange() {
            laidOut += 1
        }
    }

    /// The panel in a window, its keywords `paths`, each on one photo.
    @MainActor
    final class Panel {
        let model = EditorModel(engine: StubEngine())
        let host = Host(frame: CGRect(x: 0, y: 0, width: 320, height: 400))
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 320, height: 400), styleMask: [.titled], backing: .buffered,
            defer: false,
        )
        let view: KeywordListPanelView

        init(_ paths: [String]) {
            model.showModule(.library)
            view = KeywordListPanelView(model: model, panels: model.libraryPanels)
            view.frame = host.bounds
            show(paths)
            host.addSubview(view)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
        }

        func show(_ paths: [String]) {
            model.libraryPanels.keywords = Self.keywords(paths)
        }

        /// The keywords `paths` as the library reads them, off the main thread in the app.
        static func keywords(_ paths: [String]) -> PanelKeywords {
            var counts: [KeywordPath: KeywordCount] = [:]
            for path in paths {
                counts[KeywordPath(path)!] = KeywordCount(photos: 1, count: 1)
            }
            let list = KeywordList(counts: counts, definitions: KeywordDefinitions())
            let set = KeywordSet(name: KeywordSet.recentName, keywords: [])
            return PanelKeywords(list: list, completion: KeywordCompletion(list), sets: [set], active: set)
        }

        var outline: NSOutlineView {
            func find(_ view: NSView) -> NSOutlineView? {
                view as? NSOutlineView ?? view.subviews.lazy.compactMap(find).first
            }
            return find(view)!
        }

        /// The keywords of the outline's rows, in order.
        var rows: [String] {
            (0 ..< outline.numberOfRows).compactMap { (outline.item(atRow: $0) as? KeywordNode)?.path.text }
        }

        /// Shows `paths` and waits, turn by turn, until the outline has `rows` rows: how long that took from the list
        /// read. The panel hears of the list in a turn of its own, which the first turns waited leave it.
        func change(to paths: [String], rows count: Int) async -> Duration {
            let keywords = Self.keywords(paths)
            let clock = ContinuousClock()
            let start = clock.now
            model.libraryPanels.keywords = keywords
            for _ in 0 ..< 3 {
                await Task.yield()
            }
            while outline.numberOfRows != count, clock.now - start < .seconds(10) {
                await Task.yield()
            }
            return clock.now - start
        }
    }

    @Test func `a keyword that appears or leaves is put in or taken out in place, the column laid out only for the panel's height`(
    ) async {
        let panel = Panel(["Family", "Places/Portugal/Lisbon", "Places/Spain/Madrid"])
        let outline = panel.outline
        #expect(panel.rows == ["Family", "Places"])
        outline.expandItem(outline.item(atRow: 1), expandChildren: true)
        #expect(panel.rows == [
            "Family",
            "Places",
            "Places/Portugal",
            "Places/Portugal/Lisbon",
            "Places/Spain",
            "Places/Spain/Madrid",
        ])
        panel.host.laidOut = 0

        _ = await panel.change(
            to: ["Family", "Places/Portugal/Lisbon", "Places/Portugal/Porto", "Places/Spain/Madrid", "Zoo"], rows: 8,
        )
        #expect(panel.rows == [
            "Family",
            "Places",
            "Places/Portugal",
            "Places/Portugal/Lisbon",
            "Places/Portugal/Porto",
            "Places/Spain",
            "Places/Spain/Madrid",
            "Zoo",
        ])
        _ = await panel.change(to: ["Places/Portugal/Porto", "Places/Spain/Madrid"], rows: 5)
        #expect(panel.rows == [
            "Places",
            "Places/Portugal",
            "Places/Portugal/Porto",
            "Places/Spain",
            "Places/Spain/Madrid",
        ], "the rows open stay open")
        #expect(panel.host.laidOut == 0, "the panel's height didn't change")

        // Inside a keyword open within one closed: shown as the closed one opens.
        outline.collapseItem(outline.item(atRow: 0))
        _ = await panel.change(to: ["Places/Portugal/Faro", "Places/Portugal/Porto", "Places/Spain/Madrid"], rows: 1)
        outline.expandItem(outline.item(atRow: 0))
        #expect(panel.rows == [
            "Places",
            "Places/Portugal",
            "Places/Portugal/Faro",
            "Places/Portugal/Porto",
            "Places/Spain",
            "Places/Spain/Madrid",
        ])
        _ = await panel.change(to: ["Places/Portugal/Faro", "Places/Spain/Madrid"], rows: 5)
        #expect(panel.rows == [
            "Places",
            "Places/Portugal",
            "Places/Portugal/Faro",
            "Places/Spain",
            "Places/Spain/Madrid",
        ])

        _ = await panel.change(to: [], rows: 0)
        #expect(panel.host.laidOut == 1, "No keywords yet shown")
        _ = await panel.change(to: ["Family"], rows: 1)
        #expect(panel.rows == ["Family"] && panel.host.laidOut == 2)
    }

    @Test(.measuresSpeed)
    func `a keyword that appears in a list of thousands, or leaves it, is shown within a frame`() async {
        let base = (0 ..< 3000).map { String(format: "Keyword %04d", $0) } + ["Places/Portugal/Lisbon"]
        let panel = Panel(base)
        #expect(panel.outline.numberOfRows == 3001)
        var times: [Duration] = []
        for round in 0 ..< 5 {
            let painted = "Zebra \(round)"
            await times.append(panel.change(to: base + [painted], rows: 3002))
            #expect(panel.rows.last == painted)
            await times.append(panel.change(to: base, rows: 3001))
        }
        times.sort()
        #expect(times[times.count / 2] < .milliseconds(8), "\(times)")
    }

    @Test(.measuresSpeed)
    func `a keyword that appears among the rows on screen, or leaves them, is shown within a frame`() async {
        let base = (0 ..< 40).map { String(format: "Keyword %02d", $0) }
        let panel = Panel(base)
        #expect(panel.outline.numberOfRows == 40)
        var times: [Duration] = []
        for round in 0 ..< 5 {
            let painted = "Aardvark \(round)"
            await times.append(panel.change(to: base + [painted], rows: 41))
            #expect(panel.rows.first == painted)
            await times.append(panel.change(to: base, rows: 40))
        }
        times.sort()
        #expect(times[times.count / 2] < .milliseconds(8), "\(times)")
    }

    @Test func `a panel's height is worked out again only once it says its rows changed`() {
        let panel = PanelStackView()
        let rows = (0 ..< 3).map { PanelControls.label("Row \($0)") }
        rows.forEach(panel.addFullWidth)
        let height = panel.height(forWidth: 280)
        rows[2].isHidden = true
        #expect(panel.height(forWidth: 280) == height, "kept while another panel's change lays the column out")
        panel.rowsChanged()
        #expect(panel.height(forWidth: 280) < height)
    }
}

@MainActor
struct LibraryPanelLayoutTests {
    @Test func `toolbar icon waits for usable bounds`() throws {
        let button = ToolbarButton(symbol: "photo", identifier: "test.photo")
        let icon = try #require(button.subviews.first as? NSImageView)
        for width: CGFloat in [0, 4, 8, 28, 0] {
            button.frame.size = CGSize(width: width, height: width)
            button.needsLayout = true
            button.layoutSubtreeIfNeeded()
            #expect(icon.frame.minX.isFinite && icon.frame.minY.isFinite)
            #expect(width > 8 ? !icon.frame.isEmpty : icon.frame.isEmpty)
        }
    }

    private func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants($0) }
    }

    @Test func `empty list keeps actions and restores search with content`() async throws {
        let panel = KeywordListPanelTests.Panel([])
        defer { panel.window.contentView = nil }
        let empty = panel.view.height(forWidth: 270)
        #expect(empty < 55)
        for name in ["keywordList.create", "keywordList.more", "keywordList.empty"] {
            let control = try #require(descendants(panel.view).first { $0.accessibilityIdentifier() == name })
            #expect(!control.isHiddenOrHasHiddenAncestor)
        }
        _ = await panel.change(to: ["Safari"], rows: 1)
        let full = panel.view.height(forWidth: 270)
        #expect(full > empty + 200)
        let filter = try #require(descendants(panel.view)
            .first { $0.accessibilityIdentifier() == "keywordList.filter" })
        #expect(!filter.isHiddenOrHasHiddenAncestor)
        _ = await panel.change(to: [], rows: 0)
        #expect(panel.view.height(forWidth: 270) == empty)
    }

    @Test func `empty and sparse sets preserve keys across resizing`() async throws {
        let model = EditorModel(engine: StubEngine())
        model.showModule(.library)
        let panels = model.libraryPanels
        let recent = KeywordSet.recent([])
        let sparse = KeywordSet(name: "My Set", keywords: [nil, KeywordPath("Coast"), nil, KeywordPath("Mountain")])
        let stock = KeywordSet.builtIn[0]
        let custom = KeywordSet(name: stock.name, keywords: sparse.keywords)
        #expect(custom.displayTitle == custom.name)
        var state = KeywordListPanelTests.Panel.keywords([])
        state.sets = [recent, sparse, stock]
        state.active = recent
        panels.keywords = state
        var selected = PanelSelection()
        selected.isAvailable = true
        selected.ids = [1]
        selected.count = 1
        selected.keywords = try [#require(KeywordPath("Coast")): 1]
        panels.selection = selected
        let panel = KeywordingPanelView(panels: panels)
        let host = NSView(frame: CGRect(x: 0, y: 0, width: 340, height: 600))
        let window = NSWindow(contentRect: host.bounds, styleMask: [.titled], backing: .buffered, defer: false)
        defer { window.contentView = nil }
        host.addSubview(panel)
        window.contentView = host
        func place(_ width: CGFloat) -> CGFloat {
            let height = panel.height(forWidth: width)
            panel.frame = CGRect(x: 0, y: 0, width: width, height: height)
            host.layoutSubtreeIfNeeded()
            return height
        }
        func buttons() -> [NSButton] {
            descendants(panel).compactMap { $0 as? NSButton }.filter {
                $0.accessibilityIdentifier().hasPrefix("keywording.set.") && !$0.isHiddenOrHasHiddenAncestor
            }
        }
        let empty = place(268)
        #expect(buttons().isEmpty)
        let popup = try #require(descendants(panel).compactMap { $0 as? NSPopUpButton }.first)
        #expect(popup.itemTitles == state.sets.map(\.displayTitle))
        #expect(popup.selectedItem?.representedObject as? String == KeywordSet.recentName)
        state.active = sparse
        panels.keywords = state
        try await Task.sleep(for: .milliseconds(30))
        #expect(place(268) > empty)
        #expect(buttons().map { $0.accessibilityIdentifier() } == ["keywording.set.2", "keywording.set.4"])
        #expect(buttons().first?.state == .on)
        #expect(buttons().last?.state == .off)
        #expect(popup.selectedItem?.representedObject as? String == sparse.name)
        state.active = stock
        panels.keywords = state
        try await Task.sleep(for: .milliseconds(30))
        for width: CGFloat in [268, 218.5, 340, 253.5] {
            _ = place(width)
            let frames = buttons().map { panel.convert($0.bounds, from: $0) }
            #expect(frames.count == 9)
            for (index, frame) in frames.enumerated() {
                #expect(
                    frame.width > 70 && frame.height > 20 && panel.bounds.contains(frame),
                    "Button \(index): \(frame) in \(panel.bounds)",
                )
                #expect(!frames.dropFirst(index + 1).contains { $0.intersects(frame) })
            }
        }
        state.active = recent
        panels.keywords = state
        try await Task.sleep(for: .milliseconds(30))
        #expect(place(268) == empty && buttons().isEmpty)
    }
}
