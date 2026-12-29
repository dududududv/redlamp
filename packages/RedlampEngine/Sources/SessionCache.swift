import Darwin
import Foundation
import RedlampEngineAPI
import Synchronization

/// One admission queue across Develop, export and Library. Reservations cover decode and
/// upload only. A worker must never hold a permit while waiting for Develop.
actor SessionBudget {
    // Fit two 33 MP sessions and one 60 MP neighbour during navigation.
    // On smaller machines retain the tighter queue and single-photo budget.
    static let roomy = ProcessInfo.processInfo.physicalMemory >= 32 << 30
    static let interactiveBytes = (roomy ? 1792 : 768) << 20
    static let shared = SessionBudget(capacity: (roomy ? 3 : 2) << 30)

    private struct Request {
        let cache: SessionCache
        let url: URL
        let continuation: CheckedContinuation<Int, Never>
    }

    private final class Owner {
        weak var cache: SessionCache?
        init(_ cache: SessionCache) {
            self.cache = cache
        }
    }

    private var owners: [Owner] = []
    private var waiting: [Request] = []
    private var running: [Int: (bytes: Int, cache: SessionCache, url: URL)] = [:]
    private var serial = 0
    private let capacity: Int

    init(capacity: Int = 2 << 30) {
        self.capacity = capacity
    }

    func acquire(_ cache: SessionCache, for url: URL) async -> Int {
        await withCheckedContinuation { continuation in
            waiting.append(Request(cache: cache, url: url, continuation: continuation))
            schedule()
        }
    }

    /// Keep foreground decodes responsive. Only background exports wait for
    /// large pyramids, and continuous navigation must not starve an export.
    func yieldToNavigation() async throws {
        let until = ContinuousClock.now + .milliseconds(500)
        while ContinuousClock.now < until,
              running.values.contains(where: { !$0.cache.worker && $0.bytes >= 512 << 20 }) {
            try await Task.sleep(for: .milliseconds(15))
        }
    }

    private func schedule() {
        while running.count < 2, !waiting.isEmpty {
            // Re-evaluate priority: a prefetched photo may now be the one on screen.
            let index = waiting.firstIndex { $0.cache.isForeground($0.url) } ?? 0
            let request = waiting[index]
            let background = !request.cache.isForeground(request.url)
            // The previous speculative decode can now be the current photo.
            // Its original priority must not block reading the next neighbour.
            if background, let other = running.values.first, !other.cache.isForeground(other.url) {
                // Two neighbours may overlap within one interactive cache.
                // Export and preview workers still share one background slot.
                guard other.cache === request.cache, request.cache.allowsParallelReadAhead else { return }
            }
            let bytes = request.cache.reservation(for: request.url)
            if !running.isEmpty, running.values.reduce(bytes, { $0 + $1.bytes }) > capacity {
                return
            }
            waiting.remove(at: index)
            serial += 1
            running[serial] = (bytes, request.cache, request.url)
            request.continuation.resume(returning: serial)
        }
    }

    func finish(_ id: Int, cache: SessionCache) {
        running[id] = nil
        owners.removeAll { $0.cache == nil || $0.cache === cache }
        owners.append(Owner(cache))
        // Evict speculative sessions from older engines first. An active image may
        // exceed the cache target by itself and must stay available for the next frame.
        let live = owners.compactMap(\.cache)
        var excess = live.reduce(0) { $0 + $1.bytesCached } - (Self.interactiveBytes + (128 << 20))
        for owner in live where excess > 0 {
            excess -= owner.trimSpeculation()
        }
        schedule()
    }
}

/// Decoded images kept on the GPU, so moving between photos doesn't wait on a decode.
///
/// `wanted` lists the images to keep ready, most important first; the first is the one
/// being opened. Decodes start in that order, a few at a time, and finished sessions stay
/// cached within a byte budget, least recently used evicted first. Wanted sessions go last,
/// least wanted first, and are decoded only while they fit; the one being opened is kept
/// whatever its size.
final class SessionCache: Sendable {
    typealias Build = @Sendable (URL, @Sendable () -> Bool) throws -> ImageSession
    private typealias Waiter = CheckedContinuation<ImageSession, any Error>

