import Foundation
import RedlampEngineAPI

/// The repeating color-filter layout of a sensor. Colors are 0 = red, 1 = green, 2 = blue.
public struct CFAPattern: Codable, Sendable, Hashable {
    public let width: Int
    public let height: Int
    public let colors: [UInt8]

    public init(width: Int, height: Int, colors: [UInt8]) {
        precondition(colors.count == width * height)
        self.width = width
        self.height = height
        self.colors = colors
    }

    /// Decoding skips `init`'s check: a pattern read from elsewhere is checked with this.
    var isValid: Bool {
        // The GPU has only Bayer and X-Trans kernels. LibRaw's second green (3)
        // must already be folded into green before indexing the three RGB channels.
        guard width == height, width == 2 || width == 6, colors.count == width * height,
              colors.allSatisfy({ $0 < 3 }), colors.contains(0), colors.contains(1), colors.contains(2)
        else { return false }
        return width == 6 || (colors[0] == 1 && colors[3] == 1) || (colors[1] == 1 && colors[2] == 1)
    }

    public func color(x: Int, y: Int) -> UInt8 {
        colors[(y % height) * width + (x % width)]
    }

    public var description: String {
        if width == 6 {
            return "X-Trans"
        }
        let letters = colors.map { ["R", "G", "B"][Int($0)] }.joined()
        return String(localized: "Bayer \(String(describing: letters))")
    }
}

/// Sensor data ready for upload to the GPU, plus the calibration needed to develop it.
public struct DecodedImage: Sendable {
    public enum Layout: Codable, Sendable {
        /// One `UInt16` sample per pixel behind a color filter array.
        case mosaic(CFAPattern)
        /// Three `UInt16` samples per pixel (linear DNG, e.g. ProRAW).
        case linearRGB
        /// Four float16 samples per pixel (RGBA), linear sRGB. Bitmap files.
        case linearSRGBHalf
        /// Four float16 samples per pixel (RGBA): camera RGB already demosaiced and multiplied by
        /// the as-shot white balance over its smallest channel, as a session holds it. Focus
        /// stacks; the pattern is the sensor's the frames were demosaiced from (`nil`: linear).
        case balancedCameraHalf(CFAPattern?)
    }

    public let width: Int
    public let height: Int
    public let layout: Layout
    /// Active pixels in sensor order, margins removed, before applying orientation.
    /// Samples are tightly packed, without clipping below black or above sensor white.
    /// Half layouts hold Float16 bit patterns in the colour space specified by the layout.
    public var samples: [UInt16] {
        guard let bitmapReply else { return storedSamples }
        return Self.copySamples(bitmapReply)
    }

    private let storedSamples: [UInt16]
    /// A validated bitmap or aligned sensor body can go straight to Metal. Keep the Data alive for
    /// the upload and only materialise an array for callers that need one.
    var bitmapReply: Data?

    /// Avoid materialising a second sensor plane when analysing an XPC reply.
    func withSamples<T>(_ body: (UnsafeBufferPointer<UInt16>) throws -> T) rethrows -> T {
        try withSampleBytes { bytes in
            if Int(bitPattern: bytes.baseAddress) % MemoryLayout<UInt16>.alignment != 0 {
                return try samples.withUnsafeBufferPointer(body)
            }
            return try body(bytes.bindMemory(to: UInt16.self))
        }
    }

    static func copySamples(_ bytes: Data) -> [UInt16] {
        [UInt16](unsafeUninitializedCapacity: bytes.count / 2) { buffer, count in
            bytes.withUnsafeBytes { UnsafeMutableRawBufferPointer(buffer).copyMemory(from: $0) }
            count = buffer.count
        }
    }

    public func withSampleBytes<Result>(_ body: (UnsafeRawBufferPointer) throws -> Result) rethrows -> Result {
        if let bitmapReply {
            return try bitmapReply.withUnsafeBytes(body)
        }
        return try storedSamples.withUnsafeBytes(body)
    }

