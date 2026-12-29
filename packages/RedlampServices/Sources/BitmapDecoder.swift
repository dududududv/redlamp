import Compression
import CoreGraphics
import Foundation
import ImageIO
import RedlampEngineAPI

/// Decodes JPEG, HEIC, PNG and TIFF files into linear sRGB float16 through ImageIO.
enum BitmapDecoder {
    static func decode(_ url: URL) throws -> DecodedImage {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            throw EngineError.unsupportedFile(url.lastPathComponent)
        }
        return try decode(source, url: url, bytes: nil)
    }

    /// The same from the file's bytes, `url` naming the file.
    static func decode(_ data: Data, url: URL) throws -> DecodedImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            throw EngineError.unsupportedFile(url.lastPathComponent)
        }
        return try decode(source, url: url, bytes: data)
    }

    /// The service draws directly into its reply. The in-process decoder uses the same
    /// draw call, with a Swift array as its destination.
    static func archive(_ data: Data, url: URL) throws -> Data {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            throw EngineError.unsupportedFile(url.lastPathComponent)
        }
        let (image, stripPNG) = try bitmap(source, url: url)
        let metadata = describe(image, source: source, url: url, samples: [], bytes: data)
        return try metadata.archive(sampleCount: image.width * image.height * 4) { pixels in
            try draw(image, source: source, stripPNG: stripPNG, into: pixels.baseAddress)
        }
    }

    private static func decode(_ source: CGImageSource, url: URL, bytes: Data?) throws -> DecodedImage {
        let (image, stripPNG) = try bitmap(source, url: url)
        let samples = try [UInt16](unsafeUninitializedCapacity: image.width * image.height * 4) { buffer, count in
            buffer.initialize(repeating: 0)
            count = buffer.count
            try draw(image, source: source, stripPNG: stripPNG, into: buffer.baseAddress)
        }
        return describe(image, source: source, url: url, samples: samples, bytes: bytes)
    }

    private static func bitmap(_ source: CGImageSource, url: URL) throws -> (CGImage, Bool) {
        // On macOS 27 large PNG conversions leave full-frame float surfaces
        // in the graphics allocator. Read bounded 8-bit PNGs once up front:
        // asking for a cached image after the first lazy read is too late.
        var stripPNG = false
        if #available(macOS 27, *), CGImageSourceGetType(source) as String? == "public.png",
           let header = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           header[kCGImagePropertyDepth] as? Int == 8,
           let width = header[kCGImagePropertyPixelWidth] as? Int, width > 0,
           let height = header[kCGImagePropertyPixelHeight] as? Int, height > 0,
           width <= 64_000_000 / height, width * height >= 2_000_000 {
            stripPNG = true
        }
        guard let image = CGImageSourceCreateImageAtIndex(
            source,
            0,
            [kCGImageSourceShouldCache: stripPNG, kCGImageSourceShouldCacheImmediately: stripPNG] as CFDictionary,
        ),
            image.width > 0, image.height > 0, image.width <= Int.max / 8 / image.height
        else { throw EngineError.unsupportedFile(url.lastPathComponent) }
        return (image, stripPNG)
    }

    private static func draw(
        _ image: CGImage,
        source: CGImageSource,
        stripPNG: Bool,
        into destination: UnsafeMutableRawPointer?,
    ) throws {
        let width = image.width, height = image.height
        // On macOS 27 the full monochrome JPEG draw can allocate an extra
        // full-size half-float surface. Clip the same lazy image instead of
        // cropping it: ImageIO takes a different IDCT path for subimages.
        var rows = height
        if #available(macOS 27, *), image.colorSpace?.model == .monochrome, image.bitsPerPixel == 8,
           CGImageSourceGetType(source) as String? == "public.jpeg", width * height >= 4_000_000 {
            rows = min(height, max(1, 512_000 / width))
        }
        if stripPNG {
            rows = min(height, max(1, 512_000 / width))
        }
        for y in stride(from: 0, to: height, by: rows) {
            try autoreleasepool {
                try drawBand(image, y: y, rows: min(rows, height - y), into: destination?.advanced(by: y * width * 8))
            }
        }
    }

    private static func drawBand(
        _ image: CGImage,
        y: Int,
        rows: Int,
        into destination: UnsafeMutableRawPointer?,
    ) throws {
        let width = image.width, height = image.height
        guard let colorSpace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB) else {
            throw EngineError.decodeFailed("could not allocate a float bitmap")
        }
        guard let context = CGContext(
            data: destination,
            width: width,
            height: rows,
            bitsPerComponent: 16,
            bytesPerRow: width * 8,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                | CGBitmapInfo.floatComponents.rawValue
                | CGImageByteOrderInfo.order16Little.rawValue,
        ) else {
            throw EngineError.decodeFailed("could not allocate a float bitmap")
        }
        context.draw(image, in: CGRect(x: 0, y: y + rows - height, width: width, height: height))
    }

    private static func describe(
        _ image: CGImage, source: CGImageSource, url: URL, samples: [UInt16], bytes: Data?,
    ) -> DecodedImage {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        let exifOrientation = properties[kCGImagePropertyOrientation] as? Int ?? 1

        let width = image.width
        let height = image.height

        let orientation = switch exifOrientation {
        case 3: 3
        case 6: 6
        case 8: 5
        default: 0
        }
        let orientedSize = orientation == 5 || orientation == 6
            ? PixelSize(width: height, height: width)
            : PixelSize(width: width, height: height)

        var info = ImageInfo(
            url: url,
            pixelSize: orientedSize,
            isRaw: false,
            sensorDescription: url.pathExtension.uppercased(),
            make: tiff[kCGImagePropertyTIFFMake] as? String,
            model: tiff[kCGImagePropertyTIFFModel] as? String,
            lens: exif[kCGImagePropertyExifLensModel] as? String,
            iso: (exif[kCGImagePropertyExifISOSpeedRatings] as? [Double])?.first,
            exposureTime: exif[kCGImagePropertyExifExposureTime] as? Double,
            aperture: exif[kCGImagePropertyExifFNumber] as? Double,
            focalLength: exif[kCGImagePropertyExifFocalLength] as? Double,
        )

        // A JPEG can declare sRGB via EXIF alone, without an APP2 profile.
        if image.colorSpace?.name == CGColorSpace.sRGB, exif[kCGImagePropertyExifColorSpace] as? Int != 1,
           Self.assumedSRGB(
               source,
               bytes: bytes,
               url: url,
           ) {
            info.assumedSRGB = true
        }
        info.recordedLensProfile = recordedLensProfile(in: source)
        return DecodedImage(
            width: width,
            height: height,
            layout: .linearSRGBHalf,
            samples: samples,
            blackLevels: [0, 0, 0],
            whiteLevel: 1,
            asShotMultipliers: SIMD3(1, 1, 1),
            cameraToSRGB: [1, 0, 0, 0, 1, 0, 0, 0, 1],
            xyzToCamera: nil,
            orientation: orientation,
            baselineExposure: 0,
            info: info,
        )
    }

    static func recordedLensProfile(in source: CGImageSource) -> String? {
        guard let metadata = CGImageSourceCopyMetadataAtIndex(source, 0, nil) else { return nil }
        func field(_ name: String) -> String? {
            CGImageMetadataCopyStringValueWithPath(metadata, nil, "crs:\(name)" as CFString) as String?
        }
        guard let enabled = field("LensProfileEnable"), ["1", "true"].contains(enabled.lowercased()) else {
            return nil
        }
        let label = field("LensProfileName") ?? field("LensProfileFilename") ?? "XMP"
        return String(label.prefix(256))
    }
}

