import Accelerate
import Foundation
import RedlampServices

/// The B025 guided blend on the half-resolution quad grid. One weight for all four phases.
extension PMRID {
    private static func passes<T>(_ input: [T], _ filter: ([T], Int, Int, Int) -> T) -> [T] {
        var from = input
        var to = input
        for step in [1, width] {
            for y in 0 ..< height {
                for x in 0 ..< width {
                    let i = y * width + x
                    to[i] = filter(from, i, step, step == 1 ? x : y)
                }
            }
            swap(&from, &to)
        }
        return from
    }

    private static func index(_ i: Int, _ step: Int, _ pos: Int, _ offset: Int) -> Int {
        let n = step == 1 ? width : height
        let p = pos + offset
        let reflected = p < 0 ? -1 - p : (p >= n ? 2 * n - 1 - p : p)
        return i + (reflected - pos) * step
    }

    private static func smooth(_ signal: [Float], sigma: Float) -> [Float] {
        let radius = Int(4 * sigma)
        let weights = (-radius ... radius).map { exp(-Float($0 * $0) / (2 * sigma * sigma)) }
        let sum = weights.reduce(0, +)
        let kernel = weights.map { $0 / sum }
        // Convolve contiguous rows twice, transposing after each pass. Mirror the borders
        // exactly as in B025, including the first and last pixel.
        var current = signal
        var filtered = signal
        for columns in [width, height] {
            let rows = signal.count / columns
            // Leave room for the final vector load of a non-multiple-of-four kernel.
            var padded = [Float](repeating: 0, count: columns + 2 * radius + 3)
            current.withUnsafeBufferPointer { source in
                filtered.withUnsafeMutableBufferPointer { target in
                    for y in 0 ..< rows {
                        let start = y * columns
                        padded.withUnsafeMutableBufferPointer { line in
                            let base = line.baseAddress!
                            base.advanced(by: radius).update(from: source.baseAddress! + start, count: columns)
                            for i in 0 ..< radius {
                                base[radius - 1 - i] = source[start + i]
                                base[radius + columns + i] = source[start + columns - 1 - i]
                            }
                            vDSP_conv(
                                base,
                                1,
                                kernel,
                                1,
                                target.baseAddress! + start,
                                1,
                                vDSP_Length(columns),
                                vDSP_Length(kernel.count),
                            )
                        }
                    }
                }
            }
            vDSP_mtrans(filtered, 1, &current, 1, vDSP_Length(columns), vDSP_Length(rows))
        }
        return current
    }

    private static func localMean(_ input: [Quad]) -> [Quad] {
        var source = input
        var target = input
        for step in [1, width] {
            let n = step == 1 ? width : height
            let rows = step == 1 ? height : width
            for row in 0 ..< rows {
                let start = step == 1 ? row * width : row
                var sum = Quad.zero
                for j in -8 ... 8 {
                    sum += source[index(start, step, 0, j)]
                }
                target[start] = sum / 17
                for p in 1 ..< n {
                    let i = start + p * step
                    sum += source[index(i, step, p, 8)] - source[index(i, step, p, -9)]
                    target[i] = sum / 17
                }
            }
            swap(&source, &target)
        }
        return source
    }

    static func protect(_ raw: [Quad], estimate: [Quad], noise: NoiseModel, standalone: Bool = false) throws -> [Quad] {
        guard raw.count == width * height, estimate.count == raw.count else { throw BayerFailure.invalidPrediction }
        var green = [Float](repeating: 0, count: raw.count)
        for i in raw.indices {
            for c in 0 ..< 4 {
                guard estimate[i][c].isFinite, abs(estimate[i][c]) <= 4 else { throw BayerFailure.invalidPrediction }
            }
            green[i] = (estimate[i].y + estimate[i].z) * 0.5
        }
        let blur = smooth(green, sigma: 1)
        var gradient = green
        var dark = green
        for y in 0 ..< height {
            let u = max(0, y - 1), d = min(height - 1, y + 1)
            for x in 0 ..< width {
                let l = max(0, x - 1), r = min(width - 1, x + 1)
                let i = y * width + x
                let dx = (blur[y * width + r] - blur[y * width + l]) / Float(r - l)
                let dy = (blur[d * width + x] - blur[u * width + x]) / Float(d - u)
                let std = max(1e-5, sqrt(max(0, green[i]) * noise.a.y + noise.b.y))
                gradient[i] = min(1, max(0, sqrt(dx * dx + dy * dy) / std - 0.4))
                dark[i] = min(1, max(0, 3 - blur[i] / std))
            }
        }
        let edge = passes(gradient) { line, i, step, p in
            var value: Float = 0
            for j in -2 ... 2 {
                value = max(value, line[index(i, step, p, j)])
            }
            return value
        }
        let edges = smooth(edge, sigma: 1.5)
        let preserve = smooth(dark, sigma: 1.5)
        var delta = raw
        // Process 32 has no global RGB denoiser after the mosaic. Use the full estimate
        // in flats. In deep shadows a gradient may just be noise, so only restore edge
        // texture where the green signal is reliable.
        for i in raw.indices {
            let weight = standalone ? 1 - 0.60 * edges[i] * (1 - preserve[i]) : 0.55 - 0.40 * edges[i]
            delta[i] = (estimate[i] - raw[i]) * weight
        }
        let bias = localMean(delta)
        for i in raw.indices {
            delta[i] = raw[i] + delta[i] - bias[i] * (standalone ? preserve[i] : 0.75 * preserve[i])
        }
        return delta
    }
}
