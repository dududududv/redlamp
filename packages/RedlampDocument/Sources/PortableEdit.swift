import CryptoKit
import Foundation
import RedlampEngineAPI

/// The complete allowlist for edit exchange. Never encode a Sidecar, a profile file, a security
/// bookmark or a file URL here. Local fields stay with the original document on each device.
public struct PortableEdit: Codable, Equatable, Sendable {
    public enum Failure: Error, Equatable {
        case invalid, unrelated, conflict, missingProfile, unsupportedProcess, unsupportedMask
    }

    public struct Look: Codable, Equatable, Sendable {
        private let builtinID: String?
        public var builtin: BuiltInBaseLook? {
            builtinID.flatMap(BuiltInBaseLook.init(rawValue:))
        }

        private let fingerprint: Data?
        public let amount: Double

        public init(_ reference: BaseLookReference) {
            builtinID = BuiltInBaseLook(reference: reference)?.rawValue
            amount = reference.amount
            if builtinID == nil {
                let fields = [reference.id, String(reference.version), reference.contentHash ?? ""]
                fingerprint = Data(SHA256.hash(data: Data(fields.map { "\($0.utf8.count):\($0)" }.joined().utf8)))
            } else {
                fingerprint = nil
            }
        }

        public func resolve(among available: [BaseLookReference]) throws -> BaseLookReference {
            guard valid else { throw Failure.invalid }
            if let builtin {
                return builtin.reference.withAmount(amount)
            }
            guard let match = available.first(where: { Look($0).fingerprint == fingerprint }) else {
                throw Failure.missingProfile
            }
            return match.withAmount(amount)
        }

        fileprivate var valid: Bool {
            BaseLookReference.amountRange.contains(amount) &&
                (builtinID == nil ? fingerprint?.count == 32 : builtin != nil && fingerprint == nil)
        }
    }

    /// Only the simple pressure mask the mobile editor can create. Preserve local names
    /// by ID without exchanging free text or opaque component payloads.
    private struct Brush: Codable, Equatable, Sendable {
        let layer: UUID
        let component: UUID
        let stroke: BrushStroke
        let exposure: Double

        init?(_ mask: MaskLayer) {
            guard mask.components.count == 1, let part = mask.components.first,
                  case let .brush(value) = part.shape, value.strokes.count == 1,
                  let first = value.strokes.first else { return nil }
            layer = mask.id
            component = part.id
            stroke = first
            exposure = mask[.localExposure]
            guard rebuilt(name: mask.name) == mask else { return nil }
        }

        func rebuilt(name: String) -> MaskLayer {
            let part = MaskComponent(id: component, shape: .brush(BrushMask(strokes: [stroke])))
            return MaskLayer(id: layer, name: name, components: [part], adjustments: [.localExposure: exposure])
        }

        var valid: Bool {
            (1 ... 16384).contains(stroke.points.count)
                && (stroke.pressures.isEmpty || stroke.points.count == stroke.pressures.count)
                && stroke.points.allSatisfy { (0 ... 1).contains($0.x) && (0 ... 1).contains($0.y) }
                && stroke.pressures.allSatisfy { (0 ... 1).contains($0) }
                && (0.0001 ... 1).contains(stroke.size)
                && [stroke.feather, stroke.density, stroke.flow].allSatisfy { (0 ... 100).contains($0) }
                && ParameterID.localExposure.spec.range.contains(exposure)
        }
    }

    // Optional so pre-brush revisions retain exactly their original encoded identity.
    private var brushes: [Brush]?
    private var unsupportedMask: Bool?

    public static let parameters: [ParameterID] = [
        .exposure, .contrast, .highlights, .shadows, .whites, .blacks, .vibrance, .saturation,
    ]

    public let process: Int
    public var look: Look
    public var crop: CropRect
    public var treatment: Treatment
    public var rating: Int
    public var flag: PhotoFlag?
    private var adjustments: [String: Double]

