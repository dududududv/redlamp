import Foundation
import Metal
import Synchronization
import Testing
@testable import RedlampEngine

/// The decoded photos the engine keeps ready: all they hold counts against the budget, prefetches
/// stay within it, and memory pressure lets them go.
@Suite(.enabled(if: MTLCreateSystemDefaultDevice() != nil))
struct SessionCacheTests {
    static let urls = (0 ..< 4).map { URL(fileURLWithPath: "/photos/\($0).dng") }

    /// How many decodes are running.
    final class Decodes: Sendable {
        let running = Mutex(0)
    }

    let sessions: [URL: ImageSession]

    init() throws {
        let helpers = try DetailStageTests()
        var sessions: [URL: ImageSession] = [:]
        for url in Self.urls {
            sessions[url] = try helpers.makeSession(.bayer, width: 640, height: 480)
        }
        self.sessions = sessions
    }

    /// Everything a session holds: each of its textures once, and its analysis copy.
    private func held(_ session: ImageSession) -> Int {
        var textures: [any MTLTexture] = [
            session.pyramid, session.hazeMap, session.refinedHaze, session.addedHaze, session.toneBase,
            session.clarityBase,
            session.glowSource, session.glowLights, session.noiseGain,
        ]
        textures += [session.hueSatMaps?.cool, session.hueSatMaps?.warm, session.gainTableMap?.texture]
            .compactMap(\.self)
        var seen = Set<ObjectIdentifier>()
        return textures.filter { seen.insert(ObjectIdentifier($0)).inserted }.map(\.allocatedSize).reduce(0, +)
            + session.analysis.pixels.withUnsafeBytes(\.count)
    }

    private func held(_ index: Int) throws -> Int {
        try held(#require(sessions[Self.urls[index]]))
    }

    private func cache(budget: Int, building: Decodes) -> SessionCache {
        SessionCache(budget: budget) { [sessions] url in
            building.running.withLock { $0 += 1 }
            defer { building.running.withLock { $0 -= 1 } }
            guard let session = sessions[url] else { throw CancellationError() }
            return session
        }
    }

    /// Waits for the decodes `cache` started to finish and be cached.
    private func settle(_ building: Decodes) async throws {
        for _ in 0 ..< 500 where building.running.withLock({ $0 }) > 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(100))
    }

    private func cachedIndices(_ cache: SessionCache) -> [Int] {
        Self.urls.indices.filter { cache.cached(Self.urls[$0]) != nil }
    }

    @Test func `invalidated prefetch cannot repopulate the cache`() async throws {
        let url = Self.urls[0]
        let old = try #require(sessions[url])
        let fresh = try #require(sessions[Self.urls[1]])
        let started = Mutex(false)
        let release = DispatchSemaphore(value: 0)
        let cache = SessionCache(budget: 1 << 40) { _ in
            let first = started.withLock { flag in
                defer { flag = true }
                return !flag
            }
            if first {
                guard release.wait(timeout: .now() + 5) == .success else { throw CancellationError() }
                return old
            }
            return fresh
        }
        cache.prefetch([url])
        for _ in 0 ..< 200 where !started.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(started.withLock { $0 })
        cache.invalidate(url)
        release.signal()
        let opened = try await cache.session(for: url)
        #expect(opened === fresh)
        #expect(cache.cached(url) === fresh)
    }

    @Test func `the budget counts a photo's maps and analysis copy, not only its pyramid`() async throws {
        let building = Decodes()
        let cache = cache(budget: 1 << 40, building: building)
        _ = try await cache.session(for: Self.urls[0])
        let expected = try held(0)
        #expect(cache.bytesCached == expected)
    }

    /// Every photo kept ready holds its analysis copy, so the copy takes no padding.
    @Test func `a photo's analysis copy takes 12 bytes a pixel`() throws {
        let analysis = try #require(sessions[Self.urls[0]]).analysis
        #expect(analysis.pixels.withUnsafeBytes(\.count) == analysis.width * analysis.height * 12)
    }

    @Test func `prefetches stay within the budget, the photo being opened first`() async throws {
        let size = try held(0)
        for (budget, kept) in [(size * 5 / 2, [0, 1]), (size / 2, [0])] {
            let building = Decodes()
            let cache = cache(budget: budget, building: building)
            cache.prefetch(Self.urls)
            try await settle(building)
            #expect(cachedIndices(cache) == kept)
            #expect(cache.bytesCached <= max(budget, size))
        }
    }

