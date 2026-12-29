import Foundation
import Metal
import RedlampEngineAPI
import RedlampKernels
import RedlampServices
import simd
import Testing
@testable import RedlampEngine

/// Linear raws the camera white-balanced already, as LibRaw says of Sony's YCbCr ARWs and Nikon's
/// small raws. Balanced again, every one of them opened pink (#480). From process 18 (raw
/// revision 4) they're balanced once, and edits made before render as they did.
@Suite(.enabled(if: MTLCreateSystemDefaultDevice() != nil))
struct InCameraBalanceTests {
    /// The as-shot multipliers of an A7 IV's lossless compressed M raw, shot in daylight.
    static let asShot = SIMD3<Double>(2.368, 1, 1.773)
    /// Adobe's colour matrix for a typical Sony body (XYZ to camera), scaled.
    static let sony = [0.7374, -0.2389, -0.0551, -0.5435, 1.3162, 0.2519, -0.1006, 0.1795, 0.6552]
    /// A grey card in camera RGB, before white balance.
    static let card = SIMD3<Float>(repeating: 0.25) / SIMD3<Float>(asShot)
    /// The black and white levels LibRaw gives Sony's YCbCr ARWs.
    static let black: Float = 1024
    static let white: Float = 17536

    let device: any MTLDevice
    let queue: any MTLCommandQueue
    let kernels: KernelLibrary

    init() throws {
        device = try #require(MTLCreateSystemDefaultDevice())
        queue = try #require(device.makeCommandQueue())
        kernels = try KernelLibrary(device: device)
    }

    @Test func `a raw the camera balanced opens as the same raw unbalanced`() throws {
        let balanced = try session(Self.card * SIMD3<Float>(Self.asShot), balancedInCamera: true)
        let unbalanced = try session(Self.card, balancedInCamera: false)
        let pixel = balanced.analysis.pixel(x: 8, y: 8)
        #expect(simd_reduce_max(simd_abs(pixel - SIMD3(repeating: 0.25))) < 0.001, "the card is grey: \(pixel)")
        #expect(simd_reduce_max(simd_abs(pixel - unbalanced.analysis.pixel(x: 8, y: 8))) < 0.001)
        let rendered = try render(balanced), expected = try render(unbalanced)
        #expect(simd_reduce_max(simd_abs(rendered - expected)) < 0.002, "\(rendered), unbalanced \(expected)")
    }

    @Test func `Auto white balance keeps a grey card's as-shot balance`() throws {
        let session = try session(Self.card * SIMD3<Float>(Self.asShot), balancedInCamera: true)
        let model = try #require(session.colorModel)
        let auto = ImageAnalysis.autoWhiteBalance(session: session, model: model)
        let asShot = model.whiteBalance(forMultipliers: Self.asShot)
        #expect(abs(auto.temperature - asShot.temperature) < 30, "\(auto), as shot \(asShot)")
        #expect(abs(auto.tint - asShot.tint) < 1, "\(auto), as shot \(asShot)")
    }

    @Test func `the white balance picker rejects unusable light and out of bounds coordinates`() throws {
        let invalid: [SIMD3<Float>] = [.zero, SIMD3(repeating: 0.001), SIMD3(repeating: 1), SIMD3(0.8, 0.02, 0.02)]
        for value in invalid {
            let photo = try session(value, balancedInCamera: true)
            let model = try #require(photo.colorModel)
            #expect(ImageAnalysis.whiteBalance(session: photo, model: model, at: SIMD2(0.5, 0.5)) == nil)
        }
        for balanced in [false, true] {
            let photo = try session(balanced ? SIMD3(repeating: 0.25) : Self.card, balancedInCamera: balanced)
            let model = try #require(photo.colorModel)
            let shot = try #require(photo.info.asShotWhiteBalance)
            for x: Double in [.nan, .infinity, -0.1, 1.1] {
                #expect(ImageAnalysis.whiteBalance(session: photo, model: model, at: SIMD2(x, 0)) == nil)
            }
            for x: Double in [0, 0.5, 1] {
                let wb = try #require(ImageAnalysis.whiteBalance(session: photo, model: model, at: SIMD2(x, x)))
                #expect(abs(wb.temperature - shot.temperature) < 30)
                #expect(abs(wb.tint - shot.tint) < 1)
            }
        }
    }

