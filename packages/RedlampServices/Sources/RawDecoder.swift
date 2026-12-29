import Foundation
import LibRaw
import RedlampEngineAPI
import Synchronization

/// Decodes camera raw files through LibRaw.
///
/// Only LibRaw's unpacking is used: black levels, white balance, demosaicing and color
/// are all done by Redlamp's own GPU pipeline.
enum RawDecoder {
    /// A view into LibRaw's unpacked sensor rows. It is consumed before libraw_close.
    private struct Mosaic: RandomAccessCollection {
        let first: UnsafePointer<UInt16>
        let width: Int
        let height: Int
        let pitch: Int
        var startIndex: Int {
            0
        }

        var endIndex: Int {
            width * height
        }

        subscript(index: Int) -> UInt16 {
            first[(index / width) * pitch + index % width]
        }

        /// A single increment chain can dominate decode on low-contrast
        /// sensors. Count disjoint row groups in private histograms, then
        /// merge every bin. The same active pixels feed white-level detection.
        func countLevels(into histogram: inout [UInt32]) {
            let groups = Swift.min(12, Swift.max(1, count / 2_000_000))
            let bins = 1 << 16
            let width = width, height = height, pitch = pitch
            nonisolated(unsafe) let input = first
            var partials = [UInt32](repeating: 0, count: groups * bins)
            partials.withUnsafeMutableBufferPointer { partial in
                nonisolated(unsafe) let base = partial.baseAddress!
                DispatchQueue.concurrentPerform(iterations: groups) { group in
                    let counts = base + group * bins
                    for y in (group * height / groups) ..< ((group + 1) * height / groups) {
                        let row = input + y * pitch
                        for x in 0 ..< width {
                            counts[Int(row[x])] &+= 1
                        }
                    }
                }
                histogram.withUnsafeMutableBufferPointer { counts in
                    for group in 0 ..< groups {
                        let source = base + group * bins
                        for bin in 0 ..< bins {
                            counts[bin] &+= source[bin]
                        }
                    }
                }
            }
        }

        func write(to bytes: UnsafeMutableRawBufferPointer) {
            // Fault in the large XPC reply on several cores. Each group owns
            // whole rows, including when LibRaw's pitch exceeds the active width.
            let groups = Swift.min(8, Swift.max(1, bytes.count / (16 << 20)))
            let width = width, height = height, pitch = pitch
            nonisolated(unsafe) let input = first
            nonisolated(unsafe) let output = bytes.baseAddress!
            DispatchQueue.concurrentPerform(iterations: groups) { group in
                for row in (group * height / groups) ..< ((group + 1) * height / groups) {
                    (output + row * width * 2).copyMemory(from: input + row * pitch, byteCount: width * 2)
                }
            }
        }
    }

    static func decode(_ url: URL) throws -> DecodedImage {
        try decode(url: url, data: nil, direct: false, open: { raw in
            url.withUnsafeFileSystemRepresentation { libraw_open_file(raw, $0) }
        }) { image, _ in image }
    }

    static func decode(_ data: Data, url: URL) throws -> DecodedImage {
        try data.withUnsafeBytes { bytes in
            try decode(url: url, data: data, direct: false, open: { raw in
                libraw_open_buffer(raw, bytes.baseAddress, bytes.count)
            }) { image, _ in image }
        }
    }

    /// Copy ordinary Bayer and X-Trans rows straight to the XPC reply. Phase One
    /// corrections, linear RGB and JPEG XL still use their processed samples.
    static func archive(_ data: Data, url: URL) throws -> Data {
        try data.withUnsafeBytes { bytes in
            try decode(url: url, data: data, direct: true, open: { raw in
                libraw_open_buffer(raw, bytes.baseAddress, bytes.count)
            }) { image, rows in
                guard let rows else { return try image.archived() }
                return try image.archive(sampleCount: rows.count, fill: rows.write)
            }
        }
    }

