// Apple's VideoToolbox super-resolution scaler (macOS 26) over raw float images.
// Input:  <dir>/*.bin, each "width height" as two UInt32 then width*height*3 Float32 RGB (display-encoded).
// Output: <out>/*.bin in the same format at 4x (the only factor the scaler reports on the M1 Ultra),
//         and one "<name> <seconds>" line per image on stdout.
// Usage:  swift research/prototypes/restoration/vt_superres.swift <in dir> <out dir>

import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

func makeBuffer(width: Int, height: Int, attributes: [String: Any]) throws -> CVPixelBuffer {
    var attrs = attributes
    attrs[kCVPixelBufferWidthKey as String] = width
    attrs[kCVPixelBufferHeightKey as String] = height
    var buffer: CVPixelBuffer?
    let status = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_64RGBAHalf, attrs as CFDictionary, &buffer)
    guard status == kCVReturnSuccess, let buffer else { throw Failure.buffer(status) }
    return buffer
}

func fill(_ buffer: CVPixelBuffer, rgb: [Float], width: Int, height: Int) {
    CVPixelBufferLockBaseAddress(buffer, [])
    let row = CVPixelBufferGetBytesPerRow(buffer)
    let base = CVPixelBufferGetBaseAddress(buffer)!
    for y in 0 ..< height {
        let line = (base + y * row).assumingMemoryBound(to: Float16.self)
        for x in 0 ..< width {
            let i = (y * width + x) * 3
            line[x * 4] = Float16(rgb[i])
            line[x * 4 + 1] = Float16(rgb[i + 1])
            line[x * 4 + 2] = Float16(rgb[i + 2])
            line[x * 4 + 3] = 1
        }
    }
    CVPixelBufferUnlockBaseAddress(buffer, [])
}

func read(_ buffer: CVPixelBuffer) -> [Float] {
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
    let row = CVPixelBufferGetBytesPerRow(buffer)
    let base = CVPixelBufferGetBaseAddress(buffer)!
    var out = [Float](repeating: 0, count: width * height * 3)
    for y in 0 ..< height {
        let line = (base + y * row).assumingMemoryBound(to: Float16.self)
        for x in 0 ..< width {
            for c in 0 ..< 3 {
                out[(y * width + x) * 3 + c] = Float(line[x * 4 + c])
            }
        }
    }
    return out
}

/// The completion-handler form: on macOS 26.6 the async overload returned before the output was written.
func process(_ processor: VTFrameProcessor, _ parameters: VTSuperResolutionScalerParameters) throws {
    let done = DispatchSemaphore(value: 0)
    var failure: Error?
    processor.process(parameters: parameters) { _, error in
        failure = error
        done.signal()
    }
    done.wait()
    if let failure {
        throw failure
    }
}

enum Failure: Error {
    case usage, invalidFile(String), unavailable(String), buffer(Int32), frame
}

func run() throws {
    let arguments = CommandLine.arguments
    guard arguments.count == 3 else { throw Failure.usage }
    let inDir = URL(fileURLWithPath: arguments[1]), outDir = URL(fileURLWithPath: arguments[2])
    guard inDir.resolvingSymlinksInPath() != outDir.resolvingSymlinksInPath() else { throw Failure.usage }
    try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
    let files = try FileManager.default.contentsOfDirectory(at: inDir, includingPropertiesForKeys: nil)
        .filter { $0.pathExtension == "bin" }.sorted { $0.path < $1.path }

    var sessions: [String: (VTFrameProcessor, VTSuperResolutionScalerConfiguration)] = [:]
    defer { for (p, _) in sessions.values {
        p.endSession()
    } }
    for (index, file) in files.enumerated() {
        let data = try Data(contentsOf: file, options: .mappedIfSafe)
        guard data.count >= 8 else { throw Failure.invalidFile(file.lastPathComponent) }
        let width = Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self) })
        let height = Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self) })
        guard width > 0, height > 0, width <= 4096, height <= 4096, width * height <= 4_194_304,
              data.count == 8 + width * height * 12 else { throw Failure.invalidFile(file.lastPathComponent) }
        let rgb = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)[2...]) }
        let key = "\(width)x\(height)"
        for attempt in 0 ... 1 {
            do {
                if sessions[key] == nil {
                    for (p, _) in sessions.values {
                        p.endSession()
                    }
                    sessions.removeAll()
                    guard let configuration = VTSuperResolutionScalerConfiguration(
                        frameWidth: width, frameHeight: height, scaleFactor: 4, inputType: .image,
                        usePrecomputedFlow: false, qualityPrioritization: .normal, revision: .revision1,
                    ), configuration.configurationModelStatus == .ready else { throw Failure.unavailable(key) }
                    let processor = VTFrameProcessor()
                    try processor.startSession(configuration: configuration)
                    sessions[key] = (processor, configuration)
                }
                let (processor, configuration) = sessions[key]!
                let source = try makeBuffer(
                    width: width,
                    height: height,
                    attributes: configuration.sourcePixelBufferAttributes,
                )
                let destination = try makeBuffer(
                    width: width * 4,
                    height: height * 4,
                    attributes: configuration.destinationPixelBufferAttributes,
                )
                fill(source, rgb: rgb, width: width, height: height)
                guard let src = VTFrameProcessorFrame(buffer: source, presentationTimeStamp: .zero),
                      let dst = VTFrameProcessorFrame(buffer: destination, presentationTimeStamp: .zero),
                      let parameters = VTSuperResolutionScalerParameters(
                          sourceFrame: src,
                          previousFrame: nil, previousOutputFrame: nil, opticalFlow: nil, submissionMode: .random,
                          destinationFrame: dst,
                      ) else { throw Failure.frame }
                if index == 0 {
                    try process(processor, parameters)
                } // warm-up
                let start = Date()
                try process(processor, parameters)
                let elapsed = Date().timeIntervalSince(start)
                var header = Data()
                withUnsafeBytes(of: UInt32(width * 4)) { header.append(contentsOf: $0) }
                withUnsafeBytes(of: UInt32(height * 4)) { header.append(contentsOf: $0) }
                let pixels = read(destination)
                try (header + pixels.withUnsafeBufferPointer { Data(buffer: $0) })
                    .write(to: outDir.appendingPathComponent(file.lastPathComponent), options: .withoutOverwriting)
                print("\(file.deletingPathExtension().lastPathComponent) \(elapsed)")
                break
            } catch
                where (error as NSError).domain == "VTFrameProcessorErrorDomain" && (error as NSError)
                .code == -19730 && attempt == 0 {
                sessions.removeValue(forKey: key)?.0.endSession()
            }
        }
    }
}

do { try run() } catch {
    FileHandle.standardError.write(Data("Scaling failed: \(error)\n".utf8))
    exit(1)
}
