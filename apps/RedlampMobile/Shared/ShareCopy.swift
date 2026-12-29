import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum ShareCopy {
    /// Destination is a unique cache file, never the user's URL. Encode without source metadata.
    static func write(_ image: CGImage, to folder: URL) async throws -> URL {
        let worker = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let target = folder.appending(path: UUID().uuidString + ".jpg")
            var completed = false
            defer {
                if !completed {
                    try? FileManager.default.removeItem(at: target)
                }
            }
            guard let destination = CGImageDestinationCreateWithURL(
                target as CFURL,
                UTType.jpeg.identifier as CFString,
                1,
                nil,
            ) else {
                throw CocoaError(.fileWriteUnknown)
            }
            CGImageDestinationAddImage(
                destination,
                image,
                [kCGImageDestinationLossyCompressionQuality: 0.94] as CFDictionary,
            )
            try Task.checkCancellation()
            guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
            try Task.checkCancellation()
            completed = true
            return target
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }
}