    /// Black level per CFA position (or per channel for linear RGB).
    public let blackLevels: [Float]
    public var whiteLevel: Float
    /// Camera white-balance multipliers as shot, green = 1.
    public let asShotMultipliers: SIMD3<Double>
    /// Row-major camera RGB → linear sRGB (D65), for white-balanced camera data.
    public var cameraToSRGB: [Double]
    /// Row-major XYZ → camera RGB, when the camera is calibrated.
    public var xyzToCamera: [Double]?
    /// LibRaw orientation code: 0, 3 (180°), 5 (90° CCW) or 6 (90° CW).
    public let orientation: Int
    /// DNG BaselineExposure, in stops.
    public let baselineExposure: Double
    public let info: ImageInfo
    /// The file's own noise calibration (DNG NoiseProfile), when it has one.
    public var noiseProfile: NoiseModel?
    /// The file's gain maps (DNG OpcodeList2), usually lens shading, applied before demosaicing.
    public var gainMaps: [GainMap] = []
    /// The file's DNG colour calibrations, interpolated by white balance when rendering.
    public var dngColor: DNGColorCalibration?
    /// The DNG's embedded camera profile tables and tone curve, when it has any.
    public var dngProfile: DNGProfile?
    /// The lens correction the file carries (DNG opcodes, Sony's tags), EXIF-oriented.
    public var lensCorrection: LensCorrection?
    public var stackLensApplied = false
    /// Row and column offsets from the optical-black margins, when they show banding.
    public var banding: BandingCorrection?
    /// Linear samples the camera has already multiplied by the as-shot white balance, as LibRaw
    /// says of Sony's YCbCr ARWs and Nikon's small raws (`as_shot_wb_applied`).
    public var balancedInCamera = false
    /// The first raw revision that develops with the camera's colour matrix: the first, but for a
    /// camera LibRaw had none for until Redlamp's fork gave it one (`RawDecoder.laterColorMatrices`).
    /// Earlier revisions take the photo as LibRaw opened it then: its `rgb_cam` the identity, so
    /// camera RGB is taken for linear sRGB, and no `cam_xyz`, so no colour model.
    public var colorMatrixRevision = RawRevision.first
    /// The first raw revision that normalises the samples at `whiteLevel`: the first, but for a Canon
    /// small raw of a body whose small raws' white level was measured (`RawDecoder.smallRawWhiteLevels`).
    public var whiteLevelRevision = RawRevision.first
    /// The white level revisions before `whiteLevelRevision` normalise at: LibRaw's.
    public var earlierWhiteLevel: Float?

    public init(
        width: Int,
        height: Int,
        layout: Layout,
        samples: [UInt16],
        blackLevels: [Float],
        whiteLevel: Float,
        asShotMultipliers: SIMD3<Double>,
        cameraToSRGB: [Double],
        xyzToCamera: [Double]?,
        orientation: Int,
        baselineExposure: Double,
        info: ImageInfo,
    ) {
        self.width = width
        self.height = height
        self.layout = layout
        storedSamples = samples
        self.blackLevels = blackLevels
        self.whiteLevel = whiteLevel
        self.asShotMultipliers = asShotMultipliers
        self.cameraToSRGB = cameraToSRGB
        self.xyzToCamera = xyzToCamera
        self.orientation = orientation
        self.baselineExposure = baselineExposure
        self.info = info
    }

    /// Sensor noise in normalised units, before white balance: the file's own profile, else its
    /// camera's calibrated one at its ISO, else measured from the image (DN-01).
    public var noise: NoiseModel {
        noise(profiles: .bundled)
    }

    /// A raw far cleaner than its camera's profile says has had noise reduction in the camera (or
    /// the profile isn't this camera's): the measurement wins. Measurements read too noisy when
    /// anything (texture, compression) adds variance, never too clean.
    public func noise(profiles: NoiseProfileCatalog) -> NoiseModel {
        if let noiseProfile {
            return noiseProfile
        }
        let measured = NoiseEstimator.estimate(self).map {
            balancedInCamera ? $0.scaled(by: SIMD3<Float>(1 / asShotMultipliers)) : $0
        }
        if let profiled = profiles.model(for: info) {
            if let measured, measured.a.y < profiled.a.y * 0.4 {
                return measured
            }
            return profiled
        }
        return measured ?? .quantization
    }

    public var isRaw: Bool {
        if case .linearSRGBHalf = layout {
            return false
        }
        return true
    }

    /// Size after orientation.
    public var orientedSize: PixelSize {
        orientation == 5 || orientation == 6
            ? PixelSize(width: height, height: width)
            : PixelSize(width: width, height: height)
    }
}

public enum ImageDecoder {
    /// Decodes a raw or bitmap file.
    public static func decode(_ url: URL) throws -> DecodedImage {
        if SupportedFormats.isRaw(url) {
            return try RawDecoder.decode(url)
        }
        return try BitmapDecoder.decode(url)
    }

    /// Decodes a file from its bytes, `url` naming it (for its type and the photo's info): how
    /// the decode service works, since it has no access to the file system.
    public static func decode(_ data: Data, url: URL) throws -> DecodedImage {
        if SupportedFormats.isRaw(url) {
            return try RawDecoder.decode(data, url: url)
        }
        return try BitmapDecoder.decode(data, url: url)
    }
}

public extension DecodedImage {
    /// Maps oriented, normalised coordinates to source coordinates (mirrors `orient` in Develop.metal).
    static func sourceCoordinate(_ point: SIMD2<Double>, orientation: Int) -> SIMD2<Double> {
        switch orientation {
        case 3: SIMD2(1 - point.x, 1 - point.y)
        case 5: SIMD2(1 - point.y, point.x)
        case 6: SIMD2(point.y, 1 - point.x)
        default: point
        }
    }
}
