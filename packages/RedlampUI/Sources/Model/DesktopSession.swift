import CoreGraphics
import Darwin
import Foundation
import ImageIO
import Observation
import RedlampDocument
import RedlampEngineAPI
import UniformTypeIdentifiers

/// A capability for one editor selection. No URLs, metadata, masks or custom names cross the link.
@MainActor @Observable
public final class DesktopSession {
    public static let preference = "assistant.acceptRequests"
    public let review = AdjustmentReview()
    public private(set) var code: String?
    public private(set) var service = ""
    public private(set) var allowsPreview = false
    public private(set) var expires: Date?
    private weak var editor: EditorModel?
    private var link: DesktopLink?
    private var expiry: Task<Void, Never>?
    private var photos: [PhotoAddress] = []
    private var ids: [String] = []
    private var current = 0
    public struct Invitation: Identifiable, Sendable {
        public let id = UUID()
        let address: PhotoAddress
        public let service: String
        public let tool: String
        public let count: Int
        public let fileName: String
        public let canSuggest: Bool
        public let deadline = Date().addingTimeInterval(55)
        public let pid: pid_t
    }

    public struct Event: Identifiable {
        public let id = UUID()
        public let time = Date()
        public let client: String
        public let action: String
        public let failed: Bool
        fileprivate let session: UUID?
    }

    public private(set) var pending: Invitation?
    public private(set) var history: [Event] = []
    // A display-only identifier, independent of the IPC credential. Connection
    // events stay in the full log, outside the current session’s action list.
    private var activityID: UUID?
    var recentActions: ArraySlice<Event> {
        guard let activityID else { return [] }
        return history.prefix { $0.session == activityID }.prefix(5)
    }

    public private(set) var operation: String?
    public private(set) var external = false
    public private(set) var listening = false
    @ObservationIgnored private var inbox: DesktopLink?
    @ObservationIgnored private var inboxURL: URL?
    @ObservationIgnored private weak var host: EditorModel?
    @ObservationIgnored private var decision: CheckedContinuation<Data, Never>?
    @ObservationIgnored private var monitor: Task<Void, Never>?
    private static let clients = ["agy", "Codex", "Claude", "Cursor", "MCP"]

    public init() {
        review.onDecision = { [weak self] applied in
            self?.record(applied ? String(localized: "Adjustment applied") : String(localized: "Adjustment rejected"))
        }
    }

    public func runAssistant(local: Bool, perform: () async throws -> Void) async throws {
        guard let ticket = code, !external, operation == nil else { throw DesktopLink.Failure.unavailable }
        let action = local ? String(localized: "Local match") : String(localized: "Request adjustment suggestions")
        operation = action
        var completed = false
        defer {
            if code == ticket {
                operation = nil
                record(action, failed: !completed)
            }
        }
        try await perform()
        completed = true
    }

    // A turn is bound to a single photo. Each write consumes the current revision.
    // A response computed before an interruption can never write after handback.
    public enum Driver: String { case agent, user, input }
    public private(set) var driver: Driver?
    public private(set) var instruction: String?
    private var revision = UUID()
    /// A delayed local edit must never land under a different writer or sync policy.
    @ObservationIgnored private(set) var editEpoch = UUID()
    private var manualTurn: UUID?
    private var requests = Set<UUID>()
    private var writing = false
    private var startStep: UUID?
    private var started = Date()
    private var wroteAdjustments = false
    private var handoffBase: EditRecipe?
    private var previousLocks = Set<ParameterID>()
    private(set) var protected = Set<ParameterID>()
    private var needsRecipe = false
    private var needsImage = false
    private var lastStep: String?
    // Only layers created in this grant may be amended. Keep IDs private.
    private var localLayers: [MaskKind: MaskLayer] = [:]
    enum Ending: String {
        case finished, stopped, interrupted, expired, switched

        var label: String {
            switch self {
            case .finished: String(localized: "Editing complete")
            case .stopped: String(localized: "You stopped editing")
            case .interrupted: String(localized: "Connection interrupted")
            case .expired: String(localized: "Access expired")
            case .switched: String(localized: "Selection changed")
            }
        }
    }

    private(set) var ending: Ending?
    private var deliveredTask: UUID?
    @ObservationIgnored private weak var deliveryEditor: EditorModel?
    private var hasRestorableChanges = false
    var canRestore: Bool {
        guard let model = deliveryEditor else { return false }
        return hasRestorableChanges && model.canRestoreAgentRun
    }

    var canGrantControl: Bool {
        guard let host, let pending, pending.canSuggest, pending.address == host.openPhoto else { return false }
        return Self.available(host) && !host.isReadOnly && !host.isModalDialogOpen &&
            host.editStart == nil && !host.isFindingDust && host.lightroomConversion == nil &&
            host.settingsSync.progress == nil && host.history.indices.contains(host.historyIndex)
    }

