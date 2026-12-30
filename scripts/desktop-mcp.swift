import AppKit
import ImageIO
import RedlampDocument
import RedlampEngineAPI
import RedlampLibrary
import RedlampUI

extension WindowMemoryBench {
    /// Use the built CLI over pipes. Neither launch arguments nor logs contain a session code.
    static func desktop(_ model: EditorModel, urls: [URL]) async throws {
        if let reply = ProcessInfo.processInfo.environment["REDLAMP_QA_BATCH_REPLY"] {
            try await batchReview(model, urls: urls, reply: Data(contentsOf: URL(fileURLWithPath: reply)))
            return
        }
        if ProcessInfo.processInfo.environment["REDLAMP_QA_REFERENCE"] == "1" {
            try await referenceReview(model, urls: urls)
            return
        }
        let session = DesktopSession()
        guard let cli = ProcessInfo.processInfo.environment["REDLAMP_QA_CLI"] else { throw CocoaError(.fileNoSuchFile) }
        let original = model.recipe
        let photo = model.selection
        let history = model.history.count
        let live = ProcessInfo.processInfo.environment["REDLAMP_LIVE_PROVIDER"]
        let suggestions = live != nil || ProcessInfo.processInfo.environment["REDLAMP_QA_SUGGEST"] == "1"
        try session.authorize(model, service: live ?? "Codex", preview: true, suggestions: suggestions)
        guard let code = session.code else { throw CocoaError(.userCancelled) }

        func call(_ tool: String, _ args: [String: Any] = [:], denied: Bool = false) async throws -> [String: Any] {
            let message = try JSONSerialization.data(withJSONObject: [
                "jsonrpc": "2.0",
                "id": 1,
                "method": "tools/call",
                "params": ["name": tool, "arguments": args],
            ]) + Data([10])
            let reply = try await Task.detached {
                let process = Process(), input = Pipe(), output = Pipe()
                process.executableURL = URL(fileURLWithPath: cli)
                process.arguments = ["mcp", "--desktop"]
                process.environment = ProcessInfo.processInfo.environment
                    .merging(["REDLAMP_DESKTOP_SESSION": code]) { _, new in new }
                process.standardInput = input
                process.standardOutput = output
                try process.run()
                try input.fileHandleForWriting.write(contentsOf: message)
                try input.fileHandleForWriting.close()
                let data = try output.fileHandleForReading.readToEnd() ?? Data()
                process.waitUntilExit()
                guard process.terminationStatus == 0 else { throw CocoaError(.executableLoad) }
                return data
            }.value
            let object = try JSONSerialization.jsonObject(with: reply) as? [String: Any]
            guard let response = object?["result"] as? [String: Any],
                  let content = response["content"] as? [[String: String]],
                  let text = content.first?["text"] else { throw CocoaError(.fileReadCorruptFile) }
            check(!text.contains("/") && !text.contains("shot000") && !text.contains(code), "private information")
            check((response["isError"] as? Bool ?? false) == denied, tool + " error status")
            if denied {
                return [:]
            }
            if tool == "preview" {
                guard let encoded = content.last?["data"], let jpeg = Data(base64Encoded: encoded),
                      let src = CGImageSourceCreateWithData(jpeg as CFData, nil),
                      let image = CGImageSourceCreateImageAtIndex(src, 0, nil),
                      let info = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any]
                else { throw CocoaError(.fileReadCorruptFile) }
                check(
                    max(image.width, image.height) == 512 && info[kCGImagePropertyGPSDictionary as String] == nil &&
                        info[kCGImagePropertyExifDictionary as String] == nil,
                    "preview size or metadata",
                )
            }
            return try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] ?? [:]
        }
        let info = try await call("current_photo")
        guard let id = info["photo"] as? String else { throw CocoaError(.fileReadCorruptFile) }
        let selection = try await call("selection")
        check(selection["active"] as? String == id && selection["photos"] as? [String] == [id], "selection")
        let edit = try await call("current_recipe", ["photo": id])
        check((edit["parameters"] as? [String: Double])?["basic.exposure"] == original[.exposure], "exposure")
        let histogram = try await call("histogram", ["photo": id])
        check((histogram["bins"] as? [String: [Int]])?["luminance"]?.reduce(0,+) ?? 0 > 0, "empty histogram")
        _ = try await call("preview", ["photo": id, "size": 512])
        _ = try await call("preview", ["photo": id, "size": 769], denied: true)
        _ = try await call("current_recipe", ["photo": "different"], denied: true)
        _ = try await call("render", ["image": "chart"], denied: true)
        check(
            model.recipe == original && model.selection == photo && model.history.count == history && !NSApp.isActive,
            "read side effects",
        )
        var response: Data?
        let requestID = UUID().uuidString
        let params: [String: Any] = [
            "photo": id,
            "request": requestID,
            "adjustments": [["key": "basic.exposure", "value": 0.5]],
        ]
        _ = try await call("propose_adjustment", params, denied:!suggestions)
        if suggestions {
            check(session.review.draft != nil && model.recipe == original, "proposal changed the document")
            _ = try await call("propose_adjustment", params, denied: true)
            session.review.reject()
            _ = try await call("propose_adjustment", params, denied: true)
            check(model.recipe == original && model.history.count == history, "reject or duplicate")
            if let live {
                check(photo?.pathExtension == "png" && model.info?.pixelSize.width == 1024, "use a synthetic QA chart")
                if live == "agy" {
                    let attempt = Task {
                        try await session.review.propose(id: UUID()) { base in
                            try await AdjustmentProvider.suggest("曝光提高半档。", for: base, service: live)
                        }
                    }
                    try await Task.sleep(for: .seconds(2))
                    check(session.review.rendering, "expected pending ACP request")
                    attempt.cancel()
                    session.review.reject()
                    do {
                        try await attempt.value
                        throw CocoaError(.fileReadCorruptFile)
                    } catch is CancellationError {}
                    check(
                        session.review.draft == nil && model.recipe == original && model.history.count == history,
                        "cancel",
                    )
                    print("PASS agy cancellation")
                }
                try await session.review.propose(id: UUID()) { base in
                    let result = try await AdjustmentProvider.suggest(
                        "曝光提高半档，高光减 20，阴影增加 15，不改其他参数。",
                        for: base,
                        service: live,
                    )
                    response = result
                    return result
                }
                guard let draft = session.review.draft else { throw CocoaError(.fileReadCorruptFile) }
                check(
                    draft.fields.count == 3 && draft.recipe[.exposure] == 0.5 && draft.recipe[.highlights] == -20 &&
                        draft.recipe[.shadows] == 15,
                    "provider mapping",
                )
                func bytes(_ image: CGImage) throws -> Data {
                    guard let data = image.dataProvider?.data else { throw CocoaError(.fileReadCorruptFile) }
                    return data as Data
                }
                let before = try bytes(draft.before), rendered = try bytes(draft.after)
                check(before != rendered && model.recipe == original, "preview pixels")
                try await session.review.revise(.exposure, to: 0.25)
                guard let updated = session.review.draft else { throw CocoaError(.fileReadCorruptFile) }
                let revised = try bytes(updated.after)
                check(
                    rendered != revised && session.review.accept() && !session.review.accept(),
                    "revise and accept once",
                )
                check(model.history.count == history + 1 && model.recipe[.exposure] == 0.25, "single history step")
                var still = StillRequest(recipe: model.recipe, maxLongEdge: 768)
                still.source = photo
                let committed = try await bytes(model.engine.renderStill(still))
                check(committed == revised, "accepted pixels")
                model.undo()
                check(model.recipe == original, "undo")
                let restored = try await bytes(model.engine.renderStill(StillRequest(
                    recipe: model.recipe,
                    maxLongEdge: 768,
                )))
                check(before == restored, "undo pixels")
                print("PASS", live, "adjustment, compare, revise, accept once and undo")
            }
        }
        if let live, urls.count >= 3 {
            guard let response else { throw CocoaError(.fileReadCorruptFile) }
            try await batchReview(model, urls: urls, reply: response, service: live)
        }
        guard let other = urls.first(where: { $0 != photo }) else { throw CocoaError(.fileNoSuchFile) }
        model.select(other)
        _ = try await call("current_photo", denied: true)
        try await wait("second frame") { model.info?.url == other && !model.isLoading && model.hasFrame }
        check(session.code == nil && !NSApp.isActive, "revocation")
        print("PASS desktop MCP · five reads, preview bound, authorization, history, switch, inactive")
    }

    /// Replay only numeric adjustments against private RAW copies. This path never invokes a provider.
    static func batchReview(_ model: EditorModel, urls: [URL], reply: Data, service: String = "agy") async throws {
        let baseline = model.recipe
        model.selectAllPhotos()
        try await wait("selection") { model.selectedCount == urls.count && DesktopSession.available(model) }
        let session = DesktopSession()
        try session.authorize(model, service: service, preview: false, suggestions: true)
        let verifyGroups = ProcessInfo.processInfo.environment["REDLAMP_QA_GROUPS"] == "1"
        if verifyGroups {
            let reference = try await session.review.loadReference(urls[1])
            try await session.review.match(reference: reference)
            try await session.review.prepareBatch()
            let preview = session.review.batch
            check(preview.groups.count == 2 && preview.items.count == 5, "expected two lighting groups")
            check(preview.items.filter(\.outlier).count == 1, "expected one exposure outlier")
            for item in preview.items where item.outlier || item.group != 1 {
                check(!preview.included.contains(item.id), "automatic selection outside reviewed light")
            }
            preview.selectSuggested(in: 2, include: true)
            check(
                preview.items.filter { $0.group == 2 }.allSatisfy { preview.included.contains($0.id) },
                "second group",
            )
            preview.selectSuggested(in: 2, include: false)
            session.stop()
            check(model.recipe == baseline && preview.items.isEmpty, "disconnect")
            try session.authorize(model, service: service, preview: false, suggestions: true)
        }
        let request: UUID
        if verifyGroups || ProcessInfo.processInfo.environment["REDLAMP_QA_STYLE"] == "1" {
            let image = try await session.review.loadReference(urls[1])
            try await session.review.match(reference: image)
            guard let draft = session.review.draft else { throw CocoaError(.fileReadCorruptFile) }
            request = draft.id
        } else {
            request = UUID()
            try await session.review.propose(id: request) { _ in reply }
        }
        try await session.review.prepareBatch()
        let batch = session.review.batch
        let rows = batch.items
        check(rows.count == urls.count && rows.count >= 3 && model.recipe == baseline, "selection or preview")
        for (i, row) in rows.enumerated() {
            print(
                "review",
                i,
                Int(((row.sharpness ?? -1) * 100).rounded()),
                row.pick,
                row.reduced,
                row.clipBefore,
                row.clipAfter,
                batch.included.contains(row.id),
            )
            print("group", row.group, row.difference, row.outlier)
            check(
                row.base[.temperature] == row.candidate[.temperature] && row.base[.tint] == row.candidate[.tint],
                "WB changed",
            )
            check(!row.clipping || !batch.included.contains(row.id), "clipped preselection")
        }
        let store = SidecarStore(locator: model.library.sidecars.locator)
        guard let exception = rows.last(where: { verifyGroups ? $0.outlier : $0.id.url != model.selection }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        for item in rows {
            batch.include(item, item.id != exception.id)
        }
        let included = batch.included
        check(included.count == rows.count - 1, "empty edit")
        try session.review.applyBatch()
        try await wait("apply") { model.settingsSync.progress == nil }
        check(
            model.settingsSync.canUndoAssistantBatch && model.settingsSync.changedCount == included.count,
            "missing edits",
        )
        for item in rows {
            let edit = item.id.url == model.selection ? model.recipe : store.load(for: item.id.url)?
                .recipe ?? EditRecipe()
            check(
                edit == (included.contains(item.id) ? item.candidate : item.base),
                "preview differs from committed recipe",
            )
        }
        model.undoSync()
        try await wait("undo") { model.settingsSync.progress == nil }
        var restored = model.recipe
        if restored != baseline {
            restored.exposureAnchor = baseline.exposureAnchor
            check(restored != baseline, "undo added an exposure anchor")
        }
        check(model.recipe == baseline, "open undo")
        check(!model.settingsSync.canUndoAssistantBatch, "batch still undoable")
        for item in rows where item.id.url != model.selection {
            check(store.load(for: item.id.url) == nil, "background undo or excluded photo")
        }
        session.stop()
        try session.authorize(model, service: service, preview: false, suggestions: true)
        do {
            try await session.review.propose(id: request) { _ in reply }
            check(false, "accepted a replay after undo")
        } catch AdjustmentReview.Failure.busy {
            check(session.review.draft == nil && model.recipe == baseline, "stale draft")
        }
        check(!NSApp.isActive, "batch activated window")
        print("PASS reviewed batch", included.count, "applied and undone, one excluded")
    }

    /// For live services run on the synthetic test charts only. Print numeric differences, no prompts or paths.
    static func referenceReview(_ model: EditorModel, urls: [URL]) async throws {
        let live = ProcessInfo.processInfo.environment["REDLAMP_LIVE_PROVIDER"]
        if live != nil {
            guard urls.allSatisfy({ $0.pathExtension == "png" }), model.info?.pixelSize.width == 1024 else {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
        let session = DesktopSession()
        try session.authorize(model, service: live ?? "agy", preview: false, suggestions: true)
        defer { session.stop() }
        let base = model.recipe, count = model.history.count
        let reference = try await session.review.loadReference(urls[1])
        try await session.review.match(reference: reference, instruction: "保留明暗层次，参考目标照片的反差与色彩浓度。", service: live)
        guard let draft = session.review.draft, let key = draft.fields.first,
              draft.reference != nil, let before = draft.before.dataProvider?.data,
              let after = draft.after.dataProvider?.data
        else { throw CocoaError(.fileReadCorruptFile) }
        check((before as Data) != (after as Data) && model.recipe == base, "reference previews")
        for field in draft.fields {
            print("target", field.rawValue, draft.recipe[field])
        }
        let value = (draft.recipe[key] + draft.base[key]) / 2
        try await session.review.revise(key, to: value)
        check(session.review.draft?.recipe[key] == value, "reference revision")
        session.review.reject()
        check(
            session.review.draft == nil && model.recipe == base && model.history.count == count,
            "reference rejection",
        )
        try await session.review.match(reference: reference)
        check(session.review.accept(), "local retry")
        model.undo()
        check(model.recipe == base && !NSApp.isActive, "undo")
        print("PASS reference comparison, revision, rejection, local retry and undo")
    }
}
