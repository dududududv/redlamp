import CoreGraphics
import Foundation
import RedlampColor
import RedlampEngineAPI
import simd
import Vision

/// CPU-side image statistics over the session's analysis copy.
enum ImageAnalysis {
    /// Find neutral surfaces in the already as-shot-balanced camera RGB. Limit each
    /// region to one vote so a large coloured object cannot set the whole scene's white.
    static func autoWhiteBalance(session: ImageSession, model: CameraColorModel) -> WhiteBalanceValue {
        let shot = model.whiteBalance(forMultipliers: session.asShotMultipliers)
        guard let neutral = neutralEstimate(session.analysis) else { return shot }
        let camera = neutral / session.balanceMultipliers
        return model.whiteBalance(forCameraNeutral: camera)
    }

    /// A bounded, spatially distributed sample. Reject clipped highlights, noisy shadows
    /// and saturated colours. A smooth taper favours the least coloured diffuse whites.
    static func neutralEstimate(_ image: AnalysisImage) -> SIMD3<Double>? {
        let stride = max(1, max(image.width, image.height) / 256)
        let columns = min(8, image.width)
        let rows = min(8, image.height)
        var cells = [SIMD3<Double>](repeating: .zero, count: columns * rows)
        var samples = 0
        for y in Swift.stride(from: stride / 2, to: image.height, by: stride) {
            let row = y * rows / image.height
            for x in Swift.stride(from: stride / 2, to: image.width, by: stride) {
                samples += 1
                let pixel = image.pixel(x: x, y: y)
                let peak = pixel.max()
                guard peak > 0.06, peak < 0.9, pixel.min() > 0.8 * peak else { continue }
                let proximity = Double((pixel.min() / peak - 0.8) / 0.2)
                let weight = proximity * proximity * min(1, Double(peak - 0.06) / 0.3)
                cells[row * columns + x * columns / image.width] += SIMD3<Double>(pixel / pixel.y) * weight
            }
        }

        // The green component contains the accumulated weight. Require support in
        // several cells and use the median ratios to resist stray patches of colour.
        guard samples > 0, !cells.isEmpty else { return nil }
        let area = Double(samples) / Double(cells.count)
        let votes = cells.filter { $0.y > 0.01 * area }.map { $0 / $0.y }
        guard votes.count >= min(cells.count, 4) else { return nil }
        func median(_ channel: Int) -> Double {
            let values = votes.map { $0[channel] }.sorted()
            return (values[(values.count - 1) / 2] + values[values.count / 2]) / 2
        }
        let estimate = SIMD3(median(0), 1, median(2))
        // Keep a weak or divided estimate close to the photographer's white balance.
        let agreeing = votes.filter { abs($0 - estimate).max() < 0.05 }.count
        let support = min(1, 4 * Double(agreeing) / Double(cells.count))
        let agreement = Double(agreeing) / Double(votes.count)
        return 1 + (estimate - 1) * (support * agreement)
    }

    /// The white balance that neutralises a small area around `point` (oriented, 0...1).
    static func whiteBalance(
        session: ImageSession,
        model: CameraColorModel,
        at point: SIMD2<Double>,
    ) -> WhiteBalanceValue? {
        let source = sourceCoordinate(point, orientation: session.orientation)
        guard let sample = sampledNeutral(session.analysis, at: source) else { return nil }
        let camera = sample / session.balanceMultipliers
        let wb = model.whiteBalance(forCameraNeutral: camera)
        // A strongly coloured surface can put the inferred white beyond the
        // temperature/tint range. Don't silently apply a clipped correction.
        let corrected = camera * model.multipliers(for: wb)
        guard abs(corrected / corrected.y - 1).max() < 0.1 else { return nil }
        return wb
    }