    public init(_ sidecar: Sidecar) {
        let recipe = sidecar.recipe
        if !recipe.masks.isEmpty {
            let portable = recipe.masks.compactMap(Brush.init)
            if portable.count == recipe.masks.count {
                brushes = portable
            } else {
                unsupportedMask = true
            }
        }
        process = recipe.processVersion
        look = Look(recipe.baseLook)
        crop = recipe.crop
        treatment = recipe.treatment
        rating = sidecar.metadata?.rating ?? 0
        flag = sidecar.metadata?.flag
        adjustments = Dictionary(uniqueKeysWithValues: Self.parameters.map { ($0.rawValue, recipe[$0]) })
    }

    public subscript(key: ParameterID) -> Double {
        get { adjustments[key.rawValue] ?? key.spec.defaultValue }
        set { adjustments[key.rawValue] = newValue }
    }

    public func validate() throws {
        guard (1 ... EditRecipe.currentProcessVersion).contains(process) else { throw Failure.unsupportedProcess }
        guard unsupportedMask == nil else { throw Failure.unsupportedMask }
        if let brushes {
            guard (1 ... MaskLayer.maximumLayers).contains(brushes.count), brushes.allSatisfy(\.valid),
                  Set(brushes.map(\.layer)).count == brushes.count,
                  Set(brushes.map(\.component)).count == brushes.count else { throw Failure.invalid }
        }
        guard (0 ... 5).contains(rating), look.valid,
              crop.left >= 0, crop.top >= 0, crop.right <= 1, crop.bottom <= 1,
              crop.width > 0, crop.height > 0,
              adjustments.count == Self.parameters.count,
              Self.parameters.allSatisfy({ key in
                  guard let value = adjustments[key.rawValue] else { return false }
                  return key.spec.range.contains(value)
              }) else { throw Failure.invalid }
    }

    /// Apply only the portable fields. Never silently substitute a different local profile.
    public func applying(to local: Sidecar, profiles: [BaseLookReference] = []) throws -> Sidecar {
        try validate()
        guard local.recipe.masks.allSatisfy({ Brush($0) != nil }) else { throw Failure.unsupportedMask }
        var copy = local
        copy.recipe.masks = (brushes ?? []).map { brush in
            brush.rebuilt(name: local.recipe.masks.first { $0.id == brush.layer }?.name ?? "画笔")
        }
        copy.recipe.processVersion = process
        copy.recipe.baseLook = try look.resolve(among: profiles + [local.recipe.baseLook])
        copy.recipe.crop = crop
        copy.recipe.treatment = treatment
        for key in Self.parameters where copy.recipe[key] != self[key] {
            copy.recipe[key] = self[key]
        }
        var metadata = local.metadata ?? PhotoMetadata()
        metadata.rating = rating
        metadata.flag = flag
        copy.metadata = metadata.isEmpty ? nil : metadata
        return copy
    }

    fileprivate func merging(_ other: Self, since base: Self) throws -> Self {
        func pick<T: Equatable>(_ a: T, _ b: T, _ ancestor: T) throws -> T {
            if a == b || b == ancestor {
                return a
            }
            if a == ancestor {
                return b
            }
            throw Failure.conflict
        }
        guard process == other.process, process == base.process else { throw Failure.conflict }
        var result = self
        result.brushes = try pick(brushes, other.brushes, base.brushes)
        result.look = try pick(look, other.look, base.look)
        result.crop = try pick(crop, other.crop, base.crop)
        result.treatment = try pick(treatment, other.treatment, base.treatment)
        result.rating = try pick(rating, other.rating, base.rating)
        result.flag = try pick(flag, other.flag, base.flag)
        for key in Self.parameters {
            result[key] = try pick(self[key], other[key], base[key])
        }
        return result
    }
}

/// An immutable revision graph per asset. Timestamps never decide which edit survives.
/// Both peers derive the same revision for an automatic merge, including after an offline retry.
public struct EditReplica: Sendable {
    public struct Revision: Codable, Identifiable, Equatable, Sendable {
        public let id: Data
        public let generation: Int
        public let edit: PortableEdit
        fileprivate let parents: [Data]
    }

    private struct Record: Codable {
        let asset: UUID
        let parents: [Data]
        let edit: PortableEdit
    }

