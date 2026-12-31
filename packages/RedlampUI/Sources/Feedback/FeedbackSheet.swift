import AppKit
import RedlampDesign
import SwiftUI
import UniformTypeIdentifiers

/// Report a Bug or Send Feedback: a note asking people to be kind, then the report, then
/// what became of it.
struct FeedbackSheet: View {
    @Bindable var sheet: FeedbackSheetModel
    /// `size`'s height, or less on a short window: the report's fields scroll above its buttons.
    var height = Self.size.height
    let dismiss: () -> Void
    /// Closes the sheet and opens Your Reports.
    let showReports: () -> Void

    static let size = CGSize(width: 620, height: 780)
    /// A report on a crash or a hang asks for less.
    static let incidentSize = CGSize(width: 620, height: 660)

    var body: some View {
        Group {
            switch sheet.phase {
            case .note:
                FeedbackNote(accept: sheet.acceptNote, dismiss: dismiss)
            case .form, .sending:
                FeedbackForm(sheet: sheet, dismiss: dismiss, showReports: showReports)
            case let .sent(result):
                FeedbackSent(result: result, dismiss: dismiss)
            case .queued:
                FeedbackQueued(dismiss: dismiss, showReports: showReports)
            }
        }
        .frame(width: Self.size.width, height: height)
    }
}

/// Shown the first time, and again whenever its words change.
private struct FeedbackNote: View {
    let accept: () -> Void
    let dismiss: () -> Void

    var body: some View {
        VStack(spacing: 22) {
            Spacer()
            Image(systemName: "hand.wave")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(.secondary)
            Text(String(localized: "Before you send a report"))
                .font(.title2.weight(.semibold))
            VStack(alignment: .leading, spacing: 14) {
                Text(String(localized: "Reports and attachments are public on GitHub. Anyone can read them."))
                Text(
                    String(
                        localized: "Preview the text, screenshots and diagnostics. Remove private details before sending.",
                    ),
                )
                Text(
                    String(
                        localized: "Please keep it friendly and constructive. Saying what you saw, and what you expected instead, helps most.",
                    ),
                )
                Text(String(localized: "Thank you for helping make Redlamp better."))
                    .fontWeight(.medium)
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 460, alignment: .leading)
            Spacer()
            HStack {
                Spacer()
                Button(String(localized: "Cancel"), role: .cancel, action: dismiss).keyboardShortcut(.cancelAction)
                Button(String(localized: "Continue"), action: accept).keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
    }
}

private struct FeedbackForm: View {
    @Bindable var sheet: FeedbackSheetModel
    let dismiss: () -> Void
    let showReports: () -> Void
    @Environment(\.openURL) private var openURL
    @State private var choosingArea = false
    @State private var previewing = false

    private var kind: FeedbackReport.Kind {
        sheet.report.kind
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                if let incident = sheet.report.incident {
                    IncidentSections(sheet: sheet, incident: incident, preview: { previewing = true })
                } else {
                    reportSections
                }
                hearingBack
            }
            .overlayScrollers()
            .formStyle(.grouped)

            Divider()
            footer
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
        }
        .disabled(sheet.phase == .sending)
        .sheet(isPresented: $previewing) {
            if let submission = try? sheet.submission() {
                ReportPreview(submission: submission, done: { previewing = false })
            } else {
                VStack(spacing: 16) {
                    Text(String(localized: "Unable to prepare the report. Check the selected details."))
                    Button(String(localized: "Done")) { previewing = false }
                }
                .padding(24)
            }
        }
    }