    /// The image being opened may use any slot; prefetches get fewer, so it never queues
    /// behind them.
    private static let maxDecodes = 3
    private static let maxPrefetchDecodes = 2

    private struct Entry {
        let session: ImageSession
        let bytes: Int
        var lastUse: UInt64
    }

    private struct Work {
        var start: [URL] = []
        var resume: [(Waiter, Result<ImageSession, any Error>)] = []
    }

    private struct State {
        var ready: [URL: Entry] = [:]
        var decoding: Set<URL> = []
        var failed: Set<URL> = []
        var waiters: [URL: [Waiter]] = [:]
        var wanted: [URL] = []
        /// Decoding when every session was let go of, and not asked for since: not kept once done.
        var released: Set<URL> = []
        /// The underlying file changed during decode. A subsequent request
        /// must wait for a fresh decode, even if it arrived before this one finished.
        var invalidated: Set<URL> = []
        var hits = 0
        var misses = 0
        var discarded = 0
        var builds = 0
        var clock: UInt64 = 0
        var bytes = 0
        /// What the latest decoded session held: the guess for one not decoded yet.
        var typical = 0
        // Mixed shoots often alternate large camera JPEGs and a different
        // sensor's RAW files. Keep two scalar estimates, never a per-file map.
        var rawBytes = 0
        var otherBytes = 0

        var idle: Task<Void, Never>?
        var generation: UInt64 = 0

        func estimate(_ url: URL) -> Int {
            let size = SupportedFormats.isRaw(url) ? rawBytes : otherBytes
            return size > 0 ? size : typical
        }

        mutating func trim() {
            wanted = Array(wanted.prefix(1))
            released.formUnion(decoding.subtracting(wanted))
            keep(only: wanted)
        }

        mutating func touch(_ url: URL) -> ImageSession? {
            guard var entry = ready[url] else {
                misses += 1
                return nil
            }
            hits += 1
            clock += 1
            entry.lastUse = clock
            ready[url] = entry
            return entry.session
        }

        mutating func insert(_ session: ImageSession, for url: URL, budget: Int) {
            clock += 1
            let size = session.allocatedBytes
            ready[url] = Entry(session: session, bytes: size, lastUse: clock)
            bytes += size
            typical = size
            if SupportedFormats.isRaw(url) {
                rawBytes = size
            } else {
                otherBytes = size
            }
            while bytes > budget,
                  let oldest = ready.filter({ !wanted.contains($0.key) })
                  .min(by: { $0.value.lastUse < $1.value.lastUse }) {
                remove(oldest.key)
            }
            for url in wanted.dropFirst().reversed() where bytes > budget {
                if ready[url] != nil {
                    // A larger neighbour can exceed the estimate. Do not immediately rebuild it.
                    wanted.removeAll { $0 == url }
                    remove(url)
                }
            }
        }

        mutating func remove(_ url: URL) {
            if let entry = ready.removeValue(forKey: url) {
                bytes -= entry.bytes
            }
        }

        /// Lets go of every session but those of `kept`.
        mutating func keep(only kept: some Sequence<URL>) {
            let kept = Set(kept)
            for url in Array(ready.keys) where !kept.contains(url) {
                remove(url)
            }
        }

        mutating func schedule(budget: Int) -> Work {
            var work = Work()
            // Nothing would ever finish these: they aren't decoding and nobody wants them.
            for (url, pending) in waiters where !decoding.contains(url) && !wanted.contains(url) {
                waiters[url] = nil
                work.resume += pending.map { ($0, .failure(CancellationError())) }
            }
            var planned = 0
            for (index, url) in wanted.enumerated() where !failed.contains(url) {
                planned += ready[url]?.bytes ?? estimate(url)
                // Past the one being opened, only what fits: on a small budget the least wanted
                // aren't decoded at all.
                if index > 0, waiters[url] == nil, planned > budget || typical == 0 {
                    continue
                }
                // A large sensor needs two scratch planes in addition to the
                // final pyramid. Don't overlap that allocation with a second
                // speculative RAW. finish() schedules the next wanted URL.
                // Keep the hot pair when it already holds a GiB: one more
                // 61 MP build can take nearly two GiB before insertion.
                // An explicit selection always has priority over this cap.
                if index > 0, rawBytes >= 256 << 20, SupportedFormats.isRaw(url),
                   waiters[url] == nil, !decoding.isEmpty || bytes >= 1024 << 20 {
                    continue
                }
                guard ready[url] == nil, !decoding.contains(url),
                      decoding.count < (index == 0 ? SessionCache.maxDecodes : SessionCache.maxPrefetchDecodes)
                else { continue }
                decoding.insert(url)
                work.start.append(url)
            }
            return work
        }
    }