    private static func decode<Result>(
        url: URL, data: Data?, direct: Bool,
        open: (UnsafeMutablePointer<libraw_data_t>) -> Int32,
        finish: (DecodedImage, Mosaic?) throws -> Result,
    ) throws -> Result {
        var rows: Mosaic?
        guard let raw = libraw_init(0) else { throw EngineError.decodeFailed("LibRaw failed to initialise") }
        defer { libraw_close(raw) }

        try check(open(raw), url: url)
        // LibRaw still owns identification, geometry and colour metadata. Its serial
        // lossless decoder handles every layout outside this narrow tiled subset.
        let sony = try SonyTiles.unpack(raw, url: url, data: data)
        defer { sony?.deallocate() }
        let jpegXL = try sony == nil ? unpack(raw, url: url, data: data) : nil

        let sizes = raw.pointee.sizes
        let width = Int(sizes.width)
        let height = Int(sizes.height)
        let top = Int(sizes.top_margin)
        let left = Int(sizes.left_margin)
        let pitch = sony == nil ? Int(sizes.raw_pitch) : Int(sizes.raw_width) * 2
        guard width > 0, height > 0 else { throw EngineError.decodeFailed("empty image") }

        let filters = raw.pointee.idata.filters
        let colors = Int(raw.pointee.idata.colors)
        let black = Float(raw.pointee.color.black)
        let nominalWhite = Float(raw.pointee.color.maximum)
        var whiteLevel = nominalWhite

        let layout: DecodedImage.Layout
        let samples: [UInt16]
        let blackLevels: [Float]
        var banding: BandingCorrection?
        var mosaic: MosaicMeasures?

        if let jpegXL {
            layout = .linearRGB
            samples = try cropped(jpegXL, to: sizes)
            blackLevels = (0 ..< 3).map { black + Float(rl_cblack(raw, Int32($0))) }
        } else if let rawImage = sony ?? raw.pointee.rawdata.raw_image, filters != 0 {
            let pattern = try cfaPattern(raw, filters: filters)
            guard pattern.isValid else { throw EngineError.decodeFailed("unsupported color filter layout") }
            layout = .mosaic(pattern)
            var histogram = [UInt32](repeating: 0, count: 65536)
            // LibRaw applies a Phase One back's black levels and calibration only in raw2image: its
            // unpacked data and margins still hold the black it reports as subtracted.
            let phaseOne = raw.pointee.color.phase_one_data.format != 0
            if direct, !phaseOne {
                let stride = pitch / MemoryLayout<UInt16>.size
                guard left + width <= stride, top + height <= Int(sizes.raw_height) else {
                    throw EngineError.decodeFailed("invalid sensor dimensions")
                }
                let first = UnsafePointer(rawImage + top * stride + left)
                let plane = Mosaic(first: first, width: width, height: height, pitch: stride)
                rows = plane
                samples = []
                plane.countLevels(into: &histogram)
            } else {
                samples = try phaseOne
                    ? correctedPhaseOneMosaic(raw, filters: filters, url: url, histogram: &histogram)
                    : copyMosaic(
                        rawImage, width: width, height: height, top: top, left: left,
                        pitchBytes: pitch, histogram: &histogram,
                    )
            }
            whiteLevel = histogram.withUnsafeBufferPointer {
                WhiteLevel.measured(histogram: $0, nominal: whiteLevel, total: width * height)
            }
            blackLevels = CanonOpticalBlack.checked(
                raw, stated: blackPattern(raw, filters: filters, pattern: pattern, base: black),
                pattern: pattern, white: whiteLevel,
            )
            let patternBlack = { [blackLevels] (x: Int, y: Int) -> Float in
                let column = (x % pattern.width + pattern.width) % pattern.width
                let row = (y % pattern.height + pattern.height) % pattern.height
                return blackLevels[row * pattern.width + column]
            }
            banding = phaseOne ? nil : OpticalBlack.measure(
                raw: rawImage, pitch: pitch / MemoryLayout<UInt16>.size, top: top, left: left,
                width: width, height: height, white: whiteLevel, black: patternBlack,
            )
            let margin = phaseOne ? nil : OpticalBlack.marginLevel(
                raw: rawImage, pitch: pitch / MemoryLayout<UInt16>.size, top: top, left: left,
                width: width, height: height, white: whiteLevel, black: patternBlack,
            )
            func measure<Plane: RandomAccessCollection<UInt16>>(_ plane: Plane) -> MosaicMeasures
                where Plane.Index == Int {
                MosaicMeasures(
                    samples: plane,
                    histogram: histogram,
                    width: width,
                    height: height,
                    blackLevels: blackLevels,
                    white: whiteLevel,
                    margin: margin,
                )
            }
            if let rows {
                mosaic = measure(rows)
            } else {
                mosaic = measure(samples)
            }
        } else if colors >= 3, let pixels = raw.pointee.rawdata.color3_image {
            layout = .linearRGB
            samples = copyRGB(
                UnsafeRawPointer(pixels), channels: 3, width: width, height: height,
                top: top, left: left, pitchBytes: pitch,
            )
            blackLevels = (0 ..< 3).map { black + Float(rl_cblack(raw, Int32($0))) }
        } else if colors >= 3, let pixels = raw.pointee.rawdata.color4_image {
            layout = .linearRGB
            samples = copyRGB(
                UnsafeRawPointer(pixels), channels: 4, width: width, height: height,
                top: top, left: left, pitchBytes: pitch,
            )
            blackLevels = (0 ..< 3).map { black + Float(rl_cblack(raw, Int32($0))) }
        } else {
            throw EngineError.unsupportedFile(url.lastPathComponent)
        }
        let smallRawWhite = smallRawWhiteLevel(
            make: string(rl_make(raw)), model: string(rl_model(raw)), decoder: decoderName(raw),
        )
        if let smallRawWhite {
            whiteLevel = smallRawWhite.level
        }

        var asShot = SIMD3<Double>((0 ..< 3).map { Double(rl_cam_mul(raw, Int32($0))) })
        if asShot.x <= 0 || asShot.y <= 0 || asShot.z <= 0 {
            asShot = SIMD3((0 ..< 3).map { Double(rl_pre_mul(raw, Int32($0))) })
        }
        if asShot.y > 0, (asShot / asShot.y * 0).sum() == 0 {
            asShot /= asShot.y
        } else {
            asShot = SIMD3(1, 1, 1)
        }

        let rgbCam = (0 ..< 3).flatMap { row in
            (0 ..< 3).map { col in Double(rl_rgb_cam(raw, Int32(row), Int32(col))) }
        }
        let cameraToSRGB = rgbCam.allSatisfy(\.isFinite) ? rgbCam : DNGColorCalibration.identity
        var xyzToCamera = (0 ..< 3).flatMap { row in
            (0 ..< 3).map { col in Double(rl_cam_xyz(raw, Int32(row), Int32(col))) }
        }
        if !xyzToCamera.contains(where: { $0 != 0 }) {
            xyzToCamera = dngColorMatrix(raw) ?? xyzToCamera
        }

        let other = raw.pointee.other
        let orientation = Int(sizes.flip)
        let orientedSize = orientation == 5 || orientation == 6
            ? PixelSize(width: height, height: width)
            : PixelSize(width: width, height: height)
        var info = ImageInfo(
            url: url,
            pixelSize: orientedSize,
            isRaw: true,
            sensorDescription: sensorDescription(layout, raw: raw),
            make: string(rl_make(raw)),
            model: string(rl_model(raw)),
            lens: string(rl_lens(raw)),
            iso: other.iso_speed > 0 ? Double(other.iso_speed) : nil,
            exposureTime: other.shutter > 0 ? Double(other.shutter) : nil,
            aperture: other.aperture > 0 ? Double(other.aperture) : nil,
            focalLength: other.focal_len > 0 ? Double(other.focal_len) : nil,
            captureDate: other.timestamp > 0 ? Date(timeIntervalSince1970: TimeInterval(other.timestamp)) : nil,
        )
        let file = data ?? (try? Data(contentsOf: url, options: .alwaysMapped))
        info.cropFactor = CropFactor.of(raw) { file.flatMap { CropFactor.focalPlane($0, url: url) } }
        lensIdentity(raw, into: &info)
        info.exposureShift = fujifilmDynamicRangeStops(raw)
        info.diagnostics = diagnostics(
            raw, url: url, blackLevels: blackLevels, nominalWhite: nominalWhite, white: whiteLevel,
            xyzToCamera: xyzToCamera, mosaic: mosaic,
        )

        var decoded = DecodedImage(
            width: width,
            height: height,
            layout: layout,
            samples: samples,
            blackLevels: blackLevels,
            whiteLevel: whiteLevel,
            asShotMultipliers: asShot,
            cameraToSRGB: cameraToSRGB,
            xyzToCamera: xyzToCamera.contains { $0 != 0 } && xyzToCamera.allSatisfy(\.isFinite) ? xyzToCamera : nil,
            orientation: [0, 3, 5, 6].contains(orientation) ? orientation : 0,
            baselineExposure: plausibleBaselineExposure(rl_baseline_exposure(raw)),
            info: info,
        )
        if let data = file {
            decoded.noiseProfile = DNGNoiseProfile.read(data, url: url)
            decoded.gainMaps = DNGGainMaps.read(data, url: url)
            decoded.dngColor = DNGColorCalibration.read(data, url: url)
            decoded.dngProfile = DNGProfile.read(data, url: url)
            decoded.lensCorrection = LensCorrectionReader.read(
                data, url: url, orientation: decoded.orientation,
                frame: .init(width: width, height: height, left: left, top: top),
            )
        }
        decoded.banding = banding
        decoded.colorMatrixRevision = colorMatrixRevision(raw)
        if let smallRawWhite {
            decoded.whiteLevelRevision = smallRawWhite.revision
            decoded.earlierWhiteLevel = nominalWhite
        }
        if case .linearRGB = layout, asShot.min() > 0 {
            decoded.balancedInCamera = raw.pointee.color.as_shot_wb_applied & Int32(LIBRAW_ASWB_APPLIED.rawValue) != 0
        }
        return try finish(decoded, rows)
    }

