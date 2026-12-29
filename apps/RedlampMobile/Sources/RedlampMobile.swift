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
    @State private var editing = UIDevice.current.userInterfaceIdiom == .pad
    @State private var importing = false
    @State private var painting = false
    @State private var exposure: Double?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button("打开照片", systemImage: "folder") { importing = true }
                Spacer()
                Text(session.image?.lastPathComponent ?? "Redlamp")
                    .font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer()
                if UIDevice.current.userInterfaceIdiom == .pad, session.preview != nil {
                    Button(painting ? "结束画笔" : "压感画笔", systemImage: painting ? "checkmark" : "pencil.tip") {
                        painting.toggle()
                    }
                    .tint(painting ? .orange : .primary)
                }
                Button("撤销", systemImage: "arrow.uturn.backward") { session.undo() }
                    .disabled(session.undoStack.isEmpty)
                if session.preview != nil {
                    Button("分享副本", systemImage: "square.and.arrow.up") { session.exportCopy() }
                }
            }
            .labelStyle(.iconOnly).buttonStyle(.glass).controlSize(.large)
            .padding(.horizontal).padding(.vertical, 6)
            ZStack {
                if session.suspended {
                    ContentUnavailableView {
                        Label("已释放预览内存", systemImage: "memorychip")
                    } description: {
                        Text("已存储的编辑仍然保留。")
                    } actions: {
                        Button("重新载入") { Task { await session.recover() } }.buttonStyle(.glassProminent)
                    }
                } else if let image = session.preview {
                    PhotoCanvas(image: image, viewport: $session.viewport) { direction in
                        let target = session.position + direction
                        Task { await session.select(target) }
                    }
                    .overlay {
                        if painting {
                            PencilSurface(
                                pixels: CGSize(width: image.width, height: image.height),
                                viewport: session.viewport,
                                crop: session.document.recipe.crop,
                                commit: session.paint,
                            )
                        }
                    }
                    .overlay(alignment: .top) {
                        if painting {
                            Text("用 Apple Pencil 提亮 · +0.75 EV").font(.caption).padding(10).glassEffect()
                                .allowsHitTesting(false)
                        }
                    }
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
            if editing, session.preview != nil {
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
            if session.preview != nil {
                ReviewStrip(session: session, editing: $editing).padding(.bottom, 6)
            }
        }
        .disabled(session.busy || session.exporting)
        .overlay {
            if session.exporting {
                HStack {
                    ProgressView()
                    Button("取消导出") { session.cancelExport() }
                }.padding().glassEffect()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            painting = false
            exposure = nil
            Task { await session.memoryWarning() }
        }
        .onChange(of: session.image) { painting = false; exposure = nil }
        .onChange(of: editing) { painting = false }
        .background(Color(white: 0.075).ignoresSafeArea())
        .preferredColorScheme(.dark)
        .task { await session.resume() }
        .fileImporter(
            isPresented: $importing,
            allowedContentTypes: [.image, .rawImage],
            allowsMultipleSelection: true,
        ) { result in
            switch result {
            case let .success(url): Task { exposure = nil; await session.open(url) }
            case let .failure(error): session.error = error.localizedDescription
            }
        }
        .sheet(isPresented: Binding(get: { session.shareURL != nil }, set: {
            if !$0 {
                session.clearShare()
            }
        })) {
            if let copy = session.shareURL {
                ShareSheet(file: copy)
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

private struct ShareSheet: UIViewControllerRepresentable {
    let file: URL

    func makeUIViewController(context _: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [file], applicationActivities: nil)
    }

    func updateUIViewController(_: UIActivityViewController, context _: Context) {}
}
