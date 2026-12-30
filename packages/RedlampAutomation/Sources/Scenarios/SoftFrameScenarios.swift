#if DEBUG || REDLAMP_PROFILING
    import AppKit
    import RedlampLibrary
    @_spi(Harness) import RedlampUI

    /// Soft frames in bursts (LIB-42), on a scratch folder of two test bursts whose frames are known to be sharp or
    /// soft (`SoftFrameSamples`): measured in the background, proposed in the grid, filtered and accepted.
    enum SoftFrameScenarios {
        static let all: [Scenario] = [proposals]

        /// Four frames whose third is out of focus, then, ten minutes later, three whose last moved.
        static func writeBursts(to folder: URL) throws {
            let start = Date().addingTimeInterval(-86400)
            try SoftFrameSamples.writeBurst(
                [.sharp(shift: 0), .sharp(shift: 1), .blurred(sigma: 2), .sharp(shift: 2)], to: folder, name: "A_",
                start: start, interval: 0.2,
            )
            try SoftFrameSamples.writeBurst(
                [.sharp(shift: 0), .brighter, .motion(length: 9)], to: folder, name: "B_",
                start: start.addingTimeInterval(600), interval: 0.2, seed: 2,
            )
        }

        static let proposals = Scenario(
            "library.soft-frames",
            "Bursts Only in the filter bar's Proposals menu proposes each burst's sharpest frame and marks its soft "
                + "frames once they're measured; Soft Frames in the menu, and is:soft completed with Tab, show the "
                + "soft frames alone; Accept Proposals picks and rejects them as one change, which ⌘Z takes back",
            claims: [.feature("library.filter"), .feature("library.ratings")],
        ) { app in
            let scratch = try SourcesScratch(app, photos: [])
            defer { app.removeScratch(scratch) }
            try writeBursts(to: scratch.folder)
            try scratch.index(app)
            defer {
                try? app.resetFilter()
                try? app.main { $0.showProposals(nil) }
            }
            try app.wait("the folder's seven frames", timeout: 20) { $0.items.count == 7 }
            try app.main { $0.libraryFilters?.setFilter(LibraryFilter()) }
            if try !app.main({ $0.libraryFilters?.isBarShown ?? false }) {
                try app.press(.toggleFilterBar)
            }
            try app.wait("the filter bar's text to take the keyboard") { _ in
                (Views.editorWindow?.firstResponder as? NSTextView)?.delegate is NSTextField
            }
            try app.clickButton("library.filter.attribute")
            try app.wait("the Attribute section") { model in
                model.libraryFilters?.filter.sections.contains(.attribute) == true
            }

            try choose(app, "Bursts Only")
            try app.wait("the menu to show proposals") { $0.librarySoftFrames.shows }
            try app.wait("the bursts' seven frames measured in the background", timeout: 90) { model in
                model.librarySoftFrames.measuredCount >= 7
            }
            try app.wait("each burst's sharpest proposed, and its soft frames marked", timeout: 30) { model in
                shown(model, .soft) == ["A_0003.JPG", "B_0003.JPG"] && shown(model, .proposed).count == 2
            }

            try app.leaveFilterText()
            try app.press(.toggleFilterBar)
            try app.wait("the filter bar hidden") { $0.libraryFilters?.isBarShown == false }
            try app.press(.toggleFilterBar)
            try app.wait("the filter bar's text to take the keyboard again") { _ in
                (Views.editorWindow?.firstResponder as? NSTextView)?.delegate is NSTextField
            }
            try app.typeQuery("is:sof")
            try app.wait("Soft Frames offered, with the folder's two") { model in
                model.libraryFilters?.completions.first.map { $0.text == "is:soft " && $0.count == 2 } == true
            }
            try app.pressInWindow(KeyCombo(.tab))
            try app.wait("Tab to take it, and the soft frames alone", timeout: 20) { model in
                model.libraryFilters?.filter.text == "is:soft " && model.items.count == 2
            }
            app.covered(.feature("library.filter"), via: .key)
            try app.main { model in
                model.libraryFilters?.setFilter(LibraryFilter())
                Views.editorWindow?.makeFirstResponder(nil)
            }
            try app.wait("every frame again", timeout: 20) { $0.items.count == 7 }

            let checked = try app.main { _ in item("Bursts Only")?.state == .on && item("Off")?.state == .off }
            try app.expect(checked, "The Proposals menu checks Bursts Only")
            try choose(app, "Soft Frames")
            try app.wait("the menu's Soft Frames to show them alone", timeout: 20) { model in
                model.libraryFilters?.filter.text == "is:soft" && model.items.map(\.name).sorted() == [
                    "A_0003.JPG", "B_0003.JPG",
                ]
            }
            try choose(app, "Soft Frames")
            try app.wait("and every frame again", timeout: 20) { model in
                model.libraryFilters?.filter.text.isEmpty == true && model.items.count == 7
            }
            app.covered(.feature("library.filter"), via: .mouse)

            try app.main { model in
                if let first = model.items.first(where: { $0.name == "A_0001.JPG" }) {
                    model.select(first.url)
                }
            }
            if try !app.main({ $0.libraryFilters?.filter.sections.contains(.attribute) == true }) {
                try app.clickButton("library.filter.attribute")
            }
            try app.wait("a visible proposals menu") { _ in
                guard let view = item("Bursts Only")?.target as? NSView else { return false }
                return !view.isHiddenOrHasHiddenAncestor && !view.visibleRect.isEmpty
            }
            try app.wait("a recommendation for the active burst") { _ in item("Ignore This Burst") != nil }
            try choose(app, "Review Burst…")
            try app.wait("two readable candidate previews") { _ in
                guard let content = reviewButton("apply")?.window?.contentView else { return false }
                return Views.all(NSImageView.self, in: content).filter { $0.image != nil && $0.bounds.width > 150 }
                    .count == 2
            }
            try app.main { _ in
                if let window = reviewButton("apply")?.window {
                    _ = Snapshot.capture(window, to: app.runDirectory.appending(path: "burst-review.png"))
                }
                reviewButton("toggle.0")?.performClick(nil)
                reviewButton("toggle.1")?.performClick(nil)
                reviewButton("next")?.performClick(nil)
                reviewButton("toggle.1")?.performClick(nil)
                reviewButton("apply")?.performClick(nil)
            }
            try app.wait("two alternate picks without a reject") { model in
                let flagged = model.items.filter { $0.metadata.flag != nil }
                return !model.isWritingCulling && flagged.count == 2 && flagged
                    .allSatisfy { $0.metadata.flag == .pick && $0.name.hasPrefix("A_") }
            }
            try app.press(.undo)
            try app.wait("both alternates undone in one step") { model in
                !model.isWritingCulling && model.items.allSatisfy { $0.metadata.flag == nil } && shown(model, .proposed)
                    .count == 2
            }
            try choose(app, "Review Burst…")
            try app.wait("the burst reopened") { _ in reviewButton("skip") != nil }
            try app.main { _ in reviewButton("skip")?.performClick(nil) }
            try app.wait("only the other burst still suggested") { model in
                shown(model, .proposed).count == 1 && model.items.allSatisfy { $0.metadata.flag == nil }
            }
            try choose(app, "Undo Last Ignored Burst")
            try app.wait("both suggestions restored") { shown($0, .proposed).count == 2 }
            try choose(app, "Pick This Burst’s Recommendation")
            try app.wait("one A frame picked, no rejects or stars") { model in
                let flagged = model.items.filter { $0.metadata.flag != nil }
                return !model.isWritingCulling && flagged.count == 1 && flagged.first?.name.hasPrefix("A_") == true
                    && flagged.first?.metadata.flag == .pick && model.items.allSatisfy { $0.metadata.rating == 0 }
            }
            try app.press(.undo)
            try app.wait("the single pick undone") { model in
                !model.isWritingCulling && model.items.allSatisfy { $0.metadata.flag == nil } && shown(model, .proposed)
                    .count == 2
            }

            try choose(app, "Accept Proposals")
            try app.wait("the proposals picked and rejected", timeout: 30) { model in
                let flags = Dictionary(uniqueKeysWithValues: model.items.map { ($0.name, $0.metadata.flag) })
                return flags["A_0003.JPG"] == .reject && flags["B_0003.JPG"] == .reject
                    && flags.values.count { $0 == .pick } == 2 && !model.isWritingCulling
            }
            app.covered(.feature("library.ratings"), via: .mouse)
            try app.press(.undo)
            try app.wait("⌘Z to take every flag back", timeout: 30) { model in
                model.items.count == 7 && model.items.allSatisfy { $0.metadata.flag == nil } && !model.isWritingCulling
            }
            app.covered(.feature("library.ratings"), via: .key)

            try choose(app, "Off")
            try app.wait("the proposals hidden") { !$0.librarySoftFrames.shows }
        }

        /// Chooses `title` in the Attribute section's Proposals menu, as a click on the item does: its action sent to
        /// its target, posted, since the menu's own machinery can start tracking it.
        private static func choose(_ app: RunningApp, _ title: String) throws {
            guard try app.main({ _ in item(title) != nil }) else {
                throw ScenarioFailure("The Proposals menu has no \(title)")
            }
            app.post { _ in
                guard let item = item(title), let action = item.action else { return }
                NSApp.sendAction(action, to: item.target, from: item)
            }
        }

        @MainActor private static func reviewButton(_ id: String) -> NSButton? {
            for window in NSApp.windows where window.isVisible {
                if let content = window.contentView,
                   let button = Views.all(NSButton.self, in: content)
                   .first(where: { $0.accessibilityIdentifier() == "burst." + id }) {
                    return button
                }
            }
            return nil
        }

        @MainActor private static func item(_ title: String) -> NSMenuItem? {
            guard let content = Views.editorWindow?.contentView else { return nil }
            guard let control = Views.all(NSPopUpButton.self, in: content)
                .first(where: { $0.accessibilityIdentifier() == "library.filter.proposals" }) else { return nil }
            NotificationCenter.default.post(name: NSPopUpButton.willPopUpNotification, object: control)
            return control.menu?.items.first { $0.title == NSLocalizedString(title, comment: "") && $0.isEnabled }
        }

        /// The names of the photos shown that the check gives `verdict`.
        @MainActor private static func shown(_ model: EditorModel, _ verdict: SoftFrames.Verdict) -> [String] {
            let softFrames = model.librarySoftFrames
            return model.items.filter { softFrames.verdict(ofShown: $0.url) == verdict }.map(\.name).sorted()
        }
    }
#endif
