import Darwin

/// RGB triples without SIMD padding. Large analysis planes own their pages so
/// dropping a session also returns those pages after a long sequence of opens.
/// The buffer is immutable after init and never escapes its owner's lifetime.
final class PackedRGB: RandomAccessCollection, @unchecked Sendable {
    private let values: UnsafeBufferPointer<Float>
    private let mapped: Bool

    init(_ colours: some Collection<SIMD3<Float>>) {
        let count = colours.count * 3
        let size = count * MemoryLayout<Float>.stride
        let storage: UnsafeMutablePointer<Float>
        if size >= 1 << 20,
           let base = mmap(nil, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0),
           base != MAP_FAILED {
            storage = base.bindMemory(to: Float.self, capacity: count)
            mapped = true
        } else {
            storage = .allocate(capacity: count)
            mapped = false
        }
        var offset = 0
        for colour in colours {
            precondition(offset < count)
            (storage + offset).initialize(to: colour.x)
            (storage + offset + 1).initialize(to: colour.y)
            (storage + offset + 2).initialize(to: colour.z)
            offset += 3
        }
        precondition(offset == count)
        values = UnsafeBufferPointer(start: storage, count: count)
    }

    deinit {
        guard let base = UnsafeMutablePointer(mutating: values.baseAddress) else { return }
        if mapped {
            munmap(base, values.count * MemoryLayout<Float>.stride)
        } else {
            base.deallocate()
        }
    }

    var startIndex: Int {
        0
    }

    var endIndex: Int {
        values.count / 3
    }

    subscript(index: Int) -> SIMD3<Float> {
        precondition(index >= 0 && index < endIndex)
        return withExtendedLifetime(self) {
            SIMD3(values[index * 3], values[index * 3 + 1], values[index * 3 + 2])
        }
    }

    func withUnsafeBytes<R>(_ body: (UnsafeRawBufferPointer) throws -> R) rethrows -> R {
        try withExtendedLifetime(self) { try body(UnsafeRawBufferPointer(values)) }
    }
}
