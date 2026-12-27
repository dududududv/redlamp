// B026. One photo per process, isolated from the user's library. See noise-native.sh.
import Foundation
import ImageIO
import RedlampEngine
import RedlampEngineAPI
import RedlampServices

private struct Source: ImageDecoding {
    let image: DecodedImage
    func decode(_ url: URL) throws -> DecodedImage {
        guard url == image.info.url else { throw BayerFailure.unsupported }
        return image
    }
}

private struct Sample {
    let raw: DecodedImage
    let x, y: Int
    let directory: URL

    init(_ url: URL, directory: URL) throws {
        let raw = try ImageDecoder.decode(url)
        let x, y: Int
        self.directory = directory
        guard [0, 1].contains(raw.orientation) else { throw BayerFailure.unsupported }
        switch (raw.info.model, raw.info.iso) {
        case ("ILCE-7M5", 8000): (x, y) = (2420, 2380)
        case ("ILCE-7M5", 800): (x, y) = (2530, 1770)
        case ("ILCE-7M5", 100): (x, y) = (2780, 1990)
        case ("ILCE-7CR", 5000): (x, y) = (4050, 2240)
        default: (x, y) = ((raw.width - 1280) / 4 * 2, (raw.height - 800) / 4 * 2)
        }
        guard let model = raw.info.model, let iso = raw.info.iso, iso > 0, iso < 1_000_000,
              directory.lastPathComponent == "\(model)-\(Int(iso))" else { throw BayerFailure.unsupported }
        self.raw = raw
        self.x = x
        self.y = y
    }

    func benchmark(modelURL: URL) throws {
        let tile = try SensorTile(raw, left: x - 128, top: y - 112)
        let start = DispatchTime.now().uptimeNanoseconds
        let model = try PMRID(url: modelURL)
        let loaded = DispatchTime.now().uptimeNanoseconds
        var times = [Double]()
        var first = [Quad]()
        for i in 0 ..< 6 {
            let t = DispatchTime.now().uptimeNanoseconds
            let output = try autoreleasepool { try tile.denoise(with: model) }
            times.append(Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6)
            if i == 0 {
                first = output
            } else if first != output {
                throw BayerFailure.invalidPrediction
            }
        }
        print("load", Double(loaded - start) / 1e6, "first", times[0], "median", times.dropFirst().sorted()[2], "PASS")
    }

    func run(_ url: URL) -> TileResult {
        TileResult.process(raw, left: x - 128, top: y - 112, modelURL: url)
    }

    func render(_ result: TileResult, name: String, alternate: Bool = false) async throws -> Data {
        let engine = try RedlampEngine(decoder: Source(image: result.image), lensProfiles: .user)
        let info = try await engine.open(raw.info.url)
        guard let wb = info.asShotWhiteBalance,
              let sliders = result.sliders else { throw BayerFailure.invalidCalibration }
        var recipe = EditRecipe()
        recipe.whiteBalanceMode = alternate ? .custom : .asShot
        recipe[.temperature] = alternate ? (wb.temperature > 5000 ? 3400 : 7500) : wb.temperature
        recipe[.tint] = wb.tint
        recipe[.noiseLuminance] = sliders.luminance
        recipe[.noiseColor] = sliders.color
        recipe.crop = CropRect(
            left: Double(x) / Double(raw.width),
            top: Double(y) / Double(raw.height),
            right: Double(x + 1280) / Double(raw.width),
            bottom: Double(y + 800) / Double(raw.height),
        )
        let image = try await engine.renderStill(StillRequest(
            recipe: recipe,
            colorSpace: .displayP3,
            bitsPerComponent: 16,
            purpose: .export,
        ))
        guard image.width == 1280, image.height == 800, image.bytesPerRow == 1280 * 8,
              let bytes = image.dataProvider?.data as Data? else { throw BayerFailure.wrongCrop }
        if !name.isEmpty {
            try bytes.write(to: directory.appending(path: name + ".rgba16"))
            guard let target = CGImageDestinationCreateWithURL(
                directory.appending(path: name + ".png") as CFURL,
                "public.png" as CFString,
                1,
                nil,
            )
            else { throw BayerFailure.wrongCrop }
            CGImageDestinationAddImage(target, image, nil)
            guard CGImageDestinationFinalize(target) else { throw BayerFailure.wrongCrop }
        }
        return bytes
    }

