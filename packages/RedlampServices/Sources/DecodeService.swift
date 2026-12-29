import Darwin
import Foundation
import ImageIO
import RedlampEngineAPI
import Synchronization

/// Decodes images, in this process or (on the Mac) in Redlamp's sandboxed decode service.
public protocol ImageDecoding: Sendable {
    func decode(_ url: URL) throws -> DecodedImage
}

public extension EngineError {
    /// The decode service couldn't be reached, so no photo can decode until it can.
    static let decoderUnavailable = EngineError
        .decodeFailed("Redlamp's decoder isn't available; try quitting and reopening Redlamp")
}

/// Decodes in this process: the CLI, tests, and platforms without the decode service.
public struct InProcessDecoder: ImageDecoding {
    public init() {}

    public func decode(_ url: URL) throws -> DecodedImage {
        try ImageDecoder.decode(url)
    }
}

/// The decode service's XPC interface: a file's bytes in, `DecodedImage.archived()` out, or an
/// archived `EngineError`.
@objc public protocol DecodeServiceProtocol {
    func decode(_ file: Data, path: String, reply: @escaping @Sendable (Data?, Data?) -> Void)

    /// `FileInspecting.captures` of files' bytes, with their paths for their types: a JSON array
    /// holding a `CaptureSettings` or null for each.
    func captures(_ files: [Data], paths: [String], concurrently: Bool, reply: @escaping @Sendable (Data?) -> Void)

    /// `FileInspecting.focusThumbnails` likewise: a JSON array of `FocusThumbnail` or null.
    func focusThumbnails(
        _ files: [Data], paths: [String], concurrently: Bool, reply: @escaping @Sendable (Data?) -> Void,
    )

    /// `FileInspecting.imageProperties` likewise: a JSON array of `ImageProperties` or null.
    func imageProperties(_ files: [Data], paths: [String], reply: @escaping @Sendable (Data?) -> Void)
    /// `FileInspecting.haldImage`: the pixels as raw bytes and the size, or nil and zeros.
    func haldImage(_ file: Data, path: String, reply: @escaping @Sendable (Data?, Int, Int) -> Void)

    /// `FileInspecting.rawIdentities` likewise: a JSON array of `RawFileIdentity` or null.
    func rawIdentities(_ files: [Data], paths: [String], reply: @escaping @Sendable (Data?) -> Void)

    /// `FileInspecting.cameraPreviews` likewise: a JSON array of `PreviewPixels` or null.
    func cameraPreviews(
        _ files: [Data], paths: [String], maxLongEdge: Int, reply: @escaping @Sendable (Data?) -> Void,
    )

    /// `FileInspecting.embeddedMattes`: the mattes' `EmbeddedMatte` raw values.
    func embeddedMattes(_ file: Data, path: String, reply: @escaping @Sendable ([String]) -> Void)
    /// `FileInspecting.embeddedMatte`: the coverage as raw `Float`s, the size and the orientation,
    /// or nil and zeros.
    func embeddedMatte(
        _ file: Data, path: String, matte: String, reply: @escaping @Sendable (Data?, Int, Int, Int) -> Void,
    )
}

/// The service side: decodes from the bytes it is sent (it has no file system access).
public final class DecodeService: NSObject, DecodeServiceProtocol {
    override public init() {}

    /// XPC creates a service object per connection. Coalesce idle cleanup across all of them.
    private static let decodes = Mutex((active: 0, generation: UInt64(0)))

