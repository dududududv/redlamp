import AppKit
import RedlampDocument
import RedlampEngineAPI
import SwiftUI
import UniformTypeIdentifiers

/// A preview of the current edit. Dismissing the sheet drops every proof setting.
struct PrintProofSheet: View {
    @Environment(EditorModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var image: CGImage?
    @State private var proof: CGImage?
    @State private var name = String(localized: "Generic CMYK")
    @State private var profile = CGColorSpace(name: CGColorSpace.genericCMYK)?.copyICCData() as Data?
    @State private var intent = PrintProof.Intent.relative
    @State private var warnings = false
    @State private var enabled = true
    @State private var failure: String?
    @State private var choosing = false

    private struct Options: Equatable {
        let ready: Bool
        let profile: Data?
        let intent: PrintProof.Intent
        let warnings: Bool
    }

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                Text(String(localized: "Soft Proof")).font(.headline)
                Toggle(String(localized: "Simulate Paper"), isOn: $enabled).toggleStyle(.switch).controlSize(.small)
                    .automationIdentifier("proof.enabled")
                Spacer()
                Button(String(localized: "Done")) { dismiss() }.keyboardShortcut(.defaultAction)
            }
            ZStack {
                Color(white: 0.13)
                if let preview = enabled ? proof : image {
                    Image(decorative: preview, scale: 1).resizable().scaledToFit()
                        .automationIdentifier(enabled ? "proof.result" : "proof.source")
                } else if let failure {
                    Text(failure).foregroundStyle(.white).padding()
                } else {
                    ProgressView()
                }
            }.clipShape(.rect(cornerRadius: 10))
            HStack(spacing: 12) {
                Menu {
                    Button(String(localized: "Generic CMYK")) {
                        profile = CGColorSpace(name: CGColorSpace.genericCMYK)?.copyICCData() as Data?
                        name = String(localized: "Generic CMYK")
                    }
                    Button(String(localized: "Choose Paper ICC…")) { choosing = true }
                } label: { Text(name).lineLimit(1).truncationMode(.middle) }
                    .frame(maxWidth: 240)
                Picker(String(localized: "Rendering Intent"), selection: $intent) {
                    ForEach(PrintProof.Intent.allCases, id: \.self) { Text($0.name).tag($0) }
                }.fixedSize()
                Spacer()
                Toggle(String(localized: "Gamut Warning"), isOn: $warnings)
                    .help(String(localized: "Magenta marks large changes after conversion to paper and back."))
            }.disabled(!enabled)
            if let failure, proof != nil {
                Text(failure).foregroundStyle(.secondary)
            }
        }
        .padding(20).frame(minWidth: 690, idealWidth: 800, minHeight: 440, idealHeight: 570)
        .fileImporter(
            isPresented: $choosing,
            allowedContentTypes: [UTType(filenameExtension: "icc") ?? .data, UTType(filenameExtension: "icm") ?? .data],
        ) { result in
            do {
                let url = try result.get()
                profile = try PrintProof.readProfile(url)
                name = url.lastPathComponent
                failure = nil
            } catch { failure = error.localizedDescription }
        }
        .task {
            do {
                guard let info = model.info else { throw EngineError.noImageOpen }
                var request = StillRequest(recipe: model.recipe, maxLongEdge: 1800, colorSpace: .displayP3)
                request.source = info.url
                image = try await model.engine.renderStill(request)
            } catch { failure = error.localizedDescription }
        }
        .task(id: Options(ready: image != nil, profile: profile, intent: intent, warnings: warnings)) {
            guard let image else { return }
            failure = nil
            proof = nil
            guard let profile else { failure = PrintProof.Failure.invalidProfile.localizedDescription; return }
            let job = Task.detached(priority: .userInitiated) { [warnings, intent] in
                try PrintProof.render(image, paper: profile, intent: intent, warnings: warnings)
            }
            do {
                let output = try await withTaskCancellationHandler(
                    operation: { try await job.value },
                    onCancel: { job.cancel() },
                )
                if !Task.isCancelled {
                    proof = output
                }
            } catch {
                if !Task.isCancelled {
                    failure = error.localizedDescription
                }
            }
        }
    }
}
