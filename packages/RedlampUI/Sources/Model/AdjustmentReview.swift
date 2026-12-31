import AppKit
import CoreGraphics
import Foundation
import Observation
import RedlampDesign
import RedlampDocument
import RedlampEngineAPI
import RedlampLibrary

/// One proposed edit, never installed as a hover recipe or written to the document until accepted.
@MainActor @Observable
public final class AdjustmentReview {
    public nonisolated static let controls = ParameterID.assistantTone
    public enum Failure: Error { case unavailable, invalid, stale, busy, unchanged }
    public struct Draft {
        public let id: UUID
        public let base: EditRecipe
        public fileprivate(set) var recipe: EditRecipe
        public let reference: CGImage?
        public let before: CGImage
        public fileprivate(set) var after: CGImage
        public let fields: [ParameterID]
    }

    public private(set) var draft: Draft? {
        didSet {
            if let draft {
                model?.assistantSliders.show(draft, preview: true)
            } else if oldValue != nil {
                model?.assistantSliders.clear()
            }
        }
    }

    public private(set) var rendering = false
    public private(set) var enabled = false
    public let batch = AdjustmentBatch()
    @ObservationIgnored var onDecision: ((Bool) -> Void)?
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
        discard()
        enabled = false
        model = nil
        target = nil
        issued.removeAll()
    }

    public func reject() {
        if draft != nil {
            onDecision?(false)
        }
        discard()
    }

    private func discard() {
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

    /// Callers must explicitly opt into non-tone controls. Ignore no fields silently and never clamp an external edit.
    public nonisolated static func parse(
        _ data: Data,
        controls: [ParameterID] = ParameterID.assistantTone,
    ) throws -> [ParameterID: Double] {
        guard data.count <= 16384,
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              object.count == 1, let items = object["adjustments"] as? [[String: Any]],
              items.count <= controls.count else { throw Failure.invalid }
        guard !items.isEmpty else { throw Failure.unchanged }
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
        try await propose(id: id, reference: nil) { base, _ in try await make(base) }
    }

    public func loadReference(_ url: URL) async throws -> CGImage {
        guard let model, enabled, let image = await BurstPortrait.preview(url, scheduler: model.library.scheduler),
              enabled, !Task.isCancelled else { throw Failure.unavailable }
        return image
    }

    /// Local matching never starts a provider. Only an explicit send receives the
    /// aggregate numbers. The provider receives neither image nor a file URL.
    public func match(reference: CGImage, instruction: String = "", service: String? = nil) async throws {
        try await propose(id: UUID(), reference: reference) { base, before in
            guard let before else { throw Failure.invalid }
            let match = try ReferenceMatch(before, reference)
            guard let service else { return try match.local(base) }
            return try await AdjustmentProvider.suggest(instruction, for: base, service: service, match: match)
        }
    }

    private func propose(
        id: UUID,
        reference: CGImage?,
        make: @MainActor (EditRecipe, CGImage?) async throws -> Data,
    ) async throws {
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
        var initial: CGImage?
        if reference != nil {
            initial = try await preview(model, base)
            guard revision == ticket else { throw Failure.stale }
            _ = try requireEditor(base)
        }
        let values = try await Self.parse(make(base, initial))
        guard revision == ticket else { throw Failure.stale }
        _ = try requireEditor(base)
        var candidate = base
        for (field, value) in values {
            candidate[field] = value
        }
        let fields = Self.controls.filter { base[$0] != candidate[$0] }
        guard !fields.isEmpty else { throw Failure.unchanged }
        let before: CGImage = if let initial {
            initial
        } else {
            try await preview(model, base)
        }
        guard revision == ticket else { throw Failure.stale }
        _ = try requireEditor(base)
        let after = try await preview(model, candidate)
        guard revision == ticket else { throw Failure.stale }
        _ = try requireEditor(base)
        draft = Draft(
            id: id,
            base: base,
            recipe: candidate,
            reference: reference,
            before: before,
            after: after,
            fields: fields,
        )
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
        onDecision?(true)
        discard()
    }

    public var canAccept: Bool {
        guard !batch.preparing, batch.items.isEmpty else { return false }
        guard let draft, draft.recipe != draft.base,!rendering else { return false }
        return (try? requireEditor(draft.base)) != nil
    }

    @discardableResult public func accept() -> Bool {
        guard canAccept, let draft, let model else { return false }
        onDecision?(true)
        discard()
        remember(draft.id)
        model.commit(draft.recipe, .auto, String(localized: "Assistant adjustment"), autoSyncs: false)
        // Committing invalidates the selection capability. The short visual transition
        // belongs to the editor and starts after that synchronous teardown.
        model.assistantSliders.show(draft, preview: false)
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

/// Bounded display-space measurements. No source coordinates or metadata
/// survive this step. Ignore transparent padding when measuring a crop.
struct ToneSample: Sendable, Equatable {
    let low, middle, high, chroma, warmth, tint: Int
    var contrast: Int {
        high - low
    }

    var summary: String {
        "p10=\(low) p50=\(middle) p90=\(high) contrast=\(contrast) chroma=\(chroma) redMinusBlue=\(warmth) greenCast=\(tint)"
    }

    init(_ image: CGImage) throws {
        let edge = 64
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: edge,
                  height: edge,
                  bitsPerComponent: 8,
                  bytesPerRow: edge * 4,
                  space: space,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big
                      .rawValue,
              ),
              let data = ctx.data else { throw AdjustmentReview.Failure.invalid }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: edge, height: edge))
        defer { withExtendedLifetime(ctx) {} }
        let bytes = data.assumingMemoryBound(to: UInt8.self)
        var light = [Int](), color = 0, warm = 0, green = 0
        for i in stride(from: 0, to: edge * edge * 4, by: 4) where bytes[i + 3] >= 250 {
            let r = Int(bytes[i]), g = Int(bytes[i + 1]), b = Int(bytes[i + 2])
            light.append((54 * r + 183 * g + 19 * b) / 256)
            color += max(r, g, b) - min(r, g, b)
            warm += r - b
            green += g - (r + b) / 2
        }
        let count = light.count
        guard count > 0 else { throw AdjustmentReview.Failure.invalid }
        light.sort()
        low = light[count / 10]
        middle = light[count / 2]
        high = light[count * 9 / 10]
        chroma = color / count
        warmth = warm / count
        tint = green / count
    }
}

