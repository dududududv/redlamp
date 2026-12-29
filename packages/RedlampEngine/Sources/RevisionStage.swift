import Foundation
import RedlampEngineAPI
import RedlampServices
import Synchronization

/// An edit made before its photo's raw stages last changed (`RawRevision`) renders from a variant:
/// the photo's decoded image built again at the edit's revision, with its own pyramid and maps
/// (`SessionBuilder.variant(of:at:)`). The variant stands in for the photo for that edit
/// everywhere after it: its retouched copies, Detail, the develop kernel, its masks and Auto.
///
/// A photo serves every edit whose revision builds the same pyramid for it: one nothing clipped
/// in, with nothing below black, serves every edit, and has no variants. Its state is behind
/// `lock`: renders ask on the render queue, Auto elsewhere.
final class RevisionStage: @unchecked Sendable {
    private let builder: SessionBuilder
    private let lock = NSLock()
    private var variants: [ImageSession] = []
    private var builds = 0

    /// A normal raw revision must never satisfy an AI request or vice versa.
    /// Only the current and comparison strengths need GPU variants. Share one
    /// full-strength UInt16 mosaic between adjustments, never the float tiles.
    private struct Denoised {
        let session: ImageSession
        let strength: Double
        let revision: RawRevision
        let standalone: Bool

        func matches(_ recipe: EditRecipe) -> Bool {
            recipe.isOn(.detail) && recipe[.aiDenoise] == strength && recipe.rawRevision == revision
                && recipe.usesAIDenoiseOnly(.ready) == standalone
        }
    }

    private var denoised: [Denoised] = []
    private var prediction: (photo: ImageSession, standalone: Bool, samples: [UInt16])?

    /// At most twelve predictions (~72 MiB). A partial session is never inserted into
    /// the full-image cache used by export, analysis or comparison.
    private final class Work {
        weak var photo: ImageSession?
        let model: PMRID
        let standalone: Bool
        var recent: [(TileKey, [Quad])] = []

        init(_ photo: ImageSession, builder: SessionBuilder, standalone: Bool) throws {
            self.standalone = standalone
            self.photo = photo
            model = try PMRID(url: builder.denoiseModelURL)
        }

        func read(_ key: TileKey, raw: DecodedImage, preview: Bool, check: () throws -> Void) throws -> [Quad] {
            try check()
            if let index = recent.firstIndex(where: { $0.0 == key }) {
                let tile = recent.remove(at: index)
                recent.append(tile)
                return tile.1
            }
            let pixels = try autoreleasepool {
                try SensorTile(raw, left: key.x, top: key.y, mirrorTail: true).denoise(
                    with: model,
                    standalone: standalone,
                )
            }
            try check()
            if preview {
                if recent.count == 12 {
                    recent.removeFirst()
                }
                recent.append((key, pixels))
            }
            return pixels
        }
    }

    private var work: Work?

    private func processing(_ photo: ImageSession, standalone: Bool) throws -> Work {
        if let work, work.photo === photo, work.standalone == standalone {
            return work
        }
        work = nil
        let next = try Work(photo, builder: builder, standalone: standalone)
        work = next
        return next
    }

    func viewport(_ request: RenderRequest, base: ImageSession, check: () throws -> Void) throws -> ImageSession? {
        let photo = base.photo
        let recipe = request.recipe
        guard request.region != nil, recipe.isOn(.detail), recipe[.aiDenoise] > 0,
              photo.info.aiDenoise == .ready, let source = photo.rawSource else { return nil }
        lock.lock()
        defer { lock.unlock() }
        let standalone = recipe.usesAIDenoiseOnly(.ready)
        guard prediction?.photo !== photo || prediction?.standalone != standalone,
              let visible = try? SensorRegion.visible(
                  request,
                  raw: source.decoded,
                  lens: photo.lensCorrection(for: recipe),
              )
        else { return nil }
        let grid = try MosaicGrid(source.decoded)
        let area = try grid.coverage(visible)
        guard area != SensorRegion(source.decoded) else { return nil }
        try check()
        let raw = SensorTile.rebuild(source.decoded, samples: source.decoded.samples, noise: source.noise)
        let work = try processing(photo, standalone: standalone)
        let result = try grid.compose(raw, area: area) { key in
            try work.read(key, raw: raw, preview: true, check: check)
        }
        try check()
        let samples = Self.blend(raw.samples, result.samples, strength: recipe[.aiDenoise])
        let image = SensorTile.rebuild(raw, samples: samples, noise: source.noise)
        return try builder.variant(of: photo, at: recipe.rawRevision, denoised: image)
    }