    /// Reject a split between two lights rather than inventing a white between
    /// them. Unlike Auto, this sample can have a strong cast: the photographer
    /// has identified a neutral surface. Compare chromaticity, not brightness.
    static func sampledNeutral(_ image: AnalysisImage, at point: SIMD2<Double>) -> SIMD3<Double>? {
        guard image.width > 0, image.height > 0,
              (0 ... 1).contains(point.x), (0 ... 1).contains(point.y) else { return nil }
        let cx = min(Int(point.x * Double(image.width)), image.width - 1)
        let cy = min(Int(point.y * Double(image.height)), image.height - 1)
        let xs = max(0, cx - 2) ... min(image.width - 1, cx + 2)
        let ys = max(0, cy - 2) ... min(image.height - 1, cy + 2)
        var samples = [SIMD3<Double>]()
        for y in ys {
            for x in xs {
                let v = image.pixel(x: x, y: y)
                guard all(v .> 0.002), v.max() > 0.01, v.max() < 0.98 else { continue }
                samples.append(SIMD3<Double>(v / v.y))
            }
        }
        let minimum = (xs.count * ys.count * 2 + 2) / 3
        guard samples.count >= minimum else { return nil }
        func median(_ channel: Int) -> Double {
            samples.map { $0[channel] }.sorted()[samples.count / 2]
        }
        let center = SIMD3(median(0), 1, median(2))
        let agreeing = samples.filter { abs($0 / center - 1).max() <= 0.12 }
        guard agreeing.count >= minimum else { return nil }
        return agreeing.reduce(.zero, +) / Double(agreeing.count)
    }

    /// Meter a Display P3 preview for bitmap headroom. Keep separate histograms for perceived
    /// brightness and the strongest channel so saturated colours also limit the exposure.
    static func autoTone(preview: CGImage, recipe: EditRecipe) -> [ParameterID: Double] {
        let bytesPerChannel = preview.bitsPerComponent / 8
        guard preview.bitsPerComponent == 8 || preview.bitsPerComponent == 16,
              preview.bitsPerPixel == preview.bitsPerComponent * 4,
              let data = preview.dataProvider?.data as Data?,
              data.count >= preview.bytesPerRow * preview.height
        else { return [:] }
        var brightness = [Int](repeating: 0, count: 256)
        var peaks = brightness
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            for y in 0 ..< preview.height {
                for x in 0 ..< preview.width {
                    // The engine delivers little-endian UInt16. Bin the most significant byte.
                    let offset = y * preview.bytesPerRow + (x * 4 + 1) * bytesPerChannel - 1
                    let r = Int(bytes[offset])
                    let g = Int(bytes[offset + bytesPerChannel])
                    let b = Int(bytes[offset + 2 * bytesPerChannel])
                    brightness[(229 * r + 692 * g + 79 * b + 500) / 1000] += 1
                    peaks[max(r, g, b)] += 1
                }
            }
        }
        let count = preview.width * preview.height
        func percentile(_ bins: [Int], _ fraction: Double) -> Double {
            var rank = Int(Double(count - 1) * fraction)
            for (level, frequency) in bins.enumerated() {
                if rank < frequency {
                    return Double(level) / 255
                }
                rank -= frequency
            }
            return 1
        }

