import CoreGraphics
import Foundation
import Observation
import RedlampDocument
import RedlampEngineAPI
import RedlampLibrary

/// Expand one reviewed adjustment entirely locally. Neither the selection nor the individual
/// edits leave this process. Only the approved deltas are transferred, never masks or metadata.
@MainActor @Observable
public final class AdjustmentBatch {
    public struct Item: Identifiable {
        public let id: PhotoAddress
        public let base: EditRecipe
        public let candidate: EditRecipe
        public let fields: [ParameterID]
        public let before, after: CGImage
        public let clipBefore, clipAfter: Double
        public let focus: PhotoSharpness.Focus
        public internal(set) var sharpness: Float?
        public internal(set) var pick = false
        public internal(set) var group = 0
        public internal(set) var difference = 0.0
        public var outlier: Bool {
            abs(difference) > 1.25
        }

        public var suggested: Bool {
            !edited && !fields.isEmpty && !clipping && !outlier
        }

        public let reduced: Bool
        public let edited: Bool
        public var clipping: Bool {
            clipAfter > clipBefore + 0.001
        }
    }

    /// The active photo anchors group 1. Preserve the selection's original order
    /// in items so a selection change always invalidates confirmation.
    public var groups: [Int] {
        Set(items.map(\.group)).sorted()
    }

    public func selectSuggested(in group: Int, include: Bool) {
        for item in items where item.group == group {
            if include {
                if item.suggested {
                    included.insert(item.id)
                }
            } else {
                included.remove(item.id)
            }
        }
    }

    public private(set) var items: [Item] = []
    public private(set) var included = Set<PhotoAddress>()
    public private(set) var preparing = false
    public private(set) var completed = 0
    private var ticket = UUID()
    private typealias Failure = AdjustmentReview.Failure

    public func reset() {
        ticket = UUID()
        items = []
        included = []
        preparing = false
        completed = 0
    }

    public func include(_ item: Item, _ selected: Bool) {
        guard items.contains(where: { $0.id == item.id && !$0.fields.isEmpty }) else { return }
        if selected {
            included.insert(item.id)
        } else {
            included.remove(item.id)
        }
    }

    func apply(_ model: EditorModel) throws {
        guard model.allowsBatchEdits, !preparing, !included.isEmpty, model.settingsSync.progress == nil,
              items.map(\.id) == model.selectedAddresses else { throw Failure.stale }
        let selected = items.filter { included.contains($0.id) }
        let changes = Dictionary(uniqueKeysWithValues: selected.map {
            ($0.id, SettingsSync.Reviewed(base: $0.base, candidate: $0.candidate))
        })
        model.settingsSync.run(
            .reviewed(changes),
            on: selected.map(\.id),
            title: String(localized: "Assistant batch"),
            done: model.written,
        )
    }

    func prepare(_ model: EditorModel, from draft: AdjustmentReview.Draft) async throws {
        try await prepare(
            model,
            base: draft.base,
            source: draft.base,
            target: draft.recipe,
            fields: draft.fields,
            referenceImage: draft.reference == nil ? nil : draft.before,
        )
    }

