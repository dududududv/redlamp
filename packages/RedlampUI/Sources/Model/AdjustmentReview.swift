import CoreGraphics
import Foundation
import Observation
import RedlampDocument
import RedlampEngineAPI

/// One proposed edit, never installed as a hover recipe or written to the document until accepted.
@MainActor @Observable
public final class AdjustmentReview {
    public nonisolated static let controls: [ParameterID] = [
        .exposure, .contrast, .highlights, .shadows, .whites, .blacks, .texture, .clarity, .dehaze, .vibrance,
        .saturation,
    ]
    public enum Failure: Error { case unavailable, invalid, stale, busy }
    public struct Draft {
        public let id: UUID
        public let base: EditRecipe
        public fileprivate(set) var recipe: EditRecipe
        public let before: CGImage
        public fileprivate(set) var after: CGImage
        public let fields: [ParameterID]
    }

    public private(set) var draft: Draft?
    public private(set) var rendering = false
    public private(set) var enabled = false
    public let batch = AdjustmentBatch()
    private weak var model: EditorModel?
    private var target: PhotoAddress?
    private var issued = Set<UUID>()
    /// A disconnect can lose the acknowledgement after confirmation. Keep
    /// committed request IDs across reconnects, including after a local undo.
    private var committed = [UUID]()

    private func remember(_ id: UUID) {
        if committed.count == 64 {
            committed.removeFirst()
        }
        committed.append(id)
    }

    private var transaction: UUID?
    private var revision = UUID()

    func begin(_ editor: EditorModel) {
        reset()
        guard !editor.isReadOnly, editor.editStart == nil else { return }
        model = editor
        target = editor.activeAddress
        enabled = true
    }

    func reset() {
        reject()
        enabled = false
        model = nil
        target = nil
        issued.removeAll()
    }

    public func reject() {
        batch.reset()
        transaction = nil
        revision = UUID()
        rendering = false
        draft = nil
    }

    private func requireEditor(_ base: EditRecipe) throws -> EditorModel {
        guard let model, enabled, DesktopSession.available(model), model.activeAddress == target,
              model.recipe == base,!model.isReadOnly, model.editStart == nil,!Task.isCancelled
        else { throw Failure.stale }
        return model
    }

    /// Only scalar tone controls. Ignore no fields silently and never clamp an external edit.
    public nonisolated static func parse(_ data: Data) throws -> [ParameterID: Double] {
        guard data.count <= 16384,
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              object.count == 1, let items = object["adjustments"] as? [[String: Any]],
              !items.isEmpty, items.count <= controls.count else { throw Failure.invalid }
        var values: [ParameterID: Double] = [:]
        for item in items {
            guard item.count == 2, let key = item["key"] as? String, let field = ParameterID(rawValue: key),
                  controls.contains(field), values[field] == nil, let number = item["value"] as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue.isFinite,
                  field.spec.range.contains(number.doubleValue) else { throw Failure.invalid }
            values[field] = number.doubleValue
        }
        return values
    }

    /// Both app-initiated calls and MCP suggestions pass through this transaction.
    public func propose(id: UUID, make: @MainActor (EditRecipe) async throws -> Data) async throws {
        guard let editor = model else { throw Failure.unavailable }
        let base = editor.recipe
        let model = try requireEditor(base)
        guard transaction == nil, draft == nil, issued.count < 64,
              !committed.contains(id), issued.insert(id).inserted else { throw Failure.busy }
        transaction = id
        let ticket = UUID()
        revision = ticket
        rendering = true
        defer {
            if revision == ticket {
                rendering = false; transaction = nil
            }
        }
        let values = try await Self.parse(make(base))
        guard revision == ticket else { throw Failure.stale }
        _ = try requireEditor(base)
        var candidate = base
        for (field, value) in values {
            candidate[field] = value
        }
        let fields = Self.controls.filter { base[$0] != candidate[$0] }
        guard !fields.isEmpty else { throw Failure.invalid }
        let before = try await preview(model, base)
        guard revision == ticket else { throw Failure.stale }
        _ = try requireEditor(base)
        let after = try await preview(model, candidate)
        guard revision == ticket else { throw Failure.stale }
        _ = try requireEditor(base)
        draft = Draft(id: id, base: base, recipe: candidate, before: before, after: after, fields: fields)
    }

    public func revise(_ field: ParameterID, to value: Double) async throws {
        guard !batch.preparing, batch.items.isEmpty, var next = draft, next.fields.contains(field),
              field.spec.range.contains(value), value.isFinite else {
            throw Failure.invalid
        }
        let editor = try requireEditor(next.base)
        next.recipe[field] = value
        let ticket = UUID()
        revision = ticket
        rendering = true
        defer {
            if revision == ticket {
                rendering = false
            }
        }
        next.after = try await preview(editor, next.recipe)
        guard revision == ticket else { throw Failure.stale }
        _ = try requireEditor(next.base)
        draft = next
    }

    public var canPrepareBatch: Bool {
        guard let model, model.selectedCount > 1, model.settingsSync.progress == nil else { return false }
        return canAccept
    }

    public func prepareBatch() async throws {
        guard let draft, canPrepareBatch else { throw Failure.unavailable }
        try await batch.prepare(requireEditor(draft.base), from: draft)
    }

    public func applyBatch() throws {
        guard let draft else { throw Failure.stale }
        try batch.apply(requireEditor(draft.base))
        remember(draft.id)
        reject()
    }

    public var canAccept: Bool {
        guard !batch.preparing, batch.items.isEmpty else { return false }
        guard let draft, draft.recipe != draft.base,!rendering else { return false }
        return (try? requireEditor(draft.base)) != nil
    }

    @discardableResult public func accept() -> Bool {
        guard canAccept, let draft, let model else { return false }
        reject()
        remember(draft.id)
        model.commit(draft.recipe, .auto, String(localized: "Assistant adjustment"), autoSyncs: false)
        return true
    }

    private func preview(_ model: EditorModel, _ recipe: EditRecipe) async throws -> CGImage {
        guard let target else { throw Failure.stale }
        var request = StillRequest(recipe: recipe, maxLongEdge: 768)
        request.source = target.url
        let result = try await model.engine.renderStill(request)
        guard max(result.width, result.height) <= 768 else { throw Failure.invalid }
        return result
    }
}
