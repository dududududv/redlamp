import Foundation
import Metal
import RedlampColor
@_spi(Harness) import RedlampEngineAPI
import RedlampKernels
import RedlampServices
import simd
import Testing
@testable import RedlampEngine

/// The photographer's Adobe camera profiles as Base Looks (TON-51, TON-52), from synthetic
/// profiles only: Adobe's files are never committed (DEC-85).
@Suite(.enabled(if: MTLCreateSystemDefaultDevice() != nil))
struct AdobeProfileLookTests {
    typealias Synthetic = SyntheticCameraProfiles

    let device: any MTLDevice
    let queue: any MTLCommandQueue
    let kernels: KernelLibrary

    init() throws {
        device = try #require(MTLCreateSystemDefaultDevice())
        queue = try #require(device.makeCommandQueue())
        kernels = try KernelLibrary(device: device)
    }

    static let colorMatrix: [Double] = [0.6722, -0.0635, -0.0963, -0.4287, 1.2460, 0.2028, -0.0908, 0.2162, 0.5668]
    static let forward: [Double] = [0.7978, 0.1352, 0.0313, 0.2880, 0.7119, 0.0001, 0.0000, 0.0000, 0.8251]

    static func base(lookTable: Bool = true, curve: Bool = true) throws -> DNGProfile {
        let look = Synthetic.HSVTable.uniform(hues: 6, saturations: 2, values: 1, shift: SIMD3(6, 1.15, 0.97))
        let data = Synthetic.dcp(
            name: "Adobe Standard", camera: "Canon EOS R5", colorMatrices: [colorMatrix], illuminants: [21],
            forwardMatrices: [forward], lookTable: lookTable ? look : nil,
            toneCurve: curve ? [SIMD2(0, 0), SIMD2(0.1, 0.16), SIMD2(0.5, 0.62), SIMD2(1, 1)] : nil,
            baselineExposureOffset: 0.2,
        )
        return try #require(DCPProfile(data: data)).profile
    }

    static func look(
        supportsAmount: Bool = false, table: Synthetic.HSVTable? = .uniform(shift: SIMD3(12, 1.2, 1)),
        curve: [SIMD2<Float>]? = nil, rgb: Synthetic.RGBTable? = nil,
    ) throws -> AdobeLook {
        try AdobeLook(xmp: Synthetic.xmpLook(
            name: "Adobe Color", supportsAmount: supportsAmount, lookTable: table, rgbTable: rgb, toneCurve: curve,
        ))
    }

    // MARK: - The bake

    @Test(arguments: [(true, true), (true, false), (false, true)])
    func `a profile's look bakes as a DNG's own look does`(lookTable: Bool, curve: Bool) throws {
        let base = try Self.base(lookTable: lookTable, curve: curve)
        let baked = try #require(ProfileLookBake(base: base, look: nil).table(amount: 100))
        let embedded = try #require(EmbeddedLook.definition(for: base)?.table)
        #expect(baked.values == embedded.values && baked.space == .sceneLog)
    }

    @Test func `a profile of matrices alone has no table`() throws {
        let base = try Self.base(lookTable: false, curve: false)
        #expect(!ProfileLookBake(base: base, look: nil).hasTable)
        #expect(ProfileLookBake(base: base, look: nil).table(amount: 100) == nil)
    }

    @Test func `an XMP look at Amount 0 is its base profile`() throws {
        let base = try Self.base()
        let look = try Self.look(curve: [SIMD2(0, 0), SIMD2(128, 150), SIMD2(255, 255)])
        let bake = ProfileLookBake(base: base, look: look)
        let plain = try #require(ProfileLookBake(base: base, look: nil).table(amount: 100))
        #expect(try #require(bake.table(amount: 0)).values == plain.values)
        #expect(try #require(bake.table(amount: 100)).values != plain.values)
    }