private extension BitmapDecoder {
    /// ImageIO reports the name of its fallback even for an untagged or damaged JPEG.
    /// Inspect the container only when it returned sRGB. Never substitute an input
    /// space for a working ImageIO transform, including HEIF's nclx colour description.
    static func assumedSRGB(_ source: CGImageSource, bytes: Data?, url: URL) -> Bool {
        guard let kind = CGImageSourceGetType(source) as String?,
              ["public.jpeg", "public.tiff", "public.png"].contains(kind) else { return false }
        let limit = 4 << 20
        let data: Data
        if let bytes {
            data = bytes.prefix(limit)
        } else {
            guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
            defer { try? handle.close() }
            guard let head = try? handle.read(upToCount: limit) else { return false }
            data = head
        }
        return data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            func number(_ start: Int, _ size: Int, little: Bool = false) -> Int {
                var n = 0
                for i in 0 ..< size {
                    n = (n << 8) | Int(raw[start + (little ? size - 1 - i : i)])
                }
                return n
            }
            func invalid(_ profile: Data) -> Bool {
                profile.count < 128 || CGColorSpace(iccData: profile as CFData)?.model != .rgb
            }
            if kind == "public.jpeg" {
                var offset = 2
                var chunks = [Int: Data]()
                var expected = 0
                while offset + 4 <= raw.count, raw[offset] == 255 {
                    if raw[offset + 1] == 255 {
                        offset += 1; continue
                    }
                    let marker = raw[offset + 1]
                    if marker == 0xDA || marker == 0xD9 {
                        break
                    }
                    let size = number(offset + 2, 2)
                    let end = offset + 2 + size
                    guard size >= 2, end <= raw.count else { return false }
                    let start = offset + 4
                    if marker == 0xE2, end - start >= 14,
                       raw[start ..< start + 12].elementsEqual("ICC_PROFILE\0".utf8) {
                        let part = Int(raw[start + 12]), count = Int(raw[start + 13])
                        guard part > 0, part <= count, chunks[part] == nil,
                              expected == 0 || expected == count else { return true }
                        expected = count
                        chunks[part] = Data(raw[start + 14 ..< end])
                    }
                    offset = end
                }
                guard expected > 0, expected == chunks.count else { return true }
                var profile = Data()
                for part in 1 ... expected {
                    if let chunk = chunks[part] {
                        profile.append(chunk)
                    }
                }
                return invalid(profile)
            }
            if kind == "public.png" {
                var offset = 8
                while offset + 12 <= raw.count {
                    let count = number(offset, 4)
                    let tag = number(offset + 4, 4)
                    if tag == 0x4944_4154 {
                        return true
                    } // IDAT
                    if tag == 0x7352_4742 || tag == 0x6349_4350 {
                        return false
                    } // sRGB or cICP
                    guard offset + 12 + count <= raw.count else { return false }
                    if tag == 0x6943_4350 { // iCCP
                        let payload = raw[offset + 8 ..< offset + 8 + count]
                        guard let zero = payload.firstIndex(of: 0), zero + 4 < payload.endIndex,
                              raw[zero + 1] == 0 else { return true }
                        // A valid chunk's CRC protects the compressed profile.
                        return !validPNGProfile(Data(raw[zero + 2 ..< payload.endIndex]))
                    }
                    offset += 12 + count
                }
                return false
            }
            guard raw.count >= 8 else { return false }
            let little = raw[0] == 0x49
            guard number(2, 2, little: little) == 42 else { return false }
            let directory = number(4, 4, little: little)
            guard directory + 2 <= raw.count else { return false }
            for i in 0 ..< number(directory, 2, little: little) {
                let entry = directory + 2 + i * 12
                guard entry + 12 <= raw.count else { return false }
                if number(entry, 2, little: little) == 34675 {
                    let size = number(entry + 4, 4, little: little), start = number(entry + 8, 4, little: little)
                    guard start + size <= raw.count else { return false }
                    return invalid(Data(raw[start ..< start + size]))
                }
            }
            return true
        }
    }

    static func validPNGProfile(_ data: Data) -> Bool {
        guard data.count > 6 else { return false }
        var output = Data(count: 1 << 20)
        let count = output.withUnsafeMutableBytes { dst in
            data.withUnsafeBytes { src in
                compression_decode_buffer(
                    dst.bindMemory(to: UInt8.self).baseAddress!,
                    dst.count,
                    src.bindMemory(to: UInt8.self).baseAddress! + 2,
                    src.count - 6,
                    nil,
                    COMPRESSION_ZLIB,
                )
            }
        }
        guard count >= 128, count < output.count else { return false }
        return CGColorSpace(iccData: output.prefix(count) as CFData)?.model == .rgb
    }
}
