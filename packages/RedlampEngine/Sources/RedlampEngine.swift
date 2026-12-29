import CoreGraphics
import Foundation
import Metal
import MetalPerformanceShaders
import os
import RedlampEngineAPI
import RedlampKernels
import RedlampMasking
import RedlampServices
import Synchronization

/// The concrete rendering engine. UI code only ever sees it as an `EditingEngine`.
///
/// Threading: all GPU encoding runs on one dedicated serial queue, which owns the caches and
/// scratch textures. `render(_:)` only swaps the pending request, so a burst of slider events
/// collapses to the newest one. Stills wait in two lanes (previews before exports) and yield
/// between tiles, so the canvas never waits for more than a tile (see `yieldBetweenTiles`).
public final class RedlampEngine: EditingEngine, @unchecked Sendable {
    let device: any MTLDevice
    let queue: any MTLCommandQueue
    let kernels: KernelLibrary
    let renderQueue = DispatchQueue(label: "app.redlamp.engine.render", qos: .userInteractive)
    static let renderQueueKey = DispatchSpecificKey<Bool>()
    private let signposts = OSSignposter(subsystem: "app.redlamp.engine", category: .pointsOfInterest)

    private struct RenderState {
        var pending: RenderRequest?
        var isRunning = false
        /// The latest request, to render again when a retouched photo's maps are made again.
        var latest: RenderRequest?
    }

    private let session = Mutex<ImageSession?>(nil)
    /// The current photo's analysis render, for AI masks.
    let analysisCache = Mutex<AnalysisCache?>(nil)
    /// Segment Anything, once loaded, and the open photo's embedding.
    let segmenter = ModelSlot<SAMSegmenter>()
    let depthModel = ModelSlot<DepthEstimator>()
    let depthAnything3Model = ModelSlot<DepthAnything3>()
    let depthAnything3Cache = Mutex<(hash: String, result: DepthAnything3.Result)?>(nil)
    let objectEmbeddingCache = Mutex<(hash: String, embedding: SAMSegmenter.Embedding)?>(nil)
    /// SAM 3 for Landscape and people parts, once loaded; the open photo's encoding, and its
    /// class and part masks.
    let sam3Model = ModelSlot<SAM3Concepts>()
    let vitMatteModel = ModelSlot<ViTMatte>()
    let sam3Features = Mutex<(hash: String, features: SAM3Concepts.Features)?>(nil)
    let landscapeCache = Mutex<(hash: String, classes: [LandscapeClass: GrayMask])?>(nil)
    let peoplePartsCache = Mutex<(hash: String, parts: SAM3Concepts.PeopleParts)?>(nil)
    /// OWLv2, for things found by name, once loaded.
    let thingFinder = ModelSlot<OWLv2Detector>()
    /// Each person's matte for the open photo, solved per pixel, which their parts' edges take.
    let personMatteCache = Mutex<(hash: String, mattes: [GrayMask])?>(nil)
    /// Who People finds in the open photo (`peopleFound`).
    let peopleFoundCache = Mutex<(hash: String, people: [PersonFound])?>(nil)
    /// The Subject matte last solved, its edges per pixel, and what it was solved from. Background
    /// is its inverse bit for bit (`closedForm`, `vitMatteStrands`), so either gives the other.
    let subjectMatte = Mutex<(key: SubjectMatteKey, mask: ProvidedMask)?>(nil)
    /// The analysis render at the size masks are stored at.
    let matteCache = Mutex<AnalysisCache?>(nil)
    /// Set once the Masking tool has opened: photos opened after get their AI masks ready too.
    let masksWanted = Mutex(false)
    /// The warm-up started last, for tests to wait on.
    let warmUp = Mutex<Task<Void, Never>?>(nil)
    let analysisWork = Mutex(AnalysisWork())
    /// The analysis renders of the photos visited last, newest last.
    let keptAnalyses = Mutex<[KeptAnalysis]>([])
    /// The Segment Anything model whose decoder the warm-up has run once.
    let preparedDecoder = Mutex<ObjectIdentifier?>(nil)
    /// What generative fill runs on, once loaded, and the model folder it was loaded from.
    let generativeFiller = Mutex<(directory: URL, filler: any GenerativeFiller)?>(nil)

    func currentSession() -> ImageSession? {
        session.withLock { $0 }
    }

    /// The textures the stages and surface rings hold, for tests. On `renderQueue` only.
    var heldTextures: [any MTLTexture] {
        detailStage.heldTextures + masks.heldTextures
            + [surfaces, overviews, comparisons, comparisonOverviews].flatMap(\.textures)
    }

    /// How many AI mask models are loaded, for tests.
    var loadedMaskModels: Int {
        let loaded: [Any?] = [
            segmenter.model, depthModel.model, depthAnything3Model.model,
            sam3Model.model, vitMatteModel.model, thingFinder.model,
        ]
        return loaded.compactMap(\.self).count
    }

    let sessions: SessionCache
    private let worker: Bool
    private let previewSlot = PreviewSlot()

    /// A single opening can request a provisional frame. The cache's build
    /// closure also runs for neighbours, which must never start another preview.
    private final class PreviewSlot: Sendable {
        struct Request: Sendable {
            let id = UUID()
            let url: URL
            let enqueue: @Sendable (DecodedImage, SessionBuilder, UUID) -> Void
        }

        let current = Mutex<Request?>(nil)

        func deliver(_ decoded: DecodedImage, builder: SessionBuilder) {
            guard let request = current.withLock({ $0 }), request.url == decoded.info.url else { return }
            request.enqueue(decoded, builder, request.id)
        }

        func remove(_ id: UUID) {
            current.withLock { request in
                if request?.id == id {
                    request = nil
                }
            }
        }
    }

    private let lastPrefetch = Mutex<NavigationPrefetch>(NavigationPrefetch())
    /// Lets go of cached sessions when the system runs short of memory.
    private let memoryPressure: any DispatchSourceMemoryPressure
    private let openGeneration = Mutex<UInt64>(0)
    private let renderState = Mutex(RenderState())
    let stillLanes = Mutex(StillLanes())
    /// The stills being rendered, innermost last (a preview can run inside an export's yield).
    /// Owned by `renderQueue`.
    var runningStills: [StillJob] = []
    let thermalState: @Sendable () -> ProcessInfo.ThermalState
    private let continuation = Mutex<AsyncStream<RenderedFrame>.Continuation?>(nil)

    // Owned by `renderQueue`.
    let surfaces: SurfacePool
    private let histogramBuffer: any MTLBuffer
    /// Small whole-photo renders sent with region frames; they also feed the histogram.
    private let overviews: SurfacePool
    /// The request's comparison recipe gets its own rings, so a cached comparison is never
    /// overwritten by the main render.
    private let comparisons: SurfacePool
    private let comparisonOverviews: SurfacePool
    private var comparison: CachedComparison?
    /// The last region frame's overview and histogram, sent again while only the region moves.
    private var lastOverview: CachedOverview?
    private let detailStage: DetailStage
    let revisions: RevisionStage
    let expectedRevisions: ExpectedRevisions
    let retouch: RetouchStage
    let masks: MaskResources
    private let baseLooks: BaseLookRegistry
    /// The photographer's Adobe camera profiles, when the engine reads them.
    private let profileLooks: CameraProfileLooks?
    let stacks: FocusStackCache
    /// The stages that undo what they recorded for a command buffer that came to nothing.
    private let rollbacks: [any CommandBufferRollback]
    /// Output tile edge for stills, in pixels.
    let stillTile: Int
    /// The decoder's reader of capture settings and focus thumbnails; one that reads nothing
    /// when the decoder has none.
    public let files: any FileInspecting

    public convenience init() throws {
        try self.init(stillTile: 2048)
    }

    /// An engine that decodes photos with `decoder`, such as the Mac app's sandboxed decode service,
    /// corrects raws that carry no lens correction with the user's `lensProfiles`, and renders edits
    /// in the photographer's Adobe camera profiles from `cameraProfiles` (TON-51, TON-52).
    public convenience init(
        decoder: any ImageDecoding, lensProfiles: LCPProfileLibrary? = nil, cameraProfiles: CameraProfileLibrary? = nil,
        worker: Bool = false, denoiseModelURL: URL? = nil,
    ) throws {
        try self.init(
            stillTile: 2048,
            decoder: decoder,
            lensProfiles: lensProfiles,
            cameraProfiles: cameraProfiles,
            worker: worker, denoiseModelURL: denoiseModelURL,
        )
    }