    private(set) var before: EditRecipe?
    var historyMark: HistoryStep.Handoff? {
        guard driver != nil, let activityID, let startStep else { return nil }
        return .init(
            task: activityID,
            start: startStep,
            started: started,
            role: writing ? .agent : .manual,
            turn: writing ? nil : manualTurn,
            locked: writing || protected.isEmpty ? nil : protected.map(\.rawValue).sorted(),
        )
    }

    func dismissDelivery() {
        ending = nil
        deliveredTask = nil
        hasRestorableChanges = false
        deliveryEditor = nil
        wroteAdjustments = false
        before = nil
    }

    func restore(_ model: EditorModel) {
        if let deliveredTask {
            model.restoreAgentRun(deliveredTask)
        }
    }

    private func deliver(_ model: EditorModel, reason: Ending) {
        guard let task = activityID, model.activeAddress == photos[current] else { return }
        if model.history.indices.contains(model.historyIndex), model.history[model.historyIndex].handoff?.task == task {
            model.history[model.historyIndex].handoff?.outcome = reason.rawValue
            model.scheduleSave()
        }
        guard reason != .switched else { return }
        if model.editStart != nil, model.editHandoff?.task == task {
            model.editHandoff?.outcome = reason.rawValue
            return
        }
        showRun(task, in: model, reason: reason)
    }

    /// If control ended mid-gesture, present the delivery after recording its final value.
    func finishDelivery(_ mark: HistoryStep.Handoff, in model: EditorModel) {
        guard code == nil, let raw = mark.outcome, let reason = Ending(rawValue: raw),
              Self.currentPhotoReady(model) else { return }
        showRun(mark.task, in: model, reason: reason)
    }

    func revisit(_ run: EditorModel.AgentRun, in model: EditorModel) {
        guard code == nil, pending == nil, Self.currentPhotoReady(model),
              model.agentRecovery(run.id) != nil else { return }
        service = String(localized: "AI edits")
        showRun(run.id, in: model, reason: run.outcome.flatMap(Ending.init(rawValue:)) ?? .interrupted)
    }

    private func showRun(_ task: UUID, in model: EditorModel, reason: Ending) {
        ending = reason
        deliveredTask = task
        let recovery = model.agentRecovery(task)
        before = recovery?.before
        deliveryEditor = model
        hasRestorableChanges = recovery.map { $0.restored != model.recipe } ?? false
        withObservationTracking {
            _ = model.opening
            _ = model.selection
            _ = model.photoSelection
            _ = model.openVersion
            _ = model.history
            _ = model.recipe
        } onChange: { [weak self] in
            MainActor.assumeIsolated {
                if self?.deliveredTask == task {
                    self?.dismissDelivery()
                }
            }
        }
    }

    private func changeWriter() {
        editEpoch = UUID()
        editor?.cancelGenerativeFill()
        editor?.edgeBrushStrokes.removeAll()
    }

    private func pause(_ mode: Driver) {
        handoffBase = editor?.recipe
        previousLocks = protected
        manualTurn = UUID()
        driver = mode
        revision = UUID()
        editor?.assistantSliders.clear()
    }

    func takeOver() {
        guard driver == .agent else { return }
        pause(.user)
        record(String(localized: "You’re in control"))
    }

    func userEdited(from old: EditRecipe, to next: EditRecipe) {
        guard driver != nil, !writing, old != next else { return }
        if let plan = selectionPlan {
            cancelSelection(plan.id)
        }
        takeOver()
        guard let handoffBase else { return }
        let changed = ParameterID.assistantGlobal.filter { handoffBase[$0] != next[$0] }
        let locks = previousLocks.union(changed)
        if protected != locks {
            protected = locks
        }
    }

    func unlock(_ key: ParameterID) {
        guard protected.remove(key) != nil else { return }
        if manualTurn != nil {
            // Unlocking starts a new baseline for this field only, even if the next
            // manual value happens to equal the original agent value.
            handoffBase?[key] = editor?.recipe[key] ?? key.spec.defaultValue
        }
        previousLocks.remove(key)
        requireRefresh()
    }

    private func requireRefresh() {
        revision = UUID()
        needsRecipe = true
        needsImage = true
    }

    func handBack() {
        guard selectionPlan == nil else { return }
        guard driver == .user || driver == .input, let model = editor, valid(model),
              !model.isReadOnly, !model.isModalDialogOpen, model.editStart == nil else { return }
        requireRefresh()
        handoffBase = nil
        changeWriter()
        manualTurn = nil
        driver = .agent
        instruction = nil
        lastStep = nil
        record(String(localized: "Control returned"))
    }