    func prepare(
        _ model: EditorModel,
        base original: EditRecipe,
        source: EditRecipe,
        target: EditRecipe,
        fields keys: [ParameterID],
        referenceImage: CGImage?,
        consent: (() -> Bool)? = nil,
    ) async throws {
        let photos = model.selectedAddresses
        guard (2 ... 64).contains(photos.count), Set(photos).count == photos.count,
              let worker = model.makeWorkerEngine?(), worker !== model.engine else { throw Failure.unavailable }
        reset()
        let token = ticket
        preparing = true
        defer {
            if token == ticket {
                preparing = false
            }
        }
        var rows = [Item](), measures = [PhotoSharpness](), lighting = [SceneLight]()
        guard let activeIndex = photos.firstIndex(where: { $0 == model.activeAddress }),
              keys.allSatisfy({ AdjustmentReview.controls.contains($0) }) else { throw Failure.invalid }
        let reference = try referenceImage.map { try SceneLight(image: $0, balance: model.info?.asShotWhiteBalance) }
        func check() throws {
            try Task.checkCancellation()
            guard consent?() ?? model.allowsBatchEdits, token == ticket, model.recipe == original,
                  model.selectedAddresses == photos,
                  model.settingsSync.progress == nil else { throw Failure.stale }
        }
        for photo in photos {
            try check()
            let active = photo == model.activeAddress
            let url = photo.url
            let base: EditRecipe
            if active {
                base = model.recipe
            } else if url == model.selection {
                guard let version = model.openSidecar[edit: photo.version] else { throw Failure.stale }
                base = version.recipe
            } else {
                await model.saves.wait(for: url)
                let store = model.settingsSync.store
                base = try await Task.detached {
                    guard store.protection(for: url) == nil else { throw Failure.unavailable }
                    let sidecar = try store.loadThrowing(for: url) ?? Sidecar(recipe: EditRecipe())
                    guard let edit = sidecar[edit: photo.version] else { throw Failure.stale }
                    return edit.recipe
                }.value
            }
            let measure = try await SharpnessReader.measure(url, imageSize: nil, scheduler: model.library.scheduler)
            try check()
            let engine = active ? model.engine : worker
            // Rows retain only the preview pair. Release the worker's sensor
            // buffers before opening the next RAW, including cancellation.
            defer {
                if !active {
                    worker.leaveDevelop(keepingActivePhoto: false)
                }
            }
            if !active, SupportedFormats.isRaw(url) {
                // As in batch export, don't keep speculative neighbors decoded
                // in the editor while the worker decodes those same RAWs.
                model.engine.leaveDevelop(keepingActivePhoto: true)
            }
            let balance: WhiteBalanceValue? = if active {
                model.info?.asShotWhiteBalance
            } else {
                try await engine.open(url).asShotWhiteBalance
            }
            try check()
            let before = try await Self.preview(engine, base, url)
            let initial = try Self.clipped(before)
            let scene = try SceneLight(image: before, balance: balance)
            lighting.append(scene)
            // Reference matching is relative to the active frame. Nudge only
            // small same-light variations. Never brighten an outlier blindly.
            let variation = (reference?.brightness ?? scene.brightness) - scene.brightness
            let compensate = !active && reference.map { scene.similar(to: $0) } == true && abs(variation) <= 1.25
            let anchor = await active ? model.anchored(base) : base.anchored(model.anchor(
                forPhotoAt: url,
                process: base.processVersion,
            ))
            func transfer(_ amount: Double) -> EditRecipe {
                var next = anchor
                for field in keys {
                    var delta = target[field] - (active ? original[field] : source[field])
                    if field == .exposure, compensate {
                        delta += max(-0.35, min(0.35, variation * 0.5))
                    }
                    let range = field.spec.range
                    next[field] = min(range.upperBound, max(range.lowerBound, base[field] + amount * delta))
                }
                return next
            }
            var next = transfer(1)
            var after = try await Self.preview(engine, next, url)
            var final = try Self.clipped(after)
            var reduced = false
            // Never weaken the photographer's reference. For another frame, offer half
            // strength only when it demonstrably recovers clipped pixels.
            if !active, final > initial + 0.001 {
                try check()
                let weaker = transfer(0.5)
                let alternative = try await Self.preview(engine, weaker, url)
                let risk = try Self.clipped(alternative)
                if risk < final {
                    next = weaker
                    after = alternative
                    final = risk
                    reduced = true
                }
            }
            try check()
            let fields = keys.filter { base[$0] != next[$0] }
            measures.append(measure)
            rows.append(Item(
                id: photo,
                base: base,
                candidate: next,
                fields: fields,
                before: before,
                after: after,
                clipBefore: initial,
                clipAfter: final,
                focus: measure.focus,
                reduced: reduced,
                edited:!active && !base.isPristine,
            ))
            completed = rows.count
        }
        for (offset, members) in SceneLight.groups(lighting, active: activeIndex).enumerated() {
            let ranked = SoftFrames.compare(members.map { measures[$0] })
            let values = members.map { lighting[$0].brightness }.sorted()
            let middle = (values[values.count / 2] + values[(values.count - 1) / 2]) / 2
            for (position, index) in members.enumerated() {
                rows[index].group = offset + 1
                rows[index].difference = lighting[index].brightness - middle
                rows[index].sharpness = ranked[position]?.relative
                rows[index].pick = ranked[position]?.verdict == .proposed
            }
        }
        try check()
        items = rows
        included = Set(rows.filter { $0.group == 1 && $0.suggested }.map(\.id))
    }

    private static func preview(_ engine: any EditingEngine, _ recipe: EditRecipe, _ url: URL) async throws -> CGImage {
        var request = StillRequest(recipe: recipe, maxLongEdge: 256)
        request.source = url
        let image = try await engine.renderStill(request)
        guard max(image.width, image.height) <= 256 else { throw Failure.invalid }
        return image
    }

    /// Fraction of 8-bit sRGB preview pixels at or within one code of any channel ceiling.
    nonisolated static func clipped(_ image: CGImage) throws -> Double {
        let w = image.width, h = image.height
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil,
                  width: w,
                  height: h,
                  bitsPerComponent: 8,
                  bytesPerRow: w * 4,
                  space: space,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue,
              ),
              let data = context.data else { throw Failure.invalid }
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        defer { withExtendedLifetime(context) {} }
        let bytes = data.assumingMemoryBound(to: UInt8.self)
        var clipped = 0
        for i in stride(from: 0, to: w * h * 4, by: 4)
            where max(bytes[i], bytes[i + 1], bytes[i + 2]) >= 254 {
            clipped += 1
        }
        return Double(clipped) / Double(w * h)
    }
}

/// Prefer the camera's illuminant over subject colors. Without a usable
/// as-shot value, normalized RGB casts are only a grouping hint.
struct SceneLight {
    let balance: WhiteBalanceValue?
    let brightness: Double
    let warm, tint: Double

    init(image: CGImage, balance: WhiteBalanceValue?) throws {
        let sample = try ToneSample(image)
        self.balance = balance.flatMap { value in
            (1500 ... 50000).contains(value.temperature) && value.tint.isFinite ? value : nil
        }
        let level = max(12, Double(sample.middle))
        brightness = 2.2 * log2((level + 14) / 142)
        warm = Double(sample.warmth) / level
        tint = Double(sample.tint) / level
    }

    func similar(to other: Self) -> Bool {
        switch (balance, other.balance) {
        case let (.some(a), .some(b)):
            abs(1_000_000 / a.temperature - 1_000_000 / b.temperature) <= 35 && abs(a.tint - b.tint) <= 15
        case (nil, nil):
            abs(warm - other.warm) <= 0.22 && abs(tint - other.tint) <= 0.18
        default: false
        }
    }

    static func groups(_ samples: [Self], active: Int) -> [[Int]] {
        var groups = [[active]]
        for index in samples.indices where index != active {
            // Complete linkage prevents a sequence of small shifts joining two distinct lights.
            if let match = groups.firstIndex(where: { group in
                group.allSatisfy { samples[index].similar(to: samples[$0]) }
            }) {
                groups[match].append(index)
            } else {
                groups.append([index])
            }
        }
        return groups
    }
}