    init(
        stillTile: Int,
        stackCache: URL = FocusStackCache.defaultRoot,
        decoder: any ImageDecoding = InProcessDecoder(),
        lensProfiles: LCPProfileLibrary? = nil,
        cameraProfiles: CameraProfileLibrary? = nil,
        worker: Bool = false,
        denoiseModelURL: URL? = nil,
        thermalState: @escaping @Sendable () -> ProcessInfo.ThermalState = { ProcessInfo.processInfo.thermalState },
    ) throws {
        self.stillTile = stillTile
        self.thermalState = thermalState
        files = decoder as? any FileInspecting ?? UnreadableFiles()
        renderQueue.setSpecific(key: Self.renderQueueKey, value: true)
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              // Background decodes get their own queue so they never delay an interactive render.
              let buildQueue = device.makeCommandQueue(),
              let histogramBuffer = device.makeBuffer(
                  length: 1024 * MemoryLayout<UInt32>.stride,
                  options: .storageModeShared,
              )
        else {
            throw EngineError.gpuUnavailable
        }
        self.device = device
        self.queue = queue
        self.histogramBuffer = histogramBuffer
        kernels = try KernelLibrary(device: device)
        surfaces = SurfacePool(device: device)
        overviews = SurfacePool(device: device)
        comparisons = SurfacePool(device: device)
        comparisonOverviews = SurfacePool(device: device)
        detailStage = DetailStage(device: device, kernels: kernels)
        retouch = RetouchStage(device: device, kernels: kernels, queue: queue)
        masks = try MaskResources(device: device, kernels: kernels)
        baseLooks = try BaseLookRegistry(device: device)
        profileLooks = cameraProfiles.map { CameraProfileLooks(library: $0, device: device) }
        rollbacks = [detailStage, retouch, masks]

        let stacks = FocusStackCache(device: device, kernels: kernels, root: stackCache, decoder: decoder)
        self.stacks = stacks
        let builder = SessionBuilder(
            device: device, queue: buildQueue, kernels: kernels, lensProfiles: lensProfiles, files: files,
            denoiseModelURL: denoiseModelURL ?? PMRID.installedURL,
        )
        revisions = RevisionStage(builder: builder)
        let expected = ExpectedRevisions()
        expectedRevisions = expected
        let signposter = signposts
        let slot = previewSlot
        self.worker = worker
        sessions = SessionCache(
            budget: worker ? 0 : min(Int(device.recommendedMaxWorkingSetSize) / 4, SessionBudget.interactiveBytes),
            pool: .shared, worker: worker,
            build: { url, needed in
                let state = signposter.beginInterval("Open", "\(url.lastPathComponent)")
                defer { signposter.endInterval("Open", state) }
                let decoded = try SupportedFormats.isStack(url) ? stacks.decode(url) : decoder.decode(url)
                guard needed() else { throw SessionCache.Discarded() }
                slot.deliver(decoded, builder: builder)
                return try builder.build(decoded, revision: expected.revision(for: url))
            },
        )
        let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global())
        memoryPressure = pressure
        pressure.setEventHandler { [weak self, weak pressure] in
            guard let self, let pressure else { return }
            sessions.relieve(pressure.data)
            unloadMaskModels()
            renderQueue.async { self.detailStage.keepOnly(nil) }
        }
        pressure.resume()
        retouch.onRefresh = { [weak self] in
            guard let latest = self?.renderState.withLock({ $0.latest }) else { return }
            self?.render(latest)
        }
    }

    deinit {
        memoryPressure.cancel()
    }

    // MARK: - Opening

    public func expect(_ revision: RawRevision, for url: URL) {
        expectedRevisions.expect(revision, for: url)
    }

    public func open(_ url: URL, sensorPreview: @escaping @Sendable (CGImage) -> Void) async throws -> ImageInfo {
        try Task.checkCancellation()
        let slot = previewSlot
        let request = PreviewSlot.Request(url: url) { [weak self] decoded, builder, id in
            self?.renderQueue.async { [weak self] in
                guard let self, slot.current.withLock({ $0?.id }) == id else { return }
                autoreleasepool {
                    guard let reduced = decoded.pooledSensorImage(),
                          let provisional = try? builder.build(reduced, provisional: true),
                          slot.current.withLock({ $0?.id }) == id else { return }
                    let still = StillRequest(recipe: EditRecipe(), colorSpace: .displayP3, purpose: .preview)
                    guard let image = try? renderStillNow(still, session: provisional),
                          slot.current.withLock({ $0?.id }) == id else { return }
                    sensorPreview(image)
                }
            }
        }
        slot.current.withLock { $0 = request }
        defer { slot.remove(request.id) }
        return try await withTaskCancellationHandler {
            try await open(url)
        } onCancel: {
            slot.remove(request.id)
        }
    }

    public func open(_ url: URL) async throws -> ImageInfo {
        let generation = openGeneration.withLock { value -> UInt64? in
            // A cancelled task can reach this lock after the newer open. It may
            // warm the cache but must never invalidate the newer generation.
            guard !Task.isCancelled else { return nil }
            value += 1
            return value
        }
        if SupportedFormats.isStack(url) {
            stacks.retryUnreadableFrames(of: url)
        }
        let built = try await sessions.session(for: url)
        let changed = openGeneration.withLock { latest -> Bool? in
            guard !Task.isCancelled, latest == generation else { return nil }
            return install(built)
        }
        guard let changed else { throw CancellationError() }
        if changed {
            release(keeping: built)
        }
        registerEmbeddedLook(built)
        registerProfileLooks(for: built)
        warmIfWanted(built)
        return built.info
    }

    public func openIfReady(_ url: URL) -> ImageInfo? {
        guard let ready = sessions.cached(url) else { return nil }
        let changed = openGeneration.withLock { latest in
            latest += 1
            return install(ready)
        }
        if changed {
            release(keeping: ready)
        }
        registerEmbeddedLook(ready)
        warmIfWanted(ready)
        return ready.info
    }

    /// Makes `next` the photo open; true when it's another photo than the one open before.
    private func install(_ next: ImageSession) -> Bool {
        session.withLock { current in
            defer { current = next }
            return current?.original !== next.original
        }
    }

    /// Lets go of what the caches keep for photos other than `kept` (every photo when nil), so a
    /// photo is freed once the session cache lets go of it. The masks keep the photo shown before
    /// aside, holding it weakly.
    private func release(keeping kept: ImageSession?) {
        let photo = kept?.original
        analysisCache.withLock {
            if $0?.session.original !== photo {
                $0 = nil
            }
        }
        matteCache.withLock {
            if $0?.session.original !== photo {
                $0 = nil
            }
        }
        // The models' results are keyed by the analysis render they were made from.
        let hashes = Set([analysisCache.withLock { $0?.hash }, matteCache.withLock { $0?.hash }].compactMap(\.self))
        func keepOnlyThisPhoto<Value>(_ cache: borrowing Mutex<Value?>, _ hash: (Value) -> String) {
            cache.withLock { value in
                if let held = value, !hashes.contains(hash(held)) {
                    value = nil
                }
            }
        }
        keepOnlyThisPhoto(depthAnything3Cache) { $0.hash }
        keepOnlyThisPhoto(objectEmbeddingCache) { $0.hash }
        keepOnlyThisPhoto(sam3Features) { $0.hash }
        keepOnlyThisPhoto(landscapeCache) { $0.hash }
        keepOnlyThisPhoto(peoplePartsCache) { $0.hash }
        keepOnlyThisPhoto(personMatteCache) { $0.hash }
        keepOnlyThisPhoto(subjectMatte) { $0.key.analysisHash }
        renderQueue.async { [self] in
            detailStage.keepOnly(photo)
            retouch.keepOnly(photo)
            masks.keepOnly(photo, queue: queue)
            revisions.keepOnly(photo)
            if comparison?.session.original !== photo {
                comparison = nil
            }
            if lastOverview?.session.original !== photo {
                lastOverview = nil
            }
        }
    }

    public func prefetch(_ urls: [URL]) {
        let small = sessions.canPrefetchRapidly
        let settled = sessions.currentReady
        let displayed = currentSession()?.info.url
        let planned = lastPrefetch.withLock { state in
            state.plan(
                urls,
                at: .now,
                worker: worker,
                small: small,
                roomy: SessionBudget.roomy,
                settled: settled,
                displayed: displayed,
            )
        }
        sessions.prefetch(planned)
        // A full TIFF export or a native zoom can leave large reusable
        // work textures. A cold RAW is about to allocate its own. Keep
        // the displayed frame and session intact in case the open fails.
        if let target = planned.first, let displayed, target != displayed, !sessions.currentReady,
           SupportedFormats.isRaw(target) {
            renderQueue.async { [weak self] in
                guard let self, currentSession()?.info.url == displayed else { return }
                detailStage.keepOnly(nil)
            }
        }
    }

    /// Instantaneous session counts and cumulative lookups. No URLs or retained sessions.
    @_spi(Harness) public var sessionStatistics: (
        bytes: Int, ready: Int, pending: Int, hits: Int, misses: Int, discarded: Int, builds: Int,
    ) {
        sessions.diagnostics
    }

    public func leaveDevelop(keepingActivePhoto: Bool) {
        if keepingActivePhoto {
            sessions.trimSpeculation()
            return
        }
        discardPhotos()
        renderQueue.async { [self] in releaseSurfaceRings() }
    }

    private func discardPhotos() {
        openGeneration.withLock { latest in
            latest += 1
            session.withLock { $0 = nil }
        }
        renderState.withLock { state in
            state.pending = nil
            state.latest = nil
        }
        sessions.removeAll()
        release(keeping: nil)
    }

    public func releaseResources() async {
        discardPhotos()
        unloadMaskModels()
        await EmbeddingCache.shared.releaseMemory()
        await releaseGenerativeFill()
        await withCheckedContinuation { (released: CheckedContinuation<Void, Never>) in
            renderQueue.async { [self] in
                releaseSurfaceRings()
                released.resume()
            }
        }
    }

    // MARK: - Interactive rendering

    public func frames() -> AsyncStream<RenderedFrame> {
        let (stream, newContinuation) = AsyncStream<RenderedFrame>.makeStream(bufferingPolicy: .bufferingNewest(1))
        continuation.withLock { existing in
            existing?.finish()
            existing = newContinuation
        }
        return stream
    }

    public func render(_ request: RenderRequest) {
        let start = renderState.withLock { state -> Bool in
            state.pending = request
            state.latest = request
            guard !state.isRunning else { return false }
            state.isRunning = true
            return true
        }
        if start {
            renderQueue.async { [self] in drainRenders() }
        }
    }

    /// Only touched on renderQueue. The frame feed owns the displayed IOSurfaces;
    /// the reusable ring entries are unnecessary after interaction stops.
    private lazy var surfaceIdleTimer: DispatchSourceTimer = {
        let timer = DispatchSource.makeTimerSource(queue: renderQueue)
        timer.setEventHandler { [weak self] in self?.releaseSurfaceRings() }
        timer.activate()
        return timer
    }()

    func releaseSurfaceRings() {
        dispatchPrecondition(condition: .onQueue(renderQueue))
        for pool in [surfaces, overviews, comparisons, comparisonOverviews] {
            pool.removeAll()
        }
    }

    private func drainRenders() {
        while true {
            serveInteractive()
            let done = renderState.withLock { state -> Bool in
                guard state.pending == nil else { return false }
                state.isRunning = false
                return true
            }
            if done {
                surfaceIdleTimer.schedule(deadline: .now() + 8)
                return
            }
        }
    }

    /// Renders pending interactive requests until none is left. On `renderQueue` only.
    func serveInteractive() {
        while let request = renderState.withLock({ state -> RenderRequest? in
            defer { state.pending = nil }
            return state.pending
        }) {
            guard let current = session.withLock({ $0 }) else { continue }
            do {
                // Drop the previous strength before allocating the next full sensor pyramid.
                letGo(of: revisions.keep(for: [request.recipe] + [request.comparison].compactMap(\.self), of: current))
                let interactive = current.info.aiDenoise == .ready && request.recipe.isOn(.detail)
                    && request.recipe[.aiDenoise] > 0
                func check() throws {
                    guard session.withLock({ $0 === current }),
                          renderState.withLock({ $0.pending == nil && $0.latest?.generation == request.generation })
                    else { throw CancellationError() }
                }
                if interactive {
                    try check()
                    let rendered = request.rendered
                    // A second AI strength needs the complete prediction for both
                    // sides. Never queue an uninterruptible prediction inside preview.
                    if let other = rendered.comparison, other.isOn(.detail), other[.aiDenoise] > 0 {
                        _ = try revisions.session(for: other, base: current, check: check)
                    } else {
                        try showViewport(rendered, base: current, check: check)
                    }
                    try check()
                    // Finish the full prediction on this queue. A newer pan, recipe or
                    // photo interrupts at the next tile; exports never see partial samples.
                    _ = try revisions.session(for: rendered.recipe, base: current, check: check)
                    try check()
                }
                let frame = try renderFrame(request, session: current)
                if interactive {
                    try check()
                }
                continuation.withLock { _ = $0?.yield(frame) }
            } catch is CancellationError {
                continue
            } catch {
                Logger(subsystem: "app.redlamp.engine", category: "render").error("Render failed: \(error)")
            }
        }
    }

    private func showViewport(
        _ request: RenderRequest, base: ImageSession, check: () throws -> Void,
    ) throws {
        guard let partial = try revisions.viewport(request, base: base, check: check) else { return }
        defer { letGo(of: [partial]) }
        try check()
        // The visible pyramid already contains the filtered samples. Use the base
        // session without AI for the provisional overview and its histogram.
        var preview = request
        preview.recipe[.aiDenoise] = 0
        let frame = try renderFrame(preview, session: base, viewport: partial)
        try check()
        continuation.withLock { _ = $0?.yield(frame) }
    }

    // Serialized on renderQueue. A whole-sensor work area and a viewport
    // cannot share detail ladders. Drop the old set at this boundary only.
    private var renderingOversizedFrame = false
    private func prepareDetail(forOversizedFrame large: Bool) {
        if renderingOversizedFrame != large {
            detailStage.keepOnly(nil)
            renderingOversizedFrame = large
        }
    }

    func renderFrame(
        _ request: RenderRequest,
        session: ImageSession,
        viewport: ImageSession? = nil,
    ) throws -> RenderedFrame {
        let request = request.rendered
        let state = signposts.beginInterval("Render")
        defer { signposts.endInterval("Render", state) }
        let clock = ContinuousClock()
        let started = clock.now

        let region = request.region ?? .full
        let developed = request.recipe.borderedSize(imageSize: session.orientedSize)
        let size = request.region == nil ? developed.fitted(within: request.targetSize) : request.targetSize
        guard size.width > 0, size.height > 0 else { throw EngineError.renderFailed("empty target") }
        prepareDetail(forOversizedFrame: SurfacePool.oversized(size))
        let target = try surfaces.next(size: size)
        memset(histogramBuffer.contents(), 0, histogramBuffer.length)

        guard let commands = queue.makeCommandBuffer() else { throw EngineError.gpuUnavailable }
        commands.label = "Interactive render"
        let output: OutputEncoding = request.includeHighlightGain && session.isRaw &&
            !request.showClipping && !request.showRawClipping && request.maskOverlay == nil &&
            request.visualizeSpots == nil && request.visualizePointColor == nil ? .linearWithGain : .linear
        var overview: (key: OverviewKey, target: SurfacePool.Target)?
        var reused: CachedOverview?
        var overviewSize = PixelSize.zero
        let compared = try encoding(commands) {
            let area = try encodeDevelop(
                request.recipe, session: viewport ?? session, into: target.texture, size: size, region: region,
                encoding: output, showClipping: request.showClipping, maskOverlay: request.maskOverlay,
                maskOverlayColor: request.maskOverlayColor, maskOverlayStyle: request.maskOverlayStyle,
                maskOverlayOpacity: request.maskOverlayOpacity,
                commands: commands, visualizeSpots: request.visualizeSpots,
                visualizePointColor: request.visualizePointColor, retouchMaps: .refreshLater, bordered: true,
            )
            // Visualize Spots and Visualize Range replace the photo in the frame, not in the histogram.
            if request.region == nil, request.visualizeSpots == nil, request.visualizePointColor == nil {
                if let area {
                    try encodeHistogram(texture: target.texture, area: area, linear: true, commands: commands)
                }
            } else {
                overviewSize = developed.fitted(within: PixelSize(width: 1024, height: 1024))
                let key = OverviewKey(
                    session: ObjectIdentifier(session), recipe: request.recipe, size: overviewSize,
                    showClipping: request.showClipping, output: output, maskOverlay: request.maskOverlay,
                    maskOverlayColor: request.maskOverlayColor, maskOverlayStyle: request.maskOverlayStyle,
                    maskOverlayOpacity: request.maskOverlayOpacity,
                    retouchMaps: retouch.mapsGeneration, looks: baseLooks.generation,
                )
                if let lastOverview, lastOverview.key == key {
                    reused = lastOverview
                } else {
                    let whole = try overviews.next(size: overviewSize)
                    let area = try encodeDevelop(
                        request.recipe, session: session, into: whole.texture, size: overviewSize,
                        encoding: output, showClipping: request.showClipping, maskOverlay: request.maskOverlay,
                        maskOverlayColor: request.maskOverlayColor, maskOverlayStyle: request.maskOverlayStyle,
                        maskOverlayOpacity: request.maskOverlayOpacity,
                        commands: commands, retouchMaps: .refreshLater, bordered: true,
                    )
                    if let area {
                        try encodeHistogram(texture: whole.texture, area: area, linear: true, commands: commands)
                    }
                    overview = (key, whole)
                }
            }
            // After the histogram, which describes the photo rather than the overlay.
            if request.showRawClipping {
                try encodeRawClipping(
                    request.recipe, session: session, into: target.texture, size: size, region: region,
                    commands: commands,
                )
            }
            return try encodeComparison(
                request, session: session, size: size, overviewSize: overviewSize, output: output, commands: commands,
            )
        }
        commands.commit()
        commands.waitUntilCompleted()
        if let error = commands.error {
            comparison = nil
            lastOverview = nil
            rollBack(commands, after: .failed)
            throw EngineError.renderFailed(error.localizedDescription)
        }
        comparison = compared
        let histogram = reused?.histogram ?? readHistogram()
        if let overview {
            lastOverview = CachedOverview(
                key: overview.key, session: session, surface: overview.target.surface, histogram: histogram,
            )
        } else if reused == nil {
            lastOverview = nil
        }

        return RenderedFrame(
            surface: target.surface,
            size: size,
            region: region,
            overview: overview?.target.surface ?? reused?.surface,
            overviewSize: overviewSize,
            comparison: compared?.surface,
            comparisonOverview: compared?.overview,
            histogram: histogram,
            generation: request.generation,
            renderDuration: clock.now - started,
        )
    }

    /// Lets go of variants no edit renders from any more (an edit's process updated), and of what
    /// the stages kept for them.
    private func letGo(of variants: [ImageSession]) {
        // Reusable detail scratch textures can be larger than the sensor itself.
        // A strength change rebuilds the whole pyramid before any of them can
        // be reused. Release that pool ahead of the demosaic allocation.
        if variants.contains(where: { $0.info.aiDenoise == .ready }) {
            detailStage.keepOnly(nil)
        }
        for variant in variants {
            retouch.letGo(ofVariant: variant)
            masks.letGo(ofVariant: variant)
            detailStage.letGo(ofVariant: variant)
        }
    }

    /// `session` with the recipe's spots in, and from process 10 the maps `maps` asks for; the
    /// photo's before.
    func retouched(
        _ recipe: EditRecipe, session: ImageSession, commands: any MTLCommandBuffer, maps: RetouchStage.Maps,
    ) throws -> ImageSession {
        try retouch.session(
            for: recipe, base: session, commands: commands, maps: recipe.processVersion >= 10 ? maps : .current,
        )
    }

    func encodePhoto(
        _ recipe: EditRecipe,
        session: ImageSession,
        into texture: any MTLTexture,
        size: PixelSize,
        region: ImageRect = .full,
        encoding: OutputEncoding,
        showClipping: Bool,
        maskOverlay: UUID? = nil,
        maskOverlayColor: MaskOverlayColor = .red,
        maskOverlayStyle: MaskOverlayStyle = .colorOverlay,
        maskOverlayOpacity: Double = MaskOverlayStyle.defaultOpacity,
        commands: any MTLCommandBuffer,
        cacheDetail: Bool = true,
        detail: Bool = true,
        visualizeSpots: Double? = nil,
        visualizePointColor: UUID? = nil,
        pointColorCoverage: Int? = nil,
        retouchMaps: RetouchStage.Maps = .current,
        origin: (x: Int, y: Int) = (0, 0),
    ) throws {
        let photo = try revisions.session(for: recipe, base: session)
        let session = try retouched(recipe, session: photo, commands: commands, maps: retouchMaps)
        let maskBindings = try prepareMasks(
            recipe, session: photo, retouched: session, commands: commands,
            needsGuide: maskOverlay != nil && maskOverlayStyle == .luminanceMap, retouchMaps: retouchMaps,
        )
        let profile = resolveBaseLook(recipe.baseLook, session: session)
        let recipe = profile.applyingProfile(to: recipe)
        let processed = detail ? try detailStage.process(
            recipe, session: session, region: region, outputSize: size, commands: commands, cache: cacheDetail,
            masks: maskBindings,
        ) : nil
        var inputs = DevelopParameters.make(
            recipe: recipe, session: session, baseLook: profile,
            outputSize: size, region: region, encoding: encoding,
            showClipping: showClipping, maskOverlay: maskOverlay, maskOverlayColor: maskOverlayColor,
            maskOverlayStyle: maskOverlayStyle, maskOverlayOpacity: maskOverlayOpacity, masks: maskBindings,
            visualizePointColor: visualizePointColor, pointColorCoverage: pointColorCoverage,
        )
        let maskPointColors = encoding == .pointColorInput ? nil : try encodeMaskPointColors(
            inputs.pointColorMeasured, recipe: recipe, session: photo, commands: commands, retouchMaps: retouchMaps,
        )
        try commands.withComputeEncoder { encoder in
            inputs.params.denoised = processed?.area ?? .zero
            inputs.params.outputOrigin = SIMD4(Float(origin.x), Float(origin.y), 0, 0)
            if let visualizeSpots {
                let sensitivity = Float(min(max(visualizeSpots, 0), 100) / 100)
                inputs.params.spots = SIMD4(1, 0.002 + 0.1 * (1 - sensitivity) * (1 - sensitivity), 0, 0)
            }
            encoder.setComputePipelineState(kernels.develop)
            encoder.setTexture(session.pyramid, index: 0)
            encoder.setTexture(texture, index: 1)
            encoder.setTexture(processed?.texture ?? session.pyramid, index: 2)
            encoder.setTexture(inputs.lookTable ?? baseLooks.identity, index: 3)
            encoder.setTexture(session.hazeMap, index: 4)
            encoder.setTexture(session.glowSource, index: 5)
            encoder.setTexture(session.glowLights, index: 8)
            encoder.setTexture(maskBindings.rasters ?? masks.emptyRasters, index: 6)
            encoder.setTexture(maskBindings.guide ?? masks.emptyGuide, index: 7)
            encoder.setTexture(maskBindings.edges ?? masks.emptyEdges, index: 14)
            encoder.setTexture(maskBindings.colors ?? masks.emptyEdges, index: 15)
            encoder.setTexture(inputs.hueSatMaps?.cool ?? baseLooks.identity, index: 9)
            encoder.setTexture(inputs.hueSatMaps?.warm ?? baseLooks.identity, index: 10)
            encoder.setTexture(session.gainTableMap?.texture ?? baseLooks.identity, index: 11)
            encoder.setTexture(session.toneBase, index: 12)
            encoder.setTexture(session.refinedHaze, index: 13)
            encoder.setTexture(session.addedHaze, index: 16)
            encoder.setBytes(&inputs.params, length: MemoryLayout<DevelopParams>.stride, index: 0)
            try encoder.setArray(inputs.toneLUT, index: 1, device: device)
            encoder.setBytes(&inputs.mixer, length: inputs.mixer.count * MemoryLayout<Float>.stride, index: 2)
            encoder.setBytes(&inputs.layers, length: inputs.layers.count * MemoryLayout<MaskLayerGPU>.stride, index: 3)
            encoder.setBytes(
                &inputs.lensTable, length: inputs.lensTable.count * MemoryLayout<SIMD4<Float>>.stride, index: 5,
            )
            try encoder.setArray(inputs.components, index: 4, device: device)
            try encoder.setArray(inputs.maskCurves, index: 6, device: device)
            try encoder.setArray(inputs.pointColor, index: 7, device: device)
            if let maskPointColors {
                encoder.setBuffer(maskPointColors, offset: 0, index: 8)
            } else {
                var none = SIMD4<Float>.zero
                encoder.setBytes(&none, length: MemoryLayout<SIMD4<Float>>.stride, index: 8)
            }
            encoder.dispatchGrid(width: size.width, height: size.height, pipeline: kernels.develop)
        }
    }

    /// Paints photosites the sensor clipped over a developed frame (see RawClipping.metal).
    private func encodeRawClipping(
        _ recipe: EditRecipe,
        session: ImageSession,
        into texture: any MTLTexture,
        size: PixelSize,
        region: ImageRect,
        commands: any MTLCommandBuffer,
    ) throws {
        let session = try revisions.session(for: recipe, base: session)
        var size = size, region = region, origin = (x: 0, y: 0)
        let layout = recipe.borderLayout(imageSize: session.orientedSize)
        if layout.hasBorder {
            guard let pixels = layout.photoPixels(in: region, size: size) else { return }
            (size, region, origin) = (pixels.size, pixels.photoRegion, pixels.origin)
        }
        guard let encoder = commands.makeComputeCommandEncoder() else { throw EngineError.gpuUnavailable }
        var inputs = DevelopParameters.make(
            recipe: recipe, session: session, baseLook: resolveBaseLook(recipe.baseLook, session: session),
            outputSize: size, region: region, encoding: .linear, showClipping: false, maskOverlay: nil,
            maskOverlayColor: .red,
        )
        inputs.params.outputOrigin = SIMD4(Float(origin.x), Float(origin.y), 0, 0)
        // Mosaics clip where highlight reconstruction says they did; linear raws were clamped at 1.
        // Both just below, so values rounded to half floats still count.
        let mosaic = session.sensor == .bayer || session.sensor == .xTrans
        var clip = mosaic
            ? SIMD4<Float>(SIMD3<Float>(session.balanceMultipliers) * HighlightModel.clipFraction * 0.998, 1)
            : SIMD4<Float>(0.998, 0.998, 0.998, 0)
        encoder.setComputePipelineState(kernels.rawClipping)
        encoder.setTexture(session.pyramid, index: 0)
        encoder.setTexture(texture, index: 1)
        encoder.setTexture(session.noiseGain, index: 2)
        encoder.setBytes(&inputs.params, length: MemoryLayout<DevelopParams>.stride, index: 0)
        encoder.setBytes(&clip, length: MemoryLayout<SIMD4<Float>>.stride, index: 1)
        encoder.setBytes(
            &inputs.lensTable, length: inputs.lensTable.count * MemoryLayout<SIMD4<Float>>.stride, index: 2,
        )
        encoder.dispatchGrid(width: size.width, height: size.height, pipeline: kernels.rawClipping)
        encoder.endEncoding()
    }

    private func encodeHistogram(
        texture: any MTLTexture,
        area: PhotoArea,
        linear: Bool,
        commands: any MTLCommandBuffer,
    ) throws {
        guard let encoder = commands.makeComputeCommandEncoder() else { throw EngineError.gpuUnavailable }
        let size = area.size
        let step = max(1, Int((Double(size.width * size.height) / 400_000).squareRoot().rounded(.up)))
        var params = HistogramParams(
            width: UInt32(size.width),
            height: UInt32(size.height),
            step: UInt32(step),
            linearInput: linear,
            originX: UInt32(area.x),
            originY: UInt32(area.y),
        )
        encoder.setComputePipelineState(kernels.histogram)
        encoder.setTexture(texture, index: 0)
        encoder.setBuffer(histogramBuffer, offset: 0, index: 0)
        encoder.setBytes(&params, length: MemoryLayout<HistogramParams>.stride, index: 1)
        encoder.dispatchThreads(
            MTLSize(width: (size.width + step - 1) / step, height: (size.height + step - 1) / step, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1),
        )
        encoder.endEncoding()
    }

    private func readHistogram() -> Histogram {
        let bins = UnsafeBufferPointer(
            start: histogramBuffer.contents().assumingMemoryBound(to: UInt32.self),
            count: 1024,
        )
        return Histogram(
            red: Array(bins[0 ..< 256]),
            green: Array(bins[256 ..< 512]),
            blue: Array(bins[512 ..< 768]),
            luminance: Array(bins[768 ..< 1024]),
        )
    }

    // MARK: - Still rendering

    public func renderStill(_ request: StillRequest) async throws -> CGImage {
        guard let current = session.withLock({ $0 }) else { throw EngineError.noImageOpen }
        if let source = request.source, source.standardizedFileURL != current.info.url.standardizedFileURL {
            throw EngineError.imageChanged
        }
        if request.purpose == .export, request.recipe.isOn(.detail), request.recipe[.aiDenoise] > 0,
           current.info.aiDenoise != .ready {
            throw EngineError.renderFailed(current.info.aiDenoise == .missingModel
                ? String(localized: "Install PMRID v1 or turn off AI Denoise before export.")
                : String(localized: "AI Denoise does not support this RAW. Turn it off before export."))
        }
        let large = request.purpose == .export && current.isRaw &&
            current.info.pixelSize.width * current.info.pixelSize.height >= 40_000_000
        if large {
            sessions.trimSpeculation()
        }
        if worker, large {
            try await SessionBudget.shared.yieldToNavigation()
        }
        let job = StillJob(request: request, session: current)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                job.continuation.withLock { $0 = continuation }
                schedule(job)
            }
        } onCancel: { [self] in
            cancel(job)
        }
    }

    func renderStillNow(_ request: StillRequest, session: ImageSession) throws -> CGImage {
        let request = request.rendered
        // A photo no longer open (the editor moved on, or let go of it, while this waited) or
        // never open, as a focus stack's preview, is rendered without the detail stage keeping
        // anything for it, nor evicting what it keeps for the photo open. Its retouches and masks
        // last until it's done, for its tiles.
        let isOpen = currentSession() === session
        if isOpen, session.info.aiDenoise == .ready {
            letGo(of: revisions.keep(for: [request.recipe], of: session))
        }
        defer {
            if !isOpen {
                let open = currentSession()
                detailStage.keepOnly(open)
                retouch.keepOnly(open)
                revisions.keepOnly(open)
                if open !== session {
                    masks.letGo(of: session)
                }
            }
        }
        let developed = request.recipe.borderedSize(imageSize: session.orientedSize)
        var size = developed
        if let limit = request.maxLongEdge, limit < size.longEdge {
            size = size.fitted(within: PixelSize(width: limit, height: limit))
        }
        // A native Library loupe borrows the editor's session. Its full-size
        // tiles cannot reuse the fit render's scratch planes. Don't retain both
        // sets, or park the new ones while Core Graphics converts the result.
        let nativePreview = isOpen && request.purpose == .preview && size == developed && SurfacePool.oversized(size)
        if nativePreview {
            detailStage.keepOnly(nil)
            releaseSurfaceRings()
        }
        defer {
            if nativePreview {
                detailStage.keepOnly(nil)
            }
        }
        prepareDetail(forOversizedFrame: false)
        if request.hdrPQ {
            guard session.isRaw else {
                throw EngineError
                    .renderFailed(String(localized: "HDR PNG requires a RAW photo. Turn off HDR for SDR files."))
            }
            guard request.purpose == .export, request.bitsPerComponent == 16, !request.workingGamutForICC,
                  request.maskOverlay == nil, request.outputSharpening == .off else {
                throw EngineError
                    .renderFailed(
                        String(
                            localized: "HDR PNG requires 16-bit output without ICC conversion or output sharpening.",
                        ),
                    )
            }
        }
        let sixteenBit = request.bitsPerComponent > 8
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: sixteenBit ? .rgba16Unorm : .rgba8Unorm,
            width: size.width, height: size.height, mipmapped: false,
        )
        descriptor.usage = [.shaderWrite, .shaderRead]
        descriptor.storageMode = .shared
        let bytesPerPixel = sixteenBit ? 8 : 4
        let bytesPerRow = size.width * bytesPerPixel
        // Large stills otherwise need both a full Metal texture and a CPU copy.
        let shared = (request.purpose == .export || nativePreview) && bytesPerRow * size.height >= 128 << 20
            ? SharedStill(device: device, descriptor: descriptor, row: bytesPerRow) : nil
        guard let texture = shared?.texture ?? device.makeTexture(descriptor: descriptor)
        else { throw EngineError.gpuUnavailable }
        if request.purpose == .export, size != developed, request.maskOverlay == nil {
            try developDownscaled(request, session: session, into: texture, size: size, cacheDetail: isOpen)
        } else {
            let encoding: OutputEncoding = request.hdrPQ ? .hdrPQ : request
                .workingGamutForICC ? .workingRGB : (request.colorSpace == .sRGB ? .sRGB : .displayP3)
            try developStill(
                request.recipe, session: session, into: texture, size: size, encoding: encoding,
                maskOverlay: request.maskOverlay, maskOverlayStyle: request.maskOverlayStyle, cacheDetail: isOpen,
            )
        }

        let provider: CGDataProvider?
        if let shared {
            provider = shared.takeProvider()
        } else {
            var data = Data(count: bytesPerRow * size.height)
            data.withUnsafeMutableBytes { buffer in
                texture.getBytes(
                    buffer.baseAddress!, bytesPerRow: bytesPerRow,
                    from: MTLRegionMake2D(0, 0, size.width, size.height), mipmapLevel: 0,
                )
            }
            provider = CGDataProvider(data: data as CFData)
        }
        let colorSpaceName = request.hdrPQ ? CGColorSpace.itur_2100_PQ : request.workingGamutForICC ? CGColorSpace
            .itur_2020_sRGBGamma : (request.colorSpace == .sRGB ? CGColorSpace.sRGB : CGColorSpace.displayP3)
        let bitmapInfo = CGImageAlphaInfo.noneSkipLast.rawValue
            | (sixteenBit ? CGImageByteOrderInfo.order16Little.rawValue : 0)
        guard let colorSpace = CGColorSpace(name: colorSpaceName),
              let provider,
              let image = CGImage(
                  width: size.width,
                  height: size.height,
                  bitsPerComponent: sixteenBit ? 16 : 8,
                  bitsPerPixel: bytesPerPixel * 8,
                  bytesPerRow: bytesPerRow,
                  space: colorSpace,
                  bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: true,
                  intent: .defaultIntent,
              )
        else {
            throw EngineError.renderFailed("could not create the output image")
        }
        return image
    }

    // MARK: - Analysis

    public func autoWhiteBalance() async -> WhiteBalanceValue? {
        guard let current = session.withLock({ $0 }), let model = current.colorModel else { return nil }
        return ImageAnalysis.autoWhiteBalance(session: current, model: model)
    }

    public func whiteBalance(sampledAt point: CGPoint) async -> WhiteBalanceValue? {
        guard let current = session.withLock({ $0 }), let model = current.colorModel else { return nil }
        return ImageAnalysis.whiteBalance(session: current, model: model, at: SIMD2(point.x, point.y))
    }

    public func autoTone(for recipe: EditRecipe) async -> [ParameterID: Double] {
        guard let current = currentSession() else { return [:] }
        // Only neutralize the controls Auto owns. Keep the crop, white balance,
        // profile, local edits and any converted bitmap tones in the meter.
        var meter = recipe.withoutBorder()
        meter[.exposure] = 0
        var prior: [ParameterID: Double]?
        if current.isRaw {
            guard let photo = try? revisions.session(for: recipe, base: current) else { return [:] }
            for id: ParameterID in [.highlights, .shadows, .whites, .blacks] {
                meter[id] = 0
            }
            let edit = meter.rendered
            let look = edit.processVersion >= 22 && edit.baseLook.isAdobeProfile
                ? resolveBaseLook(edit.baseLook, session: photo) : nil
            let raw = ImageAnalysis.autoTone(session: photo, recipe: edit, baseLook: look)
            guard !raw.isEmpty else { return [:] }
            prior = raw
        }
        func preview(_ settings: EditRecipe) async -> CGImage? {
            guard !Task.isCancelled, currentSession() === current else { return nil }
            var request = StillRequest(recipe: settings, maxLongEdge: 768, colorSpace: .displayP3, bitsPerComponent: 16)
            request.source = current.info.url
            guard let image = try? await renderStill(request), currentSession() === current else { return nil }
            return image
        }
        guard let image = await preview(meter) else { return [:] }
        let attention = ToneReading.attention(in: image)
        guard let baseline = ToneReading(image, attention: attention.box, face: attention.face) else { return [:] }
        var proposal = baseline.proposal(raw: prior)
        guard !proposal.isEmpty else { return [:] }
        if !current.isRaw {
            // A rendered JPEG has no RAW highlight recovery. Keep its headroom
            // limit and lift a backlit subject only if shadows are untouched.
            let bitmap = ImageAnalysis.autoTone(preview: image, recipe: meter)
            guard let limit = bitmap[.exposure] else { return [:] }
            if limit >= 0 {
                proposal[.exposure] = min(limit, proposal[.exposure] ?? 0)
            }
            proposal[.shadows] = bitmap[.shadows]
        }
        // Rank different balances of global gain and local tone recovery.
        // Never let a model score override the strongest-channel clipping limit.
        var best: (settings: [ParameterID: Double], score: Float, reading: ToneReading)?
        var evaluated = 0
        for _ in 0 ..< 6 {
            var trial = meter
            for (id, value) in proposal {
                trial[id] = value
            }
            guard let rendered = await preview(trial),
                  let output = ToneReading(rendered, attention: attention.box) else { return [:] }
            if output.clipping <= baseline.clipping + 0.0005 {
                let rating = ToneReading.score(rendered)
                guard currentSession() === current, !Task.isCancelled else { return [:] }
                guard let score = rating else { return best?.settings ?? proposal }
                if best == nil || score > (best?.score ?? -1) + 0.001 {
                    best = (proposal, score, output)
                }
                evaluated += 1
                if evaluated == 3 {
                    break
                }
            }
            let previous = proposal
            let exposure = proposal[.exposure] ?? 0
            proposal[.exposure] = ParameterID.exposure.spec.quantize(abs(exposure) > 0.06 ? exposure * 0.5 : 0)
            if let shadows = proposal[.shadows] {
                proposal[.shadows] = ParameterID.shadows.spec.quantize(shadows * 0.5)
            }
            // Start easing highlight recovery only after finding a safe exposure.
            if evaluated > 0, let high = proposal[.highlights] {
                proposal[.highlights] = ParameterID.highlights.spec.quantize(high * 0.6)
            }
            if proposal == previous {
                break
            }
        }
        guard currentSession() === current, !Task.isCancelled else { return [:] }
        guard let best else { return [:] }
        if current.isRaw, let settings = baseline.lowKeyLift(over: best.reading, settings: best.settings) {
            var trial = meter
            for (id, value) in settings {
                trial[id] = value
            }
            if let rendered = await preview(trial), let output = ToneReading(rendered, attention: attention.box),
               baseline.acceptsLowKey(output, over: best.reading),
               let rating = ToneReading.score(rendered), rating >= best.score - 0.05 {
                return currentSession() === current && !Task.isCancelled ? settings : [:]
            }
        }
        return currentSession() === current && !Task.isCancelled ? best.settings : [:]
    }

    public func detectLines() async -> [DetectedLine] {
        guard let current = session.withLock({ $0 }) else { return [] }
        return LineDetector.lines(in: current)
    }

    public func maskColor(sampledAt point: CGPoint, recipe: EditRecipe) async -> SIMD3<Double>? {
        guard let current = session.withLock({ $0 }) else { return nil }
        return await withCheckedContinuation { continuation in
            renderQueue.async { [self] in
                continuation.resume(
                    returning: try? sampleEditGuide(at: point, recipe: recipe.rendered, session: current),
                )
            }
        }
    }

    public func thumbnail(for url: URL, maxPixelSize: Int) async -> CGImage? {
        let stacks = stacks
        return await Task.detached(priority: .utility) {
            let source = SupportedFormats.isStack(url) ? stacks.thumbnailFrame(for: url) : url
            return source.flatMap { Thumbnails.thumbnail(for: $0, maxPixelSize: maxPixelSize) }
        }.value
    }

    // MARK: - Base Looks

    public func registerBaseLook(_ look: BaseLookDefinition) {
        baseLooks.register(look)
    }

    public func registerBaseLooks(_ looks: [BaseLookSource]) {
        baseLooks.register(looks)
    }

    public func canRender(_ reference: BaseLookReference) -> Bool {
        baseLooks.canRender(reference)
    }

    public func embeddedBaseLook() -> BaseLookDefinition? {
        session.withLock { $0 }?.embeddedLook
    }

    /// The session kept for `photo`: the open one, or one decoded ahead.
    private func keptSession(of photo: ImageInfo) -> ImageSession? {
        currentSession().flatMap { $0.info.url == photo.url ? $0 : nil } ?? sessions.cached(photo.url)
    }

    public func lensCorrection(for recipe: EditRecipe, of photo: ImageInfo) -> LensCorrection? {
        keptSession(of: photo)?.lensCorrection(for: recipe) ?? photo.lensCorrection
    }

    public func lensProfileOptions(for photo: ImageInfo) async -> [LensProfileOption] {
        guard let resolver = keptSession(of: photo)?.lensProfiles else { return [] }
        return await Task.detached(priority: .userInitiated) { resolver.options() }.value
    }

    /// Makes the photo's embedded look renderable while it is open.
    private func registerEmbeddedLook(_ session: ImageSession) {
        if let look = session.embeddedLook {
            baseLooks.register(look)
        }
    }

    // MARK: - Adobe camera profiles

    public func cameraProfileCatalog() async -> CameraProfileCatalog {
        guard let session = currentSession() else { return CameraProfileCatalog(looks: []) }
        var missing: [UnavailableCameraProfile] = []
        let entries = registerProfileLooks(for: session, refresh: true) { missing = $0 }
        return CameraProfileCatalog(looks: entries.map(\.descriptor), unavailable: missing)
    }

    public func cameraProfileLooks() async -> [CameraProfileLook] {
        guard let session = currentSession() else { return [] }
        return registerProfileLooks(for: session, refresh: true).map(\.descriptor)
    }

    public func cameraProfileLooks(make: String, model: String) async -> [CameraProfileLook] {
        guard let profileLooks else { return [] }
        let (entries, gone) = profileLooks.looks(make: make, model: model, refresh: false)
        baseLooks.unregister(gone)
        return entries.map(\.descriptor)
    }

    public func setChosenCameraProfiles(_ urls: [URL]) {
        profileLooks?.library.setChosen(urls)
    }

    public func cameraProfileIssue(_ url: URL) async -> String? {
        guard let profileLooks else { return "can't be read" }
        return profileLooks.library.issue(with: url)
    }

    /// Makes the photo's camera's Adobe looks renderable: those found for the camera before, unless
    /// `refresh` lists the folders again.
    @discardableResult
    private func registerProfileLooks(
        for session: ImageSession,
        refresh: Bool = false,
        report: ([UnavailableCameraProfile]) -> Void = { _ in },
    ) -> [CameraProfileLooks.Entry] {
        guard let profileLooks else { return [] }
        let (entries, gone) = profileLooks.looks(
            make: session.info.make,
            model: session.info.model,
            isRaw: session.isRaw,
            refresh: refresh, report: report,
        )
        // A profile no longer on the Mac renders as its stand-in from now on.
        baseLooks.unregister(gone)
        for entry in entries {
            baseLooks.register(entry.look)
            for legacy in entry.previous {
                baseLooks.register(legacy)
            }
        }
        return entries
    }

    /// The edit's look. An Adobe look resolves through its photo's camera's own profiles, found
    /// when first needed (a photo exported without being opened): only they calibrate its photos,
    /// so a look chosen over another camera's profile renders over this camera's, and with
    /// neither, Redlamp's look of the same name stands in.
    func resolveBaseLook(_ reference: BaseLookReference, session: ImageSession) -> BaseLookRegistry.Resolved {
        guard reference.isAdobeProfile else { return baseLooks.resolve(reference) }
        let entries = registerProfileLooks(for: session.photo)
        let current = entries.first { $0.look.reference.isSameLook(as: reference) }
            ?? entries.first { $0.look.reference.isSameAdobeLook(as: reference) }
        guard let own = current?.look.reference
            ?? entries.flatMap(\.descriptor.previousReferences).first(where: { $0.isSameAdobeLook(as: reference) })
        else {
            let standIn = reference.adobeStandIn ?? .color
            return BaseLookRegistry.Resolved(
                parameters: standIn.parameters,
                table: nil,
                tableSize: 0,
                isAvailable: false,
            )
        }
        return baseLooks.resolve(own.withAmount(reference.amount))
    }
}

