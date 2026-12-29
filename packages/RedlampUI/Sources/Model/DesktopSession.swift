import CoreGraphics
import Foundation
import ImageIO
import Observation
import RedlampDocument
import RedlampEngineAPI
import UniformTypeIdentifiers

/// A capability for one editor selection. No URLs, metadata, masks or custom names cross the link.
@MainActor @Observable
public final class DesktopSession {
    public let review = AdjustmentReview()
    public private(set) var code: String?
    public private(set) var service = ""
    public private(set) var allowsPreview = false
    public private(set) var expires: Date?
    private weak var editor: EditorModel?
    private var link: DesktopLink?
    private var expiry: Task<Void, Never>?
    private var photos: [PhotoAddress] = []
    private var ids: [String] = []
    private var current = 0
    private var busy = false
    public init() {}

    public static func available(_ model: EditorModel) -> Bool {
        !model.isLoading && model.opening == nil && model.errorMessage == nil &&
            model.activeAddress != nil && model.info?.url == model.activeAddress?.url &&
            (1 ... 64).contains(model.selectedCount) && model.hasReadSelection
    }

    public func authorize(_ model: EditorModel, service: String, preview: Bool, suggestions: Bool = false) throws {
        stop()
        guard Self.available(model), let active = model.activeAddress,
              ["Codex", "Claude Code", "agy"].contains(service) else { throw DesktopLink.Failure.unavailable }
        let addresses = model.selectedAddresses
        guard let index = addresses.firstIndex(of: active), addresses.count == model.selectedCount else {
            throw DesktopLink.Failure.unavailable
        }
        let ticket = UUID()
        let connection = try DesktopLink { [weak self] request in
            guard let self, ids.first == ticket.uuidString else { return Self.failure("Session expired") }
            return await respond(request)
        }
        if suggestions {
            review.begin(model)
        }
        editor = model
        photos = addresses
        current = index
        ids = addresses.indices.map { $0 == 0 ? ticket.uuidString : UUID().uuidString }
        self.service = service
        allowsPreview = preview
        link = connection
        code = connection.code
        expires = Date().addingTimeInterval(900)
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(900)) } catch { return }
            self?.stop()
        }
        // Observe changes, not just the next request. Navigating A → B → A must invalidate A's ticket.
        withObservationTracking {
            _ = model.selection
            _ = model.photoSelection
            _ = model.openVersion
            _ = model.opening
            _ = model.info
            if suggestions {
                _ = model.recipe
            }
        } onChange: { [weak self] in
            MainActor.assumeIsolated {
                if self?.ids.first == ticket.uuidString {
                    self?.stop()
                }
            }
        }
    }

    public func stop() {
        review.reset()
        expiry?.cancel()
        expiry = nil
        link = nil
        editor = nil
        code = nil
        photos = []
        ids = []
        expires = nil
        allowsPreview = false
    }

    private static func failure(_ reason: String) -> Data {
        (try? JSONSerialization.data(withJSONObject: ["error": reason])) ?? Data()
    }

    private func valid(_ model: EditorModel) -> Bool {
        editor === model && expires.map { $0 > Date() } == true &&
            Self.available(model) && photos == model.selectedAddresses && photos.indices.contains(current)
            && model.activeAddress == photos[current]
    }

    private func respond(_ request: Data) async -> Data {
        guard let model = editor, valid(model),
              let object = try? JSONSerialization.jsonObject(with: request) as? [String: Any],
              let tool = object["name"] as? String,
              let args = object["arguments"] as? [String: Any] else { return Self.failure("Session expired") }
        let id = ids[current]
        let recipe = model.recipe
        let result: [String: Any]
        do {
            switch tool {
            case "current_photo" where args.isEmpty:
                result = [
                    "photo": id,
                    "selectionCount": ids.count,
                    "previewAllowed": allowsPreview,
                    "service": service,
                    "suggestionsAllowed": review.enabled,
                ]
            case "selection" where args.isEmpty:
                result = ["active": id, "photos": ids]
            case "current_recipe" where args.count == 1 && args["photo"] as? String == id:
                let values = Dictionary(uniqueKeysWithValues: ParameterID.allCases.map { ($0.rawValue, recipe[$0]) })
                result = [
                    "photo": id,
                    "process": recipe.processVersion,
                    "treatment": recipe.treatment.rawValue,
                    "parameters": values,
                ]
            case "propose_adjustment":
                guard args.count == 3, review.enabled, args["photo"] as? String == id,
                      let raw = args["request"] as? String, let token = UUID(uuidString: raw),
                      let items = args["adjustments"] as? [[String: Any]] else {
                    return Self.failure("Proposals disabled or invalid request")
                }
                let payload = try JSONSerialization.data(withJSONObject: ["adjustments": items])
                try await review.propose(id: token) { _ in payload }
                result = ["photo": id, "pending": true, "request": raw]
            case "histogram", "preview":
                let preview = tool == "preview"
                guard !busy, args["photo"] as? String == id, args.count == (preview ? 2 : 1) else {
                    return Self.failure("Invalid scope or busy")
                }
                var size = 512
                if preview {
                    guard allowsPreview, let number = args["size"] as? NSNumber,
                          CFGetTypeID(number) != CFBooleanGetTypeID(), let pixels = args["size"] as? Int,
                          (64 ... 768).contains(pixels) else { return Self.failure("Preview denied or out of range") }
                    size = pixels
                }
                busy = true
                defer { busy = false }
                let image = try await render(model, recipe: recipe, size: size)
                guard valid(model), ids[current] == id, model.recipe == recipe else {
                    return Self.failure("Selection or edit changed")
                }
                if preview {
                    result = try ["photo": id, "jpeg": Self.jpeg(image), "width": image.width, "height": image.height]
                } else {
                    result = try ["photo": id, "bins": Self.histogram(image)]
                }
            default: return Self.failure("Unknown operation or photo outside authorization")
            }
            return try JSONSerialization.data(withJSONObject: result)
        } catch { return Self.failure("Editor unavailable") }
    }

    private func render(_ model: EditorModel, recipe: EditRecipe, size: Int) async throws -> CGImage {
        var request = StillRequest(recipe: recipe, maxLongEdge: size)
        request.source = photos[current].url
        let image = try await model.engine.renderStill(request)
        guard max(image.width, image.height) <= size else { throw DesktopLink.Failure.oversized }
        return image
    }

    /// Re-encode pixels alone. Never forward an embedded preview or its EXIF.
    private static func jpeg(_ image: CGImage) throws -> String {
        let data = NSMutableData()
        guard let file = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw DesktopLink.Failure.invalid }
        CGImageDestinationAddImage(file, image, [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
        guard CGImageDestinationFinalize(file) else { throw DesktopLink.Failure.invalid }
        // ImageIO adds an APP1 block even to a fresh sRGB context. Drop EXIF/XMP
        // and comments from this encoder's header, never search compressed pixels.
        let bytes = data as Data
        guard bytes.starts(with: [0xFF, 0xD8]) else { throw DesktopLink.Failure.invalid }
        var clean = Data(bytes.prefix(2))
        var offset = 2
        while offset + 4 <= bytes.count, bytes[offset] == 0xFF {
            let marker = bytes[offset + 1]
            if marker == 0xDA {
                clean.append(bytes[offset...])
                return clean.base64EncodedString()
            }
            let length = Int(bytes[offset + 2]) * 256 + Int(bytes[offset + 3])
            let end = offset + 2 + length
            guard length >= 2, end <= bytes.count else { throw DesktopLink.Failure.invalid }
            if marker != 0xE1, marker != 0xFE {
                clean.append(bytes[offset ..< end])
            }
            offset = end
        }
        throw DesktopLink.Failure.invalid
    }

    private static func histogram(_ image: CGImage) throws -> [String: [Int]] {
        var bytes = [UInt8](repeating: 0, count: 4 * image.width * image.height)
        try bytes.withUnsafeMutableBytes {
            guard let ctx = CGContext(
                data: $0.baseAddress,
                width: image.width,
                height: image.height,
                bitsPerComponent: 8,
                bytesPerRow: image.width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue,
            )
            else { throw DesktopLink.Failure.invalid }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        var bins = Array(repeating: Array(repeating: 0, count: 256), count: 4)
        for i in stride(from: 0, to: bytes.count, by: 4) {
            let r = Int(bytes[i]), g = Int(bytes[i + 1]), b = Int(bytes[i + 2])
            bins[0][r] += 1
            bins[1][g] += 1
            bins[2][b] += 1
            bins[3][(2126 * r + 7152 * g + 722 * b + 5000) / 10000] += 1
        }
        return ["red": bins[0], "green": bins[1], "blue": bins[2], "luminance": bins[3]]
    }
}
