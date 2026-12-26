import RedlampDesign
import RedlampEngineAPI
import SwiftUI

/// Settings › Models: the models Redlamp downloads on first use, with their size and state.
struct ModelsSettings: View {
    let engine: any EditingEngine
    @State private var models: [ModelInfo] = []
    @State private var progress: [String: Double] = [:]
    @State private var failure: String?
    @AppStorage("app.redlamp.evaluationModels") private var evaluationModels = false

    var body: some View {
        Form {
            Section {
                if models.isEmpty {
                    Text(String(localized: "No downloadable models.")).foregroundStyle(.secondary)
                }
                ForEach(models) { model in
                    row(model)
                }
            } footer: {
                Text(String(localized: """
                Subject, Background and People masks use models built into macOS. Sky is estimated from the \
                photo's colours until Segment Anything 2.1 and Depth Anything 3 are here, which find the sky that \
                branches, wires and buildings cut off. Others are downloaded only when you first use them. Every \
                model runs on this Mac: photos are never uploaded.
                """))
                .formFooter()
            }
            Section {
                Toggle(String(localized: "Offer models awaiting licence review"), isOn: $evaluationModels)
                    .onChange(of: evaluationModels) { Task { await refresh() } }
            } footer: {
                Text(String(localized: """
                For evaluation: models whose training data's terms are still being reviewed. Masks made \
                with them are kept in your edits either way.
                """))
                .formFooter()
            }
            if let failure {
                Section {
                    Label(failure, systemImage: "exclamationmark.triangle")
                }
            }
        }
        .overlayScrollers()
        .formStyle(.grouped)
        .fixedSize(horizontal: false, vertical: true)
        .task { await refresh() }
    }

    private func row(_ model: ModelInfo) -> some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(model.name)
                Text(model.purpose).font(.caption).foregroundStyle(.secondary)
                if let licence = model.licence {
                    HStack(spacing: 4) {
                        Text(String(localized: "Licence: \(String(describing: licence))"))
                        if let url = model.licenceURL {
                            Link(String(localized: "Read it"), destination: url)
                        }
                    }
                    .font(.caption).foregroundStyle(.secondary)
                }
                if !model.trainingData.isEmpty {
                    Text(
                        String(
                            localized: "Trained on \(String(describing: model.trainingData.joined(separator: "; "))).",
                        ),
                    )
                    .font(.caption).foregroundStyle(.secondary)
                }
                if !model.isCleared {
                    Text(
                        String(
                            localized: "Awaiting licence review (\(String(describing: model.decision ?? String(localized: "pending")))).",
                        ),
                    )
                    .font(.caption).foregroundStyle(.orange)
                }
                if let note = model.memoryNote, model.state != .ready {
                    Text(note).font(.caption).foregroundStyle(.secondary)
                }
                if let note = model.untestedNote {
                    Text(note).font(.caption).foregroundStyle(.orange)
                }
            }
            Spacer()
            if let fraction = progress[model.id] {
                ProgressView(value: fraction).frame(width: 90)
            } else {
                switch model.state {
                case .ready:
                    Button(String(localized: "Remove")) { Task { await remove(model) } }
                case .downloading:
                    ProgressView().controlSize(.small)
                case .notDownloaded where !model.isPublished:
                    Text(String(localized: "Not published")).foregroundStyle(.secondary)
                case .notDownloaded where !model.fitsThisMac:
                    Text(String(localized: "Not for this Mac")).foregroundStyle(.secondary)
                case .notDownloaded:
                    Button(String(localized: "Download \(String(describing: model.formattedSize))")) {
                        Task { await download(model) }
                    }
                }
            }
        }
    }

    private func refresh() async {
        models = await engine.models()
    }

    private func download(_ model: ModelInfo) async {
        failure = nil
        progress[model.id] = 0
        defer { progress[model.id] = nil }
        do {
            try await engine.downloadModel(model.id) { fraction in
                Task { @MainActor in progress[model.id] = fraction }
            }
        } catch {
            failure =
                String(
                    localized: "\(String(describing: model.name)) couldn't be downloaded: \(String(describing: error))",
                )
        }
        await refresh()
    }

    private func remove(_ model: ModelInfo) async {
        failure = nil
        do {
            try await engine.removeModel(model.id)
        } catch {
            failure =
                String(localized: "\(String(describing: model.name)) couldn't be removed: \(String(describing: error))")
        }
        await refresh()
    }
}