// MARK: - Tiled stills

extension RedlampEngine {
    /// Develops a still at `size`, in tiles when a spatial stage needs them.
    func developStill(
        _ recipe: EditRecipe,
        session: ImageSession,
        into texture: any MTLTexture,
        size: PixelSize,
        encoding: OutputEncoding,
        maskOverlay: UUID? = nil,
        maskOverlayStyle: MaskOverlayStyle = .colorOverlay,
        cacheDetail: Bool,
    ) throws {
        // A profile can enable clarity even when the user's detail sliders are neutral.
        let spatialRecipe = recipe.baseLook.isAdobeProfile && recipe.baseLook.version >= 2
            ? resolveBaseLook(recipe.baseLook, session: session).applyingProfile(to: recipe) : recipe
        let denoised = recipe.usesAIDenoiseOnly(session.photo.info.aiDenoise)
        if DetailStage.isActive(DetailStage.detailInput(spatialRecipe, denoised: denoised)) {
            try renderTiles(
                recipe, session: session, into: texture, size: size, encoding: encoding,
                maskOverlay: maskOverlay, maskOverlayStyle: maskOverlayStyle,
            )
        } else {
            guard let commands = queue.makeCommandBuffer() else { throw EngineError.gpuUnavailable }
            _ = try self.encoding(commands) {
                try encodeDevelop(
                    recipe, session: session, into: texture, size: size,
                    encoding: encoding, showClipping: false, maskOverlay: maskOverlay,
                    maskOverlayStyle: maskOverlayStyle, commands: commands, cacheDetail: cacheDetail,
                    retouchMaps: .fresh, bordered: true,
                )
            }
            try finish(commands)
        }
    }

