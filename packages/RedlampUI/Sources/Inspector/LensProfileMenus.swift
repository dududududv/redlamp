import RedlampDesign
import RedlampEngineAPI
import SwiftUI

/// Lightroom's Setup menu for lens profiles (LNS-15): Default and Auto match a profile to the
/// photo's lens; Custom keeps the one chosen in the menus below.
struct LensProfileSetupPicker: View {
    @Environment(EditorModel.self) private var model

    var body: some View {
        Picker(String(localized: "Setup"), selection: Binding(
            get: { model.lensProfileSetup },
            set: { model.setLensProfileSetup($0) },
        )) {
            ForEach(LensProfileChoice.Setup.allCases, id: \.self) { Text($0.name).tag($0) }
        }
        .labelsHidden()
        .controlSize(.small)
        .disabled(model.info?.isRaw != true)
        .help(
            String(
                localized: "Default and Auto use the lens profile matched to the photo's lens; Custom, the one chosen below",
            ),
        )
    }
}

/// Lightroom's Make, Model and Profile menus (LNS-15), over the lens profiles on this Mac the photo
/// can use. Choosing in any of them chooses a profile, and makes the Setup Custom.
struct LensProfilePicker: View {
    enum Level {
        case make, model, profile
    }

    @Environment(EditorModel.self) private var model
    let level: Level

    /// "" stands for no profile.
    static func items(_ level: Level, in model: EditorModel) -> [(tag: String, title: String)] {
        let options = model.lensProfileOptions ?? []
        let shown = model.shownLensProfile
        func unique(_ names: [String]) -> [(tag: String, title: String)] {
            var seen = Set<String>()
            return names.filter { seen.insert($0).inserted }.map { ($0, $0) }
        }
        let items: [(tag: String, title: String)] = switch level {
        case .make: unique(options.map(\.make))
        case .model: unique(options.filter { $0.make == shown?.make }.map(\.model))
        case .profile:
            options.filter { $0.make == shown?.make && $0.model == shown?.model }.map { option in
                let same = options.filter {
                    $0.make == option.make && $0.model == option.model && $0.name == option.name
                }
                guard same.count > 1 else { return (option.fileName, option.name) }
                let duplicate = same.filter { $0.folder == option.folder }.count > 1
                let suffix = duplicate ? option.fileName : option.folder.shortName
                return (option.fileName, option.name + " (\(suffix))")
            }
        }
        return shown == nil ? [("", String(localized: "None"))] + items : items
    }

    static func selection(_ level: Level, in model: EditorModel) -> String {
        guard let shown = model.shownLensProfile else { return "" }
        return switch level {
        case .make: shown.make
        case .model: shown.model
        case .profile: shown.fileName
        }
    }

    var body: some View {
        let items = Self.items(level, in: model)
        Picker(Self.label(level), selection: Binding(
            get: { Self.selection(level, in: model) },
            set: { choose($0) },
        )) {
            ForEach(items, id: \.tag) { Text($0.title).tag($0.tag) }
        }
        .labelsHidden()
        .controlSize(.small)
        .disabled(model.info?.isRaw != true || (model.lensProfileOptions ?? []).isEmpty)
        .help(Self.help(level, in: model))
    }

    private func choose(_ tag: String) {
        guard !tag.isEmpty, tag != Self.selection(level, in: model) else { return }
        switch level {
        case .make: model.chooseLensProfile(make: tag)
        case .model: model.chooseLensProfile(make: model.shownLensProfile?.make ?? "", model: tag)
        case .profile:
            if let option = model.lensProfileOptions?.first(where: { $0.fileName == tag }) {
                model.chooseLensProfile(option)
            }
        }
    }

    static func label(_ level: Level) -> String {
        switch level {
        case .make: String(localized: "Make")
        case .model: String(localized: "Model")
        case .profile: String(localized: "Profile")
        }
    }

    static func help(_ level: Level, in model: EditorModel) -> String {
        guard !(model.lensProfileOptions ?? []).isEmpty else {
            return String(
                localized: "No lens profile on this Mac fits this photo. Put LCP files in your Lens Profiles folder, or ",
            )
                + String(localized: "install Lightroom Classic or Camera Raw")
        }
        return switch level {
        case .make: String(localized: "The lens's maker")
        case .model: String(localized: "The lens")
        case .profile: model.shownLensProfile
            .map { String(localized: "\(String(describing: $0.fileName)), in \(String(describing: $0.folder.name))")
            } ??
            String(localized: "The lens profile")
        }
    }
}

/// Common matches are one click away. Keep the large maker/model list out of the
/// inspector until requested, especially on Macs with thousands of Adobe profiles.
struct LensSourceMenu: View {
    @Environment(EditorModel.self) private var model
    let status: String

    var body: some View {
        let matches = model.matchedLensProfiles
        let current = model.lensCorrection?.profileFileName
        let available = !matches.isEmpty && model.lensCorrection == nil
        let sources = matches.map(\.folder.shortName).joined(separator: " / ")
        let caption = Text(available ? sources + " · " + String(localized: "Choose matched profile") : status)
            .font(Theme.captionFont)
            .foregroundStyle(.secondary)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
        if matches.isEmpty {
            caption
        } else {
            Menu {
                Button(String(localized: "Default")) { model.setLensProfileSetup(.defaults) }
                ForEach(matches, id: \.fileName) { option in
                    Button {
                        model.applyLensMatch(option)
                    } label: {
                        let title = option.folder.shortName + " · " + option.model
                        if current == option.fileName {
                            Label(title, systemImage: "checkmark")
                        } else {
                            Text(title)
                        }
                    }
                    .accessibilityIdentifier("lens.match." + option.folder.rawValue)
                }
            } label: {
                HStack(spacing: 4) {
                    caption
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .medium))
                }
                .contentShape(.rect)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .accessibilityIdentifier("lens.source")
        }
    }
}

/// Holding the button bypasses this panel only. A keyboard/VoiceOver activation
/// without a pointer gesture toggles the same preview.
struct LensCompareButton: View {
    @Environment(EditorModel.self) private var model
    @GestureState private var held = false
    var body: some View {
        Text(model.previewWithoutLens ? String(localized: "Before correction") : String(localized: "Hold to compare"))
            .font(Theme.captionFont)
            .foregroundStyle(model.previewWithoutLens ? Theme.accent : Theme.label)
            .padding(.horizontal, 7)
            .frame(minWidth: 46, minHeight: 22)
            .background(.primary.opacity(0.07), in: .capsule)
            .contentShape(.rect)
            .fixedSize()
            .opacity(model.canPreviewLens ? 1 : 0.45)
            .gesture(DragGesture(minimumDistance: 0).updating($held) { _, state, _ in state = true })
            .onChange(of: held) { _, down in model.previewWithoutLens = down && model.canPreviewLens }
            .onDisappear { model.previewWithoutLens = false }
            .onChange(of: model.canPreviewLens) { _, available in
                if !available {
                    model.previewWithoutLens = false
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
                model.previewWithoutLens = false
            }
            .disabled(!model.canPreviewLens)
            .accessibilityAddTraits(.isButton)
            .accessibilityIdentifier("lens.compare")
            .accessibilityAction {
                if model.canPreviewLens {
                    model.previewWithoutLens.toggle()
                }
            }
            .help(String(localized: "Hold to preview without lens corrections. Release to restore."))
    }
}
