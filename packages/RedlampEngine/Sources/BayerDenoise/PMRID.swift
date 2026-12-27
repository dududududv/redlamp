// PMRID v1. Fixed-size sensor tile. No photo URL, white balance or network access.
import CoreML
import CryptoKit
import Foundation
import RedlampServices

typealias Quad = SIMD4<Float>

enum BayerFailure: Error {
    case unsupported, invalidCalibration, invalidModel, invalidPrediction, wrongCrop
}

struct PMRID {
    static let width = 768
    static let height = 512
    private static let pad = 32
    private static let columns = width + 2 * pad
    private static let rows = height + 2 * pad
    private static let shape: [NSNumber] = [1, 4, NSNumber(value: rows), NSNumber(value: columns)]
    private let model: MLModel

    static let installedURL = URL.applicationSupportDirectory.appending(path: "Redlamp/Models/PMRID-v1.mlmodelc")

    static func validateWeights(at url: URL) throws {
        let weights = try Data(contentsOf: url.appending(path: "weights/weight.bin"), options: .mappedIfSafe)
        let digest = SHA256.hash(data: weights).map { String(format: "%02x", $0) }.joined()
        guard digest == "a439e52a9951d47a39138c1bea21cc9bbab4a0c1842628554943afc223a7c2fd"
        else { throw BayerFailure.invalidModel }
    }

    init(url: URL) throws {
        try Self.validateWeights(at: url)
        let config = MLModelConfiguration()
        config.computeUnits = .cpuAndGPU
        model = try MLModel(contentsOf: url, configuration: config)
        let description = model.modelDescription
        for feature in [
            description.inputDescriptionsByName["sensor"],
            description.outputDescriptionsByName["estimate"],
        ] {
            guard let array = feature?.multiArrayConstraint, array.shape == Self.shape, array.dataType == .float32
            else { throw BayerFailure.invalidModel }
        }
    }

    /// Map this camera's shot and read noise to the network's ISO 1600 reference.
    struct Scale {
        let gain: Float
        let offset: Float

        init(_ noise: NoiseModel) throws {
            for c in 0 ..< 3 {
                guard noise.a[c].isFinite, noise.a[c] > 0, noise.b[c].isFinite, noise.b[c] >= 0
                else { throw BayerFailure.invalidCalibration }
            }
            let v = 959.0
            let k = Double(noise.a.sum()) / 3 * v
            let s = Double(noise.b.sum()) / 3 * v * v
            let ka = 0.0005995267 * 1600 + 0.00868861
            let sa = (7.11772e-7 * 1600 + 6.514934e-4) * 1600 + 0.11492713
            gain = Float(256 * ka / k)
            offset = Float(256 / v * (s / (k * k) - sa / (ka * ka)) * ka)
            guard gain.isFinite, gain > 0, offset.isFinite else { throw BayerFailure.invalidCalibration }
        }
    }

    func estimate(_ pixels: [Quad], noise: NoiseModel) throws -> [Quad] {
        guard pixels.count == Self.width * Self.height else { throw BayerFailure.wrongCrop }
        let scale = try Scale(noise)
        let input = try MLMultiArray(shape: Self.shape, dataType: .float32)
        input.withUnsafeMutableBufferPointer(ofType: Float.self) { values, strides in
            /// Reflect the sensor coordinates before packing, including the odd CFA phases.
            func mirror(_ i: Int, _ n: Int, _ phase: Int) -> Int {
                if i < 0 {
                    return -i - phase
                }
                if i >= n {
                    return 2 * n - 1 - i - phase
                }
                return i
            }
            for c in 0 ..< 4 {
                for y in 0 ..< Self.rows {
                    let row = mirror(y - Self.pad, Self.height, c / 2) * Self.width
                    let start = c * strides[1] + y * strides[2]
                    for x in 0 ..< Self.columns {
                        let src = row + mirror(x - Self.pad, Self.width, c % 2)
                        values[start + x * strides[3]] = pixels[src][c] * scale.gain + scale.offset
                    }
                }
            }
        }
        let features = try MLDictionaryFeatureProvider(dictionary: ["sensor": MLFeatureValue(multiArray: input)])
        let prediction = try model.prediction(from: features)
        guard let out = prediction.featureValue(for: "estimate")?.multiArrayValue,
              out.dataType == .float32, out.shape == Self.shape else { throw BayerFailure.invalidPrediction }
        var result = [Quad](repeating: .zero, count: pixels.count)
        let strides = out.strides.map(\.intValue)
        out.withUnsafeBufferPointer(ofType: Float.self) { values in
            for c in 0 ..< 4 {
                for y in 0 ..< Self.height {
                    let row = c * strides[1] + (y + Self.pad) * strides[2] + Self.pad * strides[3]
                    for x in 0 ..< Self.width {
                        let value = values[row + x * strides[3]]
                        result[y * Self.width + x][c] = (value - scale.offset) / scale.gain
                    }
                }
            }
        }
        return result
    }
}