    // MARK: - Helpers

    /// Unpacks the sensor data into LibRaw, or returns the JPEG XL raw image LibRaw can't read.
    /// A failed unpack clears everything LibRaw read, so JPEG XL is caught before unpacking, and
    /// Nikon's High Efficiency data before LibRaw decodes it into noise.
    private static func unpack(
        _ raw: UnsafeMutablePointer<libraw_data_t>,
        url: URL,
        data: Data?,
    ) throws -> DNGJPEGXL.Image? {
        let rawSize = PixelSize(width: Int(raw.pointee.sizes.raw_width), height: Int(raw.pointee.sizes.raw_height))
        if raw.pointee.idata.dng_version != 0,
           let image = try data.map({ try DNGJPEGXL.decode($0, rawSize: rawSize) })
           ?? DNGJPEGXL.decode(url, rawSize: rawSize) {
            return image
        }
        if NikonHighEfficiency.libRawCantDecode(raw, data: data, url: url) {
            throw NikonHighEfficiency.refusal
        }
        try check(libraw_unpack(raw), url: url)
        return nil
    }

    /// The JPEG XL image cropped to the ActiveArea LibRaw read.
    private static func cropped(_ image: DNGJPEGXL.Image, to sizes: libraw_image_sizes_t) throws -> [UInt16] {
        guard image.width == Int(sizes.raw_width), image.height == Int(sizes.raw_height) else {
            throw EngineError.decodeFailed("the JPEG XL image size doesn't match the DNG's")
        }
        return image.samples.withUnsafeBytes { stored in
            copyRGB(
                stored.baseAddress!, channels: 3, width: Int(sizes.width), height: Int(sizes.height),
                top: Int(sizes.top_margin), left: Int(sizes.left_margin),
                pitchBytes: image.width * 3 * MemoryLayout<UInt16>.size,
            )
        }
    }