    @ViewBuilder private var reportSections: some View {
        if sheet.restoredDraft {
            Section {
                HStack {
                    Text(String(localized: "Your unsent report is back as you left it.")).foregroundStyle(.secondary)
                    Spacer()
                    Button(String(localized: "Start Over"), action: sheet.startOver)
                }
            }
        }
        Section {
            Picker(String(localized: "Kind"), selection: $sheet.report.kind) {
                ForEach(FeedbackReport.Kind.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            LabeledContent(String(localized: "Area")) {
                Button {
                    choosingArea = true
                } label: {
                    HStack(spacing: 4) {
                        Text(sheet.report.topic?.path ?? String(localized: "Choose an area…"))
                        Image(systemName: "chevron.up.chevron.down").font(.caption2)
                    }
                }
                .popover(isPresented: $choosingArea, arrowEdge: .trailing) {
                    AreaPicker(
                        featureID: $sheet.report.featureID,
                        suggestion: sheet.context.suggestedTopic,
                        done: { choosingArea = false },
                    )
                }
            }
        } footer: {
            if sheet.isSuggested {
                Text(String(localized: "Suggested from what you were doing. Change it if it's about something else."))
                    .formFooter()
            }
        }

        Section {
            TextField(titlePrompt, text: $sheet.report.title, prompt: Text(titlePlaceholder))
            WordsField(label: bodyLabel, text: $sheet.report.body, height: 96)
            if kind != .question {
                WordsField(
                    label: kind == .bug ? String(localized: "What did you expect?") :
                        String(localized: "How could it work?"),
                    text: $sheet.report.expected,
                    height: 60,
                )
            }
            if kind == .bug {
                WordsField(label: String(localized: "Steps to reproduce"), text: $sheet.report.steps, height: 70)
                HStack {
                    Spacer()
                    Button(String(localized: "Insert Recent Steps"), action: sheet.insertRecentSteps)
                        .help(String(localized: "Adds the last things you did, from the activity this report includes"))
                        .disabled(sheet.context.recentActivity.isEmpty)
                }
                Picker(String(localized: "How often?"), selection: $sheet.report.frequency) {
                    Text(String(localized: "Not sure")).tag(FeedbackReport.Frequency?.none)
                    ForEach(FeedbackReport.Frequency.allCases) { Text($0.title).tag(Optional($0)) }
                }
                if sheet.context.photo != nil {
                    Picker(String(localized: "Other photos too?"), selection: $sheet.report.otherPhotos) {
                        Text(String(localized: "Not sure")).tag(FeedbackReport.OtherPhotos?.none)
                        ForEach(FeedbackReport.OtherPhotos.allCases) { Text($0.title).tag(Optional($0)) }
                    }
                }
            }
        }

        ScreenshotsSection(sheet: sheet)

        Section {
            Toggle(String(localized: "About what I was doing just now"), isOn: $sheet.aboutSession)
            Group {
                Toggle(String(localized: "The photo, its edit and its history"), isOn: $sheet.report.details.photo)
                    .disabled(sheet.context.photo == nil)
                Toggle(
                    sheet.context.activityLog
                        ? String(localized: "What I did in the last 15 minutes, and the editor's state")
                        : String(localized: "The editor's state and the messages on screen"),
                    isOn: $sheet.report.details.activity,
                )
                .automationIdentifier("feedback.details.activity")
                Toggle(String(localized: "Redlamp's log"), isOn: $sheet.report.details.log)
            }
            .padding(.leading, 18)
            Toggle(String(localized: "The Mac and the Redlamp build"), isOn: $sheet.report.details.system)
            Toggle(String(localized: "File names (otherwise Photo A, Photo B)"), isOn: $sheet.report.details.fileNames)
            HStack {
                Spacer()
                Button(String(localized: "Preview the Report…")) { previewing = true }
            }
        } header: {
            Text(String(localized: "Included with your report"))
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                ActivityLogNote(isOn: sheet.context.activityLog)
                Text(
                    String(
                        localized: "Check the preview for private details before sending. Report text and attachments will be public.",
                    ),
                )
                .formFooter()
            }
        }
    }

    private var hearingBack: some View {
        Section {
            TextField(
                String(localized: "GitHub username"),
                text: $sheet.report.githubUsername,
                prompt: Text(String(localized: "Optional")),
            )
            HStack {
                Spacer()
                Button(String(localized: "Your Reports…"), action: showReports)
            }
        } header: {
            Text(String(localized: "Hearing back"))
        } footer: {
            Text(
                String(
                    localized: "With a GitHub account, you're mentioned in the report and notified of replies. Either way, Help › Your Reports lists what you've sent, with a link to each report.",
                ),
            )
            .formFooter()
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let error = sheet.error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .symbolRenderingMode(.multicolor)
                    .font(.callout)
                HStack {
                    if sheet.unreachable {
                        Button(String(localized: "Send When Online"), action: sheet.queue)
                            .help(
                                String(
                                    localized: "Keep the report and send it the next time Redlamp can reach redlamp.app",
                                ),
                            )
                    }
                    Button(String(localized: "Save Report…"), action: saveReport)
                    Button(String(localized: "File on GitHub Instead…"), action: fileOnGitHub)
                        .help(
                            String(
                                localized: "Opens GitHub's new-issue page and copies the whole report; needs a GitHub account",
                            ),
                        )
                }
            }
            HStack {
                Text(sheet.dryRun
                    ? String(localized: "Debug build: sending is a dry run, and files nothing.")
                    : String(localized: "Reports are public. Please be kind: a person reads every one."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                if sheet.phase == .sending {
                    ProgressView().controlSize(.small)
                }
                Button(String(localized: "Cancel"), role: .cancel, action: dismiss)
                    .keyboardShortcut(.cancelAction)
                    .automationIdentifier("feedback.cancel")
                Button(sheet.error == nil ? String(localized: "Send Report") : String(localized: "Try Again")) {
                    Task { await sheet.send() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!sheet.canSend)
                .automationIdentifier("feedback.send")
            }
        }
    }

    private func saveReport() {
        guard let submission = try? sheet.submission() else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Redlamp Report \(Date().formatted(.iso8601.year().month().day()))"
        panel
            .message =
            String(localized: "Saves the report as a folder: report.md, its screenshots and diagnostics.json.")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try FeedbackFallbacks.save(submission, to: url)
        } catch {
            sheet
                .error =
                String(localized: "The report couldn't be saved: \(String(describing: error.localizedDescription))")
        }
    }

    private func fileOnGitHub() {
        guard let submission = try? sheet.submission() else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(FeedbackFallbacks.clipboardText(for: submission), forType: .string)
        openURL(FeedbackFallbacks.newIssueURL(for: submission))
    }

    private var titlePrompt: String {
        String(localized: "Title")
    }

    private var titlePlaceholder: String {
        switch kind {
        case .bug: String(localized: "What went wrong, in a line")
        case .idea: String(localized: "What you'd like, in a line")
        case .question: String(localized: "Your question, in a line")
        }
    }

    private var bodyLabel: String {
        switch kind {
        case .bug: String(localized: "What happened?")
        case .idea: String(localized: "What would you like to do?")
        case .question: String(localized: "Your question or message")
        }
    }
}

/// A report on a crash or a hang: what it's about, a title and a line of the person's own, kept
/// short, and what goes with it. It's a bug, filed under Crashes or Freezes; no screenshot, photo
/// or log of this session goes with it.
private struct IncidentSections: View {
    @Bindable var sheet: FeedbackSheetModel
    let incident: PendingIncident
    let preview: () -> Void

    var body: some View {
        Section {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor)
                VStack(alignment: .leading, spacing: 3) {
                    Text(incident.incident.headline).fontWeight(.semibold)
                    Text(about).font(.callout).foregroundStyle(.secondary)
                }
            }
            Picker(String(localized: "Kind"), selection: $sheet.report.kind) {
                ForEach(FeedbackReport.Kind.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .disabled(true)
            .help(String(localized: "A report on a crash or a hang is a bug"))
            LabeledContent(String(localized: "Area"), value: sheet.report.topic?.path ?? "")
        }

        Section {
            TextField(
                String(localized: "Title"),
                text: $sheet.report.title,
                prompt: Text(String(localized: "What went wrong, in a line")),
            )
            .automationIdentifier("feedback.title")
            WordsField(label: String(localized: "What were you doing?"), text: $sheet.report.body, height: 80)
                .automationIdentifier("feedback.words")
        } footer: {
            Text(sheet.report.details.incident
                ? String(localized: "Optional. Anything you remember about what led to it helps.")
                : String(localized: "Without what happened, the report needs your own words."))
                .formFooter()
        }

        Section {
            Toggle(String(localized: "What happened, with the threads' stacks"), isOn: $sheet.report.details.incident)
                .automationIdentifier("feedback.details.incident")
            Toggle(String(localized: "What I did in the 15 minutes before it"), isOn: $sheet.report.details.activity)
                .disabled(!sheet.context.activityLog)
                .automationIdentifier("feedback.details.activity")
            Toggle(String(localized: "The Mac and the Redlamp build"), isOn: $sheet.report.details.system)
                .automationIdentifier("feedback.details.system")
            HStack {
                Spacer()
                Button(String(localized: "Preview the Report…"), action: preview)
                    .automationIdentifier("feedback.preview")
            }
        } header: {
            Text(String(localized: "Included with your report"))
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                ActivityLogNote(isOn: sheet.context.activityLog)
                Text(
                    String(
                        localized: "Photos are named Photo A, Photo B. Check the preview for private details before sending. Report text and attachments will be public.",
                    ),
                )
                .formFooter()
            }
        }
    }

    /// "Today at 10:08, for 14 s, in Redlamp 0.3.2-alpha (431)".
    private var about: String {
        let incident = incident.incident
        return [
            IncidentBanner.when(incident.time),
            incident.kind == .hang ? incident.duration
                .map { String(localized: "for \(String(describing: Incident.seconds($0)))") } : nil,
            incident.version.map { String(localized: "in Redlamp \(String(describing: $0))") },
        ].compactMap(\.self).joined(separator: ", ")
    }
}

/// What the activity in a report holds and where it comes from, or that the activity log is off and none goes with it.
private struct ActivityLogNote: View {
    let isOn: Bool

