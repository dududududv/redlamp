import CoreGraphics
import Foundation
import ImageIO
import RedlampEngineAPI
import Testing
@testable import RedlampServices

/// The decode diagnostics the camera bench judges (CAM-14), on every sample camera.
struct RawDiagnosticsTests {
    @Test func `Sony predictor one accepts a complete flat tile and rejects truncation`() {
        // The fixed code for category zero is 111110. With four components
        // this is three bytes per quad. Every predictor remains at 8192.
        var bytes = SonyTiles.header
        for _ in 0 ..< 65536 {
            bytes += [0xFB, 0xEF, 0xBE]
        }
        bytes += [255, 217]
        var pixels = [UInt16](repeating: 0, count: 512 * 512)
        func decode() -> Bool {
            bytes.withUnsafeBufferPointer { input in
                pixels.withUnsafeMutableBufferPointer { output in
                    SonyTiles.decode(input, into: output.baseAddress!, stride: 512)
                }
            }
        }
        #expect(decode())
        #expect(pixels.allSatisfy { $0 == 8192 })
        bytes.removeLast()
        #expect(!decode())
        bytes[6] = 12
        #expect(!decode())
    }

    /// Independent encoder for every category of the fixed Sony table.
    /// Alternate negative/positive deltas in each channel so no predictor
    /// leaves the sensor range. Includes stuffed FF and 24-bit codes.
    @Test func `sony fast and long codes agree with predictor`() throws {
        let codes = [
            "111110",
            "1111110",
            "11110",
            "11100",
            "1100",
            "100",
            "011",
            "00",
            "010",
            "101",
            "1101",
            "11101",
            "11111110",
            "111111110",
            "1111111110",
        ]
        var bytes = SonyTiles.header
        var byte: UInt8 = 0, count = 0
        func emit(_ value: Int, _ bits: Int) {
            for bit in (0 ..< bits).reversed() {
                byte = (byte << 1) | UInt8((value >> bit) & 1)
                count += 1
                if count == 8 {
                    bytes.append(byte)
                    if byte == 255 {
                        bytes.append(0)
                    }
                    byte = 0
                    count = 0
                }
            }
        }
        var expected = [UInt16](repeating: 0, count: 512 * 512)
        var first = [Int](repeating: 8192, count: 4)
        for y in 0 ..< 256 {
            var current = first
            for x in 0 ..< 256 {
                for channel in 0 ..< 4 {
                    let n = (x / 2 + y / 2 + 3 * channel) % codes.count
                    let magnitude = n == 0 ? 0 : 1 << (n - 1)
                    let negative = x == 0 ? y % 2 == 0 : (current[channel] >= 8192)
                    let delta = negative ? -magnitude : magnitude
                    current[channel] += delta
                    let value = delta < 0 ? delta + (1 << n) - 1 : delta
                    try emit(#require(Int(codes[n], radix: 2)), codes[n].count)
                    emit(value, n)
                    expected[(y * 2 + channel / 2) * 512 + x * 2 + channel % 2] = UInt16(current[channel])
                }
                if x == 0 {
                    first = current
                }
            }
        }
        if count > 0 {
            emit(255, 8 - count)
        }
        bytes += [255, 217]
        var pixels = [UInt16](repeating: 0, count: expected.count)
        func decode() -> Bool {
            bytes.withUnsafeBufferPointer { input in
                pixels.withUnsafeMutableBufferPointer { out in
                    SonyTiles.decode(input, into: out.baseAddress!, stride: 512)
                }
            }
        }
        #expect(decode())
        #expect(pixels == expected)
        bytes[bytes.count - 1] = 0xD8
        #expect(!decode())
    }

    static let samples = DecodeRegressionTests.fixtures + DecodeRegressionTests.cameras
    /// Newer Canon CR3s embed their preview as HEVC, which isn't a JPEG to compare with.
    static let hevcPreviews: Set = ["Canon_EOS-R5-Mark-II.CR3"]

    @Test(.enabled(if: !samples.isEmpty), .serialized, arguments: samples)
    func `every sample's decode carries its identity and measurements`(url: URL) throws {
        let image = try ImageDecoder.decode(url)
        let diagnostics = try #require(image.info.diagnostics)
        let identity = diagnostics.identity
        let measured = diagnostics.measurements
        #expect(identity.decoder != nil)
        #expect(identity.normalizedMake != nil && identity.normalizedModel != nil)
        #expect(identity.imageSize == PixelSize(width: image.width, height: image.height))
        #expect(identity.refusal == nil)
        #expect(
            measured.black < measured.white,
            "\(url.lastPathComponent): black \(measured.black), white \(measured.white)",
        )
        #expect(
            measured.darkEdges?.widest ?? 0 == 0,
            "\(url.lastPathComponent): dark edges \(String(describing: measured.darkEdges))",
        )
        if let optical = measured.opticalBlack, let noise = measured.opticalBlackNoise {
            #expect(
                abs(optical - measured.black) <= max(2, 3 * noise),
                "\(url.lastPathComponent): margins at \(optical), black \(measured.black)",
            )
        }
    }

    @Test(.enabled(if: !DecodeRegressionTests.cameras.isEmpty))
    func `a small raw is described as one, and only a DNG as a linear DNG`() throws {
        let sample = { (name: String) in
            try #require(Self.samples.first { $0.lastPathComponent == name }, "\(name) missing; `mise run fixtures`")
        }
        for name in ["Canon_EOS-5D-Mark-IV_sRAW.CR2", "Nikon_D810_sRAW.NEF", "Sony_ILCE-7M4_M-lossless.ARW"] {
            #expect(try ImageDecoder.decode(sample(name)).info.sensorDescription == "Small raw", "\(name)")
        }
        #expect(try ImageDecoder.decode(sample("Samsung_Galaxy-S23-Ultra.dng")).info.sensorDescription == "Linear DNG")
        #expect(RawDecoder.linearDescription(isDNG: false, decoder: "kodak_rgb_load_raw()") == "Linear RGB")
    }

    @Test(.enabled(if: !samples.isEmpty), arguments: samples.prefix(6))
    func `identifying a file agrees with decoding it`(url: URL) throws {
        let identified = try #require(ImageDecoder.identify(url))
        let decoded = try #require(try ImageDecoder.decode(url).info.diagnostics?.identity)
        #expect(identified == decoded)
    }

    @Test(.enabled(if: !samples.isEmpty), arguments: samples)
    func `a file that lists a preview gives the camera's JPEG`(url: URL) throws {
        let identity = try #require(ImageDecoder.identify(url))
        guard identity.previews.contains(where: { max($0.width, $0.height) >= 640 }),
              !Self.hevcPreviews.contains(url.lastPathComponent)
        else { return }
        let preview = try #require(Thumbnails.cameraPreview(of: url, maxPixelSize: 1024), "\(url.lastPathComponent)")
        #expect(max(preview.width, preview.height) >= 640)
    }

    @Test(.enabled(if: !samples.isEmpty))
    func `the decode service's archive carries the diagnostics`() throws {
        let url = try #require(Self.samples.first)
        let image = try ImageDecoder.decode(url)
        let restored = try DecodedImage(archive: image.archived())
        #expect(restored.info.diagnostics == image.info.diagnostics)
    }

    @Test func `a strip at the black level along an edge is found`() {
        let (width, height) = (240, 120)
        var samples = (0 ..< width * height).map { UInt16(3000 + ($0 * 7919) % 200) }
        for y in height - 9 ..< height {
            for x in 0 ..< width {
                samples[y * width + x] = UInt16(512 + (x % 3))
            }
        }
        let edges = RawMeasurement.darkEdges(samples, width: width, height: height, black: 512, white: 16383)
        #expect(edges == DarkEdges(bottom: 9))
    }

    @Test func `a dark frame has no strips`() {
        let samples = [UInt16](repeating: 514, count: 240 * 120)
        #expect(RawMeasurement.darkEdges(samples, width: 240, height: 120, black: 512, white: 16383) == DarkEdges())
    }

    @Test func `a file LibRaw refuses is identified from its EXIF`() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "refused.NEF")
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(
            data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue,
        ))
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil))
        let properties: [CFString: Any] = [
            kCGImagePropertyTIFFDictionary: [
                kCGImagePropertyTIFFMake: "NIKON CORPORATION",
                kCGImagePropertyTIFFModel: "NIKON Z 8",
            ],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifISOSpeedRatings: [400]],
        ]
        let image = try #require(context.makeImage())
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))

        let identity = try #require(ImageDecoder.identify(url))
        #expect(identity.refusal != nil)
        #expect(identity.model == "NIKON Z 8")
        #expect(identity.iso == 400)
        #expect(identity.format == "NEF")
    }

    @Test func `bitmaps aren't identified`() {
        #expect(ImageDecoder.identify(URL(fileURLWithPath: "/tmp/photo.jpg")) == nil)
    }

    // MARK: - In the decode service (DATA-17)

    /// Every sample, a Nikon HE NEF and a damaged raw, the last two in a folder of their own.
    static func parityFiles() throws -> (files: [URL], highEfficiency: URL, damaged: URL, cleanup: () -> Void) {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let highEfficiency = try Self.highEfficiencyNEF(in: folder)
        let damaged = folder.appending(path: "damaged.CR3")
        try Data(repeating: 7, count: 4096).write(to: damaged)
        return (samples + [highEfficiency, damaged], highEfficiency, damaged, {
            try? FileManager.default.removeItem(at: folder)
        })
    }

    /// DSC_0750.NEF with its raw image opening on JPEG XS's markers, as an HE NEF's does.
    static func highEfficiencyNEF(in folder: URL) throws -> URL {
        let source = try #require(samples.first { $0.lastPathComponent == "DSC_0750.NEF" })
        var data = try Data(contentsOf: source)
        let strip = data.withUnsafeBytes { bytes in
            TIFFReader(bytes: bytes).flatMap { reader in
                reader.imageFileDirectories().lazy.compactMap { entries -> Int? in
                    let tags = Dictionary(entries.map { ($0.tag, $0) }) { first, _ in first }
                    let value = { (tag: UInt16) in tags[tag].flatMap { reader.integers($0).first } }
                    guard value(254) ?? 0 == 0, value(259) == NikonHighEfficiency.nefCompression,
                          value(256) ?? 0 > 0
                    else { return nil }
                    return value(273)
                }.first
            }
        }
        let offset = try #require(strip)
        data.replaceSubrange(offset ..< offset + NikonHighEfficiency.markers.count, with: NikonHighEfficiency.markers)
        #expect(NikonHighEfficiency.isHighEfficiency(data))
        let url = folder.appending(path: "DSC_0750_HE.NEF")
        try data.write(to: url)
        return url
    }

    /// An image's colour space and its pixels drawn in sRGB, 8 bits a channel.
    static func drawn(_ image: CGImage?) -> (profile: Data?, width: Int, height: Int, pixels: [UInt8])? {
        guard let image, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = CGContext(
            data: &pixels, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
            space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue,
        )
        context?.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return (image.colorSpace?.copyICCData() as Data?, image.width, image.height, pixels)
    }

    /// An image drawn in Display P3, 8 bits a channel, as the app would convert it.
    static func inDisplayP3(_ image: CGImage) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.displayP3),
              let context = CGContext(
                  data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                  bytesPerRow: image.width * 4, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue,
              )
        else { return nil }
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context.makeImage()
    }

    @Test(.enabled(if: samples.count > 1))
    func `the decode service identifies each file as the app does`() throws {
        let (files, highEfficiency, damaged, cleanup) = try Self.parityFiles()
        defer { cleanup() }
        let local = files.map { ImageDecoder.identify($0) }
        #expect(local.allSatisfy { $0 != nil })
        #expect(try local[#require(files.firstIndex(of: highEfficiency))]?.decoder == NikonHighEfficiency.libRawDecoder)
        #expect(try local[#require(files.firstIndex(of: damaged))]?.refusal != nil)
        #expect(InProcessDecoder().rawIdentities(of: files) == local)

        let listener = FileInspectionTests.Listener()
        let service = DecodeServiceClient(endpoint: listener.listener.endpoint)
        let served = service.rawIdentities(of: files)
        for (url, (served, local)) in zip(files, zip(served, local)) {
            #expect(served == local, "\(url.lastPathComponent)")
        }
        #expect(served.count == files.count)
    }

    /// Include a calibrated RGB preview even when the installed cameras all use
    /// named spaces. The temporary copy preserves every NEF strip offset.
    static func calibratedPreview(in folder: URL) throws -> URL {
        let source = try #require(samples.first { $0.lastPathComponent == "DSC_0750.NEF" })
        var data = try Data(contentsOf: source)
        let (preview, _) = try #require(Thumbnails.smallestPreview(in: data, atLeast: 3000))
        let space = try #require(CGColorSpace(
            calibratedRGBWhitePoint: [0.9505, 1, 1.089], blackPoint: [0, 0, 0], gamma: [2.2, 2.2, 2.2],
            matrix: [0.4124, 0.2126, 0.0193, 0.3576, 0.7152, 0.1192, 0.1805, 0.0722, 0.9505],
        ))
        // Stay larger than this camera's other 1620 px preview, or LibRaw
        // will correctly put that one first when reading the modified file.
        let context = try #require(CGContext(
            data: nil, width: 2048, height: 1536, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue,
        ))
        context.setFillColor(red: 0.25, green: 0.7, blue: 0.4, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 1280, height: 1536))
        let bytes = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(bytes, "public.jpeg" as CFString, 1, nil))
        try CGImageDestinationAddImage(destination, #require(context.makeImage()), nil)
        try #require(CGImageDestinationFinalize(destination))
        try #require(bytes.length <= preview.length)
        data.replaceSubrange(preview.offset ..< (preview.offset + bytes.length), with: bytes as Data)
        let url = folder.appending(path: "calibrated.NEF")
        try data.write(to: url)
        return url
    }

    @Test(.enabled(if: samples.count > 1))
    func `the decode service's camera previews are the app's, pixel for pixel`() throws {
        let (samples, _, damaged, cleanup) = try Self.parityFiles()
        defer { cleanup() }
        let calibrated = try Self.calibratedPreview(in: damaged.deletingLastPathComponent())
        let files = samples + [calibrated]
        let size = 1024
        let local = files.map { Thumbnails.cameraPreview(of: $0, maxPixelSize: size) }
        #expect(local.compactMap(\.self).count >= files.count - 5)
        #expect(try local[#require(files.firstIndex(of: damaged))] == nil)

        let listener = FileInspectionTests.Listener()
        let service = DecodeServiceClient(endpoint: listener.listener.endpoint)
        let served = service.cameraPreviews(of: files, maxLongEdge: size)
        #expect(served.count == files.count)
        let preview = try #require(local[files.count - 1])
        #expect(preview.width == 1024 && preview.height == 768)
        #expect(preview.colorSpace?.name == nil, "Profile: \(String(describing: preview.colorSpace?.name))")
        for (url, (served, local)) in zip(files, zip(served, local)) {
            let unnamed = local.map { $0.colorSpace?.name == nil } ?? false
            let (theirs, ours) = (Self.drawn(served), Self.drawn(unnamed ? local.flatMap(Self.inDisplayP3) : local))
            #expect(theirs?.profile == ours?.profile, "\(url.lastPathComponent)")
            #expect(theirs?.width == ours?.width && theirs?.height == ours?.height, "\(url.lastPathComponent)")
            #expect(theirs?.pixels == ours?.pixels, "\(url.lastPathComponent)")
            #expect(served == nil || served?.colorSpace?.name != nil, "\(url.lastPathComponent)")
        }
    }
}

struct SonyTileDirectoryTests {
    @Test func `a missing Sony tile fails before fallback even when the first tile uses an unknown encoding`() throws {
        // Little-endian TIFF. Two adjacent tiles with their offsets and byte counts after the IFD.
        var file = Data([73, 73, 42, 0, 8, 0, 0, 0, 8, 0])
        func word(_ value: UInt32) {
            withUnsafeBytes(of: value.littleEndian) { file.append(contentsOf: $0) }
        }
        for (tag, value): (UInt32, UInt32) in [
            (256, 1024), (257, 512), (258, 14), (259, 7), (322, 512), (323, 512), (324, 110), (325, 118),
        ] {
            word(tag | (4 << 16))
            word(tag >= 324 ? 2 : 1)
            word(value)
        }
        word(0)
        word(126)
        word(126 + 65536)
        word(65536)
        word(65536)
        file.append(Data(count: 2 * 65536))
        #expect(try SonyTiles.unpack(file, width: 1024, height: 512) == nil)
        for end in [file.count - 1, 126, 117] {
            #expect(throws: EngineError.incompleteRaw) {
                try SonyTiles.unpack(file.prefix(end), width: 1024, height: 512)
            }
        }
    }
}