    @Test func `a large JPEG does not prevent the next smaller raw from fitting`() async throws {
        let raw = try #require(sessions[Self.urls[0]])
        let jpeg = try DetailStageTests().makeSession(.bayer, width: 1280, height: 960)
        let large = URL(fileURLWithPath: "/photos/camera.JPG")
        let next = Self.urls[1]
        let budget = raw.allocatedBytes + jpeg.allocatedBytes
        let cache = SessionCache(budget: budget) { url in url == large ? jpeg : raw }
        _ = try await cache.session(for: Self.urls[0])
        _ = try await cache.session(for: large)
        cache.prefetch([large, next])
        for _ in 0 ..< 200 where cache.cached(next) == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(cache.cached(next) === raw)
        #expect(cache.cached(large) === jpeg)
        #expect(cache.cached(Self.urls[0]) == nil)
        #expect(cache.bytesCached == budget)
    }

    @Test func `memory pressure lets go of photos not wanted, then of all but the one open`() async throws {
        let building = Decodes()
        let cache = cache(budget: 1 << 40, building: building)
        _ = try await cache.session(for: Self.urls[3])
        cache.prefetch(Array(Self.urls.prefix(3)))
        try await settle(building)
        #expect(cachedIndices(cache) == [0, 1, 2, 3])
        cache.relieve(DispatchSource.MemoryPressureEvent.warning)
        #expect(cachedIndices(cache) == [0, 1, 2])
        cache.relieve(DispatchSource.MemoryPressureEvent.critical)
        let expected = try held(0)
        #expect(cachedIndices(cache) == [0])
        #expect(cache.bytesCached == expected)
    }

    @Test func `idle cleanup prevents an in-flight neighbour from refilling the cache`() async throws {
        let current = Self.urls[0], next = Self.urls[1]
        let started = Mutex(false)
        let unblock = DispatchSemaphore(value: 0)
        let cache = SessionCache(budget: 1 << 30, pool: SessionBudget(), worker: false) { [sessions] url, _ in
            if url == next {
                started.withLock { $0 = true }
                guard unblock.wait(timeout: .now() + 5) == .success else { throw CancellationError() }
            }
            return try #require(sessions[url])
        }
        _ = try await cache.session(for: current)
        cache.prefetch([current, next])
        for _ in 0 ..< 200 where !started.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(started.withLock { $0 })
        cache.trimSpeculation()
        unblock.signal()
        _ = try await cache.session(for: Self.urls[2])
        try await Task.sleep(for: .milliseconds(100))
        #expect(cache.cached(next) == nil)
        #expect(cache.cached(current) != nil)
        #expect(cache.cached(Self.urls[2]) != nil)
    }

