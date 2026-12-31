#if DEBUG || REDLAMP_PROFILING
    import AppKit
    import RedlampDocument
    import RedlampEngineAPI
    @_spi(Harness) import RedlampUI

    /// The menu bar's keys against what its items show (LIB-14). SwiftUI sets a top-level menu's items' targets, which
    /// AppKit enables them by, only as the menu opens, and AppKit's search for a key equivalent doesn't open it.
    enum MenuBarScenarios {
        static let all: [Scenario] = [keysAfterMenu, assistantConsent]

        static let assistantConsent = Scenario(
            "menus.assistant-consent",
            "A local MCP request waits for consent and the photographer can stop it on the canvas",
            tiers: [.smoke, .full], claims: [],
        ) { app in
            try app.open(app.workingPhoto())
            let address = DesktopLink.inbox.appendingPathExtension(UUID().uuidString)
            try app.main { try $0.assistant.listen($0, at: address) }
            defer { try? app.main { $0.assistant.disableRequests() } }
            let inbox = try String(contentsOf: address, encoding: .utf8)
            let message = Data(#"{"client":"Codex","tool":"current_photo"}"#.utf8)
            DispatchQueue.global().async { _ = try? DesktopLink.request(message, code: inbox, timeout: 15) }
            try app.wait("access request") { $0.assistant.pending != nil && $0.assistant.code == nil }
            /// Keep synchronous window captures out of the normal stall measurements.
            func capture(_ name: String) throws {
                guard ProcessInfo.processInfo.environment["REDLAMP_QA_MCP_SNAPSHOTS"] == "1" else { return }
                let url = app.runDirectory.appending(path: name)
                app.pause(0.35)
                try app.main { _ in Snapshot.capture(to: url) }
            }
            try capture("mcp-invitation.png")
            try app.click(.identifier("assistant.allow"))
            try app.wait("limited access") {
                $0.assistant.external && !$0.assistant.allowsPreview && !$0.assistant.review.enabled
            }
            guard let token = try app.main({ $0.assistant.code }) else { throw ScenarioFailure("No local session") }
            let read = Data(#"{"name":"current_photo","arguments":{}}"#.utf8)
            let reply = try DesktopLink.request(read, code: token)
            try app.expect(String(decoding: reply, as: UTF8.self).contains("selectionCount"), "Read denied")
            guard let info = try JSONSerialization.jsonObject(with: reply) as? [String: Any],
                  let photo = info["photo"] as? String else { throw ScenarioFailure("Missing photo ID") }
            for name in ["current_recipe", "histogram"] {
                let packet = try JSONSerialization.data(withJSONObject: ["name": name, "arguments": ["photo": photo]])
                let data = try DesktopLink.request(packet, code: token)
                let result = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                try app.expect(result?[name == "histogram" ? "bins" : "parameters"] != nil, "Missing analysis")
            }
            try app.click(.identifier("assistant.activity"))
            _ = try app.place(of: .identifier("assistant.details"))
            try capture("mcp-activity.png")
            try app.click(.identifier("assistant.stop"))
            try app.wait("access revoked") { $0.assistant.code == nil && $0.assistant.pending == nil }

            // Direct editing needs one explicit grant. Exercise the real socket and window.
            DispatchQueue.global().async { _ = try? DesktopLink.request(message, code: inbox, timeout: 15) }
            try app.wait("new request") { $0.assistant.pending != nil }
            try app.click(.identifier("assistant.edit"))
            try app.wait("control granted") { $0.assistant.driver == .agent }
            let original = try app.main { $0.recipe }
            guard var grant = try app.main({ $0.assistant.code }) else { throw ScenarioFailure("No grant") }
            func call(_ name: String, _ args: [String: Any] = [:]) throws -> [String: Any] {
                let packet = try JSONSerialization.data(withJSONObject: ["name": name, "arguments": args])
                let data = try DesktopLink.request(packet, code: grant)
                guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    throw ScenarioFailure("Malformed response")
                }
                return object
            }
            guard var photo = try call("current_photo")["photo"] as? String else { throw ScenarioFailure("No photo") }
            func turn() throws -> [String: Any] {
                guard let revision = try call("agent_status")["revision"] as? String else {
                    throw ScenarioFailure("Missing revision")
                }
                return ["photo": photo, "revision": revision]
            }
            func edit(_ values: [ParameterID: Double]) throws {
                var args = try turn()
                args["request"] = UUID().uuidString
                args["adjustments"] = values.map { ["key": $0.key.rawValue, "value": $0.value] as [String: Any] }
                let result = try call("apply_adjustments", args)
                try app.expect(result["applied"] as? Bool == true, "Direct edit failed")
                try app.wait("values applied") { model in values.allSatisfy { model.recipe[$0.key] == $0.value } }
            }
            try edit([.contrast: 32, .saturation: 19, .exposure: -0.65, .shadows: 24, .highlights: -44])
            try capture("agent-edit.png")
            let before = try call("preview", ["photo": photo, "size": 256])
            try app.click(.canvas)
            try app.wait("click takes control") { $0.assistant.driver == .user }
            try capture("agent-user.png")
            try app.click(.identifier("assistant.handback"))
            try app.wait("back with agent") { $0.assistant.driver == .agent }
            func refresh() throws {
                _ = try call("current_recipe", ["photo": photo])
                let frame = try call("preview", ["photo": photo, "size": 256])
                try app.expect(frame["jpeg"] != nil, "No fresh preview")
            }
            try refresh()
            try edit([.exposure: -0.25, .contrast: 18])
            let after = try call("preview", ["photo": photo, "size": 256])
            try app.expect(
                before["jpeg"] != nil && after["jpeg"] != nil && before["jpeg"] as? String != after["jpeg"] as? String,
                "Render did not change",
            )
            var prompt = try turn()
            prompt["message"] = "请把阴影调到你喜欢的亮度，完成后我会继续调整色彩。"
            let handoff = try call("request_user_action", prompt)
            try app.expect(handoff["paused"] as? Bool == true, "No handoff")
            try app.drag(.slider(.shadows), from: CGPoint(x: 0.62, y: 0.5), by: CGVector(dx: 15, dy: 0))
            let manual = try app.main { $0.recipe[.shadows] }
            try app.expect(manual != 24, "Slider did not move")
            try capture("agent-input.png")
            try app.click(.identifier("assistant.handback"))
            try app.wait("user finished") { $0.assistant.driver == .agent }
            try refresh()
            let status = try call("agent_status")
            try app.expect(status["protected"] as? [String] == [ParameterID.shadows.rawValue], "Manual choice lost")
            try edit([.saturation: 12])
            let finish = try call("finish_edit", turn())
            try app.expect(finish["finished"] as? Bool == true, "No delivery")
            try app.wait("released") { $0.assistant.code == nil }
            try capture("agent-finished.png")
            let (center, zoom, edited) = try app.main { ($0.canvas.center, $0.canvas.zoomPercent, $0.recipe) }
            try app.hold(.identifier("assistant.compare")) {
                $0.previewingEdit == original.withGeometry(of: edited) && $0.recipe == edited
                    && $0.canvas.center == center && $0.canvas.zoomPercent == zoom
            }
            try app.wait("released comparison") {
                $0.previewingEdit == nil && $0.recipe == edited && $0.canvas.center == center && $0.canvas
                    .zoomPercent == zoom
            }
            try app.click(.identifier("assistant.restore"))
            let restored = try app.main { $0.recipe }
            var expected = original
            expected[.shadows] = manual
            expected.exposureAnchor = restored.exposureAnchor
            try app.expect(restored == expected, "Restore changed a manual choice or left an agent edit")

            // A second task must not inherit a credential, locks or an undo target from the first one.
            DispatchQueue.global().async { _ = try? DesktopLink.request(message, code: inbox, timeout: 15) }
            try app.wait("second editing request") { $0.assistant.pending != nil }
            try app.click(.identifier("assistant.edit"))
            try app.wait("second grant") { $0.assistant.driver == .agent }
            guard let renewed = try app.main({ $0.assistant.code }), renewed != grant else {
                throw ScenarioFailure("No fresh grant")
            }
            grant = renewed
            guard let active = try call("current_photo")["photo"] as? String, active != photo else {
                throw ScenarioFailure("Reused photo handle")
            }
            photo = active
            try edit([.shadows: -15])
            try app.click(.identifier("assistant.stop"))
            try app.wait("stopped without delivering") { $0.assistant.code == nil && $0.recipe[.shadows] == -15 }
            try capture("agent-stopped.png")
            try app.click(.identifier("assistant.restore"))
            try app.wait("second restore keeps the previous handoff") { $0.recipe == restored }
        }

        /// ⌘R (Show in Finder, in the Photo menu) and ⌘1 (Basic Panel, in a submenu of View), each after its menu was
        /// opened while a dialog held the items, as during an export: once the dialog is over, a moment before the
        /// key or in the key's own turn, the key runs it. The keys go in as the keyboard's do, through the app's event
        /// handling, with no menu opened for them.
        static let keysAfterMenu = Scenario(
            "menus.keys-after-menu",
            "A ⌘ key runs its item once its action can run, though its menu last showed the item disabled",
            tiers: [.smoke, .full], claims: [],
        ) { app in
            try app.open(app.workingPhoto())
            try app.main { $0.libraryViews.revealInFinder = { Revealed.photos.append(contentsOf: $0) } }
            defer { try? app.main { $0.libraryViews.revealInFinder = Revealed.finder } }
            let checks: [(ShortcutAction, @MainActor (EditorModel) -> String)] = [
                (.showInFinder, { _ in "\(Revealed.photos.count)" }),
                (.panelBasic, { "\($0.expandedPanels.contains(.basic))" }),
            ]
            for (action, observe) in checks {
                guard let combo = action.combos.first else { throw ScenarioFailure("\(action.title) has no key") }
                let title = Menus.title(of: action)
                for sameTurn in [false, true] {
                    try app.main { MenuBarProbe.shared.holdDialog(true, on: $0) }
                    app.pause(0.3)
                    try app.expect(
                        try !app.menuItem(title).enabled,
                        "\(title) is enabled while a dialog holds the items",
                    )
                    let before = try app.main(observe)
                    if sameTurn {
                        let key = try app.main { _ in try Keyboard.event(combo) }
                        try app.main { model in
                            MenuBarProbe.shared.holdDialog(false, on: model)
                            NSApp.sendEvent(key)
                        }
                    } else {
                        try app.main { MenuBarProbe.shared.holdDialog(false, on: $0) }
                        app.pause(0.3)
                        try app.press(combo)
                    }
                    try app.wait(
                        "\(combo.display) to run \(title)\(sameTurn ? ", pressed as the dialog ended" : "")",
                        timeout: 3,
                    ) { observe($0) != before }
                }
            }
        }
    }
#endif