    /// An export below full size: developed at full resolution in linear light, downscaled
    /// before encoding and optional sharpening.
    private func developDownscaled(
        _ request: StillRequest,
        session: ImageSession,
        into texture: any MTLTexture,
        size: PixelSize,
        cacheDetail: Bool,
    ) throws {
        let full = request.recipe.borderedSize(imageSize: session.orientedSize)
        func linearTexture(_ size: PixelSize) throws -> any MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba16Float, width: size.width, height: size.height, mipmapped: false,
            )
            descriptor.usage = [.shaderWrite, .shaderRead]
            descriptor.storageMode = .private
            guard let texture = device.makeTexture(descriptor: descriptor) else { throw EngineError.gpuUnavailable }
            return texture
        }
        let fullTexture = try linearTexture(full)
        let encoding: OutputEncoding = request.hdrPQ ? .linearHDR : request
            .workingGamutForICC ? .linearWorkingRGB : (request.colorSpace == .sRGB ? .linearSRGB : .linear)
        try developStill(
            request.recipe, session: session, into: fullTexture, size: full, encoding: encoding,
            cacheDetail: cacheDetail,
        )
        try yieldBetweenTiles()
        let scaled = try linearTexture(size)
        guard let commands = queue.makeCommandBuffer() else { throw EngineError.gpuUnavailable }
        if request.recipe.processVersion >= 27 {
            // Bound the work per thread for tiny thumbnails. Normal exports
            // take one pass with no extra intermediate texture.
            var input = fullTexture
            while input.width > size.width * 32 || input.height > size.height * 32 {
                let intermediate = try linearTexture(PixelSize(
                    width: max(size.width, (input.width + 15) / 16),
                    height: max(size.height, (input.height + 15) / 16),
                ))
                try areaDownscale(input, into: intermediate, commands: commands)
                input = intermediate
            }
            try areaDownscale(input, into: scaled, commands: commands)
        } else {
            MPSImageLanczosScale(device: device).encode(
                commandBuffer: commands, sourceTexture: fullTexture, destinationTexture: scaled,
            )
        }
        try OutputSharpen.encode(
            scaled, into: texture, sharpening: request.outputSharpening, medium: request.sharpeningMedium,
            colorSpace: request.colorSpace, workingGamut: request.workingGamutForICC, hdrPQ: request.hdrPQ,
            kernels: kernels, commands: commands,
        )
        try finish(commands)
    }

    private func areaDownscale(
        _ input: any MTLTexture, into output: any MTLTexture, commands: any MTLCommandBuffer,
    ) throws {
        guard let encoder = commands.makeComputeCommandEncoder() else { throw EngineError.gpuUnavailable }
        encoder.label = "Area downscale"
        encoder.setComputePipelineState(kernels.areaDownscale)
        encoder.setTexture(input, index: 0)
        encoder.setTexture(output, index: 1)
        encoder.dispatchGrid(width: output.width, height: output.height, pipeline: kernels.areaDownscale)
        encoder.endEncoding()
    }

    /// Develops a still in tiles, so spatial stages only ever need a tile's worth of memory.
    private func renderTiles(
        _ recipe: EditRecipe,
        session: ImageSession,
        into texture: any MTLTexture,
        size: PixelSize,
        encoding: OutputEncoding,
        maskOverlay: UUID? = nil,
        maskOverlayStyle: MaskOverlayStyle = .colorOverlay,
    ) throws {
        let tile = stillTile
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: texture.pixelFormat, width: min(tile, size.width), height: min(tile, size.height),
            mipmapped: false,
        )
        descriptor.usage = [.shaderWrite, .shaderRead]
        descriptor.storageMode = .private
        guard let scratch = device.makeTexture(descriptor: descriptor) else { throw EngineError.gpuUnavailable }
        for y in stride(from: 0, to: size.height, by: tile) {
            for x in stride(from: 0, to: size.width, by: tile) {
                let tileSize = PixelSize(width: min(tile, size.width - x), height: min(tile, size.height - y))
                let region = ImageRect(
                    x: Double(x) / Double(size.width), y: Double(y) / Double(size.height),
                    width: Double(tileSize.width) / Double(size.width),
                    height: Double(tileSize.height) / Double(size.height),
                )
                guard let commands = queue.makeCommandBuffer() else { throw EngineError.gpuUnavailable }
                try self.encoding(commands) {
                    try encodeDevelop(
                        recipe, session: session, into: scratch, size: tileSize, region: region,
                        encoding: encoding, showClipping: false, maskOverlay: maskOverlay,
                        maskOverlayStyle: maskOverlayStyle, commands: commands, cacheDetail: false, retouchMaps: .fresh,
                        bordered: true,
                    )
                    guard let blit = commands.makeBlitCommandEncoder() else { throw EngineError.gpuUnavailable }
                    blit.copy(
                        from: scratch, sourceSlice: 0, sourceLevel: 0,
                        sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                        sourceSize: MTLSize(width: tileSize.width, height: tileSize.height, depth: 1),
                        to: texture, destinationSlice: 0, destinationLevel: 0,
                        destinationOrigin: MTLOrigin(x: x, y: y, z: 0),
                    )
                    blit.endEncoding()
                }
                try finish(commands)
                try yieldBetweenTiles()
            }
        }
    }

    /// Encodes into `commands`; if that fails they are dropped uncommitted, and the stages roll
    /// back what they recorded for them.
    func encoding<T>(_ commands: any MTLCommandBuffer, _ encode: () throws -> T) throws -> T {
        do {
            return try encode()
        } catch {
            rollBack(commands, after: .abandoned)
            throw error
        }
    }

    /// Commits `commands` and waits; if they fail on the GPU, the stages roll back what they
    /// recorded for them.
    func finish(_ commands: any MTLCommandBuffer) throws {
        commands.commit()
        commands.waitUntilCompleted()
        if let error = commands.error {
            rollBack(commands, after: .failed)
            throw EngineError.renderFailed(error.localizedDescription)
        }
    }

    /// What every render error path runs for a command buffer that came to nothing: each stage
    /// undoes what it recorded for it.
    func rollBack(_ commands: any MTLCommandBuffer, after failure: CommandBufferFailure) {
        for stage in rollbacks {
            stage.rollBack(commands, after: failure)
        }
    }
}

