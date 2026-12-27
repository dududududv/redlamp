import Foundation
import RedlampEngineAPI

/// A read-only index of local Lensfun data. No DB is bundled, fetched, or written.
/// Prefer the photographer's Redlamp folder, otherwise reuse LightCraft or a system install.
/// Data and model definitions: https://github.com/lensfun/lensfun/tree/master/data/db
struct LensfunDatabase: Sendable {
    static let local: LensfunDatabase = {
        let support = URL.applicationSupportDirectory
        let locations = [
            support.appending(path: "Redlamp/Lensfun"),
            support.appending(path: "LightCraft/lensfun"),
            URL(fileURLWithPath: "/opt/homebrew/share/lensfun/version_1"),
            URL(fileURLWithPath: "/usr/local/share/lensfun/version_1"),
        ]
        for url in locations {
            let database = LensfunDatabase(directory: url)
            if !database.lenses.isEmpty {
                return database
            }
        }
        return LensfunDatabase()
    }()

    private var cameras: [String: Set<Body>] = [:]
    private var lenses: [String: [Lens]] = [:]

    private init() {}

    init(directory: URL) {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey],
        )) ?? []
        for file in files where file.pathExtension.lowercased() == "xml" {
            guard let meta = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]),
                  meta.isRegularFile == true, meta.isSymbolicLink != true, let size = meta.fileSize,
                  size <= 8 << 20, let data = try? Data(contentsOf: file),
                  data.range(of: Data("<!ENTITY".utf8)) == nil else { continue }
            let reader = Reader()
            let parser = XMLParser(data: data)
            parser.shouldResolveExternalEntities = false
            parser.delegate = reader
            guard parser.parse() else { continue }
            for body in reader.cameras {
                let make = key(body.maker), model = key(body.model)
                guard !make.isEmpty, !model.isEmpty, !body.mounts.isEmpty else { continue }
                cameras[make + ":" + model, default: []].insert(body)
            }
            for lens in reader.lenses {
                let name = key(lens.model)
                let maker = key(lens.maker)
                guard !name.isEmpty, !maker.isEmpty else { continue }
                let short = name.hasPrefix(maker) ? String(name.dropFirst(maker.count)) : name
                for alias in Set([name, short, maker + short]) {
                    lenses[alias, default: []].append(lens)
                }
            }
        }
    }

    private func key(_ name: String) -> String {
        name.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "." }
    }

    /// Conservative matching: lens names alone can be ambiguous across mounts and sensor sizes.
    func match(_ info: ImageInfo) -> (option: LensProfileOption, correction: LensCorrection)? {
        guard info.isRaw, let name = info.lens, let focal = info.focalLength, focal.isFinite, focal > 0,
              let candidates = lenses[key(name)] else { return nil }
        let bodies = [(info.make, info.model), (info.canonicalMake, info.canonicalModel)]
        // A second file or canonical alias must not silently win by load order.
        var records = Set<Body>()
        for (make, model) in bodies {
            guard let make, let model, let found = cameras[key(make) + ":" + key(model)] else { continue }
            records.formUnion(found)
        }
        guard records.count == 1, let body = records.first, let crop = info.cropFactor ?? body.crop, crop.isFinite,
              crop > 0 else { return nil }
        let matches = candidates.filter {
            !$0.mounts.isDisjoint(with: body.mounts) && $0.crop > 0 && $0.crop <= crop * 1.05
        }.sorted { abs($0.crop - crop) < abs($1.crop - crop) }
        guard let best = matches.first, matches.dropFirst().first?.crop != best.crop,
              var correction = best.table(focal: focal, aperture: info.aperture, crop: crop) else { return nil }
        let file = "lensfun-" + key(best.maker) + "-" + key(best.model) + "-" + String(best.crop)
        let option = LensProfileOption(
            make: best.maker,
            model: best.model,
            name: best.model,
            fileName: file,
            folder: .lensfun,
        )
        correction.profileFileName = file
        correction.profileFolder = .lensfun
        correction.profileProcess = LCPProfileLibrary.widerMatchingProcess
        return (option, correction)
    }

    private struct Body: Sendable, Hashable {
        var maker = ""
        var model = ""
        var mounts: Set<String> = []
        var crop: Double?

        static func == (lhs: Body, rhs: Body) -> Bool {
            lhs.mounts == rhs.mounts && lhs.crop == rhs.crop
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(mounts)
            hasher.combine(crop)
        }
    }

    private struct Lens: Sendable {
        var maker = ""
        var model = ""
        var mounts: Set<String> = []
        var crop = 0.0
        var aspect = 1.5
        var rectilinear = true
        var distortion: [Double: SIMD4<Double>] = [:]
        var fringes: [Double: SIMD3<Double>] = [:]
        var shading: [Double: [Double: SIMD4<Double>]] = [:]

        mutating func add(_ element: String, _ attributes: [String: String]) {
            func number(_ key: String, _ fallback: Double = 0) -> Double {
                guard let value = attributes[key] else { return fallback }
                return Double(value) ?? .nan
            }
            let f = number("focal")
            guard f.isFinite, f > 0 else { return }
            switch (element, attributes["model"]) {
            // Coefficients for the radius ratio in ascending powers of r (poly5 uses r^4).
            case ("distortion", "ptlens"):
                let a = number("a"), b = number("b"), c = number("c")
                distortion[f] = SIMD4(1 - a - b - c, c, b, a)
            case ("distortion", "poly3"):
                let k = number("k1")
                distortion[f] = SIMD4(1 - k, 0, k, 0)
            case ("distortion", "poly5"):
                distortion[f] = SIMD4(1, 0, number("k1"), 0)
                fourth[f] = number("k2")
            case ("tca", "linear"):
                fringes[f] = SIMD3(number("kr", 1), 1, number("kb", 1))
            case ("tca", "poly3"):
                fringes[f] = SIMD3(number("vr", 1), 1, number("vb", 1))
                linear[f] = SIMD3(number("cr"), 0, number("cb"))
                quadratic[f] = SIMD3(number("br"), 0, number("bb"))
            case ("vignetting", "pa"):
                let stop = number("aperture"), distance = number("distance")
                guard stop.isFinite, stop > 0, distance.isFinite,
                      distance > (shading[f]?[stop]?.w ?? -1) else { return }
                shading[f, default: [:]][stop] = SIMD4(number("k1"), number("k2"), number("k3"), distance)
            default: break
            }
        }

        var fourth: [Double: Double] = [:]
        var linear: [Double: SIMD3<Double>] = [:]
        var quadratic: [Double: SIMD3<Double>] = [:]

        /// Linear interpolation between measured focal lengths, in stops for aperture.
        private func interpolate<T: SIMD>(_ values: [Double: T], at x: Double) -> T? where T.Scalar == Double {
            guard let low = values.keys.filter({ $0 <= x }).max() ?? values.keys.min(),
                  let high = values.keys.filter({ $0 >= x }).min() ?? values.keys.max(),
                  let a = values[low], let b = values[high] else { return nil }
            return low == high ? a : a + (b - a) * T(repeating: (x - low) / (high - low))
        }

        func table(focal: Double, aperture: Double?, crop sensor: Double) -> LensCorrection? {
            guard rectilinear, aspect >= 1, aspect <= 4 else { return nil }
            let samples = Array(distortion.keys) + Array(fringes.keys) + Array(shading.keys)
            guard let start = samples.min(), let end = samples.max(),
                  focal >= start * 0.95, focal <= end * 1.05 else { return nil }
            let d = interpolate(distortion, at: focal)
            let fourthOrder = interpolate(distortion.mapValues { _ in SIMD2<Double>.zero }.merging(
                fourth.mapValues { SIMD2($0, 0) }, uniquingKeysWith: { _, new in new },
            ), at: focal)?.x ?? 0
            let tca = interpolate(fringes, at: focal)
            let b = interpolate(quadratic, at: focal) ?? .zero
            let c = interpolate(linear, at: focal) ?? .zero
            var vignette: SIMD4<Double>?
            if let aperture, aperture.isFinite, aperture > 0 {
                let stops = shading.compactMapValues { samples in
                    let keys = samples.map { (log2($0.key), $0.value) }
                    return interpolate(Dictionary(keys, uniquingKeysWith: { a, _ in a }), at: log2(aperture))
                }
                vignette = interpolate(stops, at: focal)
            }
            guard d != nil || tca != nil || vignette != nil else { return nil }

            // Lensfun's distortion unit is half the short side, shading uses half the
            // diagonal. Redlamp samples directly at half-diagonal radii, without a refit.
            let radii = (0 ... 128).map { Double($0) / 128 }
            var scales: [SIMD3<Double>] = []
            var gains: [Double] = []
            var previous = SIMD3<Double>(repeating: -1)
            for radius in radii {
                let u = radius * crop / sensor
                if d != nil || tca != nil {
                    let r = u * hypot(1, aspect)
                    let k = d ?? SIMD4(1, 0, 0, 0)
                    let warp = (((fourthOrder * r + k.w) * r + k.z) * r + k.y) * r + k.x
                    let green = r * warp
                    let scale = ((b * green + c) * green + (tca ?? SIMD3(repeating: 1))) * warp
                    guard scale.min() > 0.5, scale.max() < 2, (scale * radius - previous).min() > 0 else { return nil }
                    previous = scale * radius
                    scales.append(scale)
                }
                if let v = vignette {
                    let square = u * u
                    let light = 1 + square * (v.x + square * (v.y + square * v.z))
                    guard light >= 0.0625, light <= 2 else { return nil }
                    gains.append(1 / light)
                }
            }
            let result = LensCorrection(
                source: .profile,
                center: SIMD2(repeating: 0.5),
                radii: radii,
                distortion: scales,
                vignetting: gains,
                profileName: model,
            )
            return result.isValid ? result : nil
        }
    }

    private final class Reader: NSObject, XMLParserDelegate {
        var cameras: [Body] = []
        var lenses: [Lens] = []
        private var camera: Body?
        private var lens: Lens?
        private var calibration: Lens?
        private var text = ""
        private var translated = false

        private func aspect(_ text: String) -> Double {
            let parts = text.split(separator: ":")
            if parts.count == 2, let w = Double(parts[0]), let h = Double(parts[1]), h > 0 {
                return w / h
            }
            return Double(text) ?? 0
        }

        func parser(
            _: XMLParser,
            didStartElement element: String,
            namespaceURI _: String?,
            qualifiedName _: String?,
            attributes attrs: [String: String],
        ) {
            text = ""
            translated = attrs["lang"] != nil
            switch element {
            case "camera": camera = Body()
            case "lens": lens = Lens()
            case "calibration":
                calibration = lens
                if let crop = attrs["cropfactor"] {
                    calibration?.crop = Double(crop) ?? 0
                }
                if let ratio = attrs["aspect-ratio"] {
                    calibration?.aspect = aspect(ratio)
                }
            case "distortion", "tca", "vignetting": calibration?.add(element, attrs)
            default: break
            }
        }

        func parser(_: XMLParser, foundCharacters string: String) {
            text += string
        }

        func parser(_: XMLParser, didEndElement element: String, namespaceURI _: String?, qualifiedName _: String?) {
            defer { translated = false }
            guard !translated else { return }
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            switch element {
            case "camera":
                if let camera {
                    cameras.append(camera)
                }
                camera = nil
            case "lens": lens = nil
            case "calibration":
                if let calibration, calibration.rectilinear {
                    lenses.append(calibration)
                }
                calibration = nil
            case "model": camera?.model = value; lens?.model = value
            case "maker": camera?.maker = value; lens?.maker = value
            case "mount" where !value.isEmpty:
                camera?.mounts.insert(value)
                lens?.mounts.insert(value)
            case "cropfactor": camera?.crop = Double(value); lens?.crop = Double(value) ?? 0
            case "aspect-ratio": lens?.aspect = aspect(value)
            case "type": lens?.rectilinear = value == "rectilinear"
            default: break
            }
        }
    }
}
