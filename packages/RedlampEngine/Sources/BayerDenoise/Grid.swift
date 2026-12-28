import Foundation
import RedlampEngineAPI
import RedlampServices

/// Full-resolution, half-open sensor coordinates. The same grid is used for any viewport.
struct SensorRegion: Equatable, Sendable {
    let x, y: Range<Int>
    init(_ x: Range<Int>, _ y: Range<Int>) {
        self.x = x; self.y = y
    }

    init(_ raw: DecodedImage) {
        self.init(0 ..< raw.width, 0 ..< raw.height)
    }

    func crop(in raw: DecodedImage) -> CropRect {
        CropRect(
            left: Double(x.lowerBound) / Double(raw.info.pixelSize.width),
            top: Double(y.lowerBound) / Double(raw.info.pixelSize.height),
            right: Double(x.upperBound) / Double(raw.info.pixelSize.width),
            bottom: Double(y.upperBound) / Double(raw.info.pixelSize.height),
        )
    }

    /// Map the developed viewport back to sensor space, including Sony's embedded lens profile.
    /// Keep space for demosaic, chromatic aberration and neighbouring detail filters.
    func footprint(in raw: DecodedImage, margin: Int = 128) throws -> SensorRegion {
        guard !x.isEmpty, !y.isEmpty, x.lowerBound >= 0, y.lowerBound >= 0,
              x.upperBound <= raw.info.pixelSize.width,
              y.upperBound <= raw.info.pixelSize.height else { throw BayerFailure.wrongCrop }
        var recipe = EditRecipe()
        recipe.crop = crop(in: raw)
        let map = GeometryMap(
            recipe: recipe,
            imageSize: raw.info.pixelSize,
            lens: LensCorrectionReader.correction(for: raw),
        )
        return try Self.footprint(in: raw, map: map, region: .full, margin: margin)
    }

    /// Map a region of the bordered, cropped output to unrotated sensor rows.
    /// Invalid geometry or a view showing only the border falls back to the normal render.
    static func visible(
        _ request: RenderRequest, raw: DecodedImage, lens: LensCorrection?,
    ) throws -> SensorRegion? {
        guard var region = request.region else { return nil }
        let recipe = request.recipe
        let size = raw.info.pixelSize
        let layout = recipe.borderLayout(imageSize: size)
        if layout.hasBorder {
            guard let pixels = layout.photoPixels(in: region, size: request.targetSize) else { return nil }
            region = pixels.photoRegion
        }
        let map = GeometryMap(recipe: recipe, imageSize: size, lens: lens)
        return try footprint(in: raw, map: map, region: region, margin: 256)
    }

    private static func footprint(
        in raw: DecodedImage, map: GeometryMap, region: ImageRect, margin: Int,
    ) throws -> SensorRegion {
        var low = SIMD2<Double>(repeating: 1)
        var high = SIMD2<Double>.zero
        for i in 0 ... 64 {
            let t = Double(i) / 64
            for point in [SIMD2(t, 0), SIMD2(t, 1), SIMD2(0, t), SIMD2(1, t)] {
                let output = SIMD2(region.x + point.x * region.width, region.y + point.y * region.height)
                guard let uv = map.imagePoint(output), uv.x.isFinite, uv.y.isFinite
                else { throw BayerFailure.wrongCrop }
                let sensor = DecodedImage.sourceCoordinate(
                    pointwiseMin(SIMD2(repeating: 1), pointwiseMax(.zero, uv)),
                    orientation: raw.orientation,
                )
                low = pointwiseMin(low, sensor)
                high = pointwiseMax(high, sensor)
            }
        }
        func bounds(_ index: Int, _ size: Int) throws -> Range<Int> {
            let a = max(0, Int(floor(low[index] * Double(size))) - margin) & ~1
            let b = min(size, Int(ceil(high[index] * Double(size))) + margin + 1) & ~1
            guard a < b else { throw BayerFailure.wrongCrop }
            return a ..< b
        }
        return try SensorRegion(bounds(0, raw.width), bounds(1, raw.height))
    }
}

struct TileSpan: Sendable {
    let origin: Int
    let support: Range<Int>
    let blend: Int

    static func axis(length: Int, block: Int) throws -> [TileSpan] {
        guard length >= block, length.isMultiple(of: 2) else { throw BayerFailure.wrongCrop }
        let distance = length - block
        if distance == 0 {
            return [TileSpan(origin: 0, support: 0 ..< length, blend: 0)]
        }
        // Keep 96 or more pixels of context on both sides of the 128-pixel crossfade.
        // Align internal origins to the four downsampling stages on the packed grid.
        let stride = block - 352
        let steps = (distance + stride - 1) / stride
        let starts = (0 ... steps).map { i in
            i == steps ? (distance + 31) / 32 * 32 : ((distance * i / steps + 16) / 32) * 32
        }
        let joints = zip(starts, starts.dropFirst()).map { a, b in ((a + block + b) / 2) & ~1 }
        return starts.enumerated().map { i, start in
            let low = i == 0 ? 0 : joints[i - 1] - 64
            let high = i == steps ? length : joints[i] + 64
            return TileSpan(origin: start, support: low ..< high, blend: i == 0 ? 0 : 128)
        }
    }

