import AppKit
import RedlampDocument
import RedlampEngineAPI
import SwiftUI
import UniformTypeIdentifiers

struct WatermarkSection: View {
    @Binding var mark: ExportWatermark?
    let size: PixelSize?
    let date: Date?
    @State private var error: String?
    @State private var saved: ExportWatermark?

    var body: some View {
        Section {
            Toggle(String(localized: "Watermark"), isOn: Binding(get: { mark != nil }, set: { on in
                if !on {
                    saved = mark
                }
                mark = on ? saved ?? ExportWatermark() : nil
                error = nil
            }))
            if let binding = Binding($mark) {
                controls(binding)
                if let error {
                    Text(error).foregroundStyle(.red)
                }
                proof(binding.wrappedValue)
            }
        }
    }

    @ViewBuilder private func controls(_ value: Binding<ExportWatermark>) -> some View {
        if value.wrappedValue.logo == nil {
            TextField(String(localized: "Credit"), text: value.text)
            HStack {
                Button(String(localized: "Insert Capture Date")) { value.wrappedValue.text += "{date}" }
                Button(String(localized: "Choose Logo…")) { chooseLogo() }
            }
            Picker(String(localized: "Font"), selection: value.font) {
                if value.wrappedValue.usesFallback {
                    Text(String(localized: "Unavailable · using Helvetica")).tag(value.wrappedValue.font)
                }
                ForEach(NSFontManager.shared.availableFonts.sorted(), id: \.self) { Text($0).tag($0) }
            }
        } else {
            HStack {
                Button(String(localized: "Choose Logo…")) { chooseLogo() }
                Button(String(localized: "Text")) { value.wrappedValue.logo = nil; error = nil }
            }
        }
        Picker(String(localized: "Position"), selection: value.corner) {
            ForEach(ExportWatermark.Corner.allCases, id: \.self) { Text($0.name).tag($0) }
        }
        Slider(value: value.width, in: 0.05 ... 0.8) { Text(String(localized: "Width")) }
        Slider(value: value.opacity, in: 0.05 ... 1) { Text(String(localized: "Opacity")) }
    }

    @ViewBuilder private func proof(_ value: ExportWatermark) -> some View {
        let w = CGFloat(size?.width ?? 3)
        let h = CGFloat(size?.height ?? 2)
        let scale = min(760 / max(1, w), 300 / max(1, h))
        let canvas = CGSize(width: (w * scale).rounded(), height: (h * scale).rounded())
        let result = Result { try value.preview(size: canvas, date: date ?? Date()) }
        switch result {
        case let .success(image):
            Image(decorative: image, scale: 2)
                .background(Color(white: 0.24))
                .frame(maxWidth: .infinity)
            if size == nil || (date == nil && value.logo == nil && value.text.contains("{date}")) {
                Text(String(localized: "Sample placement. Each export uses its own frame and capture date."))
                    .font(.caption).foregroundStyle(.secondary)
            }
        case let .failure(problem):
            Text(problem.localizedDescription).foregroundStyle(.red)
        }
    }

    private func chooseLogo() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try mark?.loadLogo(url); error = nil } catch { self.error = error.localizedDescription }
    }
}