// MARK: - Overviews

extension RedlampEngine {
    /// Everything a region frame's overview is rendered from.
    fileprivate struct OverviewKey: Equatable {
        var session: ObjectIdentifier
        var recipe: EditRecipe
        var size: PixelSize
        var showClipping: Bool
        var output: OutputEncoding
        var maskOverlay: UUID?
        var maskOverlayColor: MaskOverlayColor
        var maskOverlayStyle: MaskOverlayStyle
        var maskOverlayOpacity: Double
        var retouchMaps: UInt64
        var looks: UInt64
    }

    struct CachedOverview {
        fileprivate var key: OverviewKey
        /// Keeps the session alive so its identifier can't be reused while cached.
        var session: ImageSession
        var surface: IOSurfaceRef
        var histogram: Histogram
    }
}

// MARK: - Comparison renders

extension RedlampEngine {
    fileprivate struct ComparisonKey: Equatable {
        var session: ObjectIdentifier
        var recipe: EditRecipe
        var size: PixelSize
        var region: ImageRect?
        var showClipping: Bool
        var output: OutputEncoding
        var looks: UInt64
    }

    struct CachedComparison {
        fileprivate var key: ComparisonKey
        /// Keeps the session alive so its identifier can't be reused while cached.
        var session: ImageSession
        var surface: IOSurfaceRef
        var overview: IOSurfaceRef?
    }