        let median = percentile(brightness, 0.5)
        let peak = percentile(peaks, 0.998)
        guard peak > 0, percentile(brightness, 0.02) < 1 else { return [:] }
        // Move partway towards middle grey. Reserve headroom for subpixel detail lost in
        // the preview, ignoring isolated glints. Never darken a low-key scene for a glint.
        let target = 0.5 * log2(0.18 / max(SRGB.decode(median), 0.001))
        let headroom = max(0, log2(SRGB.decode(0.96) / SRGB.decode(peak)))
        let exposure = min(max(target, -0.5), headroom, 1.25)
        var result: [ParameterID: Double] = [.exposure: ParameterID.exposure.spec.quantize(exposure)]
        // A backlit JPEG may have no room for global gain. Open only the lower tones,
        // and leave an existing shadow adjustment (including converted XMP) alone.
        if headroom == 0, median < 0.35, recipe[.shadows] == 0 {
            let lift = min(18, (0.35 - median) * 80)
            result[.shadows] = ParameterID.shadows.spec.quantize(lift)
        }
        return result
    }

    /// RAW Auto: exposure from the log-average luminance, held
    /// back where Highlights couldn't keep the brightest tones from clipping, and
    /// highlights/shadows/whites/blacks from the tails of the distribution.
    static func autoTone(
        session: ImageSession,
        recipe: EditRecipe,
        baseLook: BaseLookRegistry.Resolved? = nil,
    ) -> [ParameterID: Double] {
        let ratio = SIMD3<Float>(session.whiteBalanceRatio(for: recipe))
        let calibration = baseLook?.usesSonyStandardCurve == true ? baseLook?.calibration : nil
        let matrix = calibration?.cameraToWorking(for: recipe, session: session) ?? session.cameraToWorking
        let luma = Luma.rec2020
        let gain = Float(pow(2, session.baseExposure(for: recipe, baseLook: baseLook)))

        var luminances: [Float] = []
        var peaks: [Float] = []
        luminances.reserveCapacity(session.analysis.pixels.count)
        peaks.reserveCapacity(session.analysis.pixels.count)
        let map = GeometryMap(
            recipe: recipe,
            imageSize: session.orientedSize,
            lens: session.lensCorrection(for: recipe),
        )
        meter(session.analysis, orientation: session.orientation, geometry: map) { pixel in
            let scene = simd_max(matrix * (pixel * ratio), .zero) * gain
            let brightness = simd_dot(scene, luma)
            guard brightness.isFinite, scene.max().isFinite else { return }
            luminances.append(max(brightness, 1e-5))
            peaks.append(scene.max())
        }
        return autoTone(luminances: luminances, peaks: peaks)
    }

    /// Meter the same frame as Develop. Sample output pixel centres back through
    /// the crop, lens and perspective map, then undo EXIF orientation. Empty
    /// corners after straightening are not black pixels in the scene.
    static func meter(
        _ image: AnalysisImage, orientation: Int, geometry: GeometryMap, sample: (SIMD3<Float>) -> Void,
    ) {
        guard image.width > 0, image.height > 0 else { return }
        if geometry.isIdentity {
            for pixel in image.pixels {
                sample(pixel)
            }
            return
        }
        let size = geometry.outputSize
        let step = max(1, Double(max(size.width, size.height)) / 256)
        let columns = max(1, Int((Double(size.width) / step).rounded()))
        let rows = max(1, Int((Double(size.height) / step).rounded()))
        for row in 0 ..< rows {
            let v = (Double(row) + 0.5) / Double(rows)
            for column in 0 ..< columns {
                let u = (Double(column) + 0.5) / Double(columns)
                guard let point = geometry.imagePoint(SIMD2(u, v)),
                      (0 ... 1).contains(point.x), (0 ... 1).contains(point.y) else { continue }
                let source = sourceCoordinate(point, orientation: orientation)
                sample(image.pixel(x: Int(source.x * Double(image.width)), y: Int(source.y * Double(image.height))))
            }
        }
    }

    /// Auto's values for a photo whose pixels have these luminances and brightest channels, in
    /// linear Rec. 2020 at Exposure 0.
    static func autoTone(luminances: [Float], peaks: [Float]) -> [ParameterID: Double] {
        guard !luminances.isEmpty, !peaks.isEmpty else { return [:] }
        let values = luminances.sorted()
        let peaks = peaks.sorted()
        func percentile(_ sorted: [Float], _ p: Double) -> Double {
            Double(sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))])
        }

        let logAverage = exp(values.reduce(0.0) { $0 + log(Double($1)) } / Double(values.count))
        let midtones = min(max(log2(0.16 / logAverage) * 0.8, -3), 3)
        // A pixel clips by its brightest channel (a blue sky by its blue). Highlights brings the
        // brightest 1% down to `held`, inside the tone curve's shoulder, by up to `reach` EV
        // (-100 lowers the brightest regions by 1.25 EV: `toneControlsEV`). Past that the exposure
        // gives way, by up to 1 EV, so lights in a dark scene don't keep it dark, and never below 0.
        let held = 1.0
        let reach = 1.0
        let brightest = percentile(peaks, 0.99)
        // A black frame, hot pixels or a masked-out crop contain no usable exposure information.
        guard brightest.isFinite, brightest > 1e-5, logAverage.isFinite, logAverage > 0 else { return [:] }
        let exposure = min(midtones, max(log2(held / brightest) + reach, midtones - 1, 0))
        let scale = pow(2, exposure)

        let pulled = min(max(log2(brightest * scale / held), 0), reach)
        let bright = brightest * scale / pow(2, pulled)
        let dark = percentile(values, 0.02) * scale
        let highlights = -pulled / 1.25 * 100
        let shadows = dark < 0.01 ? min((0.01 - dark) * 3000, 45) : 0
        let whites = bright < 0.7 ? min((0.7 - bright) * 60, 30) : -min(max(bright - 1.2, 0) * 20, 20)
        let blacks = dark > 0.03 ? -min((dark - 0.03) * 400, 25) : 0

        func q(_ id: ParameterID, _ value: Double) -> (ParameterID, Double) {
            (id, id.spec.quantize(value))
        }
        return Dictionary(uniqueKeysWithValues: [
            q(.exposure, exposure),
            q(.highlights, highlights),
            q(.shadows, shadows),
            q(.whites, whites),
            q(.blacks, blacks),
        ])
    }
}

