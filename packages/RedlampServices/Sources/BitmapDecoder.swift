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
        return try decode(source, url: url)
    }

    /// The same from the file's bytes, `url` naming the file.
    static func decode(_ data: Data, url: URL) throws -> DecodedImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            throw EngineError.unsupportedFile(url.lastPathComponent)
        }
        return try decode(source, url: url)
    }

    /// The service draws directly into its reply. The in-process decoder uses the same
    /// draw call, with a Swift array as its destination.
    static func archive(_ data: Data, url: URL) throws -> Data {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            throw EngineError.unsupportedFile(url.lastPathComponent)
        }
        let image = try bitmap(source, url: url)
        let metadata = describe(image, source: source, url: url, samples: [])
        return try metadata.archive(sampleCount: image.width * image.height * 4) { pixels in
            try draw(image, into: pixels.baseAddress)
        }
    }

    private static func decode(_ source: CGImageSource, url: URL) throws -> DecodedImage {
        let image = try bitmap(source, url: url)
        let samples = try [UInt16](unsafeUninitializedCapacity: image.width * image.height * 4) { buffer, count in
            buffer.initialize(repeating: 0)
            count = buffer.count
            try draw(image, into: buffer.baseAddress)
        }
        return describe(image, source: source, url: url, samples: samples)
    }

    private static func bitmap(_ source: CGImageSource, url: URL) throws -> CGImage {
        guard let image = CGImageSourceCreateImageAtIndex(
            source,
            0,
            [kCGImageSourceShouldCache: false] as CFDictionary,
        ),
            image.width > 0, image.height > 0, image.width <= Int.max / 8 / image.height
        else { throw EngineError.unsupportedFile(url.lastPathComponent) }
        return image
    }

    private static func draw(_ image: CGImage, into destination: UnsafeMutableRawPointer?) throws {
        let width = image.width, height = image.height
        guard let colorSpace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB) else {
            throw EngineError.decodeFailed("could not allocate a float bitmap")
        }
        guard let context = CGContext(
            data: destination,
            width: width,
            height: height,
            bitsPerComponent: 16,
            bytesPerRow: width * 8,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                | CGBitmapInfo.floatComponents.rawValue
                | CGImageByteOrderInfo.order16Little.rawValue,
        ) else {
            throw EngineError.decodeFailed("could not allocate a float bitmap")
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    }

    private static func describe(
        _ image: CGImage, source: CGImageSource, url: URL, samples: [UInt16],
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
