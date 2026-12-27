import CoreGraphics
import Foundation
import RedlampEngine
import RedlampEngineAPI
import RedlampServices

private struct PreviewSource: ImageDecoding {
    let image: DecodedImage
    func decode(_ url: URL) throws -> DecodedImage {
        guard image.info.url == url else { throw BayerFailure.unsupported }
        return image
    }
}

struct PreviewFrame: Sendable {
    let viewport: SensorRegion
    let image: CGImage
    let fallback: Bool
    let inferred, reused: Int
    let reusedRenderer: Bool
}

/// One session per original. Never reuse model output across photos or sensor calibrations.
actor DenoiseSession {
    private let raw: DecodedImage
    private let modelURL: URL
    private var model: PMRID?
    private var recent: [(TileKey, [Quad])] = []
    private(set) var inferences = 0
    private var hits = 0
    private var prepared: (area: SensorRegion, renderer: Prepared)?

    init(raw: DecodedImage, modelURL: URL) {
        var source = raw
        source.noiseProfile = raw.noise
        self.raw = source
        self.modelURL = modelURL
    }

    func reset() {
        prepared = nil; recent.removeAll(); model = nil
    }

    private func read(_ key: TileKey, cache: Bool) throws -> [Quad] {
        try Task.checkCancellation()
        if cache, let index = recent.firstIndex(where: { $0.0 == key }) {
            hits += 1
            let item = recent.remove(at: index)
            recent.append(item)
            return item.1
        }
        let tile = try SensorTile(raw, left: key.x, top: key.y, mirrorTail: true)
        if model == nil {
            model = try PMRID(url: modelURL)
        }
        guard let model else { throw BayerFailure.invalidModel }
        try Task.checkCancellation()
        let output = try autoreleasepool { try tile.denoise(with: model) }
        try Task.checkCancellation()
        inferences += 1
        if cache {
            if recent.count == 12 {
                recent.removeFirst()
            }
            recent.append((key, output))
        }
        return output
    }

    /// A cancelled or failed run never publishes a partially modified mosaic.
    func process(_ viewport: SensorRegion?, progress: (@Sendable (TileKey) -> Void)? = nil) throws -> TileResult {
        try Task.checkCancellation()
        if viewport == nil {
            recent.removeAll(); prepared = nil
        }
        do {
            let grid = try MosaicGrid(raw)
            let area = try viewport.map { try grid.coverage($0.footprint(in: raw, margin: 256)) } ?? SensorRegion(raw)
            let output = try grid.compose(raw, area: area) { key in
                let values = try read(key, cache: viewport != nil)
                progress?(key)
                return values
            }
            try Task.checkCancellation()
            return TileResult(image: output, fallback: nil)
        } catch {
            try Task.checkCancellation()
            if error is CancellationError {
                throw error
            }
            recent.removeAll()
            return TileResult(image: raw, fallback: error)
        }
    }

    func preview(
        _ viewport: SensorRegion,
        progress: (@Sendable (TileKey) -> Void)? = nil,
    ) async throws -> PreviewFrame {
        try Task.checkCancellation()
        let required = try viewport.footprint(in: raw)
        if let prepared, required.x.clamped(to: prepared.area.x) == required.x,
           required.y.clamped(to: prepared.area.y) == required.y {
            let image = try await prepared.renderer.draw(viewport)
            return PreviewFrame(
                viewport: viewport,
                image: image,
                fallback: false,
                inferred: 0,
                reused: 0,
                reusedRenderer: true,
            )
        }
        let coverage = try MosaicGrid(raw).coverage(viewport.footprint(in: raw, margin: 256))
        prepared = nil
        let before = (inferences, hits)
        let result = try process(viewport, progress: progress)
        let counts = (inferences - before.0, hits - before.1)
        let renderer = try await Prepared.open(result)
        let image = try await renderer.draw(viewport)
        if result.fallback == nil {
            prepared = (coverage, renderer)
        }
        return PreviewFrame(
            viewport: viewport,
            image: image,
            fallback: result.fallback != nil,
            inferred: counts.0,
            reused: counts.1,
            reusedRenderer: false,
        )
    }

    static func render(_ result: TileResult, viewport: SensorRegion) async throws -> CGImage {
        try await Prepared.open(result).draw(viewport)
    }
}

private struct Prepared: Sendable {
    let engine: RedlampEngine
    let recipe: EditRecipe
    let width, height: Int

    static func open(_ result: TileResult) async throws -> Prepared {
        try Task.checkCancellation()
        let source = result.image
        let engine = try RedlampEngine(decoder: PreviewSource(image: source), lensProfiles: .user)
        let info = try await engine.open(source.info.url)
        try Task.checkCancellation()
        guard let wb = info.asShotWhiteBalance,
              let sliders = result.sliders else { throw BayerFailure.invalidCalibration }
        var recipe = EditRecipe()
        recipe[.temperature] = wb.temperature
        recipe[.tint] = wb.tint
        recipe[.noiseLuminance] = sliders.luminance
        recipe[.noiseColor] = sliders.color
        return Prepared(engine: engine, recipe: recipe, width: source.width, height: source.height)
    }

    func draw(_ viewport: SensorRegion) async throws -> CGImage {
        try Task.checkCancellation()
        var recipe = recipe
        recipe.crop = CropRect(
            left: Double(viewport.x.lowerBound) / Double(width),
            top: Double(viewport.y.lowerBound) / Double(height),
            right: Double(viewport.x.upperBound) / Double(width),
            bottom: Double(viewport.y.upperBound) / Double(height),
        )
        let image = try await engine.renderStill(StillRequest(
            recipe: recipe,
            colorSpace: .displayP3,
            bitsPerComponent: 16,
            purpose: .export,
        ))
        try Task.checkCancellation()
        guard image.width == viewport.x.count, image.height == viewport.y.count else { throw BayerFailure.wrongCrop }
        return image
    }
}

/// One in flight and just the latest pending drag. No stale frame can cross the main actor.
@MainActor final class PreviewQueue {
    private let session: DenoiseSession
    private var running: Task<Void, Never>?
    private var pending: SensorRegion?
    private(set) var cancelled = 0
    var progress: (@Sendable (TileKey) -> Void)?
    var display: (Result<PreviewFrame, Error>) -> Void = { _ in }

    init(session: DenoiseSession) {
        self.session = session
    }

    func request(_ region: SensorRegion) {
        if let running {
            pending = region
            running.cancel()
        } else {
            start(region)
        }
    }

    func cancel() {
        pending = nil; running?.cancel()
    }

    func wait() async {
        while let running {
            await running.value
        }
    }

    private func start(_ region: SensorRegion) {
        running = Task { [weak self, session, progress] in
            let result: Result<PreviewFrame, Error>
            do { result = try await .success(session.preview(region, progress: progress)) }
            catch { result = .failure(error) }
            guard let self else { return }
            running = nil
            if Task.isCancelled {
                cancelled += 1
            } else {
                display(result)
            }
            if let next = pending {
                pending = nil
                start(next)
            }
        }
    }
}