    @Test func `the look's curve is mixed in to 100 and applied again above`() {
        let curve = LookCurve(points: [SIMD2(0, 0), SIMD2(0.5, 0.7), SIMD2(1, 1)], amount: 1)
        let once = curve.evaluate(0.5)
        #expect(abs(once - 0.7) < 1e-5)
        #expect(abs(LookCurve(points: [SIMD2(0, 0), SIMD2(0.5, 0.7), SIMD2(1, 1)], amount: 0.5).evaluate(0.5) - 0.6) <
            1e-5)
        let twice = LookCurve(points: [SIMD2(0, 0), SIMD2(0.5, 0.7), SIMD2(1, 1)], amount: 2).evaluate(0.5)
        #expect(abs(twice - curve.evaluate(once)) < 1e-5)
        // Greys stay grey, and the darkest and brightest channels go through the curve.
        let grey = curve.apply(SIMD3(repeating: 0.2))
        #expect(abs(grey.x - grey.y) < 1e-6 && abs(grey.y - grey.z) < 1e-6)
        let colour = curve.apply(SIMD3(0.4, 0.2, 0.1))
        #expect(abs(SRGB.encode(colour.x) - curve.evaluate(SRGB.encode(0.4))) < 1e-4)
        #expect(abs(SRGB.encode(colour.z) - curve.evaluate(SRGB.encode(0.1))) < 1e-4)
    }

    @Test func `a look table scales as Camera Raw scales one`() throws {
        let map = try #require(DNGProfile.HSVMap(hues: 2, saturations: 2, values: 1, entries: [
            10, 1.2, 0.8, 10, 1.2, 0.8, -20, 0.5, 1.1, -20, 0.5, 1.1,
        ], srgbValues: false))
        let half = ProfileLookBake.scaled(map, by: 0.5).entries
        #expect(zip(half, [5, 1.1, 0.9, 5, 1.1, 0.9, -10, 0.75, 1.05, -10, 0.75, 1.05])
            .allSatisfy { abs($0 - $1) < 1e-6 })
        #expect(ProfileLookBake.scaled(map, by: 2).entries[7] == 0)
    }

    @Test func `a look's strength stays within its table's bounds`() throws {
        let base = try Self.base()
        let bounded = try Self.look(
            supportsAmount: true, table: .uniform(shift: SIMD3(12, 1.2, 1), version: 2, amounts: 0.25 ... 1.75),
        )
        let bake = ProfileLookBake(base: base, look: bounded)
        #expect(try #require(bake.table(amount: 200)).values == #require(bake.table(amount: 175)).values)
        #expect(try #require(bake.table(amount: 10)).values == #require(bake.table(amount: 25)).values)
        // A version 1 table stays whole at any Amount, in a look Lightroom gives an Amount.
        let fixed = try ProfileLookBake(base: base, look: Self.look(supportsAmount: true))
        #expect(try #require(fixed.table(amount: 40)).values == #require(fixed.table(amount: 100)).values)
        // The Adobe Raw looks have no Amount in Lightroom; Redlamp's scales them freely.
        let free = try ProfileLookBake(base: base, look: Self.look())
        #expect(try #require(free.table(amount: 40)).values != #require(free.table(amount: 100)).values)
    }

    // MARK: - RGB tables

    static func rgbTable(_ table: Synthetic.RGBTable) throws -> AdobeRGBTable {
        let look = try AdobeLook(xmp: Synthetic.xmpLook(name: "Modern 01", baseProfile: nil, rgbTable: table))
        return try #require(look.rgbTable)
    }

    @Test func `an identity color table changes nothing`() throws {
        let table = try Self.rgbTable(.grid(divisions: 17) { $0 })
        let math = RGBTableMath(table: table, amount: 1)
        // Inside sRGB, the table's space: outside it, the table clips.
        for srgb in [SIMD3<Float>(0.2, 0.3, 0.4), SIMD3(0.7, 0.1, 0.05), SIMD3(0.01, 0.5, 0.9)] {
            let colour = ColorMatrices.sRGBToRec2020.floatMatrix * srgb
            #expect(simd_abs(math.apply(colour) - colour).max() < 2e-3, "\(colour)")
        }
    }

    @Test func `a color table moves colours by its amount, in its own encoding`() throws {
        let table = try Self.rgbTable(.grid(divisions: 9, primaries: 0, encoding: 1) { $0 * 0.5 })
        let colour = SIMD3<Float>(0.3, 0.2, 0.1)
        let srgb = ColorMatrices.rec2020ToSRGB.floatMatrix * colour
        for amount: Float in [1, 0.5] {
            let expected = ColorMatrices.sRGBToRec2020.floatMatrix * SIMD3(
                SRGB.decode(SRGB.encode(srgb.x) * (1 - amount / 2)),
                SRGB.decode(SRGB.encode(srgb.y) * (1 - amount / 2)),
                SRGB.decode(SRGB.encode(srgb.z) * (1 - amount / 2)),
            )
            #expect(simd_abs(RGBTableMath(table: table, amount: amount).apply(colour) - expected).max() < 1e-3)
        }
    }

    @Test func `a 3D table of a curve per channel gives what the 1D table gives`() throws {
        func curve(_ x: Float) -> Float {
            x * x * (3 - 2 * x)
        }
        let flat = try Self.rgbTable(Synthetic.RGBTable(
            threeDimensional: false, divisions: 9,
            samples: (0 ..< 9).map { SIMD3(repeating: curve(Float($0) / 8)) },
        ))
        let grid = try Self.rgbTable(.grid(divisions: 9) { SIMD3(curve($0.x), curve($0.y), curve($0.z)) })
        for colour in [SIMD3<Float>(0.2, 0.33, 0.47), SIMD3(0.61, 0.09, 0.3)] {
            let a = RGBTableMath(table: flat, amount: 1).apply(colour)
            let b = RGBTableMath(table: grid, amount: 1).apply(colour)
            #expect(simd_abs(a - b).max() < 1e-4, "\(a) vs \(b)")
        }
    }

    @Test func `a table that extends the gamut keeps what clipping took`() throws {
        var extending = Synthetic.RGBTable.grid(divisions: 5, encoding: 0) { $0 }
        extending.extendsGamut = true
        let table = try Self.rgbTable(extending)
        let bright = ColorMatrices.sRGBToRec2020.floatMatrix * SIMD3<Float>(1.4, 0.5, 0.2)
        let kept = RGBTableMath(table: table, amount: 1).apply(bright)
        #expect(simd_abs(kept - bright).max() < 1e-3)
        let clipped = try RGBTableMath(table: Self.rgbTable(.grid(divisions: 5, encoding: 0) { $0 }), amount: 1)
            .apply(bright)
        #expect((ColorMatrices.rec2020ToSRGB.floatMatrix * clipped).x < 1.001)
    }

    // MARK: - Rendering

    static let patches: [SIMD3<Float>] = [
        SIMD3(0.45, 0.3, 0.25), SIMD3(0.3, 0.32, 0.35), SIMD3(0.6, 0.55, 0.5), SIMD3(0.2, 0.25, 0.1),
        SIMD3(0.35, 0.2, 0.3), SIMD3(0.25, 0.4, 0.2),
    ]
    static let patchSize = 8

    func session(
        _ colors: [SIMD3<Float>],
        model: String = "EOS R5",
        identity: RawFileIdentity? = nil,
    ) throws -> ImageSession {
        let size = Self.patchSize
        let (width, height) = (size * colors.count, size)
        let white: Float = 65535
        var samples = [UInt16](repeating: 0, count: width * height * 3)
        for y in 0 ..< height {
            for x in 0 ..< width {
                for channel in 0 ..< 3 {
                    samples[(y * width + x) * 3 + channel] = UInt16((min(max(colors[x / size][channel], 0), 1) * white)
                        .rounded())
                }
            }
        }
        var info = ImageInfo(
            url: URL(fileURLWithPath: "/patches.cr3"), pixelSize: PixelSize(width: width, height: height), isRaw: true,
            sensorDescription: "synthetic",
        )
        info.make = identity?.make ?? (identity == nil ? "Canon" : "Sony")
        info.model = identity?.model ?? model
        if let identity {
            info.url = URL(fileURLWithPath: "/patches.\(identity.format)")
            info.diagnostics = DecodeDiagnostics(
                identity: identity, measurements: DecodeMeasurements(black: 512, nominalWhite: 16383, white: 16383),
            )
        }
        let decoded = DecodedImage(
            width: width, height: height, layout: .linearRGB, samples: samples, blackLevels: [0, 0, 0],
            whiteLevel: white, asShotMultipliers: SIMD3(1, 1, 1), cameraToSRGB: [1, 0, 0, 0, 1, 0, 0, 0, 1],
            xyzToCamera: nil, orientation: 0, baselineExposure: 0, info: info,
        )
        return try SessionBuilder(device: device, queue: queue, kernels: kernels).build(decoded)
    }

    func render(
        _ session: ImageSession, look: BaseLookReference, engine: RedlampEngine,
        process: Int = EditRecipe.currentProcessVersion, highlights: Double = 0, shadows: Double = 0,
        balanceShift: Double = 0,
    ) throws -> [SIMD3<Float>] {
        var recipe = EditRecipe()
        recipe.processVersion = process
        recipe.baseLook = look
        recipe[.wbShiftRed] = balanceShift
        recipe[.wbShiftBlue] = -balanceShift
        recipe[.highlights] = highlights
        recipe[.shadows] = shadows
        let frame = try engine.renderFrame(
            RenderRequest(recipe: recipe, targetSize: session.orientedSize, generation: 0), session: session,
        )
        let surface = frame.surface
        IOSurfaceLock(surface, .readOnly, nil)
        defer { IOSurfaceUnlock(surface, .readOnly, nil) }
        let row = (IOSurfaceGetBaseAddress(surface) + Self.patchSize / 2 * IOSurfaceGetBytesPerRow(surface))
            .assumingMemoryBound(to: Float16.self)
        return (0 ..< session.orientedSize.width / Self.patchSize).map { patch in
            let x = patch * Self.patchSize + Self.patchSize / 2
            return SIMD3(Float(row[x * 4]), Float(row[x * 4 + 1]), Float(row[x * 4 + 2]))
        }
    }

    /// An engine reading profiles from a folder of its own, as the photographer's Camera Raw folder.
    func engine(with files: [String: Data]) throws -> (RedlampEngine, URL) {
        let root = FileManager.default.temporaryDirectory.appending(path: "adobe-looks-\(UUID().uuidString)")
        for (path, data) in files {
            let url = root.appending(path: path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true,
            )
            try data.write(to: url)
        }
        let library = CameraProfileLibrary(locations: .init(cameraRaw: nil, userCameraRaw: root))
        return try (RedlampEngine(stillTile: 2048, cameraProfiles: library), root)
    }

    @Test func `an unfamiliar RAW never borrows a cached calibration from a similar model`() throws {
        let data = Synthetic.dcp(
            name: "Camera ST", camera: "Sony ILCE-7M5", colorMatrices: [Self.colorMatrix], illuminants: [21],
            forwardMatrices: [Self.forward], toneCurve: [SIMD2(0, 0), SIMD2(0.5, 0.65), SIMD2(1, 1)],
        )
        let dcp = try #require(DCPProfile(data: data))
        let (engine, root) = try engine(with: ["CameraProfiles/Camera ST.dcp": data])
        defer { try? FileManager.default.removeItem(at: root) }
        let ref = BaseLookReference(
            id: BaseLookReference.adobeIDPrefix + dcp.identity, version: ProfileLookBake.version, name: "Camera ST",
        )
        let known = try session(Self.patches, identity: RawFileIdentity(make: "Sony", model: "ILCE-7M5", format: "ARW"))
        let baseline = try render(known, look: ref, engine: engine)
        #expect(engine.resolveBaseLook(ref, session: known).calibration != nil)
        let (empty, folder) = try self.engine(with: [:])
        defer { try? FileManager.default.removeItem(at: folder) }
        for (make, model) in [("Sony", "ILCE-7M5X"), ("Sony", "ILCE-7M"), ("Other", "ILCE-7M5"), ("Sony", "")] {
            let unknown = try session(Self.patches, identity: RawFileIdentity(make: make, model: model, format: "ARW"))
            let result = engine.resolveBaseLook(ref, session: unknown)
            #expect(!result.isAvailable && result.calibration == nil && !result.usesSonyStandardCurve)
            #expect(try render(unknown, look: ref, engine: engine) == render(unknown, look: ref, engine: empty))
            #expect(try render(known, look: ref, engine: engine) == baseline)
        }
    }

    @Test func `Sony Camera ST replaces only its share of Redlamp tone lift`() throws {
        let data = Synthetic.dcp(
            name: "Camera ST", camera: "Sony ILCE-6700", colorMatrices: [Self.colorMatrix], illuminants: [21],
            forwardMatrices: [Self.forward], toneCurve: [SIMD2(0, 0), SIMD2(0.5, 0.62), SIMD2(1, 1)],
        )
        let dcp = try #require(DCPProfile(data: data))
        let (engine, root) = try engine(with: ["CameraProfiles/Camera ST.dcp": data])
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = try session(Self.patches, identity: RawFileIdentity(model: "ILCE-6700", format: "ARW"))
        let ref = BaseLookReference(
            id: BaseLookReference.adobeIDPrefix + dcp.identity, version: ProfileLookBake.version, name: "Camera ST",
        )
        var look = engine.resolveBaseLook(ref, session: photo)
        #expect(look.usesSonyStandardCurve)
        var edit = EditRecipe()
        let normal = photo.baseExposure(for: edit)
        for amount in [0.0, 50, 100, 150] {
            edit.baseLook = ref.withAmount(amount)
            let expected = normal - ExposureAnchor.lookStops * min(1, amount / 100)
            #expect(abs(photo.baseExposure(for: edit, baseLook: look) - expected) < 1e-8)
            #expect(photo.baseExposure(for: edit) == normal)
        }
        edit.processVersion = 21
        #expect(photo.baseExposure(for: edit, baseLook: look) == normal)
        edit.processVersion = 22
        look.amountInTable = true
        #expect(photo.baseExposure(for: edit, baseLook: look) == normal)
        look.amountInTable = false
        look.table = nil
        #expect(photo.baseExposure(for: edit, baseLook: look) == normal)
    }

    @Test func `Camera ST compensates only large negative DCP offsets and keeps the shadow scale`() throws {
        let ramp = (0 ... 32).map { SIMD3<Float>(repeating: Float($0) / 32) }
        let photo = try session(ramp, identity: RawFileIdentity(model: "ILCE-6700", format: "ARW"))
        for offset in [-0.15, -0.35, -0.80] {
            let data = Synthetic.dcp(
                name: "Camera ST", camera: "Sony ILCE-6700", colorMatrices: [Self.colorMatrix], illuminants: [21],
                forwardMatrices: [Self.forward], toneCurve: [SIMD2(0, 0), SIMD2(0.5, 0.62), SIMD2(1, 1)],
                baselineExposureOffset: offset,
            )
            let dcp = try #require(DCPProfile(data: data))
            let (engine, root) = try engine(with: ["CameraProfiles/Camera ST.dcp": data])
            defer { try? FileManager.default.removeItem(at: root) }
            let ref = BaseLookReference(
                id: BaseLookReference.adobeIDPrefix + dcp.identity,
                version: ProfileLookBake.version,
                name: "Camera ST",
            )
            let profile = try #require(engine.resolveBaseLook(ref, session: photo).calibration)
            let expected: Float = offset == -0.15 ? 0 : (offset == -0.35 ? 0.09 : 0.10)
            #expect(abs(profile.standardLift - expected) < 0.0001)
            let old = try render(photo, look: ref, engine: engine, process: 33)
            let next = try render(photo, look: ref, engine: engine, process: 34)
            #expect(old[0] == next[0])
            #expect(zip(next, next.dropFirst()).allSatisfy { $0.y <= $1.y })
            if expected == 0 {
                #expect(old == next)
            } else {
                #expect(next[5].y > old[5].y)
            }
            let off = ref.withAmount(0)
            #expect(try render(photo, look: off, engine: engine, process: 33) == render(
                photo,
                look: off,
                engine: engine,
                process: 34,
            ))
            #expect(try render(photo, look: ref, engine: engine, process: 33) == old)
        }
    }

    @Test func `S5 broad highlights preserve midtone and warm highlight separation in process 24`() throws {
        let engine = try RedlampEngine(stillTile: 2048)
        let identity = RawFileIdentity(make: "Panasonic", model: "DC-S5", format: "RW2")
        let ramp: [SIMD3<Float>] = [
            .zero, SIMD3(repeating: 0.09), SIMD3(repeating: 0.12),
            SIMD3(0.8, 0.55, 0.4), SIMD3(1, 0.7, 0.5), SIMD3(repeating: 1),
        ]
        let photo = try session(ramp, identity: identity)
        #expect(photo.panasonicHighlightWeight == 1)
        let look = BuiltInBaseLook.color.reference
        let old = try render(photo, look: look, engine: engine, process: 23)
        let result = try render(photo, look: look, engine: engine, process: 24)
        #expect(result[0] == old[0])
        #expect(result[1].y > old[1].y)
        #expect(result[2].y > result[1].y)
        #expect(result[3].x < result[4].x)
        #expect(result[4].x < old[4].x)
        #expect(result[4].x > result[4].y && result[4].y > result[4].z)
        #expect(result[5].max() - result[5].min() < 0.002)
        let linear = BuiltInBaseLook.reproduction.reference
        let reference = try render(photo, look: linear, engine: engine, process: 23)
        #expect(try render(photo, look: linear, engine: engine, process: 24) == reference)
    }

    @Test func `Panasonic Standard rolls off the standalone profile without changing XMP looks`() throws {
        let data = Synthetic.dcp(
            name: "Camera Standard", camera: "Panasonic DC-S5M2X", colorMatrices: [Self.colorMatrix], illuminants: [21],
            forwardMatrices: [Self.forward], toneCurve: [SIMD2(0, 0), SIMD2(0.5, 0.62), SIMD2(1, 1)],
        )
        let dcp = try #require(DCPProfile(data: data))
        let (engine, root) = try engine(with: ["CameraProfiles/Camera Standard.dcp": data])
        defer { try? FileManager.default.removeItem(at: root) }
        let identity = RawFileIdentity(make: "Panasonic", model: "DC-S5M2X", format: "RW2")
        let photo = try session([SIMD3(repeating: 0.9), SIMD3(repeating: 1)], identity: identity)
        var recipe = EditRecipe()
        recipe.baseLook = BaseLookReference(
            id: BaseLookReference.adobeIDPrefix + dcp.identity, version: ProfileLookBake.version,
            name: "Camera Standard",
        )
        var look = engine.resolveBaseLook(recipe.baseLook, session: photo)
        func weight() -> Float {
            DevelopParameters.make(
                recipe: recipe, session: photo, baseLook: look, outputSize: photo.orientedSize,
                encoding: .sRGB, showClipping: false,
            ).params.calibration.w
        }
        #expect(weight() == 1)
        recipe.processVersion = 23
        #expect(weight() == 0)
        recipe.processVersion = 24
        look.amountInTable = true
        #expect(weight() == 0)
        look.amountInTable = false
        look.table = nil
        #expect(weight() == 0)
    }

    @Test func `small lamps and unrelated RAW formats keep the original response`() {
        let size = PixelSize(width: 100, height: 1)
        var info = ImageInfo(
            url: URL(fileURLWithPath: "/test.RW2"), pixelSize: size, isRaw: true, sensorDescription: "synthetic",
        )
        info.make = "Panasonic"
        info.model = "DC-S5M2X"
        info.diagnostics = DecodeDiagnostics(
            identity: RawFileIdentity(make: info.make, model: info.model, format: "RW2"),
            measurements: DecodeMeasurements(black: 512, nominalWhite: 16383, white: 16383),
        )
        func weight(_ count: Int) -> Float {
            let pixels = (0 ..< 100).map { SIMD3<Float>(repeating: $0 < count ? 1 : 0.02) }
            return AnalysisImage(width: 100, height: 1, pixels: pixels).panasonicHighlightWeight(info: info)
        }
        #expect(weight(1) == 0)
        #expect(weight(3) > 0 && weight(3) < 1)
        #expect(weight(10) == 1)
        info.model = "DC-S1"
        #expect(weight(10) == 0)
        info.model = "DC-S5"
        info.diagnostics?.identity.format = "DNG"
        #expect(weight(10) == 0)
    }

    @Test func `default Sony RAW exposure keeps neutral ramps ordered and achromatic`() throws {
        let engine = try RedlampEngine(stillTile: 2048)
        let stops = (-32 ... 8).map { Float($0) / 4 }
        let greys = stops.map { SIMD3<Float>(repeating: 0.18 * exp2($0)) }
        for (model, width, height) in [("ILCE-7M5", 7028, 4688), ("ILCE-7CR", 9566, 6374)] {
            let identity = RawFileIdentity(
                make: "Sony", model: model, format: "ARW", decoder: "sony_ljpeg_load_raw",
                imageSize: PixelSize(width: width, height: height),
            )
            let photo = try session(greys, identity: identity)
            let pixels = try render(photo, look: BuiltInBaseLook.color.reference, engine: engine)
            for (stop, rgb) in zip(stops, pixels) {
                #expect(rgb.max() - rgb.min() <= 0.001, "\(model) \(stop) EV: \(rgb)")
            }
            for (a, b) in zip(pixels, pixels.dropFirst()) {
                #expect(b.y >= a.y)
            }
            #expect(pixels[32].y > pixels[28].y && pixels[32].y < pixels[36].y)
        }
    }

    @Test func `Sony 7M5 lossless mode keeps target anchors and legacy rendering`() throws {
        var identity = RawFileIdentity(
            model: "ILCE-7M5", format: "ARW", decoder: "sony_ljpeg_load_raw",
            imageSize: PixelSize(width: 7028, height: 4688),
        )
        let photo = try session(Self.patches, identity: identity)
        func shoulder(_ photo: ImageSession, _ edit: EditRecipe) -> Float {
            DevelopParameters.make(
                recipe: edit, session: photo, outputSize: photo.orientedSize, encoding: .sRGB, showClipping: false,
            ).params.calibration.y
        }
        let table = ExposureAnchorTable.bundled
        let estimate = try #require(table.anchor(for: photo.info))
        let family = table.anchor(make: "Sony", model: nil, format: "ARW")
        var edit = EditRecipe()
        let lift = ExposureAnchor.typicalStops - ExposureAnchor.lookStops
        #expect(photo.baseExposure(for: edit) == family.stops - lift)
        #expect(shoulder(photo, edit) > 0)
        edit.exposureAnchor = estimate
        #expect(photo.baseExposure(for: edit) == family.stops - lift)
        edit.processVersion = 21
        #expect(photo.baseExposure(for: edit) == estimate.stops - lift)
        #expect(shoulder(photo, edit) == 0)
        edit.processVersion = 22
        edit.exposureAnchor?.source = .target
        #expect(photo.baseExposure(for: edit) == estimate.stops - lift)
        edit.exposureAnchor = nil
        identity.decoder = "sony_arw6_load_raw"
        let reduced = try session(Self.patches, identity: identity)
        #expect(reduced.baseExposure(for: edit) == estimate.stops - lift)
        #expect(shoulder(reduced, edit) == 0)
        identity.decoder = "sony_ljpeg_load_raw"
        identity.imageSize = PixelSize(width: 4640, height: 3088)
        #expect(try !session(Self.patches, identity: identity).usesFullSizeSony7M5)
    }

    @Test func `an Adobe look renders with its profile's matrices and HueSatMap`() throws {
        let map = try HueSatMapTests.map(values: 1, srgb: false)
        let dcpData = Synthetic.dcp(
            name: "Adobe Standard", camera: "Canon EOS R5", colorMatrices: [Self.colorMatrix], illuminants: [21],
            forwardMatrices: [Self.forward],
            hueSatMaps: [Synthetic.HSVTable(
                hues: map.hues,
                saturations: map.saturations,
                values: 1,
                entries: map.entries,
            )],
        )
        let dcp = try #require(DCPProfile(data: dcpData))
        let (engine, root) = try engine(with: ["CameraProfiles/Adobe Standard.dcp": dcpData])
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = try session(Self.patches)
        let reference = BaseLookReference(
            id: BaseLookReference.adobeIDPrefix + dcp.identity, version: ProfileLookBake.version,
            name: "Adobe Standard",
        )
        let rendered = try render(photo, look: reference, engine: engine)

        let toWorking = photo.cameraToWorking
        let profileToWorking = ProfileCalibration(dcp, device: device).cameraToWorking(
            for: EditRecipe(),
            session: photo,
        )
        let toProPhoto = HueSatMaps.workingToProPhoto
        let expected = Self.patches.map { camera in
            let corrected = HueSatMapTests.reference(toProPhoto * (profileToWorking * camera), map)
            return toWorking.inverse * (toProPhoto.inverse * corrected)
        }
        #expect(expected.allSatisfy { $0.min() >= 0 && $0.max() <= 1 }, "\(expected)")
        let wanted = try render(session(expected), look: BuiltInBaseLook.color.reference, engine: engine)
        #expect(HueSatMapTests.worst(rendered, wanted) < 2e-3, "\(rendered) vs \(wanted)")
        // Redlamp's own looks keep the camera's calibration.
        let plain = try render(photo, look: BuiltInBaseLook.color.reference, engine: engine)
        let unprofiled = try render(
            photo,
            look: BuiltInBaseLook.color.reference,
            engine: RedlampEngine(stillTile: 2048),
        )
        #expect(plain == unprofiled)
        #expect(HueSatMapTests.worst(rendered, plain) > 0.01, "the profile should change the colours")
    }

    @Test func `Adobe Color applies once after white balance and before the base curve`() throws {
        let dcp = Synthetic.dcp(
            name: "Adobe Standard", camera: "Canon EOS R5", colorMatrices: [Self.colorMatrix], illuminants: [21],
            forwardMatrices: [Self.forward], toneCurve: [SIMD2(0, 0), SIMD2(0.18, 0.4), SIMD2(1, 1)],
        )
        // An HSV value factor commutes with the camera matrix, but not with this curve.
        // Apply it to the input instead to get an independent, single-application reference.
        // Use one log-grid interval so the two paths interpolate at the same fraction.
        let range = SceneLogEncoding.maximumEV - SceneLogEncoding.minimumEV
        let factor = exp2(-range / Float(ProfileLookBake.tableSize - 1))
        let xmp = Synthetic.xmpLook(name: "Adobe Color", lookTable: .uniform(shift: SIMD3(0, 1, factor)))
        let (engine, root) = try engine(with: ["CameraProfiles/Base.dcp": dcp, "Settings/Color.xmp": xmp])
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try BaseLookReference.adobeIDPrefix + #require(DCPProfile(data: dcp)).identity
        let standard = BaseLookReference(id: id, version: ProfileLookBake.version, name: "Adobe Standard")
        let color = try BaseLookReference(
            id: id + "/" + AdobeLook(xmp: xmp).identity,
            version: ProfileLookBake.version,
            name: "Adobe Color",
        )
        let photo = try session(Self.patches)
        let start = try render(photo, look: standard, engine: engine)
        #expect(try render(photo, look: color.withAmount(0), engine: engine) == start)
        for red in [0.0, 75.0] {
            let gains = SIMD3<Float>(Float(exp2(0.3 * red / 100)), 1, Float(exp2(-0.3 * red / 100)))
            func manual(_ strength: Float) throws -> [SIMD3<Float>] {
                try render(session(Self.patches.map { $0 * gains * strength }), look: standard, engine: engine)
            }
            let one = try render(photo, look: color, engine: engine, balanceShift: red)
            let error = try HueSatMapTests.worst(one, manual(factor))
            #expect(error < 0.004)
            #expect(try HueSatMapTests.worst(one, manual(factor * factor)) > 0.02)
            #expect(try HueSatMapTests.worst(one, manual(1)) > 0.02)
        }
        #expect(try render(photo, look: standard, engine: engine) == start)
    }

    @Test func `an XMP look renders over its base, at its Amount`() throws {
        let dcpData = Synthetic.dcp(
            name: "Adobe Standard", camera: "Canon EOS R5", colorMatrices: [Self.colorMatrix], illuminants: [21],
            forwardMatrices: [Self.forward], toneCurve: [SIMD2(0, 0), SIMD2(0.18, 0.4), SIMD2(1, 1)],
        )
        let lookData = Synthetic.xmpLook(
            name: "Adobe Vivid", lookTable: .uniform(shift: SIMD3(0, 1.4, 1)),
            toneCurve: [SIMD2(0, 0), SIMD2(64, 50), SIMD2(192, 210), SIMD2(255, 255)],
        )
        let dcp = try #require(DCPProfile(data: dcpData))
        let look = try AdobeLook(xmp: lookData)
        let (engine, root) = try engine(with: ["CameraProfiles/Standard.dcp": dcpData, "Settings/Vivid.xmp": lookData])
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = try session(Self.patches)
        let vivid = BaseLookReference(
            id: BaseLookReference.adobeIDPrefix + dcp.identity + "/" + look.identity, version: ProfileLookBake.version,
            name: "Adobe Vivid",
        )
        let standard = BaseLookReference(
            id: BaseLookReference.adobeIDPrefix + dcp.identity, version: ProfileLookBake.version,
            name: "Adobe Standard",
        )
        let full = try render(photo, look: vivid, engine: engine)
        let none = try render(photo, look: vivid.withAmount(0), engine: engine)
        let base = try render(photo, look: standard, engine: engine)
        #expect(none == base, "Amount 0 is the base profile")
        #expect(HueSatMapTests.worst(full, base) > 0.01, "the look changes the colours")
        let double = try render(photo, look: vivid.withAmount(200), engine: engine)
        #expect(HueSatMapTests.worst(double, full) > 0.005)
    }

    @Test func `relative balance and crop vignette compose on a rendering copy and keep both older looks`() throws {
        let dcp = Synthetic.dcp(
            name: "Adobe Standard",
            camera: "Canon EOS R5",
            colorMatrices: [Self.colorMatrix],
            illuminants: [21],
            forwardMatrices: [Self.forward],
        )
        func data(_ extra: [String: String]) -> Data {
            Synthetic.xmpLook(name: "Creative", lookTable: .uniform(shift: SIMD3(0, 1, 1)), settings: extra)
        }
        let xml = data([
            "Exposure2012": "0.25",
            "IncrementalTemperature": "+51",
            "IncrementalTint": "+34",
            "PostCropVignetteStyle": "1",
            "PostCropVignetteAmount": "-8",
            "PostCropVignetteFeather": "70",
            "PostCropVignetteMidpoint": "45",
        ])
        let look = try AdobeLook(xmp: xml)
        #expect(look.leftOut.isEmpty)
        let v1 = try AdobeLook(xmp: data([:]))
        let v2 = try AdobeLook(xmp: data(["Exposure2012": "0.25"]))
        #expect(look.legacyIdentity == v1.identity)
        #expect(look.priorSettingsIdentity == v2.identity)
        let (engine, root) = try engine(with: ["CameraProfiles/Standard.dcp": dcp, "Settings/Creative.xmp": xml])
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = try session(Array(repeating: SIMD3<Float>(repeating: 0.18), count: 12))
        let prefix = try BaseLookReference.adobeIDPrefix + #require(DCPProfile(data: dcp)).identity + "/"
        func reference(_ parsed: AdobeLook, _ version: Int) -> BaseLookReference {
            BaseLookReference(id: prefix + parsed.identity, version: version, name: parsed.name)
        }
        let current = reference(look, 3)
        let profile = engine.resolveBaseLook(current, session: photo)
        #expect(profile.isAvailable)
        let old = engine.resolveBaseLook(reference(v2, 2), session: photo)
        #expect(old.isAvailable && old.balanceOffset == .zero && old.vignette.isEmpty)
        #expect(old.adjustments[.exposure] == 0.25)
        let first = engine.resolveBaseLook(reference(v1, 1), session: photo)
        #expect(first.isAvailable && first.adjustments.isEmpty && first.vignette.isEmpty)
        let pixels = try render(photo, look: current, engine: engine)
        let previous = try render(photo, look: reference(v2, 2), engine: engine)
        #expect(HueSatMapTests.worst(pixels, previous) > 0.001)
        #expect(profile.relativeBalance(amount: 0) == SIMD3<Float>(repeating: 1))
        let gains = profile.relativeBalance(amount: 100)
        #expect(gains.x > 1 && gains.y < 1 && gains.z < 1)
        var edit = EditRecipe()
        edit.baseLook = current.withAmount(50)
        let copy = profile.applyingProfile(to: edit)
        #expect(copy[.vignetteAmount] == -4 && copy[.vignetteFeather] == 70 && copy[.vignetteMidpoint] == 45)
        #expect(edit[.vignetteAmount] == 0 && edit[.vignetteFeather] == 50)
        let unsupported = try AdobeLook(xmp: data(["PostCropVignetteStyle": "2", "PostCropVignetteAmount": "-8"]))
        #expect(!unsupported.leftOut.isEmpty && unsupported.vignette.isEmpty)
    }

    func rawSettings(_ values: [ParameterID: Double]) throws -> BaseLookRegistry.Resolved {
        let data = Synthetic.dcp(
            name: "Adobe Standard", camera: "Canon EOS R5", colorMatrices: [Self.colorMatrix], illuminants: [21],
            forwardMatrices: [Self.forward],
        )
        let dcp = try #require(DCPProfile(data: data))
        return BaseLookRegistry.Resolved(
            parameters: .identity,
            table: nil,
            tableSize: 0,
            isAvailable: true,
            calibration: ProfileCalibration(dcp, device: device),
            amountInTable: true,
            adjustments: values,
        )
    }

    @Test func `paired profile compression attenuates only its matching positive shadow range`() throws {
        var look = try rawSettings([.shadows: 18, .highlights: -12])
        var edit = EditRecipe()
        edit[.shadows] = -9
        edit[.highlights] = 2
        edit.processVersion = 34
        #expect(look.applyingProfile(to: edit)[.shadows] == 9)
        edit.processVersion = 35
        for amount in [0.0, 50, 100, 200] {
            edit.baseLook = edit.baseLook.withAmount(amount)
            let copy = look.applyingProfile(to: edit)
            #expect(copy[.shadows] == -9 + amount / 100 * 10)
            #expect(copy[.highlights] == 2 - amount / 100 * 12)
            #expect(edit[.shadows] == -9)
        }
        edit.baseLook = edit.baseLook.withAmount(100)
        look.adjustments[.highlights] = 0
        #expect(look.applyingProfile(to: edit)[.shadows] == 9)
        look.adjustments[.highlights] = -12
        look.calibration = nil
        #expect(look.applyingProfile(to: edit)[.shadows] == 9)
    }

    @Test func `profile exposure and positive shadow lift share their overlapping range`() throws {
        var look = try rawSettings([.shadows: 21, .exposure: 0.2])
        var edit = EditRecipe()
        edit[.exposure] = -1
        edit[.shadows] = 5
        edit.processVersion = 35
        #expect(look.applyingProfile(to: edit)[.shadows] == 26)
        edit.processVersion = 36
        for amount in [0.0, 50, 100, 200, 0] {
            edit.baseLook = edit.baseLook.withAmount(amount)
            let result = look.applyingProfile(to: edit)
            #expect(result[.shadows] == 5 + 8.5 * amount / 100)
            #expect(abs(result[.exposure] + 1 - 0.2 * amount / 100) < 0.0001)
            #expect(edit[.shadows] == 5)
        }
        edit.baseLook = edit.baseLook.withAmount(100)
        look.adjustments[.exposure] = -0.5
        #expect(look.applyingProfile(to: edit)[.shadows] == 26)
        look.adjustments[.exposure] = 1
        #expect(look.applyingProfile(to: edit)[.shadows] == 5)
        look.adjustments[.shadows] = -12
        #expect(look.applyingProfile(to: edit)[.shadows] == -7)
    }

    @Test func `paired profile shoulder spans both midtone bands only on calibrated colour looks`() throws {
        var look = try rawSettings([.curveLights: -20, .curveHighlights: -33, .curveDarks: 3])
        var edit = EditRecipe()
        edit[.curveDarks] = 6
        edit[.curveLights] = 15
        edit.processVersion = 36
        let old = look.applyingProfile(to: edit)
        #expect(old[.curveDarks] == 9 && old[.curveLights] == -5)
        edit.processVersion = 37
        for amount in [0.0, 50, 100, 200, 0] {
            edit.baseLook = edit.baseLook.withAmount(amount)
            let result = look.applyingProfile(to: edit)
            #expect(result[.curveDarks] == 6 - 7 * amount / 100)
            #expect(result[.curveLights] == 15 - 30 * amount / 100)
            #expect(result[.curveHighlights] == -33 * amount / 100)
            #expect(result[.curveShadows] == 0)
            #expect(edit[.curveLights] == 15)
        }
        edit.baseLook = edit.baseLook.withAmount(100)
        look.adjustments[.curveHighlights] = -8
        look.adjustments[.curveDarks] = nil
        #expect(look.applyingProfile(to: edit)[.curveDarks] == 2)
        look.adjustments[.curveHighlights] = 8
        #expect(look.applyingProfile(to: edit)[.curveDarks] == 6)
        look.adjustments[.curveHighlights] = -33
        look.calibration = nil
        #expect(look.applyingProfile(to: edit)[.curveDarks] == 6)
    }

    @Test func `monochrome gray ramp stays neutral and ordered with paired profile reductions`() throws {
        let dcp = Synthetic.dcp(
            name: "Adobe Standard",
            camera: "Canon EOS R5",
            colorMatrices: [Self.colorMatrix],
            illuminants: [21],
            forwardMatrices: [Self.forward],
        )
        let data = Synthetic.xmpLook(
            name: "Mono Ramp",
            grayscale: true,
            lookTable: .uniform(shift: SIMD3(0, 1, 1)),
            settings: ["ParametricLights": "-20", "ParametricHighlights": "-33"],
        )
        let (engine, root) = try engine(with: ["CameraProfiles/Standard.dcp": dcp, "Settings/Mono.xmp": data])
        defer { try? FileManager.default.removeItem(at: root) }
        let parsed = try AdobeLook(xmp: data)
        let prefix = try BaseLookReference.adobeIDPrefix + #require(DCPProfile(data: dcp)).identity + "/"
        let ref = BaseLookReference(id: prefix + parsed.identity, version: 2, name: parsed.name)
        let photo = try session([Float(0.01), 0.05, 0.1, 0.2, 0.4, 0.6, 0.85].map { SIMD3(repeating: $0) })
        let resolved = engine.resolveBaseLook(ref, session: photo)
        #expect(resolved.isAvailable && resolved.parameters.isMonochrome)
        #expect(resolved.adjustments[.curveLights] == -20)
        let pixels = try render(photo, look: ref, engine: engine)
        let legacy = try render(photo, look: ref, engine: engine, process: 36)
        #expect(pixels == legacy)
        for p in pixels {
            #expect(p.max() - p.min() < 0.001)
        }
        for (lo, hi) in zip(pixels, pixels.dropFirst()) {
            #expect(lo.x < hi.x)
        }
    }

    @Test func `profile tone settings move a grey ramp without touching saved sliders or old looks`() throws {
        let dcp = Synthetic.dcp(
            name: "Adobe Standard",
            camera: "Canon EOS R5",
            colorMatrices: [Self.colorMatrix],
            illuminants: [21],
            forwardMatrices: [Self.forward],
        )
        let fields: [(String, ParameterID, Double)] = [
            ("Exposure2012", .exposure, 0.5), ("Contrast2012", .contrast, 25), ("Highlights2012", .highlights, -36),
            ("Shadows2012", .shadows, 31), ("Clarity2012", .clarity, 32), ("Whites2012", .whites, -15), (
                "Blacks2012",
                .blacks,
                15,
            ),
        ]
        var files = ["CameraProfiles/Standard.dcp": dcp]
        for (name, _, value) in fields {
            files["Settings/" + name + ".xmp"] = Synthetic.xmpLook(
                name: name,
                lookTable: .uniform(shift: SIMD3(0, 1, 1)),
                settings: [name: String(value)],
            )
        }
        let (engine, root) = try engine(with: files)
        defer { try? FileManager.default.removeItem(at: root) }
        let ramp: [SIMD3<Float>] = [0.01, 0.04, 0.10, 0.18, 0.35, 0.55, 0.8, 0.98].map { SIMD3(repeating: $0) }
        let photo = try session(ramp)
        for (name, parameter, value) in fields {
            let parsed = try AdobeLook(xmp: #require(files["Settings/" + name + ".xmp"]))
            let prefix = try BaseLookReference.adobeIDPrefix + #require(DCPProfile(data: dcp)).identity + "/"
            let current = BaseLookReference(id: prefix + parsed.identity, version: 2, name: name)
            let legacy = try BaseLookReference(id: prefix + #require(parsed.legacyIdentity), name: name)
            let baseline = try render(photo, look: legacy, engine: engine)
            let adjusted = try render(photo, look: current, engine: engine)
            #expect(try render(photo, look: current.withAmount(0), engine: engine) == baseline)
            #expect(adjusted.allSatisfy { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite })
            #expect(HueSatMapTests.worst(adjusted, baseline) > 0.0001, "\(name)")
            let delta = zip(adjusted, baseline).map { $0.y - $1.y }
            if parameter == .contrast || parameter == .clarity {
                #expect(try #require(delta.min()) < 0 && delta.max()! > 0)
            } else {
                #expect(value > 0 ? delta.max()! > 0 : delta.min()! < 0, "\(name)")
            }
            var edit = EditRecipe()
            edit.baseLook = current.withAmount(50)
            let profile = engine.resolveBaseLook(current, session: photo)
            #expect(profile.applyingProfile(to: edit)[parameter] == value / 2)
            #expect(edit[parameter] == 0)
        }
    }

    @Test func `colour and monochrome profile mixers isolate hues and leave no state after switching`() throws {
        let dcp = Synthetic.dcp(
            name: "Adobe Standard",
            camera: "Canon EOS R5",
            colorMatrices: [Self.colorMatrix],
            illuminants: [21],
            forwardMatrices: [Self.forward],
        )
        let color = Synthetic.xmpLook(
            name: "Paint",
            lookTable: .uniform(shift: SIMD3(0, 1, 1)),
            settings: ["SaturationAdjustmentOrange": "-80", "HueAdjustmentRed": "15"],
        )
        let mono = Synthetic.xmpLook(
            name: "Sky",
            grayscale: true,
            lookTable: .uniform(shift: SIMD3(0, 1, 1)),
            settings: ["GrayMixerBlue": "60"],
        )
        let (engine, root) = try engine(with: [
            "CameraProfiles/Standard.dcp": dcp,
            "Settings/Paint.xmp": color,
            "Settings/Sky.xmp": mono,
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let prefix = try BaseLookReference.adobeIDPrefix + #require(DCPProfile(data: dcp)).identity + "/"
        let photo = try session([
            SIMD3(0.8, 0.02, 0.01),
            SIMD3(0.78, 0.2, 0.01),
            SIMD3(0.05, 0.17, 0.78),
            SIMD3(repeating: 0.35),
        ])
        var original: [SIMD3<Float>] = []
        for data in [color, mono, color] {
            let parsed = try AdobeLook(xmp: data)
            #expect(parsed.leftOut.isEmpty)
            let reference = BaseLookReference(id: prefix + parsed.identity, version: 2, name: parsed.name)
            let legacy = try BaseLookReference(id: prefix + #require(parsed.legacyIdentity), name: parsed.name)
            let actual = try render(photo, look: reference, engine: engine)
            let baseline = try render(photo, look: legacy, engine: engine)
            let diff = zip(actual, baseline).map { simd_abs($0 - $1).max() }
            #expect(diff[3] < 0.001)
            if parsed.convertsToGrayscale {
                #expect(diff[2] > 0.001 && diff[0] < 0.001)
            } else {
                #expect(diff[1] > 0.001 && diff[2] < 0.001)
                if !original.isEmpty {
                    #expect(original == actual)
                }
                original = actual
            }
        }
    }

    @Test func `profile split toning scales chroma, mixes across zero and respects curve pivots`() throws {
        let look = try AdobeLook(xmp: Synthetic.xmpLook(
            name: "Split",
            lookTable: .uniform(shift: SIMD3(0, 1, 1)),
            settings: [
                "ParametricHighlights": "-32",
                "ParametricShadowSplit": "30",
                "ParametricMidtoneSplit": "50",
                "SplitToningShadowHue": "350",
                "SplitToningShadowSaturation": "20",
                "SplitToningBalance": "10",
            ],
        ))
        #expect(look.leftOut.isEmpty)
        let resolved = BaseLookRegistry.Resolved(
            parameters: .identity,
            table: nil,
            tableSize: 0,
            isAvailable: true,
            adjustments: look.adjustments,
        )
        var edit = EditRecipe()
        edit.baseLook = edit.baseLook.withAmount(50)
        let half = resolved.applyingProfile(to: edit)
        #expect(half[.gradeShadowsHue] == 350 && half[.gradeShadowsSaturation] == 10)
        #expect(half[.curveHighlights] == -16 && half[.curveSplitMidtones] == 50)
        #expect(abs(half[.curveSplitShadows] - 27.5) <= 0.5)
        edit[.gradeShadowsHue] = 10
        edit[.gradeShadowsSaturation] = 10
        let combined = resolved.applyingProfile(to: edit)
        #expect(combined[.gradeShadowsHue] < 1 || combined[.gradeShadowsHue] > 359)
        #expect(combined[.gradeShadowsSaturation] > 19)
        #expect(edit[.gradeShadowsHue] == 10)
    }

    @Test func `channel curves distinguish profiles with the same tables and scale with Amount`() throws {
        let data = Synthetic.xmpLook(
            name: "Tint",
            baseProfile: nil,
            toneCurve: [SIMD2(0, 0), SIMD2(128, 180), SIMD2(255, 255)],
        )
        func channel(_ suffix: String) throws -> AdobeLook {
            let xml = String(decoding: data, as: UTF8.self)
                .replacingOccurrences(of: "ToneCurvePV2012", with: "ToneCurvePV2012" + suffix)
            return try AdobeLook(xmp: Data(xml.utf8))
        }
        let green = try channel("Green")
        #expect(green.leftOut.isEmpty && green.channelCurves[1]?.count == 3)
        #expect(try green.identity != channel("Blue").identity)
        let bake = ProfileLookBake(base: nil, look: green)
        let grey = SIMD3<Float>(repeating: 0.5)
        let zero = try #require(bake.table(amount: 0)).sample(grey)
        let half = try #require(bake.table(amount: 50)).sample(grey)
        let full = try #require(bake.table(amount: 100)).sample(grey)
        #expect(simd_abs(zero - grey).max() < 0.001)
        #expect(full.y > half.y && half.y > zero.y && full.y > full.x && full.y > full.z)
    }

    @Test func `a bitmap without EXIF takes a creative XMP without a DCP and never borrows a raw calibration`() throws {
        let data = Synthetic.xmpLook(
            name: "Print",
            baseProfile: nil,
            group: "Print",
            supportsAmount: true,
            rgbTable: .grid(divisions: 9, primaries: 0, encoding: 0) { $0 * 0.5 },
            settings: ["SupportsOutputReferred": "True"],
        )
        let (engine, root) = try engine(with: ["Settings/Print.xmp": data])
        defer { try? FileManager.default.removeItem(at: root) }
        let size = Self.patchSize
        let decoded = DecodedImage(
            width: size, height: size, layout: .linearSRGBHalf,
            samples: Array(repeating: Float16(0.4).bitPattern, count: size * size * 4),
            blackLevels: [0, 0, 0], whiteLevel: 1, asShotMultipliers: SIMD3(1, 1, 1),
            cameraToSRGB: [1, 0, 0, 0, 1, 0, 0, 0, 1], xyzToCamera: nil, orientation: 0, baselineExposure: 0,
            info: ImageInfo(
                url: URL(fileURLWithPath: "/test.jpg"),
                pixelSize: PixelSize(width: size, height: size),
                isRaw: false,
                sensorDescription: "JPEG",
            ),
        )
        let bitmap = try SessionBuilder(device: device, queue: queue, kernels: kernels).build(decoded)
        let id = try AdobeLook(xmp: data).identity
        let reference = BaseLookReference(
            id: BaseLookReference.adobeIDPrefix + "bitmap/" + id,
            version: ProfileLookBake.version,
            name: "Print",
        )
        let plain = try render(bitmap, look: BuiltInBaseLook.color.reference, engine: engine)
        #expect(try render(bitmap, look: reference.withAmount(0), engine: engine) == plain)
        let resolved = engine.resolveBaseLook(reference, session: bitmap)
        #expect(resolved.isAvailable && resolved.calibration == nil && resolved.tableSpace == .displayRec2020)
        let full = try render(bitmap, look: reference, engine: engine)
        let half = try render(bitmap, look: reference.withAmount(50), engine: engine)
        #expect(HueSatMapTests.worst(full, plain.map { $0 * 0.5 }) < 0.003)
        #expect(HueSatMapTests.worst(half, plain.map { $0 * 0.75 }) < 0.003)
        let raw = try session(Self.patches)
        #expect(!engine.resolveBaseLook(reference, session: raw).isAvailable)

        let dcp = Synthetic.dcp(
            name: "Adobe Standard",
            camera: "Canon EOS R5",
            colorMatrices: [Self.colorMatrix],
            illuminants: [21],
            forwardMatrices: [Self.forward],
        )
        let look = Synthetic.xmpLook(
            name: "Sync",
            baseProfile: nil,
            group: "Print",
            supportsAmount: true,
            lookTable: .uniform(shift: SIMD3(0, 1, 1)),
            settings: ["Contrast2012": "18", "SupportsOutputReferred": "True"],
        )
        let (sync, folder) = try self.engine(with: ["CameraProfiles/Standard.dcp": dcp, "Settings/Sync.xmp": look])
        defer { try? FileManager.default.removeItem(at: folder) }
        let parsed = try AdobeLook(xmp: look)
        let prefix = BaseLookReference.adobeIDPrefix
        let base = try #require(DCPProfile(data: dcp)).identity
        let camera = BaseLookReference(id: prefix + base + "/" + parsed.identity, version: 2, name: "Sync")
        let jpg = BaseLookReference(id: prefix + "bitmap/" + parsed.identity, version: 2, name: "Sync")
        var samples = Set<[SIMD3<Float>]>()
        for amount: Double in [0, 50, 100, 150, 200] {
            let start = try render(raw, look: camera.withAmount(amount), engine: sync)
            samples.insert(start)
            #expect(sync.resolveBaseLook(camera.withAmount(amount), session: bitmap).calibration == nil)
            let transferred = try render(bitmap, look: camera.withAmount(amount), engine: sync)
            #expect(try render(bitmap, look: jpg.withAmount(amount), engine: sync) == transferred)
            #expect(sync.resolveBaseLook(jpg.withAmount(amount), session: raw).calibration != nil)
            #expect(try render(raw, look: jpg.withAmount(amount), engine: sync) == start)
        }
        #expect(samples.count == 5)
    }

    @Test func `a look chosen over another camera's profile renders over this camera's`() throws {
        func standard(_ camera: String, shift: Float) -> Data {
            Synthetic.dcp(
                name: "Adobe Standard", camera: camera, colorMatrices: [Self.colorMatrix], illuminants: [21],
                forwardMatrices: [Self.forward], toneCurve: [SIMD2(0, 0), SIMD2(0.18, 0.35), SIMD2(1, 1)],
                baselineExposureOffset: Double(shift) / 100,
            )
        }
        let r5 = standard("Canon EOS R5", shift: 10), r6 = standard("Canon EOS R6", shift: 20)
        let colorData = Synthetic.xmpLook(name: "Adobe Color", lookTable: .uniform(shift: SIMD3(8, 1.2, 1)))
        let faithful = Synthetic.xmpLook(
            name: "Camera Faithful",
            camera: "Canon EOS R5",
            lookTable: .uniform(shift: SIMD3(2, 1, 1)),
        )
        let (engine, root) = try engine(with: [
            "CameraProfiles/R5.dcp": r5, "CameraProfiles/R6.dcp": r6, "Settings/Color.xmp": colorData,
            "Settings/Faithful.xmp": faithful,
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let (dcp5, dcp6) = try (#require(DCPProfile(data: r5)), #require(DCPProfile(data: r6)))
        let color = try AdobeLook(xmp: colorData)
        func reference(_ dcp: DCPProfile, look: AdobeLook? = nil, name: String) -> BaseLookReference {
            BaseLookReference(
                id: BaseLookReference.adobeIDPrefix + dcp.identity + (look.map { "/" + $0.identity } ?? ""),
                version: ProfileLookBake.version, name: name,
            )
        }
        let photo = try session(Self.patches, model: "EOS R6")
        let own = try render(photo, look: reference(dcp6, look: color, name: "Adobe Color"), engine: engine)
        #expect(try render(photo, look: reference(dcp5, look: color, name: "Adobe Color"), engine: engine) == own)
        let ownStandard = try render(photo, look: reference(dcp6, name: "Adobe Standard"), engine: engine)
        #expect(try render(photo, look: reference(dcp5, name: "Adobe Standard"), engine: engine) == ownStandard)
        // The R5's own profile never calibrates the R6's photo, even once registered.
        _ = try render(session(Self.patches), look: reference(dcp5, name: "Adobe Standard"), engine: engine)
        #expect(try render(photo, look: reference(dcp5, name: "Adobe Standard"), engine: engine) == ownStandard)
        // A look made for the R5 alone has nothing to go over on the R6: Redlamp's look stands in.
        let r5Only = try reference(dcp5, look: AdobeLook(xmp: faithful), name: "Camera Faithful")
        #expect(!engine.resolveBaseLook(r5Only, session: photo).isAvailable)
    }

    @Test func `where the profile isn't on this Mac, Redlamp's look of the same name stands in`() throws {
        let (engine, root) = try engine(with: [:])
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = try session(Self.patches)
        let missing = BaseLookReference(
            id: BaseLookReference.adobeIDPrefix + "00112233aabbccdd/8899aabbccddeeff",
            name: "Adobe Vivid",
        )
        #expect(!engine.canRender(missing))
        let resolved = engine.resolveBaseLook(missing, session: photo)
        #expect(!resolved.isAvailable && resolved.calibration == nil)
        #expect(try render(photo, look: missing, engine: engine) == render(
            photo,
            look: BuiltInBaseLook.vivid.reference,
            engine: engine,
        ))
    }

    @Test func `a missing Panasonic profile uses its stand-in's complete tone response`() throws {
        let engine = try RedlampEngine(stillTile: 2048)
        let identity = RawFileIdentity(make: "Panasonic", model: "DC-S5M2X", format: "RW2")
        let photo = try session([SIMD3(repeating: 0.1), SIMD3(1, 0.7, 0.5), SIMD3(repeating: 1)], identity: identity)
        try #require(photo.panasonicHighlightWeight == 1)
        for name in ["Adobe Color", "Camera Standard", "Adobe Neutral"] {
            let missing = BaseLookReference(id: BaseLookReference.adobeIDPrefix + "00112233", name: name)
            let standIn = try #require(missing.adobeStandIn)
            #expect(!engine.resolveBaseLook(missing, session: photo).isAvailable)
            for version in [23, 24] {
                let actual = try render(photo, look: missing, engine: engine, process: version)
                let expected = try render(photo, look: standIn.reference, engine: engine, process: version)
                #expect(actual == expected, "Missing \(name) at process \(version)")
            }
        }
    }

    // MARK: - The menu's list

    @Test func `highlight gain follows scene contrast and ignores isolated black and white points`() {
        func gain(_ levels: [Float], scale: Float = 1) -> Float {
            AnalysisImage(width: levels.count, height: 1, pixels: levels.map {
                SIMD3<Float>(repeating: $0 * scale)
            }).adobeHighlightGain()
        }
        let narrow = [[Float]](repeating: [0.125, 0.25], count: 16).flatMap(\.self)
        let wide = [[Float]](repeating: [0.015625, 0.25], count: 16).flatMap(\.self)
        #expect(gain(narrow) == gain([0] + narrow + [1]))
        #expect(gain(narrow) < gain(wide))
        #expect(abs(gain(wide) - gain(wide, scale: 0.5)) < 0.0001)
        let extreme = [[Float]](repeating: [0, 1], count: 16).flatMap(\.self)
        #expect(gain(extreme) == 2.22)
    }

    @Test func `Adobe RAW expands positive highlights without changing saved edits or negative highlights`(
    ) async throws {
        let standard = Synthetic.dcp(
            name: "Adobe Standard", camera: "Canon EOS R5", colorMatrices: [Self.colorMatrix], illuminants: [21],
            forwardMatrices: [Self.forward], toneCurve: [SIMD2(0, 0), SIMD2(0.5, 0.62), SIMD2(1, 1)],
        )
        let color = Synthetic.xmpLook(name: "Adobe Color", lookTable: .uniform(shift: SIMD3(8, 1.2, 1)))
        let (engine, root) = try engine(with: ["CameraProfiles/R5.dcp": standard, "Settings/Color.xmp": color])
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = try session([Float(0), 0.001, 0.06, 0.14, 0.25, 0.5, 1].map { SIMD3(repeating: $0) })
        let looks = await engine.cameraProfileLooks(make: "Canon", model: "EOS R5")
        try #require(looks.count == 2)
        for look in looks {
            let current = look.reference
            let saved = try #require(look.priorToneReference)
            #expect(current.version == 4 && saved.version == 1 && current.id == saved.id)
            #expect(engine.resolveBaseLook(saved, session: photo).isAvailable)
            for value in [-35.0, 0] {
                let before = try render(photo, look: saved, engine: engine, highlights: value)
                let after = try render(photo, look: current, engine: engine, highlights: value)
                #expect(before == after)
            }
            let old = try render(photo, look: saved, engine: engine, highlights: 35)
            let raised = try render(photo, look: current, engine: engine, highlights: 35)
            let full = try render(photo, look: current, engine: engine, highlights: 100)
            #expect(raised[0] == old[0])
            #expect(raised[3].y > old[3].y + 0.005)
            #expect(full[3].y > raised[3].y)
            let off = try render(photo, look: current.withAmount(0), engine: engine, highlights: 35)
            let priorOff = try render(photo, look: saved.withAmount(0), engine: engine, highlights: 35)
            #expect(off == priorOff)
            let reopened = try render(photo, look: saved, engine: engine, highlights: 35)
            #expect(old == reopened)
        }
    }

    @Test func `process 26 expands only the positive midtone ramp in contrasty Adobe RAW edits`() async throws {
        let standard = Synthetic.dcp(
            name: "Adobe Standard", camera: "Canon EOS R5", colorMatrices: [Self.colorMatrix], illuminants: [21],
            forwardMatrices: [Self.forward], toneCurve: [SIMD2(0, 0), SIMD2(0.5, 0.62), SIMD2(1, 1)],
        )
        let (engine, root) = try engine(with: ["CameraProfiles/R5.dcp": standard])
        defer { try? FileManager.default.removeItem(at: root) }
        let profiles = await engine.cameraProfileLooks(make: "Canon", model: "EOS R5")
        let profile = try #require(profiles.first)
        let patches: [Float] = [0, 0.001, 0.008, 0.016, 0.032, 0.06, 0.1, 0.18, 0.4, 0.7, 1]
        let wide = try session(patches.map { SIMD3(repeating: $0) })
        let narrow = try session([Float(0.04), 0.06, 0.08, 0.12].map { SIMD3(repeating: $0) })
        let look = profile.reference
        let prior = try #require(profile.priorToneReference)
        func frame(_ image: ImageSession, _ reference: BaseLookReference, _ version: Int, _ value: Double) throws
            -> [SIMD3<Float>] {
            try render(image, look: reference, engine: engine, process: version, highlights: value)
        }
        for value in [-100.0, -35, 0] {
            let before = try frame(wide, look, 25, value)
            #expect(try frame(wide, look, 26, value) == before)
        }
        for value in [35.0, 100] {
            for (image, reference) in [(narrow, look), (wide, prior), (wide, look.withAmount(0))] {
                let before = try frame(image, reference, 25, value)
                #expect(try frame(image, reference, 26, value) == before)
            }
            let before = try frame(wide, look, 25, value)
            let after = try frame(wide, look, 26, value)
            #expect(after[0] == before[0])
            #expect(after.last == before.last)
            #expect(after[4].y > before[4].y + 0.001)
            for (darker, brighter) in zip(after, after.dropFirst()) {
                #expect(darker.y <= brighter.y)
            }
            #expect(try frame(wide, look, 25, value) == before)
        }
    }

    @Test func `negative Highlights keep the order and texture of a neutral ramp`() async throws {
        let standard = Synthetic.dcp(
            name: "Adobe Standard", camera: "Canon EOS R5", colorMatrices: [Self.colorMatrix], illuminants: [21],
            forwardMatrices: [Self.forward], toneCurve: [SIMD2(0, 0), SIMD2(0.5, 0.62), SIMD2(1, 1)],
        )
        let (engine, root) = try engine(with: ["CameraProfiles/R5.dcp": standard])
        defer { try? FileManager.default.removeItem(at: root) }
        let profiles = await engine.cameraProfileLooks(make: "Canon", model: "EOS R5")
        let look = try #require(profiles.first).reference
        let ramp = try session((1 ... 32).map { SIMD3<Float>(repeating: Float($0) / 40) })
        var previous = try render(ramp, look: look, engine: engine)
        for value in [-35.0, -100] {
            let current = try render(ramp, look: look, engine: engine, highlights: value)
            for (before, after) in zip(previous, current) {
                for channel in 0 ..< 3 {
                    #expect(after[channel] <= before[channel] + 0.001)
                }
            }
            for (left, right) in zip(current, current.dropFirst()) {
                #expect(right.y >= left.y)
                if left.y > 0.05, right.y < 0.95 {
                    #expect(right.y > left.y)
                }
            }
            #expect(current[20].y < previous[20].y)
            previous = current
        }
    }

    @Test func `process 28 keeps the black and white endpoints when opening regional shadows`() async throws {
        let standard = Synthetic.dcp(
            name: "Adobe Standard", camera: "Canon EOS R5", colorMatrices: [Self.colorMatrix], illuminants: [21],
            forwardMatrices: [Self.forward], toneCurve: [SIMD2(0, 0), SIMD2(0.5, 0.62), SIMD2(1, 1)],
        )
        let (engine, root) = try engine(with: ["CameraProfiles/R5.dcp": standard])
        defer { try? FileManager.default.removeItem(at: root) }
        let profiles = await engine.cameraProfileLooks(make: "Canon", model: "EOS R5")
        let profile = try #require(profiles.first)
        let look = profile.reference
        let prior = try #require(profile.priorToneReference)
        let levels: [Float] = [0, 0.001, 0.002, 0.006, 0.012, 0.024, 0.05, 0.1, 0.2, 0.4, 0.8, 1]
        let wide = try session(levels.map { SIMD3(repeating: $0) })
        let flat = try session([Float(0.03), 0.04, 0.05].map { SIMD3(repeating: $0) })
        var previous: [SIMD3<Float>] = []
        for value in [-100.0, -35, 0, 35, 100] {
            let old = try render(wide, look: look, engine: engine, process: 27, shadows: value)
            let frame = try render(wide, look: look, engine: engine, process: 28, shadows: value)
            #expect(frame.first == old.first)
            #expect(frame.last == old.last)
            if value == 0 {
                #expect(frame == old)
            }
            if value == 35 {
                #expect(frame[6].y > old[6].y)
            }
            if value == -35 {
                #expect(frame[6].y < old[6].y)
            }
            for (a, b) in zip(frame, frame.dropFirst()) {
                #expect(a.y <= b.y)
            }
            for (a, b) in zip(previous, frame) {
                #expect(a.y <= b.y)
            }
            previous = frame
            for (image, reference) in [(flat, look), (wide, prior), (wide, look.withAmount(0))] {
                let before = try render(image, look: reference, engine: engine, process: 27, shadows: value)
                let after = try render(image, look: reference, engine: engine, process: 28, shadows: value)
                #expect(before == after)
            }
        }
    }

    @Test func `a camera's looks are listed in Lightroom's groups, each over its base`() throws {
        let standard = Synthetic.dcp(
            name: "Adobe Standard",
            camera: "Canon EOS R5",
            colorMatrices: [Self.colorMatrix],
            illuminants: [21],
        )
        let faithful = Synthetic.dcp(
            name: "Camera Faithful", camera: "Canon EOS R5", colorMatrices: [Self.colorMatrix], illuminants: [21],
            lookTable: .uniform(shift: SIMD3(1, 1, 1)),
        )
        let table = Synthetic.HSVTable.uniform(shift: SIMD3(3, 1, 1))
        let root = FileManager.default.temporaryDirectory.appending(path: "adobe-groups-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let files: [String: Data] = [
            "Shared/CameraProfiles/Adobe Standard/Canon EOS R5 Adobe Standard.dcp": standard,
            "Shared/CameraProfiles/Camera/Canon EOS R5/Canon EOS R5 Camera Faithful.dcp": faithful,
            "Shared/Settings/Adobe/Profiles/Adobe Raw/Adobe Monochrome.xmp": Synthetic.xmpLook(
                name: "Adobe Monochrome", grayscale: true, lookTable: table, settings: ["Clarity2012": "+8"],
            ),
            "Shared/Settings/Adobe/Profiles/Adobe Raw/Adobe Color.xmp": Synthetic.xmpLook(
                name: "Adobe Color", lookTable: table.with(shift: 4),
            ),
            "Shared/Settings/Adobe/Profiles/Creative/B&W 01.xmp": Synthetic.xmpLook(
                name: "B&W 01", baseProfile: nil, group: "B&W", lookTable: table.with(shift: 5),
            ),
            "Shared/Settings/Adobe/Profiles/Creative/Over Neutral.xmp": Synthetic.xmpLook(
                name: "Needs Neutral", baseProfile: "Camera Neutral", group: "Modern", lookTable: table.with(shift: 6),
            ),
        ]
        for (path, data) in files {
            let url = root.appending(path: path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true,
            )
            try data.write(to: url)
        }
        let library = CameraProfileLibrary(locations: .init(
            cameraRaw: root.appending(path: "Shared"),
            userCameraRaw: nil,
        ))
        let looks = CameraProfileLooks(library: library, device: device)
        let entries = looks.looks(make: "Canon", model: "EOS R5", refresh: true).found
        #expect(entries.map(\.descriptor.reference.name) == [
            "Adobe Color", "Adobe Monochrome", "Adobe Standard", "Camera Faithful", "B&W 01",
        ])
        #expect(entries.map(\.descriptor.group) == [.adobeRaw, .adobeRaw, .adobeRaw, .cameraMatching, .creative("B&W")])
        let standardID = try #require(entries.first { $0.descriptor.reference.name == "Adobe Standard" }).look.reference
            .id
        let color = try #require(entries.first)
        #expect(color.look.reference.id.hasPrefix(standardID + "/") && color.look.amountInTable)
        #expect(color.look.reference.contentHash == nil && color.look.reference.staysOnThisMac)
        let monochrome = try #require(entries.first { $0.descriptor.reference.name == "Adobe Monochrome" })
        #expect(monochrome.descriptor.isMonochrome && monochrome.look.parameters.isMonochrome)
        #expect(monochrome.look.bake.look?.adjustments[.clarity] == 8)
        #expect(entries.flatMap(\.descriptor.leftOut).isEmpty)
        #expect(looks.looks(make: "Canon", model: "EOS R6", refresh: true).found.isEmpty)

        // Files chosen through the library, by any engine sharing it, are found without a refresh.
        let chosen = root.appending(path: "Grain.xmp")
        try Synthetic.xmpLook(name: "Grain", baseProfile: nil, cluster: nil, lookTable: table.with(shift: 9))
            .write(to: chosen)
        #expect(looks.looks(make: "Canon", model: "EOS R5", refresh: false).found.count == entries.count)
        library.setChosen([chosen])
        #expect(looks.looks(make: "Canon", model: "EOS R5", refresh: false).found.count == entries.count + 1)

        // A profile taken off the Mac is gone at the next listing, with the looks over it.
        let source = root.appending(path: "Shared/CameraProfiles/Adobe Standard")
        let parked = root.appending(path: "parked")
        try FileManager.default.moveItem(at: source, to: parked)
        let after = looks.looks(make: "Canon", model: "EOS R5", refresh: true)
        #expect(after.found.map(\.descriptor.reference.name) == ["Camera Faithful"])
        #expect(Set(after.gone.map(\.name)) == ["Adobe Color", "Adobe Monochrome", "Adobe Standard", "B&W 01", "Grain"])
        let registry = try BaseLookRegistry(device: device)
        entries.forEach { registry.register($0.look) }
        registry.unregister(after.gone)
        #expect(!registry.canRender(color.look.reference) && registry.canRender(after.found[0].look.reference))
        try FileManager.default.moveItem(at: parked, to: source)
        let restored = looks.looks(make: "Canon", model: "EOS R5", refresh: true)
        restored.found.forEach { registry.register($0.look) }
        #expect(registry.canRender(color.look.reference) && registry.canRender(monochrome.look.reference))
    }

    @Test func `a camera's looks are listed without opening a photo, as its photos render them`() async throws {
        let standard = Synthetic.dcp(
            name: "Adobe Standard", camera: "Canon EOS R5", colorMatrices: [Self.colorMatrix], illuminants: [21],
            forwardMatrices: [Self.forward],
        )
        let color = Synthetic.xmpLook(name: "Adobe Color", lookTable: .uniform(shift: SIMD3(8, 1.2, 1)))
        let (engine, root) = try engine(with: ["CameraProfiles/R5.dcp": standard, "Settings/Color.xmp": color])
        defer { try? FileManager.default.removeItem(at: root) }
        let looks = await engine.cameraProfileLooks(make: "Canon", model: "EOS R5")
        #expect(looks.map(\.reference.name) == ["Adobe Color", "Adobe Standard"])
        // A catalog names the camera as its EXIF does, the make repeated.
        #expect(await engine.cameraProfileLooks(make: "Canon", model: "Canon EOS R5") == looks)
        #expect(await engine.cameraProfileLooks(make: "Canon", model: "EOS R6").isEmpty)
        let photo = try session(Self.patches)
        for look in looks {
            let resolved = engine.resolveBaseLook(look.reference, session: photo)
            #expect(resolved.isAvailable && resolved.calibration != nil, "\(look.reference.name)")
        }
        let unprofiled = try RedlampEngine(stillTile: 2048)
        #expect(await unprofiled.cameraProfileLooks(make: "Canon", model: "EOS R5").isEmpty)
    }
}

private extension SyntheticCameraProfiles.HSVTable {
    func with(shift: Float) -> Self {
        var copy = self
        copy.entries = entries.enumerated().map { $0.offset % 3 == 0 ? shift : $0.element }
        return copy
    }
}
