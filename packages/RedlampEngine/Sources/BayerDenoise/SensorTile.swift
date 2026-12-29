import Foundation
import RedlampServices

struct Levels {
    let black: Quad
    let range: Quad

    init(black: [Float], white: Float) throws {
        guard black.count == 4, white <= 65535, black.allSatisfy({ $0 >= 0 && $0 < white })
        else { throw BayerFailure.invalidCalibration }
        self.black = Quad(black)
        range = Quad(repeating: white) - self.black
    }

    func normalize(_ samples: Quad) -> Quad {
        (samples - black) / range
    }

    func restore(_ value: Quad) -> Quad {
        (value * range + black).rounded(.toNearestOrAwayFromZero)
    }
}

struct SensorTile {
    let left, top: Int
    let levels: Levels
    let pixels: [Quad]
    let noise: NoiseModel

    static func supports(_ raw: DecodedImage) -> Bool {
        guard ["ILCE-7M5", "ILCE-7CR", "ILCE-6700"].contains(raw.info.model ?? ""),
              case let .mosaic(cfa) = raw.layout, cfa.width == 2, cfa.height == 2, cfa.colors == [0, 1, 1, 2],
              !raw.balancedInCamera, raw.banding == nil, raw.gainMaps.isEmpty, raw.dngColor == nil,
              raw.dngProfile == nil, raw.earlierWhiteLevel == nil,
              raw.info.suggestedNoiseReduction != nil else { return false }
        return true
    }

    init(_ raw: DecodedImage, left: Int, top: Int, mirrorTail: Bool = false) throws {
        guard Self.supports(raw) else { throw BayerFailure.unsupported }
        // Last grid origin rounds up to a multiple of 32. Reflect each photosite
        // without swapping the even/odd CFA phases at the sensor boundary.
        let extra = mirrorTail ? 31 : 0
        guard raw.width >= 2 * PMRID.width, raw.height >= 2 * PMRID.height,
              left >= 0, top >= 0, left % 2 == 0, top % 2 == 0,
              left <= raw.width - 2 * PMRID.width + extra, top <= raw.height - 2 * PMRID.height + extra,
              raw.samples.count == raw.width * raw.height else { throw BayerFailure.wrongCrop }
        self.left = left
        self.top = top
        let calibration = try Levels(black: raw.blackLevels, white: raw.whiteLevel)
        levels = calibration
        noise = raw.noise
        let samples = raw.samples
        var values = [Quad]()
        values.reserveCapacity(PMRID.width * PMRID.height)
        func mirror(_ p: Int, _ n: Int) -> Int {
            p < n ? p : 2 * n - 2 - p
        }
        for y in 0 ..< PMRID.height {
            let upper = mirror(top + 2 * y, raw.height) * raw.width
            let lower = mirror(top + 2 * y + 1, raw.height) * raw.width
            for x in 0 ..< PMRID.width {
                let even = mirror(left + 2 * x, raw.width)
                let odd = mirror(left + 2 * x + 1, raw.width)
                values.append(calibration.normalize(Quad(
                    Float(samples[upper + even]), Float(samples[upper + odd]),
                    Float(samples[lower + even]), Float(samples[lower + odd]),
                )))
            }
        }
        pixels = values
    }

    func denoise(with model: PMRID, standalone: Bool = false) throws -> [Quad] {
        let estimate = try model.estimate(pixels, noise: noise)
        try Task.checkCancellation()
        return try PMRID.protect(pixels, estimate: estimate, noise: noise, standalone: standalone)
    }

    /// For the Release comparison only. Keep the full sensor coordinates for lens correction.
    func replacing(_ raw: DecodedImage, with output: [Quad]) throws -> DecodedImage {
        guard output.count == pixels.count, left <= raw.width - 2 * PMRID.width,
              top <= raw.height - 2 * PMRID.height else { throw BayerFailure.invalidPrediction }
        var samples = raw.samples
        for i in output.indices {
            let x = left + i % PMRID.width * 2
            let y = top + i / PMRID.width * 2
            let values = levels.restore(output[i])
            for c in 0 ..< 4 {
                guard values[c].isFinite, abs(output[i][c]) <= 4 else { throw BayerFailure.invalidPrediction }
                samples[(y + c / 2) * raw.width + x + c % 2] = UInt16(min(65535, max(0, values[c])))
            }
        }
        return Self.rebuild(raw, samples: samples, noise: noise)
    }

    static func rebuild(_ raw: DecodedImage, samples: [UInt16], noise: NoiseModel) -> DecodedImage {
        var result = DecodedImage(
            width: raw.width,
            height: raw.height,
            layout: raw.layout,
            samples: samples,
            blackLevels: raw.blackLevels,
            whiteLevel: raw.whiteLevel,
            asShotMultipliers: raw.asShotMultipliers,
            cameraToSRGB: raw.cameraToSRGB,
            xyzToCamera: raw.xyzToCamera,
            orientation: raw.orientation,
            baselineExposure: raw.baselineExposure,
            info: raw.info,
        )
        result.noiseProfile = noise
        result.lensCorrection = raw.lensCorrection
        result.colorMatrixRevision = raw.colorMatrixRevision
        result.whiteLevelRevision = raw.whiteLevelRevision
        return result
    }
}

struct TileResult {
    let image: DecodedImage
    let fallback: Error?

    var sliders: (luminance: Double, color: Double)? {
        fallback == nil ? (20, 25) : image.info.suggestedNoiseReduction
    }

    static func process(_ raw: DecodedImage, left: Int, top: Int, modelURL: URL) -> TileResult {
        process(raw, left: left, top: top) { tile in
            try autoreleasepool { try tile.denoise(with: PMRID(url: modelURL)) }
        }
    }

    static func process(
        _ raw: DecodedImage,
        left: Int,
        top: Int,
        denoise: (SensorTile) throws -> [Quad],
    ) -> TileResult {
        do {
            let tile = try SensorTile(raw, left: left, top: top)
            let values = try denoise(tile)
            return try TileResult(image: tile.replacing(raw, with: values), fallback: nil)
        } catch {
            return TileResult(image: raw, fallback: error)
        }
    }
}