    @Test func `promoting a running prefetch admits the next neighbour`() async throws {
        let current = Self.urls[0], next = Self.urls[1], after = Self.urls[2]
        let started = Mutex(Set<URL>())
        let unblock = DispatchSemaphore(value: 0)
        defer { unblock.signal() }
        let cache = SessionCache(budget: 1 << 30, pool: SessionBudget(), worker: false) { [sessions] url, _ in
            _ = started.withLock { $0.insert(url) }
            if url == next, unblock.wait(timeout: .now() + 5) != .success {
                throw CancellationError()
            }
            return try #require(sessions[url])
        }
        _ = try await cache.session(for: current)
        cache.prefetch([current, next])
        for _ in 0 ..< 200 where !started.withLock({ $0.contains(next) }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(started.withLock { $0.contains(next) })
        cache.prefetch([next, after])
        for _ in 0 ..< 200 where !started.withLock({ $0.contains(after) }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(started.withLock { $0.contains(after) })
    }

    @Test func `a worker keeps only the last of a thousand opened photos`() async throws {
        let session = try #require(sessions[Self.urls[0]])
        let cache = SessionCache(budget: 0, pool: SessionBudget(), worker: true) { _, _ in session }
        for index in 0 ..< 1000 {
            _ = try await cache.session(for: URL(fileURLWithPath: "/photos/worker-\(index).dng"))
            #expect(cache.bytesCached == session.allocatedBytes)
        }
    }

    @Test func `background export yields to a large RAW but not indefinitely`() async throws {
        let pool = SessionBudget()
        let first = try #require(sessions[Self.urls[0]])
        let cache = SessionCache(budget: 1 << 30, pool: pool, worker: false) { _, _ in first }
        let permit = await pool.acquire(cache, for: Self.urls[0])
        let start = ContinuousClock.now
        try await pool.yieldToNavigation()
        let elapsed = start.duration(to: .now)
        await pool.finish(permit, cache: cache)
        #expect(elapsed >= .milliseconds(500))
        #expect(elapsed < .seconds(2))
        try await pool.yieldToNavigation()
    }

    @Test func `two workers share one background slot and leave room for a foreground open`() async throws {
        let pool = SessionBudget()
        let first = try #require(sessions[Self.urls[0]])
        let started = Mutex(false)
        let counts = Mutex((running: 0, peak: 0))
        let unblock = DispatchSemaphore(value: 0)
        let workers = [0, 1].map { index in
            SessionCache(budget: 0, pool: pool, worker: true) { _, _ in
                counts.withLock { $0.running += 1; $0.peak = max($0.peak, $0.running) }
                defer { counts.withLock { $0.running -= 1 } }
                if index == 0 {
                    started.withLock { $0 = true }
                    guard unblock.wait(timeout: .now() + 5) == .success else { throw CancellationError() }
                }
                return first
            }
        }
        let a = Task { try await workers[0].session(for: Self.urls[0]) }
        for _ in 0 ..< 200 where !started.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(started.withLock { $0 })
        let b = Task { try await workers[1].session(for: Self.urls[1]) }
        let user = SessionCache(budget: 1 << 30, pool: pool, worker: false) { _, _ in first }
        _ = try await user.session(for: Self.urls[2])
        #expect(counts.withLock { $0.running } == 1)
        unblock.signal()
        _ = try await a.value
        _ = try await b.value
        #expect(counts.withLock { $0.peak } == 1)
    }
}

struct NavigationPrefetchTests {
    private let urls = SessionCacheTests.urls

    @Test func `jumping from library and reversing stops speculation without disabling forward navigation`() {
        var state = NavigationPrefetch()
        let start = ContinuousClock.now
        func plan(_ indices: [Int], _ step: Int) -> [URL] {
            state.plan(
                indices.map { urls[$0] },
                at: start + .milliseconds(step * 100),
                worker: false,
                small: false,
                roomy: true,
                settled: true,
                displayed: urls[3],
            )
        }
        #expect(plan([0, 1, 2], 0) == [urls[0]])
        #expect(plan([1, 2, 0, 3], 1) == [urls[1], urls[2], urls[3]])
        #expect(plan([0, 1, 2], 2) == [urls[0]])
        #expect(plan([1, 2, 0, 3], 3) == [urls[1]])
        #expect(plan([2, 3, 1], 4) == [urls[2], urls[3]])
    }

    @Test func `only a settled forward step looks two photos ahead`() {
        let start = ContinuousClock.now
        let current = [urls[1], urls[2], urls[0], urls[3]]
        var state = NavigationPrefetch()
        func plan(
            _ input: [URL], _ delay: Int, settled: Bool = true, roomy: Bool = true,
            worker: Bool = false, small: Bool = false,
        ) -> [URL] {
            state.plan(
                input,
                at: start + .milliseconds(delay),
                worker: worker,
                small: small,
                roomy: roomy,
                settled: settled,
            )
        }
        let first = Array(urls.prefix(2))
        #expect(plan(urls, 0) == first)
        #expect(plan(current, 25) == [urls[1], urls[2], urls[3]])
        #expect(plan(urls, 50) == [urls[0]])
        #expect(plan(current, 75, settled: false) == [urls[1]])
        #expect(plan(urls, 500) == [urls[0]])
        #expect(plan(current, 700, roomy: false) == [urls[1]])
        #expect(plan(urls, 1000) == [urls[0]])
        #expect(plan(current, 4000) == Array(current.prefix(2)))
        #expect(plan([], 4100).isEmpty)
        #expect(plan(urls, 4110) == first)
        #expect(plan(current, 4120, small: true) == current)
        let jump = [URL(fileURLWithPath: "/other/frame.ARW"), URL(fileURLWithPath: "/other/next.ARW")]
        #expect(plan(jump, 4300) == [jump[0]])
        #expect(plan([jump[1], urls[0], jump[0]], 4350) == [jump[1], urls[0]])
        #expect(plan(urls, 4400, worker: true) == [urls[0]])
        #expect(plan(current, 4900, worker: true) == [urls[1]])
    }
}