    private static func finishedDecode() {
        let token = decodes.withLock { state -> UInt64? in
            state.active -= 1
            return state.active == 0 ? state.generation : nil
        }
        guard let token else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3) {
            guard decodes.withLock({ $0.active == 0 && $0.generation == token }) else { return }
            malloc_zone_pressure_relief(nil, 0)
        }
    }

    public func decode(_ file: Data, path: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        Self.decodes.withLock { state in
            state.active += 1
            state.generation &+= 1
        }
        defer { Self.finishedDecode() }
        autoreleasepool {
            do {
                let url = URL(fileURLWithPath: path)
                let archive = try SupportedFormats.isRaw(url)
                    ? RawDecoder.archive(file, url: url)
                    : BitmapDecoder.archive(file, url: url)
                reply(archive, nil)
            } catch {
                let failure = error as? EngineError ?? .decodeFailed(error.localizedDescription)
                reply(nil, try? JSONEncoder().encode(failure))
            }
        }
    }

    public func captures(
        _ files: [Data], paths: [String], concurrently: Bool, reply: @escaping @Sendable (Data?) -> Void,
    ) {
        reply(try? JSONEncoder().encode(Self.inspect(files, paths: paths, concurrently, FileInspection.capture)))
    }

    public func focusThumbnails(
        _ files: [Data], paths: [String], concurrently: Bool, reply: @escaping @Sendable (Data?) -> Void,
    ) {
        reply(try? JSONEncoder().encode(Self.inspect(files, paths: paths, concurrently, FileInspection.focusThumbnail)))
    }

    public func imageProperties(_ files: [Data], paths: [String], reply: @escaping @Sendable (Data?) -> Void) {
        reply(try? JSONEncoder().encode(Self.inspect(files, paths: paths, false, FileInspection.imageProperties)))
    }

    public func haldImage(_ file: Data, path: String, reply: @escaping @Sendable (Data?, Int, Int) -> Void) {
        guard let image = FileInspection.source(file, path: path).flatMap(FileInspection.haldImage) else {
            return reply(nil, 0, 0)
        }
        reply(image.rgba16, image.width, image.height)
    }

    public func rawIdentities(_ files: [Data], paths: [String], reply: @escaping @Sendable (Data?) -> Void) {
        reply(try? JSONEncoder().encode(Self.read(files, paths: paths, concurrently: true) { file, url in
            ImageDecoder.identify(file, url: url)
        }))
    }

    public func cameraPreviews(
        _ files: [Data], paths: [String], maxLongEdge: Int, reply: @escaping @Sendable (Data?) -> Void,
    ) {
        reply(try? JSONEncoder().encode(Self.read(files, paths: paths, concurrently: false) { file, _ in
            Thumbnails.cameraPreview(in: file as NSData, maxPixelSize: maxLongEdge).flatMap(PreviewPixels.init)
        }))
    }

    private static func read<T: Sendable>(
        _ files: [Data], paths: [String], concurrently: Bool, _ read: @escaping @Sendable (Data, URL) -> T?,
    ) -> [T?] {
        guard files.count == paths.count else { return [] }
        return FileInspection.map(Array(files.indices), concurrently: concurrently) { index in
            read(files[index], URL(fileURLWithPath: paths[index]))
        }
    }

    public func embeddedMattes(_ file: Data, path: String, reply: @escaping @Sendable ([String]) -> Void) {
        let mattes = FileInspection.source(file, path: path).map(FileInspection.mattes) ?? []
        reply(mattes.map(\.rawValue).sorted())
    }

    public func embeddedMatte(
        _ file: Data, path: String, matte: String, reply: @escaping @Sendable (Data?, Int, Int, Int) -> Void,
    ) {
        guard let matte = EmbeddedMatte(rawValue: matte),
              let image = FileInspection.source(file, path: path).flatMap({ FileInspection.matte(matte, $0) })
        else { return reply(nil, 0, 0, 0) }
        reply(image.coverage.withUnsafeBytes { Data($0) }, image.width, image.height, image.orientation)
    }

    private static func inspect<T: Sendable>(
        _ files: [Data], paths: [String], _ concurrently: Bool, _ read: @escaping @Sendable (CGImageSource) -> T?,
    ) -> [T?] {
        guard files.count == paths.count else { return [] }
        return FileInspection.map(Array(files.indices), concurrently: concurrently) { index in
            FileInspection.source(files[index], path: paths[index]).flatMap(read)
        }
    }
}

public extension DecodedImage {
    /// Everything but the samples, which follow the header as raw bytes.
    private struct Header: Codable {
        var width: Int
        var height: Int
        var layout: Layout
        var sampleCount: Int
        var blackLevels: [Float]
        var whiteLevel: Float
        var asShotMultipliers: SIMD3<Double>
        var cameraToSRGB: [Double]
        var xyzToCamera: [Double]?
        var orientation: Int
        var baselineExposure: Double
        var info: ImageInfo
        var noiseProfile: NoiseModel?
        var gainMaps: [GainMap]
        var dngColor: DNGColorCalibration?
        var dngProfile: DNGProfile?
        var lensCorrection: LensCorrection?
        var banding: BandingCorrection?
        var balancedInCamera: Bool
        var colorMatrixRevision: RawRevision
        var whiteLevelRevision: RawRevision
        var earlierWhiteLevel: Float?