    private let state = Mutex(State())
    private let budget: Int
    private let build: Build

    private let pool: SessionBudget?
    fileprivate let worker: Bool

    convenience init(budget: Int, build: @escaping @Sendable (URL) throws -> ImageSession) {
        self.init(budget: budget, pool: nil, worker: false) { url, _ in try build(url) }
    }

    init(budget: Int, pool: SessionBudget?, worker: Bool, build: @escaping Build) {
        self.pool = pool
        self.worker = worker
        self.budget = budget
        self.build = build
    }

    /// A small preview is cheap enough to read ahead even during rapid navigation.
    var canPrefetchRapidly: Bool {
        !worker && state.withLock { $0.typical > 0 && $0.typical < (48 << 20) }
    }

    var currentReady: Bool {
        state.withLock { state in
            guard let url = state.wanted.first else { return false }
            return state.ready[url] != nil
        }
    }

    fileprivate var allowsParallelReadAhead: Bool {
        canPrefetchRapidly || (!worker && SessionBudget.roomy && budget >= SessionBudget.interactiveBytes)
    }

    fileprivate func reservation(for url: URL) -> Int {
        // Account for expanded samples, their IPC copy and the GPU upload.
        state.withLock { state in
            let estimated = state.estimate(url)
            guard estimated > 0 else { return 768 << 20 }
            guard SessionBudget.roomy, !worker else { return max(64 << 20, 3 * estimated) }
            // Count the session plus staging. Mosaic replies usually carry
            // one UInt16 per pixel, bitmaps carry four. Keep extra headroom
            // for the latter and the full fallback for unknown formats.
            let bytes = if SupportedFormats.isRaw(url) {
                2 * estimated
            } else if SupportedFormats.bitmapExtensions.contains(url.pathExtension.lowercased()) {
                5 * estimated / 2
            } else {
                3 * estimated
            }
            return max(64 << 20, bytes)
        }
    }

    fileprivate func isForeground(_ url: URL) -> Bool {
        !worker && state.withLock { $0.wanted.first == url }
    }

    @discardableResult
    func trimSpeculation() -> Int {
        state.withLock { state in
            let before = state.bytes
            state.trim()
            return before - state.bytes
        }
    }

    private func scheduleIdleTrim(_ state: inout State) {
        guard pool != nil else { return }
        state.generation += 1
        let generation = state.generation
        state.idle?.cancel()
        state.idle = Task.detached(priority: .utility) { [weak self] in
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            guard let self else { return }
            let trimmed = self.state.withLock { state in
                guard state.generation == generation else { return false }
                state.trim()
                return true
            }
            // Release the allocator's empty large pages off the interaction path.
            if trimmed, !worker {
                malloc_zone_pressure_relief(nil, 0)
            }
        }
    }

    /// The session for `url` if it is already decoded.
    func cached(_ url: URL) -> ImageSession? {
        state.withLock { $0.touch(url) }
    }

    /// The session for `url`, decoding it first if needed. `url` becomes the most wanted image.
    func session(for url: URL) async throws -> ImageSession {
        if let session = cached(url) {
            return session
        }
        return try await withCheckedThrowingContinuation { continuation in
            let work = state.withLock { state -> Work in
                if let session = state.touch(url) {
                    return Work(resume: [(continuation, .success(session))])
                }
                state.failed.remove(url)
                state.released.remove(url)
                if pool != nil, state.wanted.first != url {
                    state.wanted = [url]
                } else {
                    state.wanted.removeAll { $0 == url }
                    state.wanted.insert(url, at: 0)
                }
                scheduleIdleTrim(&state)
                state.waiters[url, default: []].append(continuation)
                return state.schedule(budget: budget)
            }
            run(work)
        }
    }