    @Test func `picking a tinted grey improves neutrality on both raw balance paths`() throws {
        let surface = SIMD3<Float>(0.26, 0.25, 0.225)
        for balanced in [false, true] {
            let color = balanced ? surface : surface / SIMD3<Float>(Self.asShot)
            let photo = try session(color, balancedInCamera: balanced)
            let model = try #require(photo.colorModel)
            let wb = try #require(ImageAnalysis.whiteBalance(session: photo, model: model, at: SIMD2(0.5, 0.5)))
            var edit = EditRecipe()
            edit.whiteBalanceMode = .custom
            edit[.temperature] = wb.temperature
            edit[.tint] = wb.tint
            let corrected = SIMD3<Double>(surface) * photo.whiteBalanceRatio(for: edit)
            #expect(corrected.max() - corrected.min() < 0.005)
        }
    }

    @Test func `picker ignores isolated coloured reflections without averaging competing light sources`() throws {
        let white = SIMD3<Float>(0.42, 0.30, 0.23)
        let other = SIMD3<Float>(0.22, 0.3, 0.5)
        func pick(_ pixels: [SIMD3<Float>]) -> SIMD3<Double>? {
            ImageAnalysis.sampledNeutral(AnalysisImage(width: 5, height: 5, pixels: pixels), at: SIMD2(0.5, 0.5))
        }
        let cast = (0 ..< 25).map { $0 < 5 ? other : white * (Float($0) / 25) }
        let clean = try #require(pick(cast))
        #expect(abs(clean - SIMD3<Double>(white / white.y)).max() < 0.0001)
        #expect(pick((0 ..< 25).map { $0 < 12 ? other : white }) == nil)
        #expect(pick((0 ..< 25).map { $0 < 12 ? .zero : white }) == nil)
    }

    @Test func `coloured light and a single bright patch cannot set a global white`() throws {
        let amber = SIMD3<Float>(0.75, 0.30, 0.08)
        let photo = try session(amber, balancedInCamera: true)
        let model = try #require(photo.colorModel)
        let shot = try #require(photo.info.asShotWhiteBalance)
        #expect(ImageAnalysis.autoWhiteBalance(session: photo, model: model) == shot)
        var pixels = [SIMD3<Float>](repeating: amber, count: 64)
        pixels[1] = SIMD3(0.34, 0.33, 0.31)
        pixels[2] = SIMD3(repeating: 1)
        pixels[3] = SIMD3(repeating: 0.01)
        let frame = AnalysisImage(width: 8, height: 8, pixels: pixels)
        #expect(ImageAnalysis.neutralEstimate(frame) == nil)
    }

    /// Synthetic version of the B011 portraits beside a yellow barrier. Change the
    /// framing without changing the light. Neither skin nor paint is a white reference.
    @Test(arguments: [true, false])
    func `Auto keeps skin stable as a yellow foreground fills the frame`(balancedInCamera: Bool) throws {
        let width = 64, height = 96
        let skin = SIMD3<Float>(0.44, 0.30, 0.24)
        let barrier = SIMD3<Float>(0.78, 0.65, 0.15)
        let dark = SIMD3<Float>(repeating: 0.013)
        for top in [48, 72, 96] {
            var samples = [UInt16]()
            for y in 0 ..< height {
                for x in 0 ..< width {
                    let face = (24 ..< 40).contains(x) && (16 ..< 40).contains(y)
                    let balanced = face ? skin : (y >= top ? barrier : dark)
                    let camera = balancedInCamera ? balanced : balanced / SIMD3<Float>(Self.asShot)
                    for c in 0 ..< 3 {
                        samples.append(UInt16((Self.black + camera[c] * (Self.white - Self.black)).rounded()))
                    }
                }
            }
            let photo = try session(raw(
                width: width, height: height, samples: samples, balancedInCamera: balancedInCamera,
            ))
            let model = try #require(photo.colorModel)
            let auto = ImageAnalysis.autoWhiteBalance(session: photo, model: model)
            #expect(auto == photo.info.asShotWhiteBalance)
            var edit = EditRecipe()
            edit.whiteBalanceMode = .auto
            edit[.temperature] = auto.temperature
            edit[.tint] = auto.tint
            #expect(photo.whiteBalanceRatio(for: edit) == SIMD3<Double>(repeating: 1))
        }
    }

    @Test func `distributed neutral patches beat brightly coloured paint`() throws {
        let card = SIMD3<Float>(0.324, 0.3, 0.285)
        let pixels = (0 ..< 64).map { $0 % 4 == 0 ? card : SIMD3<Float>(0.85, 0.23, 0.04) }
        let frame = AnalysisImage(width: 8, height: 8, pixels: pixels)
        let estimate = try #require(ImageAnalysis.neutralEstimate(frame))
        #expect(abs(estimate - SIMD3<Double>(1.08, 1, 0.95)).max() < 1e-5)
        let photo = try session(card, balancedInCamera: true)
        let model = try #require(photo.colorModel)
        let auto = ImageAnalysis.autoWhiteBalance(session: photo, model: model)
        let result = SIMD3<Double>(card) * model.multipliers(for: auto) / Self.asShot
        #expect(result.max() - result.min() < 0.001)
    }