        /// What the app relies on before it touches the samples: one per pixel and channel, a
        /// colour filter pattern that indexes itself, a black level per position the kernels
        /// read, 3 x 3 matrices, finite numbers, tables it can index and apply, and as-shot
        /// multipliers it can divide by when the camera applied them.
        var isValid: Bool {
            let channels: Int
            let blackCount: Int?
            switch layout {
            case let .mosaic(pattern):
                guard pattern.isValid else { return false }
                (channels, blackCount) = (1, pattern.width * pattern.height)
            case .linearRGB:
                (channels, blackCount) = (3, 3)
            case let .balancedCameraHalf(pattern):
                guard pattern?.isValid ?? true else { return false }
                (channels, blackCount) = (4, nil)
            case .linearSRGBHalf:
                (channels, blackCount) = (4, nil)
            }
            let (pixels, pixelsOverflow) = width.multipliedReportingOverflow(by: height)
            let (samples, samplesOverflow) = pixels.multipliedReportingOverflow(by: channels)
            guard width > 0, height > 0, !pixelsOverflow, !samplesOverflow, samples == sampleCount,
                  GainMap.areValid(gainMaps)
            else { return false }
            if let blackCount {
                guard blackLevels.count == blackCount, whiteLevel > 0,
                      blackLevels.allSatisfy({ $0 < whiteLevel }),
                      earlierWhiteLevel.map({ white in white > 0 && blackLevels.allSatisfy { $0 < white } }) ?? true
                else { return false }
            }
            let swapped = orientation == 5 || orientation == 6
            let orientedSize = swapped ? PixelSize(width: height, height: width) : PixelSize(
                width: width,
                height: height,
            )
            if balancedInCamera {
                guard case .linearRGB = layout, asShotMultipliers.min() > 0 else { return false }
            }
            return blackLevels.allSatisfy(\.isFinite)
                && whiteLevel.isFinite && earlierWhiteLevel?.isFinite ?? true
                && (asShotMultipliers * 0).sum() == 0 && baselineExposure.isFinite
                && Self.isMatrix(cameraToSRGB) && xyzToCamera.map(Self.isMatrix) ?? true
                && [0, 3, 5, 6].contains(orientation) && info.pixelSize == orientedSize
                && info.lensCorrection?.isValid ?? true && lensCorrection?.isValid ?? true
                && noiseProfile.map { ($0.a * 0 + $0.b * 0).sum() == 0 } ?? true
                && dngColor?.isValid ?? true && dngProfile?.isValid ?? true
                && banding.map { ($0.rows + $0.columns).allSatisfy(\.isFinite) } ?? true
        }

        static func isMatrix(_ values: [Double]) -> Bool {
            values.count == 9 && values.allSatisfy(\.isFinite)
        }
    }

    private func header(sampleCount: Int) -> Header {
        Header(
            width: width, height: height, layout: layout, sampleCount: sampleCount, blackLevels: blackLevels,
            whiteLevel: whiteLevel, asShotMultipliers: asShotMultipliers, cameraToSRGB: cameraToSRGB,
            xyzToCamera: xyzToCamera, orientation: orientation, baselineExposure: baselineExposure, info: info,
            noiseProfile: noiseProfile, gainMaps: gainMaps, dngColor: dngColor, dngProfile: dngProfile,
            lensCorrection: lensCorrection, banding: banding, balancedInCamera: balancedInCamera,
            colorMatrixRevision: colorMatrixRevision, whiteLevelRevision: whiteLevelRevision,
            earlierWhiteLevel: earlierWhiteLevel,
        )
    }

    /// All session inputs, including CLI decodes and reconstructed stacks, must satisfy
    /// the same contract as a service reply. Do not copy the bitmap body to count it.
    func validateForRendering() throws {
        let bytes = withSampleBytes { $0.count }
        guard bytes.isMultiple(of: 2), header(sampleCount: bytes / 2).isValid else {
            throw EngineError.decodeFailed("invalid image dimensions, sensor layout or calibration")
        }
    }

