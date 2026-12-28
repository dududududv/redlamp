// Offline B096 comparison. Write only pixels and color space, never carry over source metadata.
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct Measurement: Decodable {
    var i: Int
    var engine: String
    var roi: [[Double]]
}

let root = URL(fileURLWithPath: CommandLine.arguments[1])
let rows = try JSONDecoder().decode([Measurement].self, from: Data(contentsOf: root.appending(path: "quality.json")))
let assets = root.appending(path: "viewer/images")
try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)

func save(_ image: CGImage, _ name: String, _ type: UTType) throws {
    let dest = assets.appending(path: name + (type == .jpeg ? ".jpg" : ".png"))
    guard let writer = CGImageDestinationCreateWithURL(dest as CFURL, type.identifier as CFString, 1, nil)
    else { throw CocoaError(.fileWriteUnknown) }
    CGImageDestinationAddImage(writer, image, [kCGImageDestinationLossyCompressionQuality: 0.96] as CFDictionary)
    guard CGImageDestinationFinalize(writer) else { throw CocoaError(.fileWriteUnknown) }
}

for row in rows {
    try autoreleasepool {
        let stem = "\(row.i)-\(row.engine)"
        let file = root.appending(path: "\(row.engine)/1-0/QA0\(row.i).tif")
        let options: [CFString: Any] = [
            kCGImageSourceThumbnailMaxPixelSize: 1440, kCGImageSourceCreateThumbnailFromImageAlways: true,
        ]
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
              let preview = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let frame = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { throw CocoaError(.fileReadCorruptFile) }
        try save(preview, stem, .jpeg)
        for (index, roi) in row.roi.enumerated() {
            let rect = CGRect(x: roi[0] - 360, y: roi[1] - 240, width: 720, height: 480)
            guard let patch = frame.cropping(to: rect), patch.width == 720, patch.height == 480
            else { throw CocoaError(.fileReadCorruptFile) }
            try save(patch, "\(stem)-\(index)", .png)
        }
    }
}
