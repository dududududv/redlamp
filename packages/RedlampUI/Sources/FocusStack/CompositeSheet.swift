import AppKit
import RedlampDocument
import RedlampEngineAPI
import SwiftUI
import UniformTypeIdentifiers

struct CompositeJob: Identifiable {
    let id = UUID()
    let sources: [URL]
    var panorama = false

    /// Both sheets preview SDR. PQ must be an explicit choice for each new copy.
    static func outputSettings() -> ExportSettings {
        var settings = ExportSettings()
        settings.setFormat(.png)
        settings.bitDepth = 16
        settings.colorSpace = .displayP3
        return settings
    }
}

enum PanoramaCrop: String, CaseIterable {
    case full, wide, cinema

    func bounds(width: Int, height: Int) -> CGRect {
        let original = CGRect(x: 0, y: 0, width: width, height: height)
        if self == .full {
            return original
        }
        let ratio = self == .wide ? 2.0 : 3.0
        let w = min(width, Int(Double(height) * ratio))
        let h = min(height, Int(Double(width) / ratio))
        return CGRect(x: (width - w) / 2, y: (height - h) / 2, width: w, height: h)
    }

    func crop(width: Int, height: Int) -> CropRect {
        let r = bounds(width: width, height: height)
        return CropRect(
            left: r.minX / Double(width),
            top: r.minY / Double(height),
            right: r.maxX / Double(width),
            bottom: r.maxY / Double(height),
        )
    }
}

struct CompositeSheet: View {
    let job: CompositeJob
    let model: EditorModel
    @Environment(\.dismiss) private var dismiss
    @State private var result: ExposureComposite?
    @State private var failure: String?
    @State private var reference: Int?
    @State private var output = CompositeJob.outputSettings()
    @State private var framing: PanoramaCrop = .full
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
                    let box = framing.bounds(width: result.image.width, height: result.image.height)
                    Image(
                        decorative: framing == .full ? result.image : (result.image.cropping(to: box) ?? result.image),
                        scale: 1,
                    )
                    .resizable().scaledToFit()
                    .automationIdentifier("merge.result")
                } else if failure == nil {
                    ProgressView(job
                        .panorama ? String(localized: "Matching three views…") :
                        String(localized: "Aligning three exposures…"))
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 14))
            if job.panorama, let result {
                HStack {
                    Picker(String(localized: "Crop"), selection: $framing) {
                        Text(String(localized: "Full panorama")).tag(PanoramaCrop.full)
                        Text(verbatim: "2:1").tag(PanoramaCrop.wide)
                        Text(verbatim: "3:1").tag(PanoramaCrop.cinema)
                    }
                    .pickerStyle(.segmented).fixedSize()
                    .automationIdentifier("merge.crop")
                    Spacer()
                    let size = framing.bounds(width: result.image.width, height: result.image.height)
                    Text(verbatim: "\(Int(size.width)) × \(Int(size.height))").monospacedDigit()
                        .foregroundStyle(.secondary)
                        .automationIdentifier("merge.crop.\(framing.rawValue)")
                }
            }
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
            Text(job
                .panorama ?
                String(
                    localized: "SDR preview. Saves the full PNG and stores your crop separately for editing in Develop.",
                ) :
                String(localized: "Preview in SDR. Merges the original files without edits and saves a new PNG."))
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Picker(String(localized: "Output"), selection: $output.hdrPNG) {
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
        let settings = output
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        let base = job.sources[result.reference].deletingPathExtension().lastPathComponent
        panel
            .nameFieldStringValue = base + (job.panorama ? "-pano" : "") +
            (settings.exportsHDR ? "-HDR.png" : "-SDR.png")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let store = model.library.sidecars.store(for: url)
        guard ExportFileState(at: url) == .absent, ExportFileState(at: store.url(for: url)) == .absent,
              ExportFileState(at: store.locator.readURL(for: url)) == .absent else {
            failure = String(localized: "Choose a new file name. Merging never replaces a file.")
            return
        }
        saving = true
        let image = settings.exportsHDR ? result.hdr : result.image
        let files = model.engine.files
        let crop = framing.crop(width: image.width, height: image.height)
        Task {
            defer { saving = false }
            do {
                let savedCrop = try await Task.detached(priority: .userInitiated) {
                    try ImageExporter.write(image, to: url, settings: settings, expected: .absent, reading: files)
                    do {
                        try store.saveNewCrop(crop, for: url)
                        return true
                    } catch { return false }
                }.value
                guard savedCrop else {
                    failure =
                        String(
                            localized: "The full PNG was saved. The crop could not be saved. Reopen the PNG to crop it.",
                        )
                    return
                }
                dismiss()
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}