    /// The request's comparison recipe, from the cache when nothing it depends on changed.
    func encodeComparison(
        _ request: RenderRequest,
        session: ImageSession,
        size: PixelSize,
        overviewSize: PixelSize,
        output: OutputEncoding,
        commands: any MTLCommandBuffer,
    ) throws -> CachedComparison? {
        guard let recipe = request.comparison?.withGeometry(of: request.recipe) else {
            if comparison != nil {
                comparison = nil
                comparisons.removeAll()
                comparisonOverviews.removeAll()
            }
            return nil
        }
        let key = ComparisonKey(
            session: ObjectIdentifier(session), recipe: recipe, size: size, region: request.region,
            showClipping: request.showClipping, output: output, looks: baseLooks.generation,
        )
        if let comparison, comparison.key == key {
            return comparison
        }
        let region = request.region ?? .full
        let target = try comparisons.next(size: size)
        // Cached, so its maps are made once for it, rather than refreshed for the frame.
        try encodeDevelop(
            recipe, session: session, into: target.texture, size: size, region: region,
            encoding: output, showClipping: request.showClipping, commands: commands, retouchMaps: .fresh,
            bordered: true,
        )
        var overview: IOSurfaceRef?
        if request.region != nil {
            let whole = try comparisonOverviews.next(size: overviewSize)
            try encodeDevelop(
                recipe, session: session, into: whole.texture, size: overviewSize,
                encoding: output, showClipping: request.showClipping, commands: commands, retouchMaps: .fresh,
                bordered: true,
            )
            overview = whole.surface
        }
        return CachedComparison(key: key, session: session, surface: target.surface, overview: overview)
    }
}