/// Work in the displayed crop after the profile and tone curve. A bright sky or
/// lamp cannot be inferred reliably from the raw average alone.
struct ToneReading {
    let mean: Double
    let clipping: Double
    let peak: Double
    let subject: Double?
    let face: Bool
    private let chroma: SIMD2<Double>
    private let localClip: Double
    let blackFloor: Double

    /// Score only safe, fully developed candidates. Utility photos and
    /// unsupported images can use the deterministic metering result.
    static func score(_ image: CGImage) -> Float? {
        let request = VNCalculateImageAestheticsScoresRequest()
        do {
            try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
            guard let result = request.results?.first, !result.isUtility,
                  result.overallScore.isFinite else { return nil }
            return result.overallScore
        } catch {
            return nil
        }
    }

    /// Run Apple's attention network in output coordinates, after orientation,
    /// crop, lens correction and the active profile. A small or missing response
    /// should not turn the centre of a landscape into an invented subject.
    static func attention(in image: CGImage) -> (box: CGRect?, face: Bool) {
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        let faces = VNDetectFaceRectanglesRequest()
        let attention = VNGenerateAttentionBasedSaliencyImageRequest()
        let area: (CGRect) -> CGFloat = { $0.width * $0.height }
        if (try? handler.perform([faces])) != nil,
           let portraits = faces.results?.filter({ $0.confidence >= 0.6 && area($0.boundingBox) >= 0.002 }),
           !portraits.isEmpty {
            // One ellipse cannot safely represent faces in different light.
            return portraits.count == 1 ? (portraits[0].boundingBox, true) : (nil, false)
        }
        if (try? handler.perform([attention])) != nil,
           let region = attention.results?.first?.salientObjects?.first?.boundingBox,
           (0.005 ... 0.75).contains(area(region)) {
            return (region, false)
        }
        return (nil, false)
    }

    init?(_ image: CGImage, attention: CGRect? = nil, face: Bool = false) {
        guard image.width > 0, image.height > 0, image.bitsPerComponent == 16, image.bitsPerPixel == 64,
              let data = image.dataProvider?.data as Data?,
              data.count >= image.bytesPerRow * image.height else { return nil }
        let box = attention.map { $0.intersection(CGRect(x: 0, y: 0, width: 1, height: 1)) }
            .flatMap { $0.isEmpty ? nil : $0 }
        let left = Int((box?.minX ?? 0) * Double(image.width))
        let right = Int((box?.maxX ?? 0) * Double(image.width))
        let top = Int((1 - (box?.maxY ?? 0)) * Double(image.height))
        let bottom = Int((1 - (box?.minY ?? 0)) * Double(image.height))
        var sum = 0.0, local = 0.0, weight = 0.0
        var tint = SIMD2<Double>.zero, hotspots = 0.0
        var clipped = 0, bins = [Int](repeating: 0, count: 256)
        var luma = [Int](repeating: 0, count: 256)
        data.withUnsafeBytes { raw in
            let values = raw.bindMemory(to: UInt16.self)
            for y in 0 ..< image.height {
                let row = y * (image.bytesPerRow / 2)
                for x in 0 ..< image.width {
                    let offset = row + x * 4
                    let r = values[offset], g = values[offset + 1], b = values[offset + 2]
                    let maxChannel = max(r, g, b)
                    bins[Int(maxChannel >> 8)] += 1
                    if maxChannel >= UInt16(0.998 * 65535) {
                        clipped += 1
                    }
                    let lum = (0.229 * Double(r) + 0.692 * Double(g) + 0.079 * Double(b)) / 65535
                    sum += lum
                    luma[min(255, Int(lum * 256))] += 1
                    if x >= left, x < right, y >= top, y < bottom {
                        let dx = Double(2 * x + 1 - left - right) / Double(right - left)
                        let dy = Double(2 * y + 1 - top - bottom) / Double(bottom - top)
                        let w = max(0, 1 - dx * dx - dy * dy)
                        local += lum * w
                        tint += SIMD2(Double(r) - Double(g), Double(b) - Double(g)) * w
                        if maxChannel >= UInt16(0.998 * 65535) {
                            hotspots += w
                        }
                        weight += w
                    }
                }
            }
        }
        let count = image.width * image.height
        mean = sum / Double(count)
        subject = weight > 0 ? local / weight : nil
        self.face = face && weight > 0
        chroma = weight > 0 ? tint / (65535 * max(local, 0.05 * weight)) : .zero
        localClip = weight > 0 ? hotspots / weight : 0
        clipping = Double(clipped) / Double(count)
        var shadowRank = count / 20, low = 0
        while low < 255, shadowRank >= luma[low] {
            shadowRank -= luma[low]
            low += 1
        }
        blackFloor = Double(low) / 255
        var rank = count / 500
        var high = 255
        while high > 0, rank >= bins[high] {
            rank -= bins[high]
            high -= 1
        }
        peak = Double(high) / 255
    }