    /// A DNG's own ColorMatrix, preferring the D65 calibration (EXIF LightSource 21), scaled by
    /// the AnalogBalance gains already applied to the stored values (XYZ → camera = AB · CM).
    /// LibRaw leaves `cam_xyz` empty for some DNGs, notably linear (ProRAW) files.
    private static func dngColorMatrix(_ raw: UnsafeMutablePointer<libraw_data_t>) -> [Double]? {
        let d65: Int32 = 21
        let order: [Int32] = rl_dng_illuminant(raw, 0) == d65 ? [0, 1] : [1, 0]
        let balance = raw.pointee.color.dng_levels.analogbalance
        let gains = [balance.0, balance.1, balance.2].map { $0 > 0 ? Double($0) : 1 }
        for index in order {
            let matrix = (0 ..< 3).flatMap { row in
                (0 ..< 3).map { col in gains[row] * Double(rl_dng_colormatrix(raw, index, Int32(row), Int32(col))) }
            }
            if matrix.contains(where: { $0 != 0 }) {
                return matrix
            }
        }
        return nil
    }

    /// The stops a Fujifilm camera underexposed a RAF by for its D-Range, which its JPEG brightens
    /// back: one at DR200, two at DR400. From the maker note's D-Range, manual or automatic; where
    /// it has neither (D-Range Priority), from the raw exposure bias, whole stops below the −0.72
    /// X-Trans bodies record at DR100. Nil for a DNG, whose BaselineExposure already carries it.
    static func fujifilmDynamicRangeStops(_ raw: UnsafePointer<libraw_data_t>) -> Double? {
        guard raw.pointee.idata.dng_version == 0 else { return nil }
        // LibRaw leaves 0xffff in a field the maker note lacks, and far below -10 in the bias.
        let fuji = raw.pointee.makernotes.fuji
        let manual = fuji.DynamicRangeSetting == 1 ? fuji.DevelopmentDynamicRange : 0
        if let percent = [manual, fuji.AutoDynamicRange].first(where: { (100 ... 1600).contains($0) }) {
            return log2(Double(percent) / 100)
        }
        let bias = Double(fuji.ExpoMidPointShift)
        guard bias.isFinite, abs(bias) <= 10 else { return nil }
        return max(0, (-0.72 - bias).rounded())
    }

    /// Cameras LibRaw had no colour matrix for until Redlamp's fork gave them one (CAM-21), by LibRaw's
    /// make and model, with the raw revision that first develops with it.
    static let laterColorMatrices: [String: RawRevision] = ["Fujifilm X-E5": .fifth]

    /// The raw revision that first develops with the camera's colour matrix (`laterColorMatrices`);
    /// the first for a DNG, which carries its own.
    static func colorMatrixRevision(_ raw: UnsafePointer<libraw_data_t>) -> RawRevision {
        guard raw.pointee.idata.dng_version == 0, let make = string(rl_make(raw)), let model = string(rl_model(raw))
        else { return .first }
        return laterColorMatrices["\(make) \(model)"] ?? .first
    }