    var body: some View {
        Text(isOn ? Self.on : Self.off)
            .formFooter()
            .automationIdentifier(isOn ? "feedback.activity-log.on" : "feedback.activity-log.off")
    }

    static let on = String(localized: """
    What you did comes from Redlamp's activity log: the tools, panels and edits you used, the messages \
    Redlamp showed and the photos you opened, named Photo A, Photo B. The log stays on this Mac and \
    leaves it only in a report you send. Settings › Privacy turns it off.
    """)
    static let off = String(localized: """
    The activity log is off in Settings › Privacy, so nothing you did goes with this report.
    """)
}

/// A labelled text box for the person's own words.
private struct WordsField: View {
    let label: String
    @Binding var text: String
    let height: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
            TextEditor(text: $text)
                .overlayScrollers()
                .font(.body)
                .frame(height: height)
                .scrollContentBackground(.hidden)
                .padding(4)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.04)))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.12)))
        }
    }
}

private struct ScreenshotsSection: View {
    @Bindable var sheet: FeedbackSheetModel

    var body: some View {
        Section {
            if let shot = sheet.windowShot {
                HStack(alignment: .top, spacing: 12) {
                    Thumbnail(jpeg: shot.jpeg)
                    VStack(alignment: .leading, spacing: 4) {
                        Toggle(
                            String(localized: "Include this screenshot of Redlamp's window"),
                            isOn: $sheet.includesWindowShot,
                        )
                        Text(
                            String(
                                localized: "It shows your photo and its file name, as they were when you opened this, and it will be public.",
                            ),
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
            }
            ForEach(sheet.report.screenshots) { shot in
                HStack(spacing: 12) {
                    Thumbnail(jpeg: shot.jpeg)
                    Text(shot.source).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button(String(localized: "Remove")) { sheet.removeScreenshot(shot.id) }
                }
            }
            HStack {
                Button(String(localized: "Add Image…"), action: chooseImages)
                Button(String(localized: "Paste")) {
                    if let shot = Screenshots.fromPasteboard() {
                        sheet.add(shot)
                    }
                }
                Spacer()
                Text(String(localized: "Up to \(String(describing: FeedbackReport.screenshotLimit))")).font(.caption)
                    .foregroundStyle(.secondary)
            }
            .disabled(!sheet.canAddScreenshot)
        } header: {
            Text(String(localized: "Screenshots"))
        } footer: {
            Text(
                String(
                    localized: "Images lose their metadata, location included, before they're sent. To show a video, add it to the report on GitHub once it's sent.",
                ),
            )
            .formFooter()
        }
        .dropDestination(for: URL.self) { urls, _ in
            let shots = urls.compactMap(Screenshots.screenshot(url:))
            shots.forEach(sheet.add)
            return !shots.isEmpty
        }
    }

    private func chooseImages() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = true
        panel.prompt = String(localized: "Add")
        guard panel.runModal() == .OK else { return }
        panel.urls.compactMap(Screenshots.screenshot(url:)).forEach(sheet.add)
    }
}

private struct Thumbnail: View {
    let jpeg: Data

    var body: some View {
        Group {
            if let image = NSImage(data: jpeg) {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
            } else {
                Color.secondary.opacity(0.1)
            }
        }
        .frame(width: 96, height: 60)
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.primary.opacity(0.12)))
    }
}

