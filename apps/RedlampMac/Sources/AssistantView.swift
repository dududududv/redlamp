import AppKit
import RedlampUI
import SwiftUI
import UniformTypeIdentifiers

/// Closing this window ends the opt-in session, even if the MCP client stays open.
struct AssistantView: View {
    static let windowID = "editing-assistant"
    let model: EditorModel
    @State private var session = DesktopSession()
    @State private var service = "agy"
    @State private var preview = false
    @State private var suggestions = false
    @State private var instruction = ""
    @State private var request: Task<Void, Never>?
    @State private var issue: String?
    @State private var reference: CGImage?
    @State private var picking = false
    @State private var loading = false
    @State private var failed = false
    @State private var copied = false

    var body: some View {
        Form {
            if model.settingsSync.canUndoAssistantBatch {
                Button("Undo assistant batch") { model.undoSync() }
                    .accessibilityIdentifier("assistant.batch.undo")
            }
            Section {
                Picker("Service", selection: $service) {
                    ForEach(["agy", "Codex"], id: \.self) { name in
                        Text(verbatim: name).tag(name)
                    }
                }
                .disabled(session.code != nil)
                LabeledContent("Selection", value: model.selectedCount.formatted())
                Toggle("Allow adjustment suggestions", isOn: $suggestions)
                    .disabled(session.code != nil || model.isReadOnly)
                Toggle("Allow a preview up to 768 pixels", isOn: $preview)
                    .disabled(session.code != nil)
            } footer: {
                Text(
                    "Shares temporary selection IDs, current slider values and a histogram. No originals, paths, location or face tags. A preview may show people and places.",
                )
            }
            if session.review.enabled {
                suggestionsPanel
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
                    Button(suggestions ? "Allow suggestions for 15 minutes" : "Allow read access for 15 minutes") {
                        failed = false
                        copied = false
                        do { try session.authorize(model, service: service, preview: preview, suggestions: suggestions)
                        } catch { failed = true }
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
        .fileImporter(isPresented: $picking, allowedContentTypes: [.image]) { result in
            guard let url = try? result.get(), session.review.enabled else { return }
            request?.cancel()
            issue = nil
            loading = true
            request = Task {
                let scoped = url.startAccessingSecurityScopedResource()
                defer {
                    if scoped {
                        url.stopAccessingSecurityScopedResource()
                    }
                }
                let preview = try? await session.review.loadReference(url)
                guard !Task.isCancelled else { return }
                loading = false
                reference = preview
                if preview == nil {
                    issue = String(localized: "Could not read the reference preview.")
                }
            }
        }
        .onChange(of: session.code) { _, next in
            if next == nil {
                request?.cancel(); request = nil; instruction = ""; issue = nil
                reference = nil; loading = false; picking = false
            }
        }
        .onDisappear { request?.cancel(); session.stop() }
    }

    @ViewBuilder private var suggestionsPanel: some View {
        if let draft = session.review.draft {
            AdjustmentReviewView(review: session.review, draft: draft)
        } else if session.review.rendering {
            Section {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Preparing comparison…")
                    Spacer()
                    Button("Cancel") { request?.cancel(); session.review.reject() }
                }
            }
        } else {
            Section {
                HStack {
                    if loading {
                        ProgressView().controlSize(.small)
                    } else if let reference {
                        Image(decorative: reference, scale: 1).resizable().scaledToFit()
                            .frame(maxWidth: 88, maxHeight: 58).clipShape(.rect(cornerRadius: 6))
                        Text("Reference photo").foregroundStyle(.secondary)
                        Spacer()
                        Button("Remove reference") { self.reference = nil; issue = nil }
                    } else {
                        Button("Choose reference…") { picking = true }
                            .accessibilityIdentifier("assistant.reference.choose")
                    }
                }
                TextField(
                    reference == nil ? "Describe the adjustment" : "Optional instructions for the service",
                    text: $instruction,
                    axis: .vertical,
                )
                .lineLimit(2 ... 5).accessibilityIdentifier("assistant.instruction")
                if let issue {
                    Text(issue).foregroundStyle(.red).font(.callout)
                }
                HStack {
                    if reference != nil {
                        Button("Match locally") { generate(local: true) }
                            .buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("assistant.reference.local")
                        Spacer()
                    }
                    Button("Send to \(service)") { generate() }
                        .disabled((reference == nil && instruction.trimmingCharacters(in: .whitespacesAndNewlines)
                                .isEmpty)
                            || instruction.utf8.count > 2048)
                        .accessibilityIdentifier("assistant.generate")
                }.disabled(loading)
            } footer: {
                if reference != nil {
                    Text(
                        "Local matching uses only the two previews. Sending also shares numeric tone and color summaries, your instruction and slider values with \(service). No image or file information is sent.",
                    )
                } else {
                    Text(
                        "Sends only this instruction and 11 current slider values and ranges to \(service). Both previews render locally. Review before applying.",
                    )
                }
            }
        }
    }

    private func generate(local: Bool = false) {
        issue = nil
        let text = instruction, photo = reference, provider = service
        request = Task {
            do {
                if let photo {
                    try await session.review.match(reference: photo, instruction: text, service: local ? nil : provider)
                    return
                }
                guard !local else { return }
                try await session.review.propose(id: UUID()) { base in
                    try await AdjustmentProvider.suggest(text, for: base, service: provider)
                }
            } catch AdjustmentReview.Failure.unchanged {
                guard !Task.isCancelled, session.code != nil else { return }
                issue = String(localized: "No slider changes suggested. Try a different reference or instruction.")
            } catch AdjustmentProvider.Failure.authorization {
                guard !Task.isCancelled, session.code != nil else { return }
                issue = String(localized: "Sign in with agy acp --login in Terminal and try again.")
            } catch AdjustmentProvider.Failure.missing {
                guard !Task.isCancelled, session.code != nil else { return }
                issue = String(localized: "Install the selected command-line client first.")
            } catch {
                guard !Task.isCancelled, session.code != nil else { return }
                if local {
                    issue = String(localized: "No local change found. Try a different reference.")
                    return
                }
                issue =
                    String(
                        localized: "No usable adjustment. Check the client login or try a more specific instruction.",
                    )
            }
        }
    }
}