    /// Where the data of Canon's small raws (sRAW and mRAW CR2s, `canon_sraw_load_raw`, which LibRaw
    /// states clip at 16383) clips, by LibRaw's make and model, with the raw revision that first
    /// normalises at it (CAM-33). Measured on CC0 samples from raw.pixls.us, a body's small raws and
    /// full raw of one scene at the same ISO, shutter and aperture: the ratio of the small raw's mean
    /// green over the frame to the full raw's, black subtracted, times the full raw's white level
    /// less its black as Redlamp decodes it, which is where the full raw clips in the small raw's
    /// units; for a body with an sRAW and an mRAW shot so, the mean of the two. A body not listed
    /// keeps LibRaw's.
    static let smallRawWhiteLevels: [String: (level: Float, revision: RawRevision)] = [
        "Canon EOS 40D": (17421, .sixth),
        "Canon EOS 50D": (13960, .sixth),
        "Canon EOS 5D Mark II": (16619, .sixth),
        "Canon EOS 5D Mark III": (15622, .sixth),
        "Canon EOS 5D Mark IV": (19147, .sixth),
        "Canon EOS 5DS": (15313, .sixth),
        "Canon EOS 5DS R": (14523, .sixth),
        "Canon EOS 60D": (12801, .sixth),
        "Canon EOS 6D": (15210, .sixth),
        "Canon EOS 6D Mark II": (16209, .sixth),
        "Canon EOS 70D": (12007, .sixth),
        "Canon EOS 7D": (11785, .sixth),
        "Canon EOS 7D Mark II": (12842, .sixth),
        "Canon EOS-1D Mark IV": (15200, .sixth),
        "Canon EOS-1D X Mark II": (15819, .sixth),
    ]

    /// The white level a Canon small raw's data clips at and the raw revision that first normalises
    /// at it (`smallRawWhiteLevels`); nil for every other decode.
    static func smallRawWhiteLevel(
        make: String?, model: String?, decoder: String?,
    ) -> (level: Float, revision: RawRevision)? {
        guard decoder == "canon_sraw_load_raw", let make, let model else { return nil }
        return smallRawWhiteLevels["\(make) \(model)"]
    }

    /// LibRaw's name for the decoder that unpacks the file, without its parentheses.
    static func decoderName(_ raw: UnsafeMutablePointer<libraw_data_t>) -> String? {
        var info = libraw_decoder_info_t()
        guard libraw_get_decoder_info(raw, &info) == 0, let name = info.decoder_name else { return nil }
        return String(cString: name).replacingOccurrences(of: "()", with: "")
    }

    /// LibRaw reports a large negative sentinel when a file has no DNG BaselineExposure.
    private static func plausibleBaselineExposure(_ value: Float) -> Double {
        value.isFinite && abs(value) <= 10 ? Double(value) : 0
    }

    private static func check(_ status: Int32, url: URL) throws {
        guard status == 0 else {
            let reason = String(cString: libraw_strerror(status))
            if status == -2 {
                throw EngineError.unsupportedFile(url.lastPathComponent)
            }
            throw EngineError.decodeFailed(reason)
        }
    }

    static func string(_ pointer: UnsafePointer<CChar>?) -> String? {
        guard let pointer else { return nil }
        let value = String(cString: pointer).trimmingCharacters(in: .whitespaces)
        return value.isEmpty ? nil : value
    }

    /// What lens profiles match a raw by beside its make, model and lens (LNS-14): LibRaw's
    /// canonical name for the camera, Nikon's number for the lens, and the lens's focal lengths.
    private static func lensIdentity(_ raw: UnsafeMutablePointer<libraw_data_t>, into info: inout ImageInfo) {
        info.canonicalMake = text(raw.pointee.idata.normalized_make)
        info.canonicalModel = text(raw.pointee.idata.normalized_model)
        let lens = raw.pointee.lens
        if info.make?.lowercased() == "nikon", lens.nikon.LensIDNumber > 0 {
            info.lensID = Int(lens.nikon.LensIDNumber)
        }
        let (shortest, longest) = (Double(lens.makernotes.MinFocal), Double(lens.makernotes.MaxFocal))
        if shortest > 0, longest >= shortest {
            info.lensFocalRange = shortest ... longest
        }
    }

    /// LibRaw's `FC(row, col)` for 2x2 Bayer patterns, with G2 folded into green.
    private static func bayerColor(_ filters: UInt32, row: Int, col: Int) -> Int {
        let shift = UInt32((((row << 1) & 14) | (col & 1)) << 1)
        return Int((filters >> shift) & 3)
    }