    public var status: String {
        if driver == .user {
            return String(localized: "You’re in control")
        }
        if driver == .input {
            return String(localized: "Needs your input")
        }
        if driver == .agent {
            return operation ?? lastStep ?? String(localized: "Editing photo")
        }
        if pending != nil {
            return String(localized: "Awaiting permission")
        }
        if let ending {
            if before == nil && !wroteAdjustments {
                return ending.label + " · " + String(localized: "No agent adjustments")
            }
            return ending == .finished ? ending.label : ending.label + " · " + String(localized: "Changes kept")
        }
        if review.draft != nil {
            return String(localized: "Review adjustment")
        }
        if let operation {
            return operation
        }
        if review.rendering {
            return String(localized: "Preparing comparison…")
        }
        if code != nil {
            if let last = recentActions.first, external {
                return last.action + " · " + (last.failed ? String(localized: "Blocked") : String(localized: "Done"))
            }
            return String(localized: "Connected")
        }
        return listening ? String(localized: "Ask on connection") : String(localized: "Requests off")
    }

    public func clearHistory() {
        history.removeAll()
    }

    private func record(_ action: String, failed: Bool = false) {
        history.insert(
            Event(client: pending?.service ?? service, action: action, failed: failed, session: activityID),
            at: 0,
        )
        history = Array(history.prefix(40))
    }

    public func listen(_ model: EditorModel, at url: URL = DesktopLink.inbox) throws {
        guard inbox == nil else { return }
        let listener = try DesktopLink(peerRequest: { [weak self] data, pid in
            guard let self else { return Self.failure("Editor closed") }
            return await invitation(data, pid: pid)
        })
        try Data(listener.code.utf8).write(to: url, options: .atomic)
        host = model
        inboxURL = url
        inbox = listener
        listening = true
    }

    public func disableRequests() {
        listening = false
        if external || pending != nil {
            stop()
        }
        if let inboxURL, let inbox, (try? String(contentsOf: inboxURL, encoding: .utf8)) == inbox.code {
            try? FileManager.default.removeItem(at: inboxURL)
        }
        inbox = nil
        inboxURL = nil
        host = nil
    }