    /// Forgets `url`'s session, so the next request decodes the file again.
    func invalidate(_ url: URL) {
        state.withLock { state in
            state.remove(url)
            state.failed.remove(url)
            if state.decoding.contains(url) {
                state.invalidated.insert(url)
                if state.waiters[url] == nil {
                    state.wanted.removeAll { $0 == url }
                }
            }
        }
    }

    /// Lets go of every session, those still decoding once they're done, and wants none.
    func removeAll() {
        state.withLock { state in
            state.idle?.cancel()
            state.generation += 1
            state.wanted = []
            state.keep(only: [])
            state.released = state.decoding
            state.failed.removeAll()
        }
    }

    var diagnostics: (bytes: Int, ready: Int, pending: Int, hits: Int, misses: Int, discarded: Int, builds: Int) {
        state.withLock { ($0.bytes, $0.ready.count, $0.decoding.count, $0.hits, $0.misses, $0.discarded, $0.builds) }
    }

    /// What the cached sessions hold, as the budget counts it.
    var bytesCached: Int {
        state.withLock { $0.bytes }
    }

    /// Lets go of sessions when the system runs short of memory: on a warning those not wanted,
    /// when critical all but the one being opened. The next `prefetch` decodes them again.
    func relieve(_ pressure: DispatchSource.MemoryPressureEvent) {
        state.withLock { state in
            if pressure.contains(.critical) {
                state.trim()
            } else if pressure.contains(.warning) {
                state.keep(only: state.wanted)
            }
        }
    }

    func prefetch(_ urls: [URL]) {
        let work = state.withLock { state -> Work in
            var seen = Set<URL>()
            let previous = state.wanted.first
            state.wanted = urls.filter { seen.insert($0).inserted }
            if pool != nil, !worker, let first = state.wanted.first, SupportedFormats.isRaw(first),
               state.ready[first] == nil, state.rawBytes >= 256 << 20 {
                // Evict stale large sessions before the new mosaic and GPU scratch
                // textures are allocated. Preserve the immediately previous frame.
                state.keep(only: state.wanted + [previous].compactMap(\.self))
            }
            if pool != nil {
                state.released.formUnion(state.decoding.subtracting(state.wanted))
            }
            // A previous failed read must not suppress prefetch forever after reconnecting.
            state.failed.formIntersection(state.wanted)
            state.released.subtract(state.wanted)
            scheduleIdleTrim(&state)
            return state.schedule(budget: budget)
        }
        run(work)
    }

    private func finish(_ url: URL, _ result: Result<ImageSession, any Error>) {
        let work = state.withLock { state -> Work in
            state.decoding.remove(url)
            let released = state.released.remove(url) != nil
            if state.invalidated.remove(url) != nil {
                state.discarded += 1
                return state.schedule(budget: budget)
            }
            switch result {
            case let .success(session):
                if !released, pool == nil || state.wanted.contains(url) || state.waiters[url] != nil {
                    state.insert(session, for: url, budget: budget)
                } else {
                    state.discarded += 1
                }
            case .failure(is Discarded):
                state.discarded += 1
                return state.schedule(budget: budget)
            case .failure:
                if state.wanted.contains(url) {
                    state.failed.insert(url)
                }
            }
            let finished = state.waiters.removeValue(forKey: url) ?? []
            var work = state.schedule(budget: budget)
            work.resume += finished.map { ($0, result) }
            return work
        }
        run(work)
    }

    struct Discarded: Error {}

    private func needed(_ url: URL) -> Bool {
        state.withLock {
            !$0.invalidated.contains(url) && !$0.released
                .contains(url) && ($0.waiters[url] != nil || $0.wanted.contains(url))
        }
    }

    private func run(_ work: Work) {
        for (waiter, result) in work.resume {
            waiter.resume(with: result)
        }
        for url in work.start {
            Task.detached(priority: .userInitiated) { [self] in
                let permit = await pool?.acquire(self, for: url)
                let result = Result {
                    guard pool == nil || needed(url) else { throw Discarded() }
                    state.withLock { $0.builds += 1 }
                    return try autoreleasepool {
                        try build(url) { self.needed(url) }
                    }
                }
                finish(url, result)
                if let permit {
                    await pool?.finish(permit, cache: self)
                }
            }
        }
    }
}