    static func cfaPattern(_ raw: UnsafeMutablePointer<libraw_data_t>, filters: UInt32) throws -> CFAPattern {
        if filters == 9 {
            let colors = (0 ..< 36).map { UInt8(clamping: rl_xtrans(raw, Int32($0 / 6), Int32($0 % 6))) }
            return CFAPattern(width: 6, height: 6, colors: colors)
        }
        guard filters > 1000 else { throw EngineError.decodeFailed("unsupported color filter layout") }
        let colors = (0 ..< 4).map { index -> UInt8 in
            let color = bayerColor(filters, row: index / 2, col: index % 2)
            return UInt8(color == 3 ? 1 : color)
        }
        return CFAPattern(width: 2, height: 2, colors: colors)
    }

    /// Black level for each position of the CFA pattern: the global black, the per-channel
    /// offset and LibRaw's spatial black pattern.
    private static func blackPattern(
        _ raw: UnsafeMutablePointer<libraw_data_t>,
        filters: UInt32,
        pattern: CFAPattern,
        base: Float,
    ) -> [Float] {
        let patternRows = Int(rl_cblack(raw, 4))
        let patternCols = Int(rl_cblack(raw, 5))
        return (0 ..< pattern.width * pattern.height).map { index in
            let row = index / pattern.width
            let col = index % pattern.width
            let channel = filters == 9 ? Int(pattern.colors[index]) : bayerColor(filters, row: row, col: col)
            var level = base + Float(rl_cblack(raw, Int32(channel)))
            if patternRows > 0, patternCols > 0 {
                let offset = 6 + (row % patternRows) * patternCols + (col % patternCols)
                level += Float(rl_cblack(raw, Int32(offset)))
            }
            return level
        }
    }

    private static func copyMosaic(
        _ source: UnsafeMutablePointer<UInt16>,
        width: Int,
        height: Int,
        top: Int,
        left: Int,
        pitchBytes: Int,
        histogram: inout [UInt32],
    ) -> [UInt16] {
        let stride = pitchBytes / MemoryLayout<UInt16>.size
        return histogram.withUnsafeMutableBufferPointer { counts in
            [UInt16](unsafeUninitializedCapacity: width * height) { buffer, count in
                for y in 0 ..< height {
                    let row = source + (y + top) * stride + left
                    let destination = buffer.baseAddress! + y * width
                    destination.update(from: row, count: width)
                    for x in 0 ..< width {
                        counts[Int(row[x])] &+= 1
                    }
                }
                count = width * height
            }
        }
    }

    /// A Phase One mosaic from LibRaw's `raw2image`, which subtracts the back's black levels
    /// (global, per row and per column) and applies its flat-field and sensor-half corrections.
    private static func correctedPhaseOneMosaic(
        _ raw: UnsafeMutablePointer<libraw_data_t>,
        filters: UInt32,
        url: URL,
        histogram: inout [UInt32],
    ) throws -> [UInt16] {
        try check(libraw_raw2image(raw), url: url)
        defer { libraw_free_image(raw) }
        guard let image = raw.pointee.image else { throw EngineError.decodeFailed("LibRaw returned no image") }
        let sizes = raw.pointee.sizes
        let width = Int(sizes.width)
        let height = Int(sizes.height)
        let stride = Int(sizes.iwidth)
        guard stride == width, Int(sizes.iheight) == height else {
            throw EngineError.decodeFailed("LibRaw shrank the Phase One image")
        }
        // LibRaw's `filters` repeats every 8 rows and 2 columns; each photosite's value sits in
        // its own colour's channel of the 4-channel image.
        let channels = (0 ..< 16).map { bayerColor(filters, row: $0 >> 1, col: $0 & 1) }
        let values = UnsafeRawPointer(image).assumingMemoryBound(to: UInt16.self)
        return histogram.withUnsafeMutableBufferPointer { counts in
            [UInt16](unsafeUninitializedCapacity: width * height) { buffer, count in
                for y in 0 ..< height {
                    let row = values + y * stride * 4
                    let destination = buffer.baseAddress! + y * width
                    let phase = (y & 7) << 1
                    for x in 0 ..< width {
                        let value = row[x * 4 + channels[phase | (x & 1)]]
                        destination[x] = value
                        counts[Int(value)] &+= 1
                    }
                }
                count = width * height
            }
        }
    }

    private static func copyRGB(
        _ source: UnsafeRawPointer,
        channels: Int,
        width: Int,
        height: Int,
        top: Int,
        left: Int,
        pitchBytes: Int,
    ) -> [UInt16] {
        [UInt16](unsafeUninitializedCapacity: width * height * 3) { buffer, count in
            for y in 0 ..< height {
                let row = (source + (y + top) * pitchBytes).assumingMemoryBound(to: UInt16.self)
                for x in 0 ..< width {
                    let from = row + (x + left) * channels
                    let to = buffer.baseAddress! + (y * width + x) * 3
                    to[0] = from[0]
                    to[1] = from[1]
                    to[2] = from[2]
                }
            }
            count = width * height * 3
        }
    }