/// The issue exactly as it will be filed, before it's sent.
private struct ReportPreview: View {
    let submission: FeedbackSubmission
    let done: () -> Void
    @State private var selection = ""

    private var attachment: FeedbackSubmission.Attachment? {
        submission.attachments.first { $0.name == selection }
    }

    private var text: String {
        if let attachment {
            return String(decoding: attachment.data, as: UTF8.self)
        }
        return "# \(submission.title)\n\n\(submission.body)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(String(localized: "The report, as it will appear on GitHub")).font(.headline)
            Text(submission.title).font(.title3.weight(.semibold)).textSelection(.enabled)
            HStack(spacing: 6) {
                ForEach(submission.labels, id: \.self) { label in
                    Text(label)
                        .font(.caption)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.primary.opacity(0.08)))
                }
            }
            if !submission.attachments.isEmpty {
                Picker(String(localized: "Preview"), selection: $selection) {
                    Text(String(localized: "Report text")).tag("")
                    ForEach(submission.attachments, id: \.name) { file in
                        Text(verbatim: file.name).tag(file.name)
                    }
                }
            }
            ScrollView {
                if let attachment, attachment.type == "image/jpeg" {
                    if let image = NSImage(data: attachment.data) {
                        Image(nsImage: image)
                            .resizable()
                            .scaledToFit()
                            .accessibilityLabel(Text(verbatim: attachment.name))
                    } else {
                        Text(String(localized: "Unable to preview this image."))
                    }
                } else {
                    Text(verbatim: attachment == nil ? submission.body : text)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                }
            }
            .id(selection)
            .overlayScrollers()
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.04)))
            HStack {
                if attachment?.type != "image/jpeg" {
                    Button(String(localized: "Copy")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(text, forType: .string)
                    }
                }
                Spacer()
                Button(String(localized: "Done"), action: done).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 660, height: 660)
    }
}

