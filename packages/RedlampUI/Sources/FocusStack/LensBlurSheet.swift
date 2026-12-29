import AppKit
import ImageIO
import RedlampDocument
import RedlampEngineAPI
import SwiftUI
import UniformTypeIdentifiers

struct LensBlurJob: Identifiable {
    let id = UUID()
    let source: URL
}

struct LensBlurSheet: View {
    let job: LensBlurJob
    let model: EditorModel
    @Environment(\.dismiss) private var dismiss
    @State private var image: CGImage?
    @State private var depth: LensDepth?
    @State private var layer = LensDepth.Layer.image
    @State private var failure: String?
    @State private var overlay: CGImage?
    @State private var radius = 7.0
    @State private var rendered: CGImage?
    @State private var renderedKey: [Int]?
    @State private var saving = false

    private var key: [Int] {
        [Int(depth?.plane ?? 0), Int(radius)]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label(String(localized: "Lens blur"), systemImage: "camera.aperture").font(.headline)
                Spacer()
                if depth != nil {
                    Picker(String(localized: "Depth preview"), selection: $layer) {
                        Text(String(localized: "Photo")).tag(LensDepth.Layer.image)
                        Text(String(localized: "Foreground")).tag(LensDepth.Layer.near)
                        Text(String(localized: "Focal plane")).tag(LensDepth.Layer.subject)
                        Text(String(localized: "Background")).tag(LensDepth.Layer.far)
                    }.pickerStyle(.segmented).fixedSize().automationIdentifier("blur.layer")
                }
            }
            ZStack {
                Color.secondary.opacity(0.05)
                if let image, let depth {
                    GeometryReader { proxy in
                        let scale = min(
                            proxy.size.width / CGFloat(image.width),
                            proxy.size.height / CGFloat(image.height),
                        )
                        let w = CGFloat(image.width) * scale, h = CGFloat(image.height) * scale
                        Image(decorative: layer == .image ? (rendered ?? image) : (overlay ?? image), scale: 1)
                            .resizable().frame(
                                width: w,
                                height: h,
                            )
                            .contentShape(Rectangle())
                            .onTapGesture { p in self.depth?.pick(x: p.x / w, y: p.y / h) }
                            .automationIdentifier("blur.view.\(layer.rawValue)")
                            .accessibilityLabel(String(localized: "Focal plane"))
                            .accessibilityValue(Text(verbatim: "\(Int(depth.focus * 100))%"))
                            .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
                    }
                } else if let failure {
                    Text(verbatim: failure).multilineTextAlignment(.center).padding(24)
                        .automationIdentifier("blur.missing")
                } else {
                    ProgressView()
                }
            }.clipShape(RoundedRectangle(cornerRadius: 14))
            if let depth {
                HStack {
                    Text(String(localized: "Click the photo to set focus. White shows the selected depth range."))
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button(String(localized: "Reverse depth")) { self.depth?.reverse() }
                    Button(String(localized: "Undo focus")) { self.depth?.undo() }.disabled(!depth.canUndo)
                        .keyboardShortcut("z")
                }
            }
            if depth != nil {
                HStack {
                    Text(String(localized: "Blur radius"))
                    Slider(value: $radius, in: 0 ... 16, step: 1).automationIdentifier("blur.radius")
                    Text(verbatim: "\(Int(radius)) px").monospacedDigit().frame(width: 52, alignment: .trailing)
                }.disabled(layer != .image)
                if let failure {
                    Text(verbatim: failure).foregroundStyle(.orange).lineLimit(2)
                }
            }
            HStack {
                if let image {
                    Text(verbatim: "\(image.width) × \(image.height)  ·  sRGB").monospacedDigit()
                        .foregroundStyle(.secondary)
                    Text(String(localized: "Experimental · Unedited source · 2048 px limit")).font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(String(localized: "Close")) { dismiss() }.keyboardShortcut(.cancelAction)
                if depth != nil {
                    if renderedKey == key, let rendered, layer == .image {
                        Button(String(localized: "Save Copy…")) { save(rendered) }
                            .keyboardShortcut(.defaultAction).automationIdentifier("blur.save")
                    } else {
                        Button(String(localized: "Save Copy…")) {}.disabled(true)
                    }
                }
            }
        }.padding(20).frame(width: 720, height: 610).disabled(saving).interactiveDismissDisabled(saving)
            .task(id: key) {
                guard let image, let depth else { return }
                let snapshot = key
                do {
                    failure = nil
                    try await Task.sleep(for: .milliseconds(50))
                    guard let renderer = model.engine as? any LensBlurRendering
                    else { throw EngineError.gpuUnavailable }
                    let photo = try await renderer.lensBlur(image, depth: depth, radius: Float(radius))
                    try Task.checkCancellation()
                    rendered = photo
                    renderedKey = snapshot
                } catch {
                    if !Task.isCancelled {
                        failure = error.localizedDescription
                    }
                }
            }
            .task { await load() }
            .task(id: [layer.rawValue, Int(depth?.plane ?? 0), depth?.reversed == true ? 1 : 0]) {
                let selected = layer
                let map = depth
                let mask = await Task.detached(priority: .userInitiated) { map?.mask(selected) }.value
                if !Task.isCancelled {
                    overlay = mask
                }
            }
    }

    private func save(_ photo: CGImage) {
        guard !saving else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = job.source.deletingPathExtension().lastPathComponent + "-blur.png"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        saving = true
        let files = model.engine.files
        Task {
            defer { saving = false }
            do {
                try await Task.detached(priority: .userInitiated) {
                    var settings = ExportSettings()
                    settings.setFormat(.png)
                    settings.bitDepth = 8
                    settings.colorSpace = .sRGB
                    try ImageExporter.write(photo, to: url, settings: settings, expected: .absent, reading: files)
                }.value
                dismiss()
            } catch { failure = error.localizedDescription }
        }
    }

    private func load() async {
        guard let worker = model.makeWorkerEngine?()
        else { failure = LensDepth.Failure.missing.localizedDescription; return }
        do {
            let result = try await Self.input(worker, job.source)
            try Task.checkCancellation()
            image = result.0
            depth = result.1
        } catch {
            if !Task.isCancelled {
                failure = error.localizedDescription
            }
        }
        await worker.releaseMaskModels()
        await worker.releaseResources()
    }

    @concurrent private static func input(
        _ worker: any EditingEngine,
        _ source: URL,
    ) async throws -> (CGImage, LensDepth) {
        if source.pathExtension.lowercased() == FocusStackDocument.fileExtension {
            let stack = try await worker.focusStack(at: source, maxLongEdge: 2048) { _ in }
            return try (stack.image, LensDepth(image: stack.depth, reversed: true))
        }
        _ = try await worker.open(source)
        try Task.checkCancellation()
        guard let mask = try? await worker.computeMasks(MaskRequest(kind: .depthRange)).first,
              let data = mask.bitmap.png, let provider = CGImageSourceCreateWithData(data as CFData, nil),
              let map = CGImageSourceCreateImageAtIndex(provider, 0, nil) else { throw LensDepth.Failure.missing }
        try Task.checkCancellation()
        var recipe = EditRecipe()
        recipe[.lensProfile] = 0
        let preview = try await worker.renderStill(StillRequest(recipe: recipe, maxLongEdge: 2048, purpose: .export))
        return try (preview, LensDepth(image: map))
    }
}