/// Read further only when a step follows the predicted direction. Keep the
/// previous photo eligible for LRU eviction so it cannot crowd out the next one.
struct NavigationPrefetch {
    private var previous: URL?
    private var prior: URL?
    private var predicted: URL?
    private var last: ContinuousClock.Instant?

    mutating func plan(
        _ urls: [URL], at now: ContinuousClock.Instant, worker: Bool, small: Bool, roomy: Bool, settled: Bool,
        displayed: URL? = nil,
    ) -> [URL] {
        guard let target = urls.first else {
            self = NavigationPrefetch()
            return []
        }
        // An initial open from Library can install a session without a
        // preceding prefetch. Count the first jump from that photo too.
        if previous == nil {
            previous = displayed
        }
        defer {
            if target != previous {
                prior = previous
            }
            previous = target
            predicted = urls.dropFirst().first
            last = now
        }
        if worker {
            return [target]
        }
        if small {
            return Array(urls.prefix(4))
        }
        // Alternating between two large photos is a comparison. Warming
        // a third on every reversal both stalls the canvas and evicts one
        // of the pair. Resume directional read-ahead on the next new step.
        if prior == target, SupportedFormats.isRaw(target), let last, now - last < .seconds(2) {
            return [target]
        }
        if settled, roomy, predicted == target, let previous, previous != target, let last, now - last < .seconds(2) {
            return Array(urls.lazy.filter { $0 != previous }.prefix(3))
        }
        // A jump to another part of a RAW shoot is not a prediction of the
        // next photo. Wait for one directional step before reading ahead.
        if let previous, previous != target, predicted != target, !urls.contains(previous),
           SupportedFormats.isRaw(target) {
            return [target]
        }
        if let last, now - last < .milliseconds(55) {
            return [target]
        }
        return Array(urls.prefix(2))
    }
}