    private static func sensorDescription(_ layout: DecodedImage.Layout, raw: UnsafeMutablePointer<libraw_data_t>)
        -> String {
        switch layout {
        case let .mosaic(pattern): pattern.description
        case .linearRGB:
            linearDescription(isDNG: raw.pointee.idata.dng_version != 0, decoder: decoderName(raw))
        case .linearSRGBHalf: "Bitmap"
        case .balancedCameraHalf: "Focus stack"
        }
    }

    /// LibRaw's decoders for the reduced sizes cameras record as YCbCr: Canon's sRAW and mRAW, Nikon's
    /// small raws and Sony's M and S sizes, which it converts to RGB.
    static let smallRawDecoders: Set = ["canon_sraw_load_raw", "nikon_load_sraw", "sony_ycbcr_load_raw"]

    static func linearDescription(isDNG: Bool, decoder: String?) -> String {
        if isDNG {
            return "Linear DNG"
        }
        let name = decoder?.replacingOccurrences(of: "()", with: "") ?? ""
        return smallRawDecoders.contains(name) ? "Small raw" : "Linear RGB"
    }
}

/// Sony lossless ARW, 512-square independent strips of 256 × 256 Bayer quads.
/// Only the exact 14-bit SOF3, predictor 1 and one shared fixed Huffman table
/// below are supported. Unknown encodings defer to LibRaw, but an incomplete
/// tile directory or payload must never reach a decoder that may return partial pixels.
enum SonyTiles {
    static let header: [UInt8] = [
        255, 216, 255, 195, 0, 20, 14, 1, 0, 1, 0, 4, 1, 17, 0, 2, 17, 0, 3, 17, 0, 4, 17, 0,
        255, 196, 0, 34, 0, 0, 1, 4, 2, 3, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0,
        7, 8, 6, 5, 9, 4, 10, 3, 11, 2, 0, 1, 12, 13, 14,
        255, 218, 0, 14, 4, 1, 0, 2, 0, 3, 0, 4, 0, 1, 0, 0,
    ]
    /// Ten-bit prefixes map to the code length and number of difference bits.
    private static let table: [UInt16] = {
        var result = [UInt16](repeating: 0, count: 1024)
        var start = 0, symbol = 45
        for length in 1 ... 10 {
            for _ in 0 ..< Int(header[28 + length]) {
                let entry = UInt16(length << 8) | UInt16(header[symbol])
                for _ in 0 ..< (1 << (10 - length)) {
                    result[start] = entry
                    start += 1
                }
                symbol += 1
            }
        }
        return result
    }()

    static func unpack(
        _ raw: UnsafeMutablePointer<libraw_data_t>,
        url: URL,
        data: Data?,
    ) throws -> UnsafeMutablePointer<UInt16>? {
        let sizes = raw.pointee.sizes
        let width = Int(sizes.raw_width), height = Int(sizes.raw_height)
        guard let model = RawDecoder.string(rl_model(raw)), ["ILCE-7CR", "ILCE-7M5"].contains(model),
              width.isMultiple(of: 512), height.isMultiple(of: 512),
              (32_000_000 ... 70_000_000).contains(width * height),
              Int(sizes.left_margin) + Int(sizes.width) <= width,
              Int(sizes.top_margin) + Int(sizes.height) <= height,
              RawDecoder.decoderName(raw) == "sony_ljpeg_load_raw",
              let file = data ?? (try? Data(contentsOf: url, options: .mappedIfSafe)) else { return nil }
        return try unpack(file, width: width, height: height)
    }

    static func unpack(_ file: Data, width: Int, height: Int) throws -> UnsafeMutablePointer<UInt16>? {
        try file.withUnsafeBytes { bytes in
            guard let reader = TIFFReader(bytes: bytes), reader.littleEndian else { return nil }
            let count = width / 512 * (height / 512)
            for directory in reader.imageFileDirectories() {
                func values(_ tag: UInt16, _ n: Int = 1) -> [Int] {
                    guard let entry = directory.first(where: { $0.tag == tag }), entry.count == n else { return [] }
                    return reader.integers(entry)
                }
                guard values(256) == [width], values(257) == [height], values(259) == [7],
                      values(258) == [14], values(322) == [512], values(323) == [512] else { continue }
                let offsets = values(324, count), lengths = values(325, count)
                guard offsets.count == count, lengths.count == count,
                      offsets.indices.allSatisfy({ offsets[$0] > 0 && lengths[$0] > 0 &&
                              offsets[$0] <= bytes.count - lengths[$0] }) else {
                    throw EngineError.incompleteRaw
                }
                guard lengths.allSatisfy({ (65536 ... 1_048_576).contains($0) }) else { return nil }
                // Each worker owns exactly one non-overlapping output square. Neither
                // pointer escapes concurrentPerform or the file's withUnsafeBytes.
                nonisolated(unsafe) let pixels = UnsafeMutablePointer<UInt16>.allocate(capacity: width * height)
                nonisolated(unsafe) let fileBytes = bytes.bindMemory(to: UInt8.self)
                let failed = Mutex(false)
                DispatchQueue.concurrentPerform(iterations: count) { i in
                    let tile = UnsafeBufferPointer(rebasing: fileBytes[offsets[i] ..< offsets[i] + lengths[i]])
                    let origin = i / (width / 512) * 512 * width + (i % (width / 512)) * 512
                    if !decode(tile, into: pixels + origin, stride: width) {
                        failed.withLock { $0 = true }
                    }
                }
                if failed.withLock({ $0 }) {
                    pixels.deallocate()
                    return nil
                }
                return pixels
            }
            return nil
        }
    }

