import CoreGraphics
import Foundation
import Metal
import RedlampEngineAPI
import RedlampKernels
import simd

/// Linear Display P3, before the SDR shoulder. The fourth value is the peak sensor
/// signal used to reject clipped samples independently of white balance.
struct ExposureFrame: Sendable {
    let width: Int
    let height: Int
    let pixels: [SIMD4<Float>]

    var guide: LumaImage {
        LumaImage(width: width, height: height, pixels: pixels.map {
            log2(0.005 + simd_dot($0, SIMD4(0.229, 0.692, 0.079, 0)))
        })
    }

    func sample(_ transform: Similarity, x: Int, y: Int) -> SIMD4<Float>? {
        let (u, v) = transform.apply(Float(x), Float(y))
        guard u >= 0, v >= 0, u <= Float(width - 1), v <= Float(height - 1) else { return nil }
        let i = min(Int(u), width - 2)
        let j = min(Int(v), height - 2)
        let t = u - Float(i)
        let s = v - Float(j)
        let offset = j * width + i
        let a = pixels[offset] * (1 - t) + pixels[offset + 1] * t
        let b = pixels[offset + width] * (1 - t) + pixels[offset + width + 1] * t
        return a * (1 - s) + b * s
    }
}

enum ExposureMerge {
    struct Solution {
        let reference: Int
        let transforms: [Similarity]
        let correlations: [Float]
        let stops: [Float]
    }

    static func align(_ frames: [ExposureFrame], reference: Int?) throws -> Solution {
        guard frames.count == 3, let first = frames.first, first.width >= 64, first.height >= 64,
              frames.allSatisfy({ $0.width == first.width && $0.height == first.height &&
                      $0.pixels.count == first.width * first.height }) else {
            throw EngineError.renderFailed(String(localized: "Choose three bracketed photos of the same dimensions."))
        }
        let guides = frames.map(\.guide)
        let brightness = guides.map { $0.pixels.reduce(0,+) }
        let middle = brightness.indices.sorted { brightness[$0] < brightness[$1] }[1]
        let anchor = reference ?? middle
        guard frames.indices.contains(anchor) else { throw EngineError.imageChanged }
        var transforms = [Similarity]()
        var correlations = [Float]()
        var stops = [Float]()
        for index in frames.indices {
            try Task.checkCancellation()
            if index == anchor {
                transforms.append(.identity)
                correlations.append(1)
                stops.append(0)
                continue
            }
            let fit = ECCAligner.align(template: guides[anchor], image: guides[index])
            let t = fit.transform
            let minSide = Float(min(first.width, first.height))
            guard fit.correlation >= 0.75, abs(t.scale - 1) < 0.035, abs(t.b) < 0.035,
                  hypot(t.tx, t.ty) < minSide * 0.08 else {
                throw EngineError
                    .renderFailed(
                        String(
                            localized: "Frame \(index + 1) does not align. Choose a static bracket from one viewpoint.",
                        ),
                    )
            }
            var ratios = [Float]()
            let step = max(1, min(first.width, first.height) / 128)
            for y in stride(from: 0, to: first.height, by: step) {
                for x in stride(from: 0, to: first.width, by: step) {
                    guard let b = frames[index].sample(t, x: x, y: y) else { continue }
                    let a = frames[anchor].pixels[y * first.width + x]
                    guard max(a.w, b.w) < 0.96, min(a.y, b.y) > 0.004 else { continue }
                    ratios.append(log2(b.y / a.y))
                }
            }
            guard ratios.count >= 64 else {
                throw EngineError
                    .renderFailed(String(localized: "Frame \(index + 1) has too little shared exposure detail."))
            }
            ratios.sort()
            // The short frame has detail beyond the long frame's white. Fit again
            // over just the common range so clipping edges cannot pull the solution.
            let ratio = ratios[ratios.count / 2]
            let scale = exp2(-ratio)
            let low = 0.012 * max(1, scale)
            let high = 0.83 * min(1, scale)
            func common(_ frame: ExposureFrame, multiplier: Float) -> LumaImage {
                let luma = frame.pixels.map { p -> Float in
                    let y = simd_dot(p, SIMD4<Float>(0.229, 0.692, 0.079, 0)) * multiplier
                    return log2(max(low, min(y, high)))
                }
                return LumaImage(width: first.width, height: first.height, pixels: luma)
            }
            let refined = ECCAligner.align(
                template: common(frames[anchor], multiplier: 1),
                image: common(frames[index], multiplier: scale),
                initial: t,
                iterations: 12,
                coarsest: 0,
            )
            let adjusted = refined.transform
            guard refined.correlation >= 0.82, abs(adjusted.scale - 1) < 0.035, abs(adjusted.b) < 0.035,
                  hypot(adjusted.tx, adjusted.ty) < minSide * 0.08 else {
                throw EngineError
                    .renderFailed(
                        String(
                            localized: "Frame \(index + 1) does not align. Choose a static bracket from one viewpoint.",
                        ),
                    )
            }
            transforms.append(adjusted)
            correlations.append(refined.correlation)
            stops.append(ratio)
        }
        let zero = stops[middle]
        let normalized = stops.map { $0 - zero }
        guard normalized.min()! < -0.25, normalized.max()! > 0.25, normalized.allSatisfy({ abs($0) <= 6 }) else {
            throw EngineError.renderFailed(String(localized: "Choose a dark, a middle and a bright exposure."))
        }
        return Solution(reference: anchor, transforms: transforms, correlations: correlations, stops: normalized)
    }