/// A single-use output surface. The buffer outlives the engine if ImageIO
/// keeps the resulting image. Unsupported devices use normal texture readback.
final class SharedStill {
    let texture: any MTLTexture
    private let buffer: any MTLBuffer
    private let row: Int
    private let stride: Int

    init?(device: any MTLDevice, descriptor: MTLTextureDescriptor, row: Int) {
        let alignment = device.minimumLinearTextureAlignment(for: descriptor.pixelFormat)
        guard alignment > 0 else { return nil }
        let stride = (row + alignment - 1) / alignment * alignment
        let length = stride * descriptor.height
        guard length <= device.maxBufferLength,
              let buffer = device.makeBuffer(length: length, options: .storageModeShared),
              let texture = buffer.makeTexture(descriptor: descriptor, offset: 0, bytesPerRow: stride)
        else { return nil }
        self.buffer = buffer
        self.texture = texture
        self.row = row
        self.stride = stride
    }

    /// Only after the last command completes. Keep the tightly packed row
    /// layout required by the encoders, moving overlapping rows in order.
    func takeProvider() -> CGDataProvider? {
        let pixels = buffer.contents()
        if row != stride {
            for y in 1 ..< texture.height {
                memmove(pixels + y * row, pixels + y * stride, row)
            }
        }
        let owner = Unmanaged.passRetained(buffer as AnyObject)
        let provider = CGDataProvider(dataInfo: owner.toOpaque(), data: pixels, size: row * texture.height) {
            info, _, _ in
            if let info {
                Unmanaged<AnyObject>.fromOpaque(info).release()
            }
        }
        if provider == nil {
            owner.release()
        }
        return provider
    }
}