    /// A compact binary form for crossing process boundaries: a header length (8 bytes,
    /// little-endian), the header as JSON, then the samples.
    func archived() throws -> Data {
        try withSampleBytes { bytes in
            try archive(sampleCount: bytes.count / 2) { destination in
                destination.copyMemory(from: bytes)
            }
        }
    }

    /// A page-backed reply is zero-filled (also for transparent bitmaps) and returned
    /// to the OS when XPC releases it. Pad the JSON with spaces to align the CGContext.
    internal func archive(
        sampleCount: Int, fill: (UnsafeMutableRawBufferPointer) throws -> Void,
    ) throws -> Data {
        let header = try JSONEncoder().encode(header(sampleCount: sampleCount))
        let offset = (8 + header.count + 63) & ~63
        guard sampleCount >= 0, sampleCount <= (Int.max - offset) / 2 else {
            throw EngineError.decodeFailed("image too large")
        }
        let size = offset + sampleCount * 2
        guard let bytes = mmap(nil, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0),
              bytes != MAP_FAILED else { throw EngineError.decodeFailed("could not allocate the image reply") }
        do {
            bytes.storeBytes(of: UInt64(offset - 8).littleEndian, as: UInt64.self)
            memset(bytes + 8, 0x20, offset - 8)
            header.copyBytes(to: (bytes + 8).assumingMemoryBound(to: UInt8.self), count: header.count)
            try fill(UnsafeMutableRawBufferPointer(start: bytes + offset, count: size - offset))
            return Data(bytesNoCopy: bytes, count: size, deallocator: .unmap)
        } catch {
            munmap(bytes, size)
            throw error
        }
    }

    /// `url` replaces the archived photo's URL: the caller's own, rather than how the decode
    /// service saw it.
    init(archive data: Data, url: URL? = nil) throws {
        guard data.count >= 8 else { throw EngineError.decodeFailed("the decode service sent no image") }
        let stored = data.prefix(8).withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) }
        guard stored <= UInt64(data.count - 8) else {
            throw EngineError.decodeFailed("the decode service sent a damaged image")
        }
        let length = Int(stored)
        guard var header = try? JSONDecoder().decode(Header.self, from: data.dropFirst(8).prefix(length)) else {
            throw EngineError.decodeFailed("the decode service sent a damaged image")
        }
        if let url {
            header.info.url = url
        }
        let bodyCount = data.count - 8 - length
        guard header.isValid, bodyCount.isMultiple(of: 2), bodyCount / 2 == header.sampleCount else {
            throw EngineError.decodeFailed("the decode service sent a damaged image")
        }
        let body = data.suffix(bodyCount)
        let bitmap: Data? = switch header.layout {
        case .linearSRGBHalf: body
        case .mosaic:
            // Camera replies are page-aligned. Keep the checked slice for
            // analysis, provisional fit and GPU upload. Unaligned archives
            // (e.g. older headers) still get an aligned copy before use.
            body
                .withUnsafeBytes { Int(bitPattern: $0.baseAddress).isMultiple(of: MemoryLayout<UInt16>.alignment) } ?
                body : nil
        default: nil
        }
        let samples = bitmap == nil ? Self.copySamples(body) : []
        self.init(
            width: header.width, height: header.height, layout: header.layout, samples: samples,
            blackLevels: header.blackLevels, whiteLevel: header.whiteLevel,
            asShotMultipliers: header.asShotMultipliers, cameraToSRGB: header.cameraToSRGB,
            xyzToCamera: header.xyzToCamera, orientation: header.orientation,
            baselineExposure: header.baselineExposure, info: header.info,
        )
        bitmapReply = bitmap
        noiseProfile = header.noiseProfile
        gainMaps = header.gainMaps
        dngColor = header.dngColor
        dngProfile = header.dngProfile
        lensCorrection = header.lensCorrection
        banding = header.banding
        balancedInCamera = header.balancedInCamera
        colorMatrixRevision = header.colorMatrixRevision
        whiteLevelRevision = header.whiteLevelRevision
        earlierWhiteLevel = header.earlierWhiteLevel
    }
}

