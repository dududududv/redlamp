import AppKit
import RedlampDocument
import RedlampEngineAPI
import SwiftUI
import UniformTypeIdentifiers

struct EnlargementJob: Identifiable {
    let id = UUID()
    let source: URL
}

struct EnlargementSheet: View {
    let job: EnlargementJob
    let model: EditorModel
    @Environment(\.dismiss) private var dismiss
    @State private var requested = 2
    @State private var result: LocalEnlargement.Result?
    @State private var failure: String?
    @State private var saving = false
    @State private var progress = 0.0
    @State private var generation = UUID()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label(String(localized: "Enlarge a copy"), systemImage: "arrow.up.left.and.arrow.down.right")
                    .font(.headline)
                Spacer()
                Picker(String(localized: "Scale"), selection: $requested) {
                    Text(verbatim: "2×").tag(2)
                    Text(verbatim: "4×").tag(4)
                }.pickerStyle(.segmented).fixedSize().automationIdentifier("enlarge.factor")
            }
            ZStack {
                Color.secondary.opacity(0.06)
                if let result {
                    Image(decorative: result.image, scale: 1).resizable().scaledToFit()
                        .automationIdentifier("enlarge.result.\(result.factor)")
                } else if let failure {
                    Text(verbatim: failure).padding()
                } else {
                    ProgressView(value: progress).frame(width: 200)
                }
            }.clipShape(RoundedRectangle(cornerRadius: 14))
            Text(
                String(
                    localized: "Experimental · Uses the unedited original. Fine text and textures may change. Saves an 8-bit sRGB PNG.",
                ),
            )
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let result {
                if result
                    .factor !=
                    requested {
                    Text(String(localized: "Reduced to 2× to stay within the memory budget.")).foregroundStyle(.orange)
                }
                if let failure {
                    Text(verbatim: failure).foregroundStyle(.red)
                }
            }
            HStack {
                if let result {
                    Text(verbatim: "\(result.factor)×   ·   \(result.image.width) × \(result.image.height)")
                        .monospacedDigit()
                }
                Spacer()
                Button(String(localized: "Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(String(localized: "Save Copy…")) { save() }.keyboardShortcut(.defaultAction)
                    .disabled(result == nil)
            }
        }.padding(20).frame(width: 560, height: 490).disabled(saving).interactiveDismissDisabled(saving)
            .task(id: requested) { await prepare(requested) }
    }

    private func prepare(_ factor: Int) async {
        let token = UUID()
        generation = token
        failure = nil
        progress = 0
        result = nil
        guard let worker = model.makeWorkerEngine?()
        else { failure = LocalEnlargement.Failure.unavailable.localizedDescription; return }
        do {
            let source = try await Self.load(worker, job.source, factor)
            try Task.checkCancellation()
            let copy = try await Self.enlarge(source, factor) { fraction in
                Task {
                    @MainActor in if generation == token {
                        progress = fraction
                    }
                }
            }
            try Task.checkCancellation()
            result = copy
        } catch {
            if !Task.isCancelled {
                failure = error.localizedDescription
            }
        }
    }

    private static func load(_ worker: any EditingEngine, _ url: URL, _ factor: Int) async throws -> CGImage {
        do {
            let info = try await worker.open(url)
            try Task.checkCancellation()
            _ = try LocalEnlargement.factor(
                width: info.pixelSize.width,
                height: info.pixelSize.height,
                requested: factor,
            )
            var request = StillRequest(recipe: EditRecipe(), purpose: .export)
            request.source = url
            let image = try await worker.renderStill(request)
            await worker.releaseResources()
            return image
        } catch {
            await worker.releaseResources()
            throw error
        }
    }

    @concurrent private static func enlarge(
        _ image: CGImage,
        _ factor: Int,
        progress: @escaping @Sendable (Double) -> Void,
    ) async throws -> LocalEnlargement.Result {
        try LocalEnlargement.render(image, requested: factor, progress: progress)
    }

    private func save() {
        guard let result,!saving else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = job.source.deletingPathExtension().lastPathComponent + "-\(result.factor)x.png"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let files = model.engine.files
        saving = true
        Task {
            defer { saving = false }
            do {
                try await Task.detached(priority: .userInitiated) {
                    var settings = ExportSettings()
                    settings.setFormat(.png)
                    settings.bitDepth = 8
                    settings.colorSpace = .sRGB
                    try ImageExporter.write(
                        result.image,
                        to: url,
                        settings: settings,
                        expected: .absent,
                        reading: files,
                    )
                }.value
                dismiss()
            } catch { failure = error.localizedDescription }
        }
    }
}
