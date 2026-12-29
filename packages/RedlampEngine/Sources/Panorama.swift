import Foundation
import RedlampEngineAPI
import simd

/// Small rotations of the camera are only accepted when the overlap can actually
/// be described by a translation. Reject parallax rather than stretching the scene.
enum Panorama {
    struct Match {
        let x: Int
        let y: Int
        let correlation: Double
        let controls: Int
        let rms: Double
        let stops: Float
    }

    struct Layout {
        let origins: [SIMD2<Int>]
        let matches: [Match]
        let width: Int
        let height: Int
    }

    /// The origin of b in a. Only pixels inside the actual overlap contribute.
    static func score(_ a: LumaImage, _ b: LumaImage, x: Int, y: Int, patch: SIMD2<Int>? = nil) -> Double {
        let x0 = max(0, x)
        let x1 = min(a.width, a.width + x)
        let y0 = max(0, y)
        let y1 = min(a.height, a.height + y)
        guard x1 - x0 >= 8, y1 - y0 >= 8 else { return -1 }
        let step = patch == nil ? max(1, max(x1 - x0, y1 - y0) / 60) : 1
        let left = max(x0, patch.map { $0.x - 12 } ?? x0)
        let right = min(x1, patch.map { $0.x + 13 } ?? x1)
        let top = max(y0, patch.map { $0.y - 12 } ?? y0)
        let bottom = min(y1, patch.map { $0.y + 13 } ?? y1)
        // Reject up to two local outliers (e.g. a car crossing the overlap)
        // without allowing any one small patch to decide the global match.
        let strips = patch == nil && right - left >= 18 ? 6 : 1
        var values = [Double]()
        for k in 0 ..< strips {
            let start = left + (right - left) * k / strips
            let end = left + (right - left) * (k + 1) / strips
            var n = 0.0, sumA = 0.0, sumB = 0.0, aa = 0.0, bb = 0.0, ab = 0.0
            for v in stride(from: top, to: bottom, by: step) {
                for u in stride(from: start, to: end, by: step) {
                    let p = Double(a.pixels[v * a.width + u])
                    let q = Double(b.pixels[(v - y) * b.width + u - x])
                    n += 1
                    sumA += p
                    sumB += q
                    aa += p * p
                    bb += q * q
                    ab += p * q
                }
            }
            let va = n * aa - sumA * sumA
            let vb = n * bb - sumB * sumB
            if n >= 36, min(va, vb) > 1e-5 * n * n {
                values.append((n * ab - sumA * sumB) / sqrt(va * vb))
            }
        }
        let required = strips == 1 ? 1 : 4
        guard values.count >= required else { return -1 }
        return values.sorted().suffix(required).reduce(0,+) / Double(required)
    }