private struct FeedbackQueued: View {
    let dismiss: () -> Void
    let showReports: () -> Void

    var body: some View {
        VStack(spacing: 18) {
            Spacer()
            Image(systemName: "tray.and.arrow.up")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(.secondary)
            Text(String(localized: "Saved, to send later")).font(.title2.weight(.semibold))
            Text(
                String(
                    localized: "Redlamp sends it the next time it can reach redlamp.app. Until then it waits in Your Reports.",
                ),
            )
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(maxWidth: 420)
            .multilineTextAlignment(.center)
            Spacer()
            HStack {
                Button(String(localized: "Your Reports…"), action: showReports)
                Spacer()
                Button(String(localized: "Done"), action: dismiss).keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
    }
}

private struct FeedbackSent: View {
    let result: FeedbackResult
    let dismiss: () -> Void
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(spacing: 18) {
            switch result {
            case let .filed(number, url):
                Spacer()
                Image(systemName: "checkmark.circle")
                    .font(.system(size: 44, weight: .light))
                    .foregroundStyle(.green)
                Text(String(localized: "Thank you. Report #\(String(describing: number)) is on GitHub."))
                    .font(.title2.weight(.semibold))
                VStack(alignment: .leading, spacing: 10) {
                    Text(
                        String(
                            localized: "Help › Your Reports lists it with its status, and links to it. You don't need a GitHub account to read it or its replies.",
                        ),
                    )
                    Text(
                        String(
                            localized: "To add a video, open the report on GitHub and drag the video into a comment. That needs a GitHub account.",
                        ),
                    )
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 460, alignment: .leading)
                HStack {
                    Button(String(localized: "Copy Link")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(url.absoluteString, forType: .string)
                    }
                    Button(String(localized: "Open on GitHub")) { openURL(url) }
                }
                Spacer()
            case let .dryRun(title, body, labels):
                Text(String(localized: "Dry run: nothing was filed")).font(.title3.weight(.semibold))
                Text(
                    String(
                        localized: "The relay would have filed this issue, labelled \(String(describing: labels.joined(separator: ", "))).",
                    ),
                )
                .font(.callout)
                .foregroundStyle(.secondary)
                ScrollView {
                    Text("# \(title)\n\n\(body)")
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                }
                .overlayScrollers()
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.04)))
            }
            HStack {
                Spacer()
                Button(String(localized: "Done"), action: dismiss).keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
    }
}