public struct ReferenceMatch: Sendable {
    let source, target: ToneSample

    init(_ before: CGImage, _ reference: CGImage) throws {
        source = try ToneSample(before)
        target = try ToneSample(reference)
    }

    var prompt: String {
        """
        Match the reference tone, contrast and color intensity conservatively.
        These are global sRGB summaries (0-255, signed casts). Preserve scene lighting,
        white balance and highlights. Do not compensate for subject color with exposure.
        Current: \(source.summary)
        Reference: \(target.summary)
        """
    }

    /// A local, conservative starting point. Casts are descriptive, never white balance edits.
    func local(_ base: EditRecipe) throws -> Data {
        var edits = [[String: Any]]()
        func add(_ field: ParameterID, _ delta: Double, limit: Double) {
            let range = field.spec.range
            let step = field.spec.step
            let amount = min(limit, max(-limit, (delta / step).rounded() * step))
            let value = min(range.upperBound, max(range.lowerBound, base[field] + amount))
            if value != base[field] {
                edits.append(["key": field.rawValue, "value": value])
            }
        }
        let mid = target.middle - source.middle
        let ev = Double(mid) / 96
        add(.exposure, ev, limit: mid < 0 ? 0.65 : min(0.65, Double(max(0, 247 - source.high)) / 64))
        add(.contrast, Double(target.contrast - source.contrast) * 0.35, limit: 22)
        add(.shadows, Double(target.low - source.low - mid) * 0.4, limit: 20)
        add(.highlights, Double(target.high - source.high - mid) * 0.4, limit: 20)
        add(.vibrance, Double(target.chroma - source.chroma) * 0.7, limit: 25)
        return try JSONSerialization.data(withJSONObject: ["adjustments": edits])
    }
}

/// One presentation clock for all the changed controls. Retain only normalized
/// positions, never the draft's images. Stationary rows don't observe the clock.
@MainActor @Observable
final class AssistantSliderMotion {
    private struct Move {
        let origin: Double
        let start: Double
        let target: Double
    }

    private let travel = 0.22
    private let fade = 0.30
    private var moves: [ParameterID: Move] = [:]
    private var preview = false
    private var elapsed = 0.0
    @ObservationIgnored private var animation: Task<Void, Never>?

    func highlights(_ panel: PanelID) -> Bool {
        !preview && !moves.isEmpty && panel.parameters.contains { moves[$0] != nil }
    }

    func indication(for field: ParameterID) -> SliderIndication? {
        guard let move = moves[field] else { return nil }
        let t = min(1, elapsed / travel)
        let progress = 1 - (1 - t) * (1 - t) * (1 - t)
        return SliderIndication(
            origin: move.origin,
            position: move.start + (move.target - move.start) * progress,
            preview: preview,
            opacity: preview ? 1 : min(1, max(0, (travel + fade - elapsed) / fade)),
        )
    }

    func clear() {
        animation?.cancel()
        animation = nil
        if !moves.isEmpty {
            moves = [:]
        }
    }

    func show(
        _ draft: AdjustmentReview.Draft,
        preview: Bool,
        reduceMotion: Bool = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
    ) {
        show(from: draft.base, to: draft.recipe, fields: draft.fields, preview: preview, reduceMotion: reduceMotion)
    }

    func show(
        from base: EditRecipe, to recipe: EditRecipe, fields: [ParameterID],
        preview: Bool = false, reduceMotion: Bool = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
    ) {
        var next: [ParameterID: Move] = [:]
        for field in fields where base[field] != recipe[field] {
            let spec = field.spec
            let origin = spec.position(for: base[field])
            let target = spec.position(for: recipe[field])
            let previous = preview == self.preview ? indication(for: field)?.position : nil
            next[field] = Move(origin: origin, start: previous ?? origin, target: target)
        }
        clear()
        guard !next.isEmpty else { return }
        self.preview = preview
        moves = next
        elapsed = reduceMotion ? travel : 0
        if reduceMotion, preview {
            return
        }
        let delay: Duration = reduceMotion ? .seconds(fade) : .milliseconds(16)
        let start = ContinuousClock.now
        animation = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: delay) } catch { return }
                guard let self, !Task.isCancelled else { return }
                let seconds = start.duration(to: .now) / .seconds(1)
                if advance(to: reduceMotion ? travel + fade : seconds) {
                    animation = nil
                    return
                }
            }
        }
    }

    /// Advance the whole batch once. A finished preview remains until the decision.
    @discardableResult
    func advance(to seconds: Double) -> Bool {
        guard seconds < (preview ? travel : travel + fade) else {
            if preview {
                elapsed = travel
            } else {
                moves = [:]
            }
            return true
        }
        elapsed = seconds
        return false
    }
}