    /// Both greens, red and blue in a quad use the same smoothstep.
    func weight(_ position: Int) -> Float {
        let d = position - support.lowerBound
        if d >= blend {
            return 1
        }
        let t = Float(d + 1) / Float(blend)
        return t * t * (3 - 2 * t)
    }
}

struct TileKey: Hashable, Sendable { let x, y: Int }

struct MosaicGrid {
    let columns, rows: [TileSpan]

    init(_ raw: DecodedImage) throws {
        // LibRaw's flip flags describe the display transform. Tile origins, black levels
        // and the RGGB quad always stay in the unrotated sensor coordinate system.
        guard [0, 1, 3, 5, 6].contains(raw.orientation) else { throw BayerFailure.unsupported }
        columns = try TileSpan.axis(length: raw.width, block: 2 * PMRID.width)
        rows = try TileSpan.axis(length: raw.height, block: 2 * PMRID.height)
    }

    /// Extend a viewport to the coverage already paid for, excluding the two outside
    /// crossfades whose other contributor would require another tile.
    func coverage(_ area: SensorRegion) throws -> SensorRegion {
        func range(_ spans: [TileSpan], _ requested: Range<Int>) throws -> Range<Int> {
            let indices = spans.indices.filter { spans[$0].support.overlaps(requested) }
            guard let first = indices.first, let last = indices.last else { throw BayerFailure.wrongCrop }
            let start = first == 0 ? 0 : spans[first - 1].support.upperBound
            let end = last + 1 == spans.count ? spans[last].support.upperBound : spans[last + 1].support.lowerBound
            guard start <= requested.lowerBound, end >= requested.upperBound else { throw BayerFailure.wrongCrop }
            return start ..< end
        }
        return try SensorRegion(range(columns, area.x), range(rows, area.y))
    }

    /// Retain one horizontal strip, never an image-size floating-point accumulator.
    /// Evaluate both contributors even when the requested area starts inside a feather.
    func compose(_ raw: DecodedImage, area: SensorRegion, tile: (TileKey) throws -> [Quad]) throws -> DecodedImage {
        let levels = try Levels(black: raw.blackLevels, white: raw.whiteLevel)
        var samples = raw.samples
        let pitch = area.x.count / 2
        var strip = [Quad](repeating: .zero, count: pitch * PMRID.height)
        for row in rows where row.support.overlaps(area.y) {
            let ys = row.support.clamped(to: area.y)
            for col in columns where col.support.overlaps(area.x) {
                try Task.checkCancellation()
                let values = try tile(TileKey(x: col.origin, y: row.origin))
                guard values.count == PMRID.width * PMRID.height else { throw BayerFailure.invalidPrediction }
                let xs = col.support.clamped(to: area.x)
                for y in stride(from: ys.lowerBound, to: ys.upperBound, by: 2) {
                    let src = (y - row.origin) / 2 * PMRID.width
                    let dest = (y - ys.lowerBound) / 2 * pitch
                    for x in stride(from: xs.lowerBound, to: xs.upperBound, by: 2) {
                        let value = values[src + (x - col.origin) / 2]
                        let index = dest + (x - area.x.lowerBound) / 2
                        let t = col.weight(x)
                        strip[index] = t == 1 ? value : strip[index] + (value - strip[index]) * t
                    }
                }
            }
            try Task.checkCancellation()
            for y in stride(from: ys.lowerBound, to: ys.upperBound, by: 2) {
                let t = row.weight(y)
                for dx in 0 ..< pitch {
                    let idx = y * raw.width + area.x.lowerBound + dx * 2
                    let v = strip[(y - ys.lowerBound) / 2 * pitch + dx]
                    let scaled = v * levels.range + levels.black
                    for c in 0 ..< 4 {
                        let p = idx + (c / 2) * raw.width + c % 2
                        let value = t == 1 ? scaled[c] : Float(samples[p]) * (1 - t) + scaled[c] * t
                        guard value.isFinite else { throw BayerFailure.invalidPrediction }
                        samples[p] = UInt16(min(65535, max(0, value.rounded())))
                    }
                }
            }
        }
        return SensorTile.rebuild(raw, samples: samples, noise: raw.noise)
    }
}
