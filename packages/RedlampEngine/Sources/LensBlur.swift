import CoreGraphics
import Foundation
import Metal
import RedlampEngineAPI
import RedlampKernels

extension RedlampEngine: LensBlurRendering {
    @concurrent public func lensBlur(_ photo: CGImage, depth: LensDepth, radius: Float) async throws -> CGImage {
        guard radius.isFinite, (0 ... 16).contains(radius) else { throw LensDepth.Failure.missing }
        if radius == 0 {
            return photo
        }
        try Task.checkCancellation()
        let w = photo.width, h = photo.height
        let flags = CGImageAlphaInfo.noneSkipLast.rawValue
        guard max(w, h) <= 2048, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: w,
                  height: h,
                  bitsPerComponent: 8,
                  bytesPerRow: w * 4,
                  space: space,
                  bitmapInfo: flags,
              ),
              let bytes = ctx.data, let commands = queue.makeCommandBuffer() else { throw EngineError.gpuUnavailable }
        func texture(
            _ width: Int,
            _ height: Int,
            _ format: MTLPixelFormat,
            output: Bool = false,
        ) throws -> any MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: format,
                width: width,
                height: height,
                mipmapped: false,
            )
            d.usage = output ? .shaderWrite : .shaderRead
            d.storageMode = .shared
            guard let result = device.makeTexture(descriptor: d) else { throw EngineError.gpuUnavailable }
            return result
        }
        let color = try texture(w, h, .rgba8Unorm_srgb)
        let map = try texture(depth.width, depth.height, .r8Unorm)
        let output = try texture(w, h, .rgba8Unorm_srgb, output: true)
        ctx.draw(photo, in: CGRect(x: 0, y: 0, width: w, height: h))
        let region = MTLRegionMake2D(0, 0, w, h)
        color.replace(region: region, mipmapLevel: 0, withBytes: bytes, bytesPerRow: w * 4)
        depth.values.withUnsafeBytes {
            map.replace(
                region: MTLRegionMake2D(0, 0, depth.width, depth.height),
                mipmapLevel: 0,
                withBytes: $0.baseAddress!,
                bytesPerRow: depth.width,
            )
        }
        try Task.checkCancellation()
        guard let encoder = commands.makeComputeCommandEncoder() else { throw EngineError.gpuUnavailable }
        let pipeline = kernels.lensBlur
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(color, index: 0)
        encoder.setTexture(map, index: 1)
        encoder.setTexture(output, index: 2)
        var settings = SIMD4<Float>(Float(depth.plane) / 255, radius, 0, 0)
        encoder.setBytes(&settings, length: 16, index: 0)
        encoder.dispatchGrid(width: w, height: h, pipeline: pipeline)
        encoder.endEncoding()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            commands.addCompletedHandler { _ in continuation.resume() }
            commands.commit()
        }
        if let error = commands.error {
            throw error
        }
        try Task.checkCancellation()
        output.getBytes(bytes, bytesPerRow: w * 4, from: region, mipmapLevel: 0)
        guard let result = ctx.makeImage() else { throw EngineError.gpuUnavailable }
        return result
    }
}