    func verify(modelURL: URL) async throws {
        let tile = try SensorTile(raw, left: x - 128, top: y - 112)
        let identity = try tile.replacing(raw, with: tile.pixels)
        guard identity.samples == raw.samples else { throw BayerFailure.invalidCalibration }
        let direct = TileResult(image: raw, fallback: BayerFailure.unsupported)
        let reference = try await render(direct, name: "iso")
        let absent = run(directory.appending(path: "absent.mlmodelc"))
        let corrupt = run(directory.appending(path: "bad.mlmodelc"))
        let nan = TileResult.process(raw, left: tile.left, top: tile.top) { tile in
            var values = tile.pixels
            values[values.count - 1].w = .nan
            return values
        }
        let short = TileResult.process(raw, left: tile.left, top: tile.top) { _ in [] }
        var balanced = raw
        balanced.balancedInCamera = true
        guard (try? SensorTile(balanced, left: tile.left, top: tile.top)) == nil,
              (try? SensorTile(raw, left: tile.left + 1, top: tile.top)) == nil,
              (try? PMRID.Scale(.quantization)) == nil else { throw BayerFailure.invalidCalibration }
        for failure in [absent, corrupt, nan, short] {
            guard failure.fallback != nil, failure.image.samples == raw.samples,
                  failure.sliders?.luminance == raw.info.suggestedNoiseReduction?.luminance,
                  failure.sliders?.color == raw.info.suggestedNoiseReduction?.color
            else { throw BayerFailure.invalidPrediction }
            let fallback = try await render(failure, name: "")
            guard fallback == reference else { throw BayerFailure.invalidPrediction }
        }
        let result = run(modelURL)
        if let error = result.fallback {
            throw error
        }
        let rendered = try await render(result, name: "guided")
        let shifted = try await render(result, name: "", alternate: true)
        guard result.image.asShotMultipliers == raw.asShotMultipliers, rendered != shifted, rendered != reference
        else { throw BayerFailure.invalidPrediction }
        print(
            raw.info.model ?? "-",
            raw.info.iso ?? 0,
            "levels",
            raw.blackLevels,
            raw.whiteLevel,
            "PASS",
        )
    }
}

@main enum Check {
    static func main() async {
        do { try await check() }
        catch {
            print("B026 failed", error)
            exit(1)
        }
    }

    static func check() async throws {
        let args = CommandLine.arguments
        guard args.count == 4 else { throw BayerFailure.wrongCrop }
        let levels = try Levels(black: [128, 256, 384, 512], white: 16383)
        let under = Quad(127, 255, 383, 511)
        guard levels.normalize(levels.black) == .zero, levels.normalize(Quad(repeating: 16383)) == Quad(repeating: 1),
              levels.normalize(under).max() < 0, levels.restore(levels.normalize(under)) == under
        else { throw BayerFailure.invalidCalibration }
        guard (try? Levels(black: [0, 0, 0, 1024], white: 1024)) == nil else { throw BayerFailure.invalidCalibration }
        let directory = URL(fileURLWithPath: args[1], isDirectory: true)
        let bad = directory.appending(path: "bad.mlmodelc/weights")
        try FileManager.default.createDirectory(at: bad, withIntermediateDirectories: true)
        try Data([0]).write(to: bad.appending(path: "weight.bin"))
        let sample = try Sample(URL(fileURLWithPath: args[3]), directory: directory)
        let url = URL(fileURLWithPath: args[2])
        if ProcessInfo.processInfo.environment["B026_SENSOR_ONLY"] == "1" {
            try sample.benchmark(modelURL: url)
        } else {
            try await sample.verify(modelURL: url)
        }
    }
}