#if os(macOS)
    /// Decodes in `RedlampDecoder.xpc`, the app's sandboxed decode service, so a damaged or
    /// hostile file can only crash the service, never the editor. Each decode gets its own
    /// connection, so neighbouring photos decode in parallel as they do in-process. It never
    /// decodes in the app: a service that can't start fails the photo rather than giving up the
    /// isolation. The CLI and tests decode with `InProcessDecoder`.
    ///
    /// Its calls wait for the service, which may be starting or stuck on a hostile file, so they
    /// must never be made on the main thread; a Debug build stops on one.
    public final class DecodeServiceClient: ImageDecoding {
        public static let serviceName = "app.redlamp.mac.decoder"

        let serviceName: String
        /// A listener in this process standing in for the service, for tests.
        private let endpoint: NSXPCListenerEndpoint?

        public init() {
            serviceName = Self.serviceName
            endpoint = nil
        }

        init(serviceName: String) {
            self.serviceName = serviceName
            endpoint = nil
        }

        init(endpoint: NSXPCListenerEndpoint) {
            serviceName = Self.serviceName
            self.endpoint = endpoint
        }

        private func connect() -> NSXPCConnection {
            Self.checkOffMain()
            let connection = endpoint.map { NSXPCConnection(listenerEndpoint: $0) }
                ?? NSXPCConnection(serviceName: serviceName)
            connection.remoteObjectInterface = NSXPCInterface(with: DecodeServiceProtocol.self)
            connection.resume()
            return connection
        }

        static func checkOffMain() {
            #if DEBUG
                dispatchPrecondition(condition: .notOnQueue(.main))
            #endif
        }

        public func decode(_ url: URL) throws -> DecodedImage {
            Self.checkOffMain()
            let file = try Data(contentsOf: url, options: .alwaysMapped)
            let connection = connect()
            defer { connection.invalidate() }

            let result = Mutex<Result<DecodedImage, any Error>?>(nil)
            let proxy = connection.synchronousRemoteObjectProxyWithErrorHandler { error in
                result.withLock { $0 = .failure(error) }
            } as? DecodeServiceProtocol
            proxy?.decode(file, path: url.absoluteURL.path) { archive, failure in
                let outcome: Result<DecodedImage, any Error> = if let archive {
                    Result { try DecodedImage(archive: archive, url: url) }
                } else {
                    .failure(failure.flatMap { try? JSONDecoder().decode(EngineError.self, from: $0) }
                        ?? EngineError.decodeFailed("the decode service gave no reason"))
                }
                result.withLock { $0 = outcome }
            }
            switch result.withLock({ $0 }) {
            case let .success(image):
                return image
            case let .failure(error as NSError) where error.domain == NSCocoaErrorDomain
                && error.code == NSXPCConnectionInterrupted:
                throw EngineError
                    .decodeFailed("the decoder stopped while reading \(url.lastPathComponent); the file may be damaged")
            case let .failure(error as NSError) where error.domain == NSCocoaErrorDomain
                && error.code == NSXPCConnectionInvalid:
                throw EngineError.decoderUnavailable
            case let .failure(error):
                throw error
            case nil:
                throw EngineError.decoderUnavailable
            }
        }
    }

    /// Each call sends the batch's files, mapped, in messages of at most `filesPerCall`. A file that
    /// can't be read, or a service that can't start or answers what the app can't use, gives nil,
    /// never a read in the app.
    extension DecodeServiceClient: FileInspecting {
        /// Both sides hold about 0.1 MB a file while a message is answered (its mapped pages, not
        /// copies), so a message carries no more than this many.
        static let filesPerCall = 1000
        /// A camera preview's pixels come back in the reply, 4 MB each at the bench's 1,024 px, so a
        /// message carries no more than this many.
        static let previewsPerCall = 4

        public func captures(of urls: [URL], concurrently: Bool) -> [CaptureSettings?] {
            inspect(urls, as: CaptureSettings.self) { proxy, files, paths, reply in
                proxy.captures(files, paths: paths, concurrently: concurrently, reply: reply)
            }
        }

        public func focusThumbnails(of urls: [URL], concurrently: Bool) -> [GreyThumbnail?] {
            inspect(urls, as: FocusThumbnail.self) { proxy, files, paths, reply in
                proxy.focusThumbnails(files, paths: paths, concurrently: concurrently, reply: reply)
            }.map { $0?.grey }
        }

        public func imageProperties(of urls: [URL]) -> [ImageProperties?] {
            inspect(urls, as: ImageProperties.self) { proxy, files, paths, reply in
                proxy.imageProperties(files, paths: paths, reply: reply)
            }
        }

        public func embeddedMattes(in url: URL) -> Set<EmbeddedMatte> {
            Self.checkOffMain()
            guard let file = try? Data(contentsOf: url, options: .alwaysMapped) else { return [] }
            let connection = connect()
            defer { connection.invalidate() }
            let answer = Mutex<Set<EmbeddedMatte>>([])
            let proxy = connection.synchronousRemoteObjectProxyWithErrorHandler { _ in } as? DecodeServiceProtocol
            proxy?.embeddedMattes(file, path: url.absoluteURL.path) { names in
                answer.withLock { $0 = Set(names.compactMap(EmbeddedMatte.init(rawValue:))) }
            }
            return answer.withLock { $0 }
        }

        public func embeddedMatte(_ matte: EmbeddedMatte, in url: URL) -> EmbeddedMatteImage? {
            Self.checkOffMain()
            guard let file = try? Data(contentsOf: url, options: .alwaysMapped) else { return nil }
            let connection = connect()
            defer { connection.invalidate() }
            let answer = Mutex<EmbeddedMatteImage?>(nil)
            let proxy = connection.synchronousRemoteObjectProxyWithErrorHandler { _ in } as? DecodeServiceProtocol
            proxy?.embeddedMatte(file, path: url.absoluteURL.path, matte: matte.rawValue) { data, width, height, turn in
                let count = width.multipliedReportingOverflow(by: height)
                guard let data, width > 0, height > 0, !count.overflow,
                      data.count == count.partialValue * MemoryLayout<Float>.size
                else { return }
                let coverage = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
                answer.withLock {
                    $0 = EmbeddedMatteImage(width: width, height: height, coverage: coverage, orientation: turn)
                }
            }
            return answer.withLock { $0 }
        }

        public func haldImage(of url: URL) -> HaldImage? {
            Self.checkOffMain()
            guard let file = try? Data(contentsOf: url, options: .alwaysMapped) else { return nil }
            let connection = connect()
            defer { connection.invalidate() }
            let answer = Mutex<HaldImage?>(nil)
            let proxy = connection.synchronousRemoteObjectProxyWithErrorHandler { _ in } as? DecodeServiceProtocol
            proxy?.haldImage(file, path: url.absoluteURL.path) { pixels, width, height in
                guard let pixels else { return }
                answer.withLock { $0 = HaldImage(width: width, height: height, rgba16: pixels) }
            }
            return answer.withLock { $0 }
        }

        public func rawIdentities(of urls: [URL]) -> [RawFileIdentity?] {
            inspect(urls, as: RawFileIdentity.self) { proxy, files, paths, reply in
                proxy.rawIdentities(files, paths: paths, reply: reply)
            }
        }

        public func cameraPreviews(of urls: [URL], maxLongEdge: Int) -> [CGImage?] {
            inspect(urls, as: PreviewPixels.self, perCall: Self.previewsPerCall) { proxy, files, paths, reply in
                proxy.cameraPreviews(files, paths: paths, maxLongEdge: maxLongEdge, reply: reply)
            }.map { $0?.image(maxLongEdge: maxLongEdge) }
        }

        private func inspect<T: Decodable>(
            _ urls: [URL], as _: T.Type, perCall: Int = filesPerCall,
            _ call: (any DecodeServiceProtocol, [Data], [String], @escaping @Sendable (Data?) -> Void) -> Void,
        ) -> [T?] {
            Self.checkOffMain()
            guard !urls.isEmpty else { return [] }
            let connection = connect()
            defer { connection.invalidate() }
            let proxy = connection.synchronousRemoteObjectProxyWithErrorHandler { _ in } as? DecodeServiceProtocol
            return stride(from: 0, to: urls.count, by: perCall).flatMap { start -> [T?] in
                let batch = urls[start ..< min(start + perCall, urls.count)]
                let files = batch.map { (try? Data(contentsOf: $0, options: .alwaysMapped)) ?? Data() }
                let answer = Mutex<Data?>(nil)
                if let proxy {
                    call(proxy, files, batch.map(\.absoluteURL.path)) { data in answer.withLock { $0 = data } }
                }
                guard let data = answer.withLock({ $0 }),
                      let read = try? JSONDecoder().decode([T?].self, from: data), read.count == batch.count
                else {
                    return batch.map { _ in nil }
                }
                return read
            }
        }
    }
#endif
