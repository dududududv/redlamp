import AppKit
import RedlampDocument
import RedlampEngineAPI
import SwiftUI
import UniformTypeIdentifiers

struct CompositeJob: Identifiable {
    let id = UUID()
    let sources: [URL]
    var panorama = false
}

struct CompositeSheet: View {
    let job: CompositeJob
    let model: EditorModel
    @Environment(\.dismiss) private var dismiss
    @State private var result: ExposureComposite?
    @State private var failure: String?
    @State private var reference: Int?
    @State private var hdr = true
    @State private var saving = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label(
                    job.panorama ? String(localized: "Horizontal panorama") : String(localized: "Merge exposures"),
                    systemImage: job.panorama ? "pano" : "square.3.layers.3d",
                )
                .font(.title3.weight(.semibold))
                Spacer()
                Text(job
                    .panorama ? String(localized: "Experimental · 2048 px per view") :
                    String(localized: "Experimental · 2048 px max")).font(.callout).foregroundStyle(.secondary)
            }
            ZStack {
                RoundedRectangle(cornerRadius: 14).fill(.black.opacity(0.16))
                if let result {
                    Image(decorative: result.image, scale: 1)
                        .resizable().scaledToFit()
                        .automationIdentifier("merge.result")
                } else if failure == nil {
                    ProgressView(job
                        .panorama ? String(localized: "Matching three views…") :
                        String(localized: "Aligning three exposures…"))
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 14))
            if !job.panorama {
                HStack {
                    Picker(String(localized: "Motion reference"), selection: $reference) {
                        Text(String(localized: "Automatic")).tag(nil as Int?)
                        ForEach(job.sources.indices, id: \.self) { i in
                            Text(verbatim: "\(i + 1)").tag(Optional(i))
                        }
                    }
                    .pickerStyle(.segmented)
                    .fixedSize()
                    .automationIdentifier("merge.reference")
                    Spacer()
                    if let result {
                        Text(String(localized: "Using frame \(result.reference + 1)")).foregroundStyle(.secondary)
                            .automationIdentifier("merge.active.\(result.reference)")
                    }
                }
                .disabled(result == nil && failure == nil)
                .help(String(localized: "Keep moving details from this exposure. Clipped areas may use another frame."))
            }
            if let failure {
                Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            if let result {
                HStack {
                    ForEach(job.sources.indices, id: \.self) { i in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: "\(i + 1)  \(job.sources[i].lastPathComponent)").lineLimit(1)
                                .truncationMode(.middle)
                            Text(verbatim: String(format: "%+.2f EV", result.stops[i]))
                                .monospacedDigit().foregroundStyle(.secondary)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            Text(String(localized: "Preview in SDR. Merges the original files without edits and saves a new PNG."))
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Picker(String(localized: "Output"), selection: $hdr) {
                    Text(verbatim: "SDR").tag(false)
                    Text(verbatim: "HDR · PQ").tag(true)
                }.pickerStyle(.segmented).fixedSize()
                Spacer()
                Button(String(localized: "Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                    .automationIdentifier("merge.cancel")
                Button(String(localized: "Save Copy…")) { save() }.keyboardShortcut(.defaultAction)
                    .disabled(result == nil)
                    .automationIdentifier("merge.save")
            }
        }
        .padding(20)
        .frame(minWidth: 520, idealWidth: 740, minHeight: 380, idealHeight: 600)
        .disabled(saving)
        .interactiveDismissDisabled(saving)
        .task(id: reference) { await merge() }
    }

    private func merge() async {
        failure = nil
        result = nil
        guard let worker = model.makeWorkerEngine?() as? any ExposureMerging else {
            failure = String(localized: "The merge worker is unavailable.")
            return
        }
        do {
            let merged = try await job.panorama ? worker.panorama(job.sources) : worker.mergeExposures(
                job.sources,
                reference: reference,
            )
            try Task.checkCancellation()
            result = merged
        } catch {
            if !Task.isCancelled {
                failure = error.localizedDescription
            }
        }
        await worker.releaseResources()
    }

    private func save() {
        guard let result, !saving else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        let base = job.sources[result.reference].deletingPathExtension().lastPathComponent
        panel.nameFieldStringValue = base + (job.panorama ? "-pano" : "") + (hdr ? "-HDR.png" : "-SDR.png")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard ExportFileState(at: url) == .absent else {
            failure = String(localized: "Choose a new file name. Merging never replaces a file.")
            return
        }
        saving = true
        let image = hdr ? result.hdr : result.image
        let files = model.engine.files
        let useHDR = hdr
        Task {
            defer { saving = false }
            do {
                try await Task.detached(priority: .userInitiated) {
                    var settings = ExportSettings()
                    settings.setFormat(.png)
                    settings.hdrPNG = useHDR
                    settings.bitDepth = 16
                    settings.colorSpace = .displayP3
                    try ImageExporter.write(image, to: url, settings: settings, expected: .absent, reading: files)
                }.value
                dismiss()
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}
