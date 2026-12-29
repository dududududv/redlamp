import RedlampEngineAPI
import SwiftUI
import UniformTypeIdentifiers

@main
struct RedlampMobile: App {
    var body: some Scene {
        WindowGroup { EditorScreen() }
    }
}

struct EditorScreen: View {
    @State private var session = PhotoSession()
    @State private var importing = false
    @State private var exposure: Double?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button("打开照片", systemImage: "folder") { importing = true }
                Spacer()
                Text(session.image?.lastPathComponent ?? "Redlamp")
                    .font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("撤销", systemImage: "arrow.uturn.backward") { session.undo() }
                    .disabled(session.undoStack.isEmpty)
            }
            .labelStyle(.iconOnly).buttonStyle(.glass).controlSize(.large)
            .padding(.horizontal).padding(.vertical, 6)
            ZStack {
                if let image = session.preview {
                    PhotoCanvas(image: image, viewport: $session.viewport)
                } else if !session.busy {
                    ContentUnavailableView {
                        Label("打开一张照片", systemImage: "photo")
                    } description: {
                        Text("编辑会存储在本机副本中，原片保持不变。")
                    } actions: {
                        Button("从文件选择") { importing = true }.buttonStyle(.glassProminent)
                    }
                }
                if session.busy {
                    ProgressView().padding().glassEffect()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if session.image != nil {
                HStack(spacing: 14) {
                    Image(systemName: "sun.max").accessibilityHidden(true)
                    Slider(value: Binding(get: { exposure ?? session.document.recipe[.exposure] }, set: {
                        exposure = $0
                        session.previewExposure($0)
                    }), in: ParameterID.exposure.spec.range, step: 0.05) { editing in
                        if !editing, let value = exposure {
                            session.edit { $0.recipe[.exposure] = value }
                            exposure = nil
                        }
                    }
                    .accessibilityLabel("曝光度")
                    Text(String(format: "%+.2f", exposure ?? session.document.recipe[.exposure]))
                        .font(.body.monospacedDigit()).frame(minWidth: 56)
                }
                .padding(.horizontal, 20).padding(.vertical, 10)
                .glassEffect().frame(maxWidth: 520).padding(.horizontal).padding(.vertical, 8)
            }
        }
        .disabled(session.busy)
        .background(Color(white: 0.075).ignoresSafeArea())
        .preferredColorScheme(.dark)
        .task { await session.resume() }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.image, .rawImage]) { result in
            switch result {
            case let .success(url): Task { exposure = nil; await session.open(url) }
            case let .failure(error): session.error = error.localizedDescription
            }
        }
        .alert("Redlamp", isPresented: Binding(
            get: { session.error != nil },
            set: {
                if !$0 {
                    session.error = nil
                }
            },
        )) {
            Button("好", role: .cancel) {}
        } message: { Text(session.error ?? "") }
    }
}