    private struct Envelope: Codable {
        let schema: Int
        let asset: UUID
        let revisions: [Revision]
    }

    public let asset: UUID
    private var nodes: [Data: Revision] = [:]
    private var tips: Set<Data> = []
    public var heads: [Revision] {
        tips.compactMap { nodes[$0] }.sorted { $0.id.lexicographicallyPrecedes($1.id) }
    }

    public init(asset: UUID, initial: PortableEdit) throws {
        self.asset = asset
        try append(initial, parents: [])
    }

    public mutating func commit(_ edit: PortableEdit) throws {
        guard tips.count == 1, let head = heads.first else { throw PortableEdit.Failure.conflict }
        if edit != head.edit {
            try append(edit, parents: [head.id])
        }
    }

    /// A user decision joins the branches without deleting their original revisions.
    public mutating func resolve(choosing id: Data) throws {
        guard tips.count > 1, tips.contains(id), let chosen = nodes[id] else { throw PortableEdit.Failure.invalid }
        try append(chosen.edit, parents: heads.map(\.id))
    }

    public func joining(_ other: Self) throws -> Self {
        guard asset == other.asset else { throw PortableEdit.Failure.unrelated }
        var result = self
        result.nodes.merge(other.nodes) { first, _ in first }
        result.tips.formUnion(other.tips)
        for node in result.nodes.values {
            result.tips.subtract(node.parents)
        }
        let branches = result.heads
        guard branches.count == 2 else { return result }
        let a = branches[0], b = branches[1]
        let common = result.ancestors(a.id).intersection(result.ancestors(b.id))
        // With more than one merge base we cannot infer intent. Keep both copies.
        var bases = common
        for id in common {
            bases.subtract(result.nodes[id]?.parents ?? [])
        }
        guard bases.count == 1, let id = bases.first, let base = result.nodes[id] else { return result }
        do {
            let merged = try a.edit.merging(b.edit, since: base.edit)
            try result.append(merged, parents: [a.id, b.id])
        } catch PortableEdit.Failure.conflict {
            return result
        }
        return result
    }

    private func ancestors(_ id: Data) -> Set<Data> {
        var pending = [id], seen: Set<Data> = []
        while let next = pending.popLast() {
            if seen.insert(next).inserted {
                pending += nodes[next]?.parents ?? []
            }
        }
        return seen
    }

    private mutating func append(_ edit: PortableEdit, parents: [Data]) throws {
        try edit.validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let payload = try encoder.encode(Record(asset: asset, parents: parents, edit: edit))
        let id = Data(SHA256.hash(data: payload))
        let generation = (parents.compactMap { nodes[$0]?.generation }.max() ?? 0) + 1
        nodes[id] = Revision(id: id, generation: generation, edit: edit, parents: parents)
        tips.subtract(parents)
        tips.insert(id)
    }

    public func encoded() throws -> Data {
        let ordered = nodes.values.sorted {
            $0.generation == $1.generation ? $0.id.lexicographicallyPrecedes($1.id) : $0.generation < $1.generation
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let bytes = try encoder.encode(Envelope(schema: 1, asset: asset, revisions: ordered))
        guard bytes.count <= Self.byteLimit else { throw PortableEdit.Failure.invalid }
        return bytes
    }

    private static let byteLimit = 16 * 1024 * 1024

    public init(decoding data: Data) throws {
        guard data.count <= Self.byteLimit else { throw PortableEdit.Failure.invalid }
        let input = try JSONDecoder().decode(Envelope.self, from: data)
        guard input.schema == 1, !input.revisions.isEmpty else { throw PortableEdit.Failure.invalid }
        asset = input.asset
        for node in input.revisions {
            guard nodes[node.id] == nil, node.id.count == 32,
                  node.parents.allSatisfy({ nodes[$0] != nil }),
                  node.parents == Set(node.parents).sorted(by: { $0.lexicographicallyPrecedes($1) }) else {
                throw PortableEdit.Failure.invalid
            }
            try append(node.edit, parents: node.parents)
            guard nodes[node.id] == node else { throw PortableEdit.Failure.invalid }
        }
    }
}