    private func filtered(_ recipe: EditRecipe, photo: ImageSession, check: () throws -> Void) throws -> ImageSession {
        lock.lock()
        defer { lock.unlock() }
        if let hit = denoised.first(where: { $0.session.photo === photo && $0.matches(recipe) }) {
            return hit.session
        }
        guard let source = photo.rawSource else { throw BayerFailure.unsupported }
        // A service-backed image materialises samples on access. Do this once,
        // rather than copying a 61 MP array for every tile.
        let raw = SensorTile.rebuild(source.decoded, samples: source.decoded.samples, noise: source.noise)
        let standalone = recipe.usesAIDenoiseOnly(.ready)
        if prediction?.photo !== photo || prediction?.standalone != standalone {
            prediction = nil
            let active = try processing(photo, standalone: standalone)
            let result = try MosaicGrid(raw).compose(raw, area: SensorRegion(raw)) { key in
                try active.read(key, raw: raw, preview: false, check: check)
            }
            try check()
            prediction = (photo, standalone, result.samples)
            work = nil
        }
        guard let prediction else { throw BayerFailure.invalidPrediction }
        let strength = recipe[.aiDenoise]
        let samples = Self.blend(raw.samples, prediction.samples, strength: strength)
        let image = SensorTile.rebuild(raw, samples: samples, noise: source.noise)
        guard let variant = try builder.variant(of: photo, at: recipe.rawRevision, denoised: image)
        else { throw BayerFailure.unsupported }
        if denoised.count == 2 {
            denoised.removeFirst()
        }
        denoised.append(Denoised(
            session: variant,
            strength: strength,
            revision: recipe.rawRevision,
            standalone: standalone,
        ))
        return variant
    }

    static func blend(_ source: [UInt16], _ target: [UInt16], strength: Double) -> [UInt16] {
        guard strength > 0 else { return source }
        guard strength < 100 else { return target }
        let amount = Float(strength / 100)
        var result = source
        for i in result.indices {
            let original = Float(source[i])
            result[i] = UInt16((original + (Float(target[i]) - original) * amount).rounded())
        }
        return result
    }

    init(builder: SessionBuilder) {
        self.builder = builder
    }

    /// The variants kept, for tests.
    var keptVariants: [ImageSession] {
        lock.withLock { variants }
    }

    /// Variants built so far, for tests.
    var variantsBuilt: Int {
        lock.withLock { builds }
    }

    /// The session `recipe` renders from: `session` when it serves the edit's raw revision, otherwise
    /// the photo or its variant at that revision, built the first time it's asked for.
    func session(
        for recipe: EditRecipe,
        base session: ImageSession,
        check: () throws -> Void = {},
    ) throws -> ImageSession {
        if recipe.isOn(.detail), recipe[.aiDenoise] > 0, session.photo.info.aiDenoise == .ready {
            do {
                return try autoreleasepool { try filtered(recipe, photo: session.photo, check: check) }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw EngineError.renderFailed(String(localized: "AI Denoise failed. Check the local PMRID v1 model."))
            }
        }
        let revision = recipe.rawRevision
        guard !session.serves(revision) else { return session }
        let photo = session.photo
        guard !photo.serves(revision) else { return photo }
        lock.lock()
        defer { lock.unlock() }
        if let variant = variants.first(where: { $0.photo === photo && $0.serves(revision) }) {
            return variant
        }
        guard let variant = try builder.variant(of: photo, at: revision) else { return photo }
        variants.append(variant)
        builds += 1
        return variant
    }

    /// Lets go of the variants of photos other than `session`'s; of every one when it's nil.
    func keepOnly(_ session: ImageSession?) {
        let photo = session?.photo
        lock.withLock {
            variants.removeAll { $0.photo !== photo }
            denoised.removeAll { $0.session.photo !== photo }
            if work?.photo !== photo {
                work = nil
            }
            if prediction?.photo !== photo {
                prediction = nil
            }
        }
    }

    /// Lets go of the variants of `session`'s photo that none of `recipes` renders from, returning
    /// them so the stages that worked on them can let go too.
    func keep(for recipes: [EditRecipe], of session: ImageSession) -> [ImageSession] {
        let photo = session.photo
        let revisions = Set(recipes.map(\.rawRevision))
        let unused = { (variant: ImageSession) in
            variant.photo === photo && !revisions.contains(where: variant.serves)
        }
        return lock.withLock {
            var dropped = variants.filter(unused)
            denoised.removeAll { entry in
                guard entry.session.photo === photo, !recipes.contains(where: entry.matches) else { return false }
                dropped.append(entry.session)
                return true
            }
            if !recipes.contains(where: { $0.isOn(.detail) && $0[.aiDenoise] > 0 }) {
                if prediction?.photo === photo {
                    prediction = nil
                }
                if work?.photo === photo {
                    work = nil
                }
            }
            variants.removeAll(where: unused)
            return dropped
        }
    }
}

/// The raw revision each photo's edit renders with, when the editor knows it before the photo is
/// built: the photo is then built at that revision, so an older edit needs no variant. A photo
/// without one is built at the current revision, and an older edit falls back to its variant.
final class ExpectedRevisions: Sendable {
    private let revisions = Mutex<[URL: RawRevision]>([:])

    func expect(_ revision: RawRevision, for url: URL) {
        revisions.withLock { $0[url] = revision }
    }

    func revision(for url: URL) -> RawRevision {
        revisions.withLock { $0[url] } ?? .current
    }
}