    @Test func `competing illuminants preserve the original balance`() throws {
        func split(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> AnalysisImage {
            AnalysisImage(width: 8, height: 8, pixels: (0 ..< 64).map { $0.isMultiple(of: 2) ? a : b })
        }
        // The deep casts do not qualify as neutrals at all.
        let strong = split(SIMD3(0.33, 0.30, 0.27), SIMD3(0.27, 0.30, 0.33))
        #expect(ImageAnalysis.neutralEstimate(strong) == nil)
        // The milder casts qualify separately, yet neither agrees with the midpoint.
        let warm = SIMD3<Float>(0.324, 0.30, 0.282)
        let cool = SIMD3<Float>(0.282, 0.30, 0.32)
        #expect(try #require(ImageAnalysis.neutralEstimate(split(warm, warm))).x > 1)
        #expect(try #require(ImageAnalysis.neutralEstimate(split(cool, cool))).x < 1)
        let mixed = try #require(ImageAnalysis.neutralEstimate(split(warm, cool)))
        #expect(mixed == SIMD3(repeating: 1))
    }

    @Test func `switching to Custom keeps native gains until a control moves`() throws {
        let photo = try session(Self.card, balancedInCamera: false)
        let shot = try #require(photo.info.asShotWhiteBalance)
        var edit = EditRecipe()
        edit.whiteBalanceMode = .custom
        edit[.temperature] = shot.temperature
        edit[.tint] = shot.tint
        let identity = SIMD3<Double>(repeating: 1)
        #expect(photo.whiteBalanceRatio(for: edit) == identity)
        edit.processVersion = 22
        #expect(!photo.usesAsShotBalance(for: edit))
        let model = try #require(photo.colorModel)
        #expect(photo.whiteBalanceRatio(for: edit) == model.multipliers(for: shot) / Self.asShot)
        edit.processVersion = 23
        edit[.temperature] += 50
        let warm = photo.whiteBalanceRatio(for: edit)
        #expect(warm.x > warm.z)
        edit[.temperature] = shot.temperature
        edit[.tint] += 1
        #expect(photo.whiteBalanceRatio(for: edit) != identity)
    }

    // MARK: - Edits made before process 18

    /// The photo opens at the current revision and keeps its raw source, so an edit at process 17
    /// renders from a variant built at the third, balanced twice, pixel for pixel as the raw renders
    /// without the camera's mark, which is how Redlamp took it then.
    @Test func `an edit at process 17 renders the raw balanced twice, as it did`() throws {
        let engine = try RedlampEngine()
        let grey = Self.card * SIMD3<Float>(Self.asShot)
        let photo = try session(grey, balancedInCamera: true)
        let unmarked = try session(grey, balancedInCamera: false)
        #expect(photo.rawSource != nil && unmarked.rawSource == nil)
        var recipe = EditRecipe()
        recipe.processVersion = 17
        let twice = try engine.revisions.session(for: recipe, base: photo).analysis.pixel(x: 8, y: 8)
        #expect(simd_reduce_max(simd_abs(twice - 0.25 * SIMD3<Float>(Self.asShot))) < 0.002, "balanced twice: \(twice)")
        let request = RenderRequest(recipe: recipe, targetSize: photo.orientedSize, generation: 0)
        let older = try HighlightReconstructionTests.pixels(engine.renderFrame(request, session: photo))
        let before = try HighlightReconstructionTests.pixels(engine.renderFrame(request, session: unmarked))
        #expect(older == before)
        #expect(engine.revisions.variantsBuilt == 1)
        recipe.processVersion = 18
        #expect(try engine.revisions.session(for: recipe, base: photo) === photo)
    }

    /// A photo opened for an edit made before process 18 is built as Redlamp built it then, its
    /// noise measured on the balanced samples. Moved to 18, the edit renders from a variant
    /// balanced once, its noise measured before the camera's balance, as the photo opened at 18
    /// renders it.
    @Test func `an edit moved to process 18 renders balanced once from a photo opened for 17`() throws {
        let engine = try RedlampEngine()
        let photo = try session(noisyCard(balancedInCamera: true), revision: .third)
        let unmarked = try session(noisyCard(balancedInCamera: false), revision: .third)
        let current = try session(noisyCard(balancedInCamera: true))
        #expect(photo.rawSource != nil)
        #expect(photo.noise == unmarked.noise && photo.noise != current.noise, "\(photo.noise), \(current.noise)")
        var recipe = EditRecipe()
        recipe.processVersion = 17
        #expect(try engine.revisions.session(for: recipe, base: photo) === photo)
        recipe.processVersion = 18
        let variant = try engine.revisions.session(for: recipe, base: photo)
        #expect(variant !== photo && variant.noise == current.noise)
        let request = RenderRequest(recipe: recipe, targetSize: current.orientedSize, generation: 0)
        let moved = try HighlightReconstructionTests.pixels(engine.renderFrame(request, session: photo))
        let opened = try HighlightReconstructionTests.pixels(engine.renderFrame(request, session: current))
        #expect(moved == opened)
        #expect(engine.revisions.variantsBuilt == 1)
    }

    // MARK: - Helpers

    /// A flat 32 x 32 linear raw of `color`.
    func session(_ color: SIMD3<Float>, balancedInCamera: Bool) throws -> ImageSession {
        let pixel = (0 ..< 3).map { UInt16((Self.black + color[$0] * (Self.white - Self.black)).rounded()) }
        return try session(raw(
            width: 32, height: 32, samples: (0 ..< 32 * 32).flatMap { _ in pixel }, balancedInCamera: balancedInCamera,
        ))
    }

    /// Flat 16 x 16 patches of random greys as the camera balanced them, with Poisson–Gaussian
    /// noise from before its balance, which scales each channel's noise with its multiplier.
    func noisyCard(balancedInCamera: Bool) -> DecodedImage {
        let (width, height, a, b): (Int, Int, Float, Float) = (512, 512, 4e-4, 4e-6)
        var random = SeededRandom(seed: 480)
        let patches = (0 ..< (width / 16) * (height / 16)).map { _ in 0.05 + 0.75 * random.uniform() }
        let multipliers = SIMD3<Float>(Self.asShot)
        var samples = [UInt16](repeating: 0, count: width * height * 3)
        for y in 0 ..< height {
            for x in 0 ..< width {
                for channel in 0 ..< 3 {
                    let signal = patches[(y / 16) * (width / 16) + x / 16] / multipliers[channel]
                    let value = (signal + (a * signal + b).squareRoot() * random.gaussian()) * multipliers[channel]
                    let level = Self.black + value * (Self.white - Self.black)
                    samples[(y * width + x) * 3 + channel] = UInt16(min(max(level, 0), 65535).rounded())
                }
            }
        }
        return raw(width: width, height: height, samples: samples, balancedInCamera: balancedInCamera)
    }

    func raw(width: Int, height: Int, samples: [UInt16], balancedInCamera: Bool) -> DecodedImage {
        var decoded = DecodedImage(
            width: width, height: height, layout: .linearRGB, samples: samples,
            blackLevels: [Self.black, Self.black, Self.black], whiteLevel: Self.white, asShotMultipliers: Self.asShot,
            cameraToSRGB: [1, 0, 0, 0, 1, 0, 0, 0, 1], xyzToCamera: Self.sony, orientation: 0, baselineExposure: 0,
            info: ImageInfo(
                url: URL(fileURLWithPath: "/ILCE-7M4.ARW"), pixelSize: PixelSize(width: width, height: height),
                isRaw: true, sensorDescription: "synthetic",
            ),
        )
        decoded.balancedInCamera = balancedInCamera
        return decoded
    }

    func session(_ decoded: DecodedImage, revision: RawRevision = .current) throws -> ImageSession {
        try SessionBuilder(device: device, queue: queue, kernels: kernels).build(decoded, revision: revision)
    }

    /// The centre of `session` rendered at As Shot.
    func render(_ session: ImageSession) throws -> SIMD3<Float> {
        let frame = try RedlampEngine().renderFrame(
            RenderRequest(recipe: EditRecipe(), targetSize: session.orientedSize, generation: 0), session: session,
        )
        IOSurfaceLock(frame.surface, .readOnly, nil)
        defer { IOSurfaceUnlock(frame.surface, .readOnly, nil) }
        let row = (IOSurfaceGetBaseAddress(frame.surface) + 16 * IOSurfaceGetBytesPerRow(frame.surface))
            .assumingMemoryBound(to: Float16.self)
        return SIMD3(Float(row[16 * 4]), Float(row[16 * 4 + 1]), Float(row[16 * 4 + 2]))
    }
}

/// xorshift64* with Box–Muller, so tests are reproducible.
private struct SeededRandom {
    var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state ^= state >> 12
        state ^= state << 25
        state ^= state >> 27
        return state &* 2_685_821_657_736_338_717
    }

    mutating func uniform() -> Float {
        Float(next() >> 40) / Float(1 << 24)
    }

    mutating func gaussian() -> Float {
        let u1 = max(uniform(), 1e-7)
        return (-2 * log(u1)).squareRoot() * cos(2 * .pi * uniform())
    }
}
