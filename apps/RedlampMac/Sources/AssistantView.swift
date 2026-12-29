import AppKit
import RedlampUI
import SwiftUI

/// Closing this window ends the opt-in session, even if the MCP client stays open.
struct AssistantView: View {
    static let windowID = "editing-assistant"
    let model: EditorModel
    @State private var session = DesktopSession()
    @State private var service = "Codex"
    @State private var preview = false
    @State private var failed = false
    @State private var copied = false

    var body: some View {
        Form {
            Section {
                Picker("Service", selection: $service) {
                    ForEach(["Codex", "Claude Code", "agy"], id: \.self) { name in
                        Text(verbatim: name).tag(name)
                    }
                }
                .disabled(session.code != nil)
                LabeledContent("Selection", value: model.selectedCount.formatted())
                Toggle("Allow a preview up to 768 pixels", isOn: $preview)
                    .disabled(session.code != nil)
            } footer: {
                Text(
                    "Shares temporary selection IDs, current slider values and a histogram. No originals, paths, location or face tags. A preview may show people and places.",
                )
            }
            Section {
                if let code = session.code, let expiry = session.expires {
                    LabeledContent("Expires") { Text(expiry, style: .time) }
                    HStack {
                        Button(copied ? "Copied" : "Copy session code") {
                            let board = NSPasteboard.general
                            board.prepareForNewContents(with: .currentHostOnly)
                            copied = board.setString(code, forType: .string)
                        }
                        .accessibilityIdentifier("assistant.copy")
                        Spacer()
                        Button("Disconnect", role: .destructive) { session.stop() }
                            .accessibilityIdentifier("assistant.disconnect")
                    }
                    Text(
                        "Only give the code to your chosen MCP client via REDLAMP_DESKTOP_SESSION. Anyone with the code on this Mac can use this session.",
                    )
                    .font(.callout).foregroundStyle(.secondary)
                } else {
                    Button("Allow read access for 15 minutes") {
                        failed = false
                        copied = false
                        do { try session.authorize(model, service: service, preview: preview) }
                        catch { failed = true }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!DesktopSession.available(model))
                    .accessibilityIdentifier("assistant.authorize")
                    if failed {
                        Text("Could not start a local session. Reopen the photo and try again.").foregroundStyle(.red)
                    }
                }
            } footer: {
                Text("Open a photo and select up to 64 items. Changing selection or closing this window ends access.")
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 390, idealWidth: 430, minHeight: 400)
        .onDisappear { session.stop() }
    }
}