    /// Gate each warped observation against the selected exposure in scene light.
    /// Compare RGB, not just brightness: similarly bright moving colours also ghost.
    /// At either sensor limit we only know a bound. Project the candidate's
    /// peak into reference sensor units before testing that bound, so genuine
    /// window highlights and deep shadows can still use a better exposure.
    static func agreement(
        _ candidate: SIMD4<Float>,
        _ anchor: SIMD4<Float>,
        scale: Float,
        referenceScale: Float,
    ) -> Float {
        if anchor.w >= 0.97 {
            return candidate.w >= 0.85 * referenceScale ? 1 : 0
        }
        if anchor.w <= 0.01 {
            return candidate.w <= 0.02 * referenceScale ? 1 : 0
        }
        let d = abs(candidate - anchor)
        let deviation = max(d.x, max(d.y, d.z))
        let signal = max(anchor.x, max(anchor.y, anchor.z))
        let noise = 0.003 * max(1, scale.squareRoot())
        let residual = (deviation - noise) / max(signal, 0.02)
        let fraction = max(0, min(1, (residual - 0.08) / 0.18))
        return 1 - fraction * fraction * (3 - 2 * fraction)
    }

    static func fuse(_ frames: [ExposureFrame], solution: Solution) throws -> [SIMD4<Float>] {
        let anchor = frames[solution.reference]
        let scales = solution.stops.map { exp2(-$0) }
        var output = [SIMD4<Float>]()
        output.reserveCapacity(anchor.pixels.count)
        for y in 0 ..< anchor.height {
            try Task.checkCancellation()
            for x in 0 ..< anchor.width {
                let index = y * anchor.width + x
                var sum = SIMD4<Float>.zero
                var total: Float = 0
                let original = anchor.pixels[index]
                let base = original * scales[solution.reference]
                let reference = SIMD4(base.x, base.y, base.z, original.w)
                var best = base
                var peak: Float = .infinity
                for i in frames.indices {
                    guard let p = frames[i].sample(solution.transforms[i], x: x, y: y) else { continue }
                    let value = p * scales[i]
                    let support = i == solution.reference ? 1 : agreement(
                        value, reference, scale: scales[i], referenceScale: scales[solution.reference],
                    )
                    // A rejected background must not win the zero-weight fallback.
                    guard support > 0 else { continue }
                    if p.w < peak {
                        best = value
                        peak = p.w
                    }
                    let weight = max(0, min(1, (0.98 - p.w) * 6)) * min(1, max(0, p.w * 12)) / scales[i]
                    sum += value * (weight * support)
                    total += weight * support
                }
                var pixel = total > 0 ? sum / total : best
                pixel.w = 1
                output.append(pixel)
            }
        }
        return output
    }
}

extension RedlampEngine: ExposureMerging {
    public func mergeExposures(_ sources: [URL], reference: Int?) async throws -> ExposureComposite {
        let frames = try await compositionFrames(sources)
        let solution = try ExposureMerge.align(frames, reference: reference)
        let fused = try ExposureMerge.fuse(frames, solution: solution)
        try Task.checkCancellation()
        return try compositeOutput(fused, width: frames[0].width, height: frames[0].height, solution: solution)
    }