    static func match(_ first: ExposureFrame, _ second: ExposureFrame, pair: Int) throws -> Match {
        let failure = EngineError
            .renderFailed(
                String(
                    localized: "Frames \(pair) and \(pair + 1) do not match. Use overlapping views in horizontal order with distinct detail.",
                ),
            )
        var pyramid = [(first.guide, second.guide)]
        while let (a, b) = pyramid.last, max(a.width, a.height) > 144, min(a.width, a.height) > 72 {
            pyramid.append((a.halved(), b.halved()))
        }
        // Downsampling hides texture that can distinguish repeated windows. Keep
        // different hypotheses until the full-resolution detail can separate them.
        typealias Candidate = (x: Int, y: Int, score: Double)
        var best: [Candidate] = [(0, 0, 0)]
        for level in pyramid.indices.reversed() {
            let (a, b) = pyramid[level]
            let coarse = level == pyramid.count - 1
            let dx = coarse ? 4 * a.width / 5 : 2
            let dy = coarse ? max(2, a.height / 10) : 2
            var candidates = [Candidate]()
            for seed in best {
                let cx = seed.x * 2, cy = seed.y * 2
                for u in (cx - dx) ... (cx + dx) {
                    try Task.checkCancellation()
                    if abs(u) < a.width / 6 || abs(u) > 4 * a.width / 5 {
                        continue
                    }
                    for v in (cy - dy) ... (cy + dy) {
                        let value = score(a, b, x: u, y: v)
                        if value > 0.45 {
                            candidates.append((u, v, value))
                        }
                    }
                }
            }
            best.removeAll(keepingCapacity: true)
            for entry in candidates.sorted(by: { $0.score > $1.score }) {
                if best.contains(where: { abs($0.x - entry.x) <= 3 && abs($0.y - entry.y) <= 3 }) {
                    continue
                }
                best.append(entry)
                if best.count == 8 {
                    break
                }
            }
            guard !best.isEmpty else { throw failure }
        }
        let (x, y, peak) = best[0]
        guard best.dropFirst().allSatisfy({ $0.score < peak - 0.012 }) else { throw failure }
        guard peak > 0.83, abs(y) <= first.height / 10 else { throw failure }
        let (a, b) = pyramid[0]
        var errors = [Int]()
        var ratios = [Float]()
        let left = max(0, x), top = max(0, y)
        let w = a.width - abs(x), h = a.height - abs(y)
        for r in 1 ... 4 {
            for c in 1 ... 4 {
                let p = SIMD2(left + w * c / 5, top + h * r / 5)
                var best = score(a, b, x: x, y: y, patch: p)
                var error = 0
                for i in -3 ... 3 {
                    for j in -3 ... 3 {
                        let value = score(a, b, x: x + i, y: y + j, patch: p)
                        if value > best + 0.0001 {
                            best = value
                            error = i * i + j * j
                        }
                    }
                }
                if best > 0.82 {
                    errors.append(error)
                }
            }
        }
        guard errors.count >= 6 else { throw failure }
        let rms = sqrt(Double(errors.reduce(0,+)) / Double(errors.count))
        guard rms <= 1.25 else { throw failure }
        for v in stride(from: top, to: top + h, by: max(1, h / 100)) {
            for u in stride(from: left, to: left + w, by: max(1, w / 100)) {
                let p = first.pixels[v * a.width + u]
                let q = second.pixels[(v - y) * a.width + u - x]
                if min(p.y, q.y) > 0.01, max(p.w, q.w) < 0.97 {
                    ratios.append(log2(q.y / p.y))
                }
            }
        }
        guard ratios.count >= 30 else { throw failure }
        ratios.sort()
        let stops = ratios[ratios.count / 2]
        guard abs(stops) <= 1.5 else { throw failure }
        return Match(x: x, y: y, correlation: peak, controls: errors.count, rms: rms, stops: stops)
    }

    static func layout(_ frames: [ExposureFrame]) throws -> Layout {
        guard frames.count == 3, let first = frames.first, min(first.width, first.height) >= 64,
              frames.allSatisfy({ $0.width == first.width && $0.height == first.height &&
                      $0.pixels.count == first.width * first.height }) else {
            throw EngineError.renderFailed(String(localized: "Use three photos from the same camera at the same size."))
        }
        let a = try match(first, frames[1], pair: 1)
        let b = try match(frames[1], frames[2], pair: 2)
        guard a.x * b.x > 0 else {
            throw EngineError
                .renderFailed(
                    String(localized: "Frame 3 reverses direction. Order the photos from one side to the other."),
                )
        }
        let xs = [0, a.x, a.x + b.x], ys = [0, a.y, a.y + b.y]
        let left = xs.min()!, top = ys.max()!
        return Layout(
            origins: xs.indices.map { SIMD2(xs[$0] - left, ys[$0] - top) },
            matches: [a, b],
            width: first.width + xs.max()! - left,
            height: first.height + ys.min()! - top,
        )
    }