    /// Decode short differences in one lookup. The low byte holds the
    /// combined Huffman and magnitude length, the upper bits a signed
    /// difference. Zero delegates to the checked long-code path.
    private static let direct: [UInt32] = (0 ..< 16384).map { i in
        let entry = table[i >> 4]
        let n = Int(entry & 255), code = Int(entry >> 8)
        let count = code + n
        if count > 14 || code == 0 {
            return 0
        }
        let magnitude = (i >> (14 - count)) & ((1 << n) - 1)
        let delta = magnitude + (magnitude < ((1 << n) / 2) ? 1 - (1 << n) : 0)
        return UInt32(count) | (UInt32(bitPattern: Int32(delta)) << 8)
    }

    static func decode(
        _ bytes: UnsafeBufferPointer<UInt8>,
        into output: UnsafeMutablePointer<UInt16>,
        stride: Int,
    ) -> Bool {
        guard bytes.starts(with: header) else { return false }
        var pos = header.count, bits: UInt64 = 0, available = 0
        var first = SIMD4<Int>(repeating: 8192)
        var ended = false
        for y in 0 ..< 256 {
            let top = output + y * 2 * stride
            var previous = first
            for x in 0 ..< 256 {
                for c in 0 ..< 4 {
                    if available < 24, !ended {
                        // At most 23 bits are present. Refill five bytes at once
                        // only if none could be stuffing or a JPEG marker. The
                        // checked byte reader handles markers and the tail.
                        if pos <= bytes.count - 8 {
                            let word = UInt64(bigEndian: UnsafeRawPointer(bytes.baseAddress! + pos)
                                .loadUnaligned(as: UInt64.self)) & 0xFFFF_FFFF_FF00_0000
                            let v = ~word
                            if (v &- 0x0101_0101_0101_0101) & word & 0x8080_8080_8080_8080 == 0 {
                                bits |= word &>> available
                                available += 40
                                pos += 5
                            }
                        }
                        if available < 24 {
                            while available <= 55 {
                                guard pos < bytes.count else { return false }
                                let byte = bytes[pos]
                                pos += 1
                                if byte == 255 {
                                    guard pos < bytes.count else { return false }
                                    let marker = bytes[pos]
                                    pos += 1
                                    if marker == 217 {
                                        ended = true; break
                                    }
                                    if marker != 0 {
                                        return false
                                    }
                                }
                                bits |= UInt64(byte) << (56 - available)
                                available += 8
                            }
                        }
                    }
                    let fast = direct[Int(bits >> 50)]
                    let length = Int(fast & 255)
                    let delta: Int
                    let consumed: Int
                    if length > 0 {
                        delta = Int(Int32(bitPattern: fast) >> 8)
                        consumed = length
                    } else {
                        let entry = table[Int(bits >> 54)]
                        let code = Int(entry >> 8), n = Int(entry & 255)
                        guard code > 0, code + n <= available else { return false }
                        let magnitude = Int((bits << code) >> (64 - n))
                        delta = magnitude + (magnitude < (1 << n) / 2 ? 1 - (1 << n) : 0)
                        consumed = code + n
                    }
                    guard consumed <= available else { return false }
                    bits &<<= consumed
                    available &-= consumed
                    let sample = previous[c] + delta
                    guard (0 ... 16383).contains(sample) else { return false }
                    previous[c] = sample
                }
                if x == 0 {
                    first = previous
                }
                top[2 * x] = UInt16(previous.x)
                top[2 * x + 1] = UInt16(previous.y)
                top[stride + 2 * x] = UInt16(previous.z)
                top[stride + 2 * x + 1] = UInt16(previous.w)
            }
        }
        guard available < 8 else { return false }
        // An exact fill can leave the end marker just beyond the last code.
        return ended || (pos <= bytes.count - 2 && bytes[pos] == 255 && bytes[pos + 1] == 217)
    }
}
