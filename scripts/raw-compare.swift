// B096. One executable per backend, with the same serial order and ImageIO TIFF writer.
import CoreImage
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers
#if REDLAMP
    import RedlampEngine
    import RedlampEngineAPI
    import RedlampServices
#endif

enum Failure: Error {
    case decode, encode, exists, size
}

func event(_ text: String) {
    print("\(Date.timeIntervalSinceReferenceDate)\t\(text)")
}

func save(_ image: CGImage, _ url: URL) throws {
    guard image.bitsPerComponent == 16, image.colorSpace?.name == CGColorSpace.sRGB else { throw Failure.size }
    guard !FileManager.default.fileExists(atPath: url.path) else { throw Failure.exists }
    guard let out = CGImageDestinationCreateWithURL(url as CFURL, UTType.tiff.identifier as CFString, 1, nil)
    else { throw Failure.encode }
    let properties = [kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFCompression: 1]]
    CGImageDestinationAddImage(out, image, properties as CFDictionary)
    guard CGImageDestinationFinalize(out) else { throw Failure.encode }
}

#if REDLAMP
    let name = "redlamp"
    let engine = try RedlampEngine(decoder: InProcessDecoder(), cameraProfiles: .user, worker: true)
    func develop(_ source: URL, edge: Int, key: String) async throws -> CGImage {
        _ = try await engine.open(source)
        event("OPEN\t" + key)
        var request = StillRequest(
            recipe: EditRecipe(),
            maxLongEdge: edge > 0 ? edge : nil,
            colorSpace: .sRGB,
            bitsPerComponent: 16,
            purpose: .export,
        )
        request.source = source
        return try await engine.renderStill(request)
    }
#else
    let name = "apple"
    let context = CIContext(options: [.cacheIntermediates: false])
    func develop(_ source: URL, edge: Int, key: String) async throws -> CGImage {
        try autoreleasepool {
            guard let filter = CIRAWFilter(imageURL: source) else { throw Failure.decode }
            let size = filter.nativeSize
            if edge > 0 {
                filter.scaleFactor = Float(edge) / Float(max(size.width, size.height))
            }
            guard let output = filter.outputImage else { throw Failure.decode }
            // Core Image is lazy. OPEN is diagnostic only and excludes most decoding.
            event("OPEN\t" + key)
            guard let result = context.createCGImage(
                output, from: output.extent, format: .RGBA16, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                deferred: false,
            ) else { throw Failure.decode }
            return result
        }
    }
#endif

func measure(_ root: URL, round: Int, edge: Int, index: Int) async throws {
    let key = "\(round)\t\(edge)\t\(index)"
    let base = "QA0\(index)"
    let input = root.appending(path: "inputs/\(base).ARW")
    let dest = root.appending(path: "\(name)/\(round)-\(edge)/\(base).tif")
    event("START\t" + key)
    let image = try await develop(input, edge: edge, key: key)
    event("RENDER\t" + key)
    if edge > 0, abs(max(image.width, image.height) - edge) > 1 {
        throw Failure.size
    }
    try autoreleasepool { try save(image, dest) }
    event("END\t" + key)
    event("SIZE\t\(key)\t\(image.width)\t\(image.height)")
}

setbuf(stdout, nil)
let root = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
let batch = CommandLine.arguments.dropFirst(2).first == "--batch"
event("IDLE")
try await Task.sleep(for: .seconds(3))
for round in 1 ... 3 {
    for edge in [2048, 0] {
        for index in 0 ..< 5 {
            try await measure(root, round: round, edge: edge, index: index)
            if !batch || index == 4 {
                try await Task.sleep(for: .milliseconds(500))
            }
        }
    }
}

event("DRAIN")
try await Task.sleep(for: .seconds(10))
event("DONE")
