import Foundation
import RedlampServices

extension Fixture {
    func standaloneSeams() throws {
        let grid = try MosaicGrid(raw)
        let model = try PMRID(url: model)
        let image = try grid.compose(raw, area: SensorRegion(raw)) { key in
            let tile = try SensorTile(raw, left: key.x, top: key.y, mirrorTail: true)
            return try autoreleasepool { try tile.denoise(with: model, standalone: true) }
        }
        print("standalone", raw.width, raw.height, grid.columns.count * grid.rows.count)
        try testSeams(grid, image, standalone: true)
    }

    /// Select detailed crossings on the unfiltered raw, then put each crossing at the
    /// centre of a single independent inference. Compare along rows and columns separately.
    func testSeams(_ grid: MosaicGrid, _ actual: DecodedImage, standalone: Bool = false) throws {
        let source = raw.samples
        let assembled = actual.samples
        let model = try PMRID(url: model)
        var scores = [(x: Int, y: Int, score: Int)]()
        for row in grid.rows.dropFirst() {
            for col in grid.columns.dropFirst() {
                let x = col.support.lowerBound + 64, y = row.support.lowerBound + 64
                var score = 0
                for dy in -64 ..< 64 {
                    for dx in -64 ..< 64 {
                        let i = (y + dy) * raw.width + x + dx
                        if abs(Int(source[i]) - Int(source[i + 4])) > 256 {
                            score += 1
                        }
                        if abs(Int(source[i]) - Int(source[i + 4 * raw.width])) > 256 {
                            score += 1
                        }
                    }
                }
                scores.append((x, y, score))
            }
        }
        let best = scores.sorted { $0.score > $1.score }.prefix(4)
        guard best.count == 4 else { throw CheckError.grid }
        for (x, y, _) in best {
            let left = min(raw.width - 1536, max(0, (x - 768) / 32 * 32))
            let top = min(raw.height - 1024, max(0, (y - 512) / 32 * 32))
            let tile = try SensorTile(raw, left: left, top: top)
            let estimate = try autoreleasepool { try tile.denoise(with: model, standalone: standalone) }
            func reference(_ x: Int, _ y: Int) -> Double {
                let i = (y - top) / 2 * PMRID.width + (x - left) / 2
                return Double(tile.levels.restore(estimate[i])[2 * (y % 2) + (x % 2)])
            }
            var squared = 0.0, peak = 0.0
            var contrast = SIMD2<Double>.zero, edges = SIMD2<Double>.zero
            var steps = SIMD2<Double>.zero
            for dy in -96 ..< 96 {
                for dx in -96 ..< 96 {
                    let i = (y + dy) * raw.width + x + dx
                    let center = reference(x + dx, y + dy)
                    let delta = Double(assembled[i]) - center
                    squared += delta * delta
                    peak = max(peak, abs(delta))
                    for axis in 0 ..< 2 {
                        let adjacent = axis == 0 ? 4 : 4 * raw.width
                        let other = reference(x + dx + (axis == 0 ? 4 : 0), y + dy + (axis == 0 ? 0 : 4))
                        let baseline = other - center
                        let diff = Double(assembled[i + adjacent]) - Double(assembled[i])
                        if (axis == 0 ? dx : dy) >= -4, (axis == 0 ? dx : dy) < 0 {
                            steps[axis] += abs(diff - baseline)
                        }
                        if abs(baseline) > 256 {
                            edges[axis] += abs(baseline)
                            contrast[axis] += baseline > 0 ? diff : -diff
                        }
                    }
                }
            }
            let rms = sqrt(squared / (192 * 192))
            let ratio = contrast / edges
            let step = steps / (192 * 4)
            print("seam", x, y, "rms", rms, "max", peak, "contrast", ratio.x, ratio.y, "step", step.x, step.y)
            guard edges.min() > 0, rms < 1, peak <= 4, step.max() < 1, ratio.min() > 0.99, ratio.max() < 1.01
            else { throw CheckError.seam }
        }
    }
}
