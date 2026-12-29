import Foundation
import Metal
import RedlampColor
import RedlampEngineAPI
import RedlampKernels

/// The last step of a downscaled export: linear light to the sRGB curve, sharpened for the screen
/// when asked (`OutputSharpen.metal`, EDT-28).
enum OutputSharpen {
    /// Encodes `linear` into `output`, which is the same size; `.off` is today's plain encode.
    static func encode(
        _ linear: any MTLTexture,
        into output: any MTLTexture,
        sharpening: OutputSharpening,
        medium: SharpeningMedium = .screen,
        colorSpace: OutputColorSpace,
        workingGamut: Bool = false,
        hdrPQ: Bool = false,
        kernels: KernelLibrary,
        commands: any MTLCommandBuffer,
    ) throws {
        guard let encoder = commands.makeComputeCommandEncoder() else { throw EngineError.gpuUnavailable }
        if sharpening == .off {
            let pipeline = hdrPQ ? kernels.encodePQ : kernels.encodeSRGB
            encoder.setComputePipelineState(pipeline)
            encoder.setTexture(linear, index: 0)
            encoder.setTexture(output, index: 1)
            encoder.dispatchGrid(width: output.width, height: output.height, pipeline: pipeline)
        } else {
            encoder.label = "Output sharpening"
            // Print presets compensate for ink spread within the same single 3x3 pass.
            let (sigma, gain): (Float, Float) = switch medium {
            case .screen: (0.6, 1)
            case .glossy: (0.68, 1.15)
            case .matte: (0.78, 1.35)
            }
            let side = exp(-1 / (2 * sigma * sigma))
            let total = (1 + 2 * side) * (1 + 2 * side)
            var params = OutputSharpenParams(
                size: SIMD4(Int32(output.width), Int32(output.height), 0, 0),
                shape: SIMD4(sharpening.amount * gain, 1 / total, side / total, side * side / total),
                luma: workingGamut ? SIMD4(Luma.rec2020, 0) : lumaWeights(colorSpace),
            )
            encoder.setComputePipelineState(kernels.encodeSRGBSharpened)
            encoder.setTexture(linear, index: 0)
            encoder.setTexture(output, index: 1)
            encoder.setBytes(&params, length: MemoryLayout<OutputSharpenParams>.stride, index: 0)
            encoder.dispatchGrid(width: output.width, height: output.height, pipeline: kernels.encodeSRGBSharpened)
        }
        encoder.endEncoding()
    }

    /// The output primaries' luminance weights (the Y row of their RGB to XYZ matrix).
    static func lumaWeights(_ colorSpace: OutputColorSpace) -> SIMD4<Float> {
        switch colorSpace {
        case .sRGB: SIMD4(Luma.rec709, 0)
        case .displayP3: SIMD4(0.228_975, 0.691_739, 0.079_287, 0)
        }
    }
}