    func compositionFrames(_ sources: [URL]) async throws -> [ExposureFrame] {
        guard sources.count == 3,
              Set(sources.map { $0.standardizedFileURL.resolvingSymlinksInPath() }).count == 3 else {
            throw EngineError.renderFailed(String(localized: "Choose three different source files."))
        }
        var frames = [ExposureFrame]()
        var original: ImageInfo?
        for url in sources {
            try Task.checkCancellation()
            let info = try await open(url)
            if let original {
                guard original.pixelSize == info.pixelSize, original.model == info.model,
                      original.isRaw == info.isRaw else {
                    throw EngineError
                        .renderFailed(String(localized: "Use three photos from the same camera at the same size."))
                }
            } else {
                original = info
            }
            try Task.checkCancellation()
            let frame = try renderQueue.sync {
                guard let session = currentSession(),
                      session.info.url == info.url else { throw EngineError.imageChanged }
                return try exposureFrame(session)
            }
            frames.append(frame)
            await releaseResources()
        }
        return frames
    }

    func exposureFrame(_ session: ImageSession) throws -> ExposureFrame {
        var recipe = EditRecipe()
        if let balance = session.info.asShotWhiteBalance {
            recipe[.temperature] = balance.temperature
            recipe[.tint] = balance.tint
        }
        let size = recipe.borderedSize(imageSize: session.orientedSize).fitted(within: PixelSize(
            width: 2048,
            height: 2048,
        ))
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba32Float,
            width: size.width,
            height: size.height,
            mipmapped: false,
        )
        desc.storageMode = .shared
        desc.usage = [.shaderWrite, .shaderRead]
        guard let texture = device.makeTexture(descriptor: desc) else { throw EngineError.gpuUnavailable }
        try developStill(recipe, session: session, into: texture, size: size, encoding: .bracket, cacheDetail: false)
        var pixels = [SIMD4<Float>](repeating: .zero, count: size.width * size.height)
        pixels.withUnsafeMutableBytes {
            texture.getBytes(
                $0.baseAddress!,
                bytesPerRow: size.width * 16,
                from: MTLRegionMake2D(0, 0, size.width, size.height),
                mipmapLevel: 0,
            )
        }
        return ExposureFrame(width: size.width, height: size.height, pixels: pixels)
    }

    func compositeOutput(
        _ fused: [SIMD4<Float>],
        width: Int,
        height: Int,
        solution: ExposureMerge.Solution,
    ) throws -> ExposureComposite {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba32Float,
            width: width,
            height: height,
            mipmapped: false,
        )
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = .shared
        let region = MTLRegionMake2D(0, 0, width, height)
        guard let input = device.makeTexture(descriptor: desc) else { throw EngineError.gpuUnavailable }
        fused.withUnsafeBytes {
            input.replace(region: region, mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: width * 16)
        }
        desc.pixelFormat = .rgba16Unorm
        guard let output = device.makeTexture(descriptor: desc),
              let hdr = device.makeTexture(descriptor: desc),
              let commands = queue.makeCommandBuffer(), let encoder = commands.makeComputeCommandEncoder()
        else { throw EngineError.gpuUnavailable }
        encoder.setComputePipelineState(kernels.compositeOutput)
        encoder.setTexture(input, index: 0)
        encoder.setTexture(output, index: 1)
        encoder.setTexture(hdr, index: 2)
        encoder.dispatchGrid(width: width, height: height, pipeline: kernels.compositeOutput)
        encoder.endEncoding()
        try finish(commands)
        func image(_ texture: any MTLTexture, _ name: CFString) throws -> CGImage {
            var data = Data(count: width * height * 8)
            data.withUnsafeMutableBytes { texture.getBytes(
                $0.baseAddress!,
                bytesPerRow: width * 8,
                from: region,
                mipmapLevel: 0,
            ) }
            let flags = CGImageAlphaInfo.noneSkipLast.rawValue | CGImageByteOrderInfo.order16Little.rawValue
            guard let space = CGColorSpace(name: name), let provider = CGDataProvider(data: data as CFData),
                  let image = CGImage(
                      width: width,
                      height: height,
                      bitsPerComponent: 16,
                      bitsPerPixel: 64,
                      bytesPerRow: width * 8,
                      space: space,
                      bitmapInfo: CGBitmapInfo(rawValue: flags),
                      provider: provider,
                      decode: nil,
                      shouldInterpolate: true,
                      intent: .defaultIntent,
                  )
            else { throw EngineError.renderFailed(String(localized: "Cannot create a merged image.")) }
            return image
        }
        return try ExposureComposite(
            image: image(output, CGColorSpace.displayP3),
            hdr: image(hdr, CGColorSpace.itur_2100_PQ),
            reference: solution.reference,
            stops: solution.stops.map(Double.init),
            correlations: solution.correlations.map(Double.init),
        )
    }
}