    /// Build one alternative from the safe render. Lift a shaded face through
    /// the shadows first, without changing white balance or the black point.
    func portraitLift(over output: Self, settings: [ParameterID: Double]) -> [ParameterID: Double]? {
        guard face, let subject, let current = output.subject, subject < 0.5, current < 0.5 else { return nil }
        let gap = min(0.14, 0.53 - current)
        var next = settings
        next[.shadows] = ParameterID.shadows.spec.quantize(min(55, (settings[.shadows] ?? 0) + gap * 290))
        let exposure = settings[.exposure] ?? 0
        next[.exposure] = ParameterID.exposure.spec.quantize(max(exposure, min(0.8, exposure + gap * 3)))
        return next
    }

    func acceptsPortrait(_ trial: Self, over output: Self) -> Bool {
        guard face, let previous = output.subject, let lifted = trial.subject,
              lifted > previous + 0.01, lifted <= 0.56, trial.mean <= output.mean + 0.1,
              trial.clipping <= clipping + 0.0005, trial.localClip <= localClip + 0.0005 else { return false }
        let drift = trial.chroma - chroma
        return max(abs(drift.x), abs(drift.y)) <= 0.045
    }

    /// In a dark scene with bright accents, spend the remaining headroom
    /// on the subject rather than pushing the lights further into white.
    func lowKeyLift(over output: Self, settings: [ParameterID: Double]) -> [ParameterID: Double]? {
        guard !face, let subject, subject < 0.32, mean < 0.27, peak > 0.75,
              let current = output.subject, current < 0.34 else { return nil }
        var next = settings
        let gap = min(0.12, 0.36 - current)
        next[.shadows] = ParameterID.shadows.spec.quantize(min(40, (settings[.shadows] ?? 0) + gap * 200))
        next[.highlights] = ParameterID.highlights.spec.quantize(max(-75, (settings[.highlights] ?? 0) - 15))
        next[.blacks] = min(-4, settings[.blacks] ?? 0)
        return next
    }

    func acceptsLowKey(_ trial: Self, over output: Self) -> Bool {
        guard !face, let previous = output.subject, let lifted = trial.subject,
              trial.clipping <= min(clipping + 0.0005, output.clipping),
              trial.localClip <= localClip + 0.0005,
              abs(trial.blackFloor - blackFloor) <= 0.02,
              trial.mean <= mean + 0.065 else { return false }
        return lifted >= previous + 0.005 || (trial.clipping < output.clipping && lifted >= previous - 0.005)
    }

    /// Don't turn an intentionally dark frame into daylight. For a genuinely
    /// dim scene without bright detail there is more freedom to lift it.
    func proposal(raw: [ParameterID: Double]?) -> [ParameterID: Double] {
        guard peak > 0, mean < 0.999 else { return [:] }
        let lowKey = mean < 0.27 && peak > 0.75
        let target = face ? 0.56 : 0.46
        let emphasis = face ? 0.8 : 0.58
        let metered = subject.map { mean * (1 - emphasis) + $0 * emphasis } ?? mean
        let request = log2(target / max(0.025, metered))
        let ceiling = lowKey ? 0.25 : (peak > 0.94 ? 0.38 : 1.25)
        var ev = min(ceiling, max(-0.4, request))
        if mean < 0.4 {
            ev = max(0, ev)
        }
        var result: [ParameterID: Double] = [.exposure: ParameterID.exposure.spec.quantize(ev)]
        if let raw {
            let highlight = raw[.highlights] ?? 0
            let shadows = raw[.shadows] ?? 0
            let lift = max(0, (target - metered) * 70)
            let amount = lowKey ? 0.35 : 1.0
            result[.highlights] = ParameterID.highlights.spec.quantize(max(
                -65,
                min(0, highlight * 0.65 - max(0, peak - 0.92) * 140),
            ))
            result[.shadows] = ParameterID.shadows.spec.quantize(min(30, max(lift, shadows) * amount))
            result[.whites] = min(0, raw[.whites] ?? 0)
            result[.blacks] = min(0, raw[.blacks] ?? 0)
        }
        return result
    }
}