    private func invitation(_ data: Data, pid: pid_t) async -> Data {
        guard listening, let model = host, code == nil, pending == nil,
              Self.available(model), let address = model.openPhoto, !model.isModalDialogOpen else {
            return Self.failure("Open the selected photo or version in Develop and finish any active session first.")
        }
        guard let fields = try? JSONDecoder().decode([String: String].self, from: data),
              let client = fields["client"], let tool = fields["tool"], ["current_photo", "selection"].contains(tool)
        else { return Self.failure("Invalid access request") }
        let name = switch client.lowercased() {
        case "codex", "codex-mcp-client", "codex_cli_rs", "codex-app-server": "Codex"
        case "agy", "antigravity": "agy"
        case "claude", "claude-code", "claude-ai": "Claude"
        case "cursor": "Cursor"
        default: "MCP"
        }
        let item = Invitation(
            address: address,
            service: name,
            tool: tool,
            count: model.selectedCount,
            fileName: model.info?.fileName ?? "",
            canSuggest: !model.isReadOnly,
            pid: pid,
        )
        pending = item
        record(String(localized: "Access requested"))
        withObservationTracking {
            _ = model.selection
            _ = model.photoSelection
            _ = model.openVersion
            _ = model.opening
            _ = model.info
        } onChange: { [weak self] in
            MainActor.assumeIsolated { self?.decline(item.id) }
        }
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                guard let self else { return }
                if Darwin.kill(pid, 0) != 0 {
                    stop(.interrupted)
                    return
                }
                if pending?.id == item.id, item.deadline <= Date() {
                    decline(item.id)
                    return
                }
            }
        }
        return await withCheckedContinuation { decision = $0 }
    }

    public func decline(_ id: UUID) {
        guard pending?.id == id else { return }
        record(String(localized: "Request declined or expired"), failed: true)
        monitor?.cancel()
        pending = nil
        decision?.resume(returning: Self.failure("Request declined or expired"))
        decision = nil
    }

    public func allow(_ id: UUID, preview: Bool, control: Bool) {
        guard let item = pending, item.id == id else { return }
        guard let host, listening, item.deadline > Date(), Darwin.kill(item.pid, 0) == 0,
              host.openPhoto == item.address, !host.isModalDialogOpen,
              !control || canGrantControl
        else { decline(id); return }
        do {
            try start(host, service: item.service, preview: preview, suggestions: false, pid: item.pid)
            if control {
                driver = .agent
                started = Date()
                startStep = host.history[host.historyIndex].id
                changeWriter()
                revision = UUID()
            }
            let reply = try JSONEncoder().encode(["grant": code])
            pending = nil
            decision?.resume(returning: reply)
            decision = nil
        } catch { decline(id) }
    }

    /// The library can select a virtual copy while Develop still holds the original.
    static func currentPhotoReady(_ model: EditorModel) -> Bool {
        guard let open = model.openPhoto else { return false }
        return !model.isLoading && model.errorMessage == nil && open == model.activeAddress
    }

    public static func available(_ model: EditorModel) -> Bool {
        currentPhotoReady(model) && (1 ... 64).contains(model.selectedCount) && model.hasReadSelection
    }

    public func authorize(_ model: EditorModel, service: String, preview: Bool, suggestions: Bool = false) throws {
        guard pending == nil, !external else { throw DesktopLink.Failure.unavailable }
        stop()
        try start(model, service: service, preview: preview, suggestions: suggestions, pid: nil)
    }

    private func start(_ model: EditorModel, service: String, preview: Bool, suggestions: Bool, pid: pid_t?) throws {
        guard Self.available(model), let active = model.activeAddress,
              Self.clients.contains(service) else { throw DesktopLink.Failure.unavailable }
        let addresses = model.selectedAddresses
        guard let index = addresses.firstIndex(of: active), addresses.count == model.selectedCount else {
            throw DesktopLink.Failure.unavailable
        }
        let ticket = UUID()
        let connection = try DesktopLink(peerRequest: { [weak self] request, peer in
            guard let self, pid == nil || peer == pid,
                  ids.first == ticket.uuidString else { return Self.failure("Session expired") }
            return await respond(request)
        })
        if suggestions {
            review.begin(model)
        }
        dismissDelivery()
        batchReceipt = nil
        editor = model
        photos = addresses
        current = index
        ids = addresses.indices.map { $0 == 0 ? ticket.uuidString : UUID().uuidString }
        self.service = service
        external = pid != nil
        record(external ? String(localized: "Access granted") : String(localized: "Assistant started"))
        activityID = UUID()
        allowsPreview = preview
        link = connection
        code = connection.code
        expires = Date().addingTimeInterval(900)
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(900)) } catch { return }
            self?.stop(.expired)
        }
        // Observe changes, not just the next request. Navigating A → B → A must invalidate A's ticket.
        withObservationTracking {
            _ = model.selection
            _ = model.photoSelection
            _ = model.openVersion
            _ = model.opening
            _ = model.info
            if suggestions {
                _ = model.recipe
            }
        } onChange: { [weak self] in
            MainActor.assumeIsolated {
                if self?.ids.first == ticket.uuidString {
                    self?.stop(.switched)
                }
            }
        }
    }

    public func stop() {
        stop(.stopped)
    }

    func stop(_ reason: Ending) {
        if driver != nil, let editor {
            changeWriter()
            manualTurn = nil
            deliver(editor, reason: reason)
            record(reason.label, failed: reason == .interrupted)
        }
        driver = nil
        instruction = nil
        protected = []
        previousLocks = []
        handoffBase = nil
        startStep = nil
        needsRecipe = false
        needsImage = false
        requests = []
        localLayers = [:]
        selectionPlan?.batch.reset()
        selectionPlan = nil
        lastStep = nil
        if let pending {
            decline(pending.id)
        }
        activityID = nil
        if code != nil {
            record(String(localized: "Disconnected"))
        }
        operation = nil
        external = false
        monitor?.cancel()
        monitor = nil
        review.reset()
        expiry?.cancel()
        expiry = nil
        link = nil
        editor = nil
        code = nil
        photos = []
        ids = []
        expires = nil
        allowsPreview = false
    }

    private static func failure(_ reason: String) -> Data {
        (try? JSONSerialization.data(withJSONObject: ["error": reason])) ?? Data()
    }

    private func valid(_ model: EditorModel) -> Bool {
        editor === model && expires.map { $0 > Date() } == true &&
            Self.available(model) && photos == model.selectedAddresses && photos.indices.contains(current)
            && model.activeAddress == photos[current]
    }

    private func respond(_ request: Data) async -> Data {
        guard let ticket = code, let object = try? JSONSerialization.jsonObject(with: request) as? [String: Any],
              let name = object["name"] as? String else { return Self.failure("Invalid request") }
        if name == "agent_status", let args = object["arguments"] as? [String: Any], args.isEmpty,
           let driver, let editor, valid(editor) {
            return (try? JSONSerialization.data(withJSONObject: [
                "driver": driver.rawValue, "revision": revision.uuidString,
                "protected": protected.map(\.rawValue).sorted(), "needsRecipe": needsRecipe, "needsImage": needsImage,
            ])) ?? Self.failure("Unavailable")
        }
        if driver == .user || driver == .input {
            return Self
                .failure(
                    "Paused for user control. Poll agent_status. After handback read current_recipe and preview again.",
                )
        }
        let action: String
        switch name {
        case "request_batch": action = String(localized: "Request batch preview")
        case "apply_mask": action = String(localized: "Adjusting mask")
        case "apply_adjustments": action = String(localized: "Adjusting sliders")
        case "request_user_action": action = String(localized: "Needs your input")
        case "finish_edit": action = String(localized: "Deliver edits")
        case "current_photo": action = String(localized: "Read current photo ID")
        case "selection": action = String(localized: "Read selection IDs")
        case "current_recipe": action = String(localized: "Read adjustment values")
        case "histogram": action = String(localized: "Analyze histogram")
        case "preview": action = String(localized: "Request JPEG preview")
        case "propose_adjustment": action = String(localized: "Propose adjustment")
        default: return Self.failure("Unknown operation")
        }
        if name == "propose_adjustment", operation != nil || review.rendering || review.draft != nil {
            return Self
                .failure("Another operation is pending. Wait for review and send all slider targets in one proposal.")
        }
        guard operation == nil else { return Self.failure("Editor busy") }
        operation = action
        let result = await execute(request)
        guard code == ticket else { return Self.failure("Session expired") }
        operation = nil
        let reply = try? JSONSerialization.jsonObject(with: result) as? [String: Any]
        let failed = reply == nil || reply?["error"] != nil
        let edit = name == "apply_adjustments" || name == "apply_mask"
        if driver == .agent, failed {
            lastStep = name == "preview" || name == "histogram" ? String(localized: "Preview unavailable") :
                String(localized: "Request blocked")
        } else if driver == .agent, !edit {
            lastStep = String(localized: "Waiting for next step")
        }
        record(edit && !failed ? lastStep ?? action : action, failed: failed)
        if name == "finish_edit", !failed {
            stop(.finished)
        }
        return result
    }

    /// Requests never render neighbors. Only the local "Preview" button can start
    /// the worker. No thumbnail, name, mask or neighbor recipe crosses the link.
    struct SelectionPlan: Identifiable {
        let id: UUID
        let count: Int
        let base, source, target: EditRecipe
        let keys: [ParameterID]
        let batch: AdjustmentBatch
    }

    private(set) var selectionPlan: SelectionPlan?
    private(set) var batchError = false
    private var batchReceipt: UUID?

    func showsBatchResult(in model: EditorModel) -> Bool {
        guard let batchReceipt, code == nil, pending == nil else { return false }
        let sync = model.settingsSync
        return (sync.progress != nil || sync.canUndoAssistantBatch || sync.report != nil) && sync
            .lastBatch == batchReceipt
    }

    func dismissBatchResult() {
        batchReceipt = nil
    }

    private func currentPlan(_ id: UUID, _ model: EditorModel) -> Bool {
        guard let plan = selectionPlan, plan.id == id, driver == .input, valid(model),
              !model.isReadOnly, model.recipe == plan.base, model.editStart == nil,
              !model.isModalDialogOpen, model.settingsSync.progress == nil else { return false }
        return true
    }

    func previewSelection(_ id: UUID) async {
        guard let model = editor, let plan = selectionPlan, currentPlan(id, model),
              plan.batch.items.isEmpty, !plan.batch.preparing else { return }
        batchError = false
        record(String(localized: "Preview selected photos"))
        do {
            try await plan.batch.prepare(
                model,
                base: plan.base,
                source: plan.source,
                target: plan.target,
                fields: plan.keys,
                referenceImage: nil,
                consent: { self.currentPlan(id, model) },
            )
        } catch {
            if selectionPlan?.id == id {
                batchError = true
            }
        }
    }

    func cancelSelection(_ id: UUID) {
        guard selectionPlan?.id == id else { return }
        selectionPlan?.batch.reset()
        selectionPlan = nil
        record(String(localized: "Batch declined"))
        // Require an explicit handback after refusal.
        driver = .user
    }

    @discardableResult func applySelection(_ id: UUID) -> Bool {
        guard let model = editor, let plan = selectionPlan, currentPlan(id, model),
              !plan.batch.preparing, !plan.batch.included.isEmpty,
              plan.batch.items.map(\.id) == photos else { return false }
        // Revoke the remote capability before the reviewed settings enter the sync queue.
        selectionPlan = nil
        record(String(localized: "Assistant batch"))
        stop(.finished)
        do {
            try plan.batch.apply(model)
            dismissDelivery()
            batchReceipt = model.settingsSync.lastBatch
            return true
        } catch {
            record(String(localized: "Request blocked"), failed: true)
            return false
        }
    }

    private func adjustMask(
        _ kind: MaskKind,
        values: [ParameterID: Double],
        token: UUID,
        model: EditorModel,
    ) async throws -> Data {
        let original = model.recipe
        let grant = code
        let turn = revision
        let index = model.historyIndex
        let step = model.history[index].id
        var next = original
        var layer: MaskLayer
        if let prior = localLayers[kind] {
            guard original.masks.contains(prior) else { return Self.failure("Mask changed by user.") }
            layer = prior
        } else {
            guard original.masks.count < MaskLayer.maximumLayers, model.aiMaskProgress == nil,
                  model.canCreateMask(kind), await model.engine.modelNeeded(for: kind) == nil,
                  code == grant, revision == turn, valid(model) else { return Self.failure("Local mask unavailable.") }
            let found: [AIMask]
            do {
                found = try await model.engine.computeMasks(MaskRequest(kind: kind, combined: kind == .people))
            } catch MaskComputationError.nothingFound {
                return Self.failure("No matching mask.")
            }
            guard !found.isEmpty, found.count <= MaskLayer.maximumComponents,
                  found.allSatisfy({ $0.kind == kind }) else { return Self.failure("No matching mask.") }
            layer = MaskLayer(name: kind.name, components: found.map { MaskComponent(shape: .ai($0), operation: .add) })
        }
        guard grant == code, revision == turn, driver == .agent, valid(model), !model.isReadOnly,
              model.editStart == nil, !model.isModalDialogOpen, model.recipe == original,
              model.historyIndex == index, model.history.indices.contains(index), model.history[index].id == step,
              model.aiMaskProgress == nil, !Task.isCancelled else { return Self.failure("Selection or edit changed") }
        for (key, value) in values {
            layer[key] = key.spec.quantize(value)
        }
        if let i = next.masks.firstIndex(where: { $0.id == layer.id }) {
            next.masks[i] = layer
        } else {
            guard !layer.adjustments.isEmpty else { return Self.failure("No changes") }
            next.masks.append(layer)
        }
        guard next != original else { return Self.failure("No changes") }
        requests.insert(token)
        localLayers[kind] = layer
        revision = UUID()
        wroteAdjustments = true
        writing = true
        defer { writing = false }
        let title = String(localized: "AI edits") + " · " + kind.name
        model.commit(next, .mask(kind), title, autoSyncs: false)
        lastStep = title
        return try JSONSerialization.data(withJSONObject: [
            "applied": true,
            "revision": revision.uuidString,
            "target": kind.rawValue,
        ])
    }

    private func writable(_ key: ParameterID, model: EditorModel) -> Bool {
        guard key.spec.availability.isLive else { return false }
        if key == .temperature || key == .tint {
            return model.info?.supportsWhiteBalance == true
        }
        if let panel = SwitchablePanel(holding: key) {
            return model.recipe.isOn(panel)
        }
        return true
    }

    private func execute(_ request: Data) async -> Data {
        guard let model = editor, valid(model),
              let object = try? JSONSerialization.jsonObject(with: request) as? [String: Any],
              let tool = object["name"] as? String,
              let args = object["arguments"] as? [String: Any] else { return Self.failure("Session expired") }
        let id = ids[current]
        let recipe = model.recipe
        let turn = revision
        let result: [String: Any]
        do {
            switch tool {
            case "current_photo" where args.isEmpty:
                result = [
                    "photo": id,
                    "selectionCount": ids.count,
                    "previewAllowed": allowsPreview,
                    "service": service,
                    "suggestionsAllowed": review.enabled,
                    "controlAllowed": driver == .agent,
                    "revision": revision.uuidString,
                ]
            case "selection" where args.isEmpty:
                result = ["active": id, "photos": ids]
            case "current_recipe" where args.count == 1 && args["photo"] as? String == id:
                needsRecipe = false
                let values = Dictionary(uniqueKeysWithValues: ParameterID.allCases.map { ($0.rawValue, recipe[$0]) })
                result = [
                    "photo": id,
                    "process": recipe.processVersion,
                    "treatment": recipe.treatment.rawValue,
                    "whiteBalance": recipe.whiteBalanceMode.rawValue,
                    "ranges": Dictionary(uniqueKeysWithValues: ParameterID.assistantGlobal.filter { writable(
                        $0,
                        model: model,
                    ) }.map {
                        ($0.rawValue, [$0.spec.range.lowerBound, $0.spec.range.upperBound])
                    }),
                    "protected": protected.map(\.rawValue).sorted(), "parameters": values,
                    "revision": revision.uuidString,
                ]
            case "apply_adjustments", "apply_mask", "request_batch", "request_user_action", "finish_edit":
                guard driver == .agent, external, !model.isReadOnly, model.editStart == nil,
                      !model.isModalDialogOpen, args["photo"] as? String == id else {
                    return Self.failure("Current photo control required.")
                }
                guard args["revision"] as? String == revision.uuidString else {
                    return Self.failure("Stale revision. Read current_recipe and preview again.")
                }
                if tool == "finish_edit" {
                    guard args.count == 2 else { return Self.failure("Invalid finish") }
                    result = ["finished": true]
                } else if tool == "request_user_action" {
                    guard args.count == 3, let text = args["message"] as? String,
                          !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          text.count <= 160, text.utf8.count <= 640,
                          text.rangeOfCharacter(from: .controlCharacters) == nil else {
                        return Self.failure("Use one short plain-text instruction.")
                    }
                    instruction = text
                    pause(.input)
                    result = ["driver": "input", "paused": true]
                } else {
                    let local = tool == "apply_mask"
                    let allowed = local ? ParameterID
                        .assistantLocal :
                        (tool == "request_batch" ? ParameterID.assistantTone : ParameterID.assistantGlobal)
                    guard args.count == (local ? 5 : 4), let raw = args["request"] as? String,
                          let token = UUID(uuidString: raw), !requests.contains(token), requests.count < 256,
                          let items = args["adjustments"] as? [[String: Any]],
                          let data = try? JSONSerialization.data(withJSONObject: ["adjustments": items]),
                          let values = try? AdjustmentReview.parse(data, controls: allowed) else {
                        return Self.failure("Invalid, duplicate or exhausted slider request.")
                    }
                    guard !needsRecipe, !needsImage else {
                        return Self.failure("Read current_recipe and a fresh preview or histogram before editing.")
                    }
                    let conflicts = protected.intersection(values.keys).map(\.rawValue).sorted()
                    guard conflicts.isEmpty else {
                        return Self
                            .failure("Protected by user. Omit these fields and retry the whole group: " + conflicts
                                .joined(separator: ", "))
                    }
                    guard model.editStart == nil, model.history.indices.contains(model.historyIndex),
                          model.history.prefix(model.historyIndex + 1).contains(where: { $0.id == startStep }) else {
                        return Self.failure("History changed. End the session and request fresh access.")
                    }
                    if tool == "request_batch" {
                        guard (2 ... 64).contains(photos.count), model.settingsSync.progress == nil else {
                            return Self.failure("Select 2 to 64 photos and wait for sync.")
                        }
                        let source = activityID.flatMap { model.agentRecovery($0)?.restored } ?? recipe
                        var target = recipe
                        for (key, value) in values {
                            target[key] = key.spec.quantize(value)
                        }
                        let keys = allowed
                            .filter { values[$0] != nil && (source[$0] != target[$0] || recipe[$0] != target[$0]) }
                        guard !keys.isEmpty else { return Self.failure("No changes") }
                        requests.insert(token)
                        pause(.input)
                        batchError = false
                        selectionPlan = SelectionPlan(
                            id: UUID(),
                            count: photos.count,
                            base: recipe,
                            source: source,
                            target: target,
                            keys: keys,
                            batch: AdjustmentBatch(),
                        )
                        return try JSONSerialization.data(withJSONObject: [
                            "driver": "input",
                            "paused": true,
                            "pending": true,
                        ])
                    }
                    if local {
                        guard let target = args["target"] as? String, let kind = MaskKind(rawValue: target),
                              [.subject, .people, .sky].contains(kind)
                        else { return Self.failure("Invalid mask target") }
                        return try await adjustMask(kind, values: values, token: token, model: model)
                    }
                    var next = recipe
                    guard values.keys.allSatisfy({ writable($0, model: model) }) else {
                        return Self.failure("Unavailable parameter or disabled panel. See current_recipe ranges.")
                    }
                    let fields = ParameterID.assistantGlobal.filter { key in
                        values[key].map { key.spec.quantize($0) != recipe[key] } ?? false
                    }
                    guard !fields.isEmpty else { return Self.failure("No changes") }
                    for key in fields {
                        if let value = values[key] {
                            next[key] = key.spec.quantize(value)
                        }
                    }
                    if fields.contains(.temperature) || fields.contains(.tint) {
                        next.whiteBalanceMode = model.matchesAsShot(next) ? .asShot : .custom
                    }
                    if fields.contains(.lensDistortion) {
                        model.constrainCrop(&next)
                        guard next.crop == recipe.crop else { return Self.failure("Would change the manual crop.") }
                    }
                    requests.insert(token)
                    revision = UUID()
                    wroteAdjustments = true
                    writing = true
                    model.commit(next, .auto, String(localized: "AI edits · \(fields.count) sliders"), autoSyncs: false)
                    writing = false
                    model.assistantSliders.show(from: recipe, to: model.recipe, fields: fields)
                    let summary = fields.prefix(2).map { key in
                        "\(key.spec.label) \(key.spec.formatted(model.recipe[key]))"
                    }.joined(separator: " · ")
                    lastStep = fields.count > 2 ? summary + " · +\(fields.count - 2)" : summary
                    result = [
                        "applied": true,
                        "revision": revision.uuidString,
                        "values": Dictionary(uniqueKeysWithValues: fields
                            .map { ($0.rawValue, model.recipe[$0]) }),
                    ]
                }
            case "propose_adjustment":
                guard args.count == 3, review.enabled, args["photo"] as? String == id,
                      let raw = args["request"] as? String, let token = UUID(uuidString: raw),
                      let items = args["adjustments"] as? [[String: Any]] else {
                    return Self.failure("Proposals disabled or invalid request")
                }
                let payload = try JSONSerialization.data(withJSONObject: ["adjustments": items])
                try await review.propose(id: token) { _ in payload }
                result = ["photo": id, "pending": true, "request": raw]
            case "histogram", "preview":
                let preview = tool == "preview"
                guard args["photo"] as? String == id, args.count == (preview ? 2 : 1) else {
                    return Self.failure("Invalid scope or busy")
                }
                var size = 512
                if preview {
                    guard allowsPreview, let number = args["size"] as? NSNumber,
                          CFGetTypeID(number) != CFBooleanGetTypeID(), let pixels = args["size"] as? Int,
                          (64 ... 768).contains(pixels) else { return Self.failure("Preview denied or out of range") }
                    size = pixels
                }
                needsImage = true
                let image = try await render(model, recipe: recipe, size: size)
                guard valid(model), ids[current] == id, model.recipe == recipe, turn == revision else {
                    return Self.failure("Selection or edit changed")
                }
                if preview {
                    result = try ["photo": id, "jpeg": Self.jpeg(image), "width": image.width, "height": image.height]
                } else {
                    result = try ["photo": id, "bins": Self.histogram(image)]
                }
                needsImage = false
            default: return Self.failure("Unknown operation or photo outside authorization")
            }
            return try JSONSerialization.data(withJSONObject: result)
        } catch { return Self.failure("Editor unavailable") }
    }

    private func render(_ model: EditorModel, recipe: EditRecipe, size: Int) async throws -> CGImage {
        var request = StillRequest(recipe: recipe, maxLongEdge: size)
        request.source = photos[current].url
        let image = try await model.engine.renderStill(request)
        guard max(image.width, image.height) <= size else { throw DesktopLink.Failure.oversized }
        return image
    }

    /// Re-encode pixels alone. Never forward an embedded preview or its EXIF.
    private static func jpeg(_ image: CGImage) throws -> String {
        let data = NSMutableData()
        guard let file = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw DesktopLink.Failure.invalid }
        CGImageDestinationAddImage(file, image, [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
        guard CGImageDestinationFinalize(file) else { throw DesktopLink.Failure.invalid }
        // ImageIO adds an APP1 block even to a fresh sRGB context. Drop EXIF/XMP
        // and comments from this encoder's header, never search compressed pixels.
        let bytes = data as Data
        guard bytes.starts(with: [0xFF, 0xD8]) else { throw DesktopLink.Failure.invalid }
        var clean = Data(bytes.prefix(2))
        var offset = 2
        while offset + 4 <= bytes.count, bytes[offset] == 0xFF {
            let marker = bytes[offset + 1]
            if marker == 0xDA {
                clean.append(bytes[offset...])
                return clean.base64EncodedString()
            }
            let length = Int(bytes[offset + 2]) * 256 + Int(bytes[offset + 3])
            let end = offset + 2 + length
            guard length >= 2, end <= bytes.count else { throw DesktopLink.Failure.invalid }
            if marker != 0xE1, marker != 0xFE {
                clean.append(bytes[offset ..< end])
            }
            offset = end
        }
        throw DesktopLink.Failure.invalid
    }

    private static func histogram(_ image: CGImage) throws -> [String: [Int]] {
        var bytes = [UInt8](repeating: 0, count: 4 * image.width * image.height)
        try bytes.withUnsafeMutableBytes {
            guard let ctx = CGContext(
                data: $0.baseAddress,
                width: image.width,
                height: image.height,
                bitsPerComponent: 8,
                bytesPerRow: image.width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue,
            )
            else { throw DesktopLink.Failure.invalid }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        var bins = Array(repeating: Array(repeating: 0, count: 256), count: 4)
        for i in stride(from: 0, to: bytes.count, by: 4) {
            let r = Int(bytes[i]), g = Int(bytes[i + 1]), b = Int(bytes[i + 2])
            bins[0][r] += 1
            bins[1][g] += 1
            bins[2][b] += 1
            bins[3][(2126 * r + 7152 * g + 722 * b + 5000) / 10000] += 1
        }
        return ["red": bins[0], "green": bins[1], "blue": bins[2], "luminance": bins[3]]
    }
}