    /// A continuous top-to-bottom seam avoids duplicated edges in a moving overlap.
    /// Limit its search to the inner 60% so there is room to feather both sides.
    static func seam(
        _ frames: [ExposureFrame],
        layout: Layout,
        left: Int,
        right: Int,
        scales: [Float],
    ) throws -> [Int] {
        let width = frames[0].width
        let start = layout.origins[right].x
        let overlap = layout.origins[left].x + width - start
        let margin = overlap / 5
        let count = overlap - 2 * margin
        var previous = [Float](repeating: 0, count: count)
        var next = previous
        var path = [Int8](repeating: 0, count: count * layout.height)
        for y in 0 ..< layout.height {
            try Task.checkCancellation()
            let a = (y - layout.origins[left].y) * width + width - overlap + margin
            let b = (y - layout.origins[right].y) * width + margin
            for i in 0 ..< count {
                var pred = i
                if i > 0, previous[i - 1] < previous[pred] {
                    pred = i - 1
                }
                if i + 1 < count, previous[i + 1] < previous[pred] {
                    pred = i + 1
                }
                path[y * count + i] = Int8(pred - i)
                let p = frames[left].pixels[a + i] * scales[left]
                let q = frames[right].pixels[b + i] * scales[right]
                let d = abs(p - q)
                let distance = Float(abs(2 * i - count)) / Float(count)
                let cost = (d.x + d.y + d.z) / (0.06 + p.y + q.y) + 0.008 * distance
                next[i] = cost + previous[pred]
            }
            swap(&previous, &next)
        }
        var i = previous.indices.min(by: { previous[$0] < previous[$1] }) ?? count / 2
        var result = [Int](repeating: 0, count: layout.height)
        for y in (0 ..< layout.height).reversed() {
            result[y] = start + margin + i
            i += Int(path[y * count + i])
        }
        return result
    }

    static func stitch(_ frames: [ExposureFrame], layout: Layout) throws -> [SIMD4<Float>] {
        let width = frames[0].width
        let stops = [-layout.matches[0].stops, 0, layout.matches[1].stops]
        let scales = stops.map { exp2(-$0) }
        let order = frames.indices.sorted { layout.origins[$0].x < layout.origins[$1].x }
        var pixels = [SIMD4<Float>](repeating: .zero, count: layout.width * layout.height)
        for (position, index) in order.enumerated() {
            let origin = layout.origins[index]
            let left = order[max(0, position - 1)]
            let edge = position == 0 ? [] : try seam(frames, layout: layout, left: left, right: index, scales: scales)
            let overlap = position == 0 ? 0 : layout.origins[left].x + width - origin.x
            let radius = Float(max(1, min(96, overlap / 6)))
            for y in 0 ..< layout.height {
                try Task.checkCancellation()
                let row = (y - origin.y) * width
                for u in 0 ..< width {
                    let x = origin.x + u
                    let at = y * layout.width + x
                    var p = frames[index].pixels[row + u] * scales[index]
                    if u < overlap {
                        let old = pixels[at]
                        let d = abs(old - p)
                        let difference = (d.x + d.y + d.z) / (0.06 + old.y + p.y)
                        let blend = max(1, radius / (1 + 60 * difference))
                        let t = max(0, min(1, 0.5 + Float(x - edge[y]) / (2 * blend)))
                        p = old + (p - old) * (t * t * (3 - 2 * t))
                    }
                    p.w = 1
                    pixels[at] = p
                }
            }
        }
        return pixels
    }
}

public extension RedlampEngine {
    func panorama(_ sources: [URL]) async throws -> ExposureComposite {
        let frames = try await compositionFrames(sources)
        let layout = try Panorama.layout(frames)
        let pixels = try Panorama.stitch(frames, layout: layout)
        let matches = layout.matches
        let solution = ExposureMerge.Solution(
            reference: 1,
            transforms: [],
            correlations: [Float(matches[0].correlation), 1, Float(matches[1].correlation)],
            stops: [-matches[0].stops, 0, matches[1].stops],
        )
        try Task.checkCancellation()
        return try compositeOutput(pixels, width: layout.width, height: layout.height, solution: solution)
    }
}
