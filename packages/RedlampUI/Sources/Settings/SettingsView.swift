import AppKit
import RedlampDesign
import RedlampEngineAPI
import SwiftUI

/// The Settings window (⌘,): one tab per section, each a grouped form.
public struct SettingsView: View {
    #if !REDLAMP_APP_STORE
        public static let supportURL = URL(string: "https://ko-fi.com/pdcgomes")!
    #endif

    @Bindable var theme: ThemeSettings
    let engine: (any EditingEngine)?
    let library: LibraryService?
    let recipes: RecipeCatalog?
    let checksForUpdates: Binding<Bool>?
    let assistantModel: EditorModel?
    let showsWhatsNew: Binding<Bool>?

    /// `library` is the library, when it's on. `recipes` is the editor's, whose firmware model the
    /// Experimental tab reports on. `checksForUpdates` is Sparkle's automatic-check setting, from
    /// builds that update themselves; the app passes it in because this package doesn't link
    /// Sparkle. `showsWhatsNew` is whether What's New opens after an update, in those builds too.
    public init(
        theme: ThemeSettings, engine: (any EditingEngine)? = nil, library: LibraryService? = nil,
        recipes: RecipeCatalog? = nil, checksForUpdates: Binding<Bool>? = nil, showsWhatsNew: Binding<Bool>? = nil,
        assistantModel: EditorModel? = nil,
    ) {
        self.theme = theme
        self.engine = engine
        self.library = library
        self.recipes = recipes
        self.checksForUpdates = checksForUpdates
        self.assistantModel = assistantModel
        self.showsWhatsNew = showsWhatsNew
    }

    public var body: some View {
        TabView {
            Tab(String(localized: "Appearance"), systemImage: "paintpalette") {
                AppearanceSettings(theme: theme)
            }
            if let library {
                Tab(String(localized: "Library"), systemImage: "photo.stack") {
                    LibrarySettings(library: library)
                }
            }
            Tab(String(localized: "Import"), systemImage: "sdcard") {
                ImportSettingsView(preferences: .shared)
            }
            Tab(String(localized: "Shortcuts"), systemImage: "keyboard") {
                ShortcutsSettings()
            }
            if let engine {
                Tab(String(localized: "Models"), systemImage: "cpu") {
                    ModelsSettings(engine: engine)
                }
            }
            if let assistantModel {
                Tab("AI", systemImage: "sparkles") {
                    AssistantSettings(model: assistantModel)
                }
            }
            Tab(String(localized: "Experimental"), systemImage: "flask") {
                FirmwareModelSettings(recipes: recipes)
            }
            Tab(String(localized: "Privacy"), systemImage: "hand.raised") {
                PrivacySettings(activityLog: .shared)
            }
            Tab(String(localized: "About"), systemImage: "info.circle") {
                AboutSettings(checksForUpdates: checksForUpdates, showsWhatsNew: showsWhatsNew, engine: engine)
            }
        }
        .frame(width: 500)
    }
}

private struct AppearanceSettings: View {
    @Bindable var theme: ThemeSettings

    var body: some View {
        Form {
            Section {
                ThemePicker(selection: $theme.selection)
                Picker(String(localized: "Appearance"), selection: $theme.selection.appearance) {
                    Label(String(localized: "Dark"), systemImage: "moon.fill").tag(ThemeAppearance.dark)
                    Label(String(localized: "Light"), systemImage: "sun.max.fill").tag(ThemeAppearance.light)
                }
                .pickerStyle(.segmented)
                LabeledContent(String(localized: "Tint")) {
                    TintSlider(tint: $theme.selection.tint)
                }
            } footer: {
                Text(String(localized: """
                Neutral is Redlamp's own grey, which never tints your judgment of color. \
                Lower the tint to keep a theme's tones without its hue.
                """))
                .formFooter()
            }
            Section {
                LabeledContent(String(localized: "Transparency")) {
                    TransparencySlider(transparency: $theme.panelTransparency)
                }
            } footer: {
                Text(String(localized: """
                How much of the blurred window background shows through the panels and the \
                filmstrip. At 0 % they are solid, so a zoomed-in photo passing beneath them \
                can't tint them. Reduce Transparency in Accessibility settings makes them solid.
                """))
                .formFooter()
            }
            Section {
                Toggle(String(localized: "Tint native controls"), isOn: $theme.selection.tintsNativeControls)
            } footer: {
                Text(String(localized: """
                Checkboxes, segmented pickers and buttons take the theme's accent \
                instead of the one chosen in System Settings.
                """))
                .formFooter()
            }
            CommandPaletteThemeSettings(theme: theme)
            Section {
                Toggle(
                    String(localized: "Hide automatically"),
                    isOn: Bindable(FilmstripPreference.shared).hidesAutomatically,
                )
                .accessibilityIdentifier("settings.filmstrip.hide-automatically")
                Toggle(String(localized: "Show info line"), isOn: Bindable(FilmstripPreference.shared).showsInfoLine)
                    .accessibilityIdentifier("settings.filmstrip.info-line")
                Picker(String(localized: "Thumbnails"), selection: Binding(
                    get: { FilmstripSize(cellHeight: FilmstripPreference.shared.cellHeight) },
                    set: { size in size.map { FilmstripPreference.shared.resize(to: $0.cellHeight) } },
                )) {
                    Text(String(localized: "Small")).tag(FilmstripSize?.some(.small))
                    Text(String(localized: "Medium")).tag(FilmstripSize?.some(.medium))
                    Text(String(localized: "Large")).tag(FilmstripSize?.some(.large))
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("settings.filmstrip.size")
            } header: {
                Text(String(localized: "Filmstrip"))
            } footer: {
                Text(String(localized: """
                The filmstrip slides in when the pointer reaches the bottom of the window, and away \
                once it leaves. Turned off, the filmstrip stays up and the photo is fitted above it. \
                The info line shows the folder, the count and the open photo above the thumbnails; \
                hidden, a selection's Sync, a sync's progress and a focus stack found show at the \
                filmstrip's top edge. Drag that edge to size the thumbnails between Small and Large. \
                View › Filmstrip and the filmstrip's own menu change these too.
                """))
                .formFooter()
            }
        }
        .overlayScrollers()
        .formStyle(.grouped)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// The command palette's theme: the app's, or one of its own from the same themes.
private struct CommandPaletteThemeSettings: View {
    @Bindable var theme: ThemeSettings

    var body: some View {
        Section {
            Picker(String(localized: "Theme"), selection: Binding(
                get: { theme.paletteSelection != nil },
                // Starts from the app's theme, so choosing one changes only what's picked.
                set: { theme.paletteSelection = $0 ? (theme.paletteSelection ?? theme.selection) : nil },
            )) {
                Text(String(localized: "Same as the app")).tag(false)
                Text(String(localized: "Its own")).tag(true)
            }
            .pickerStyle(.segmented)
            if theme.paletteSelection != nil {
                ThemePicker(selection: paletteSelection)
                Picker(String(localized: "Appearance"), selection: paletteSelection.appearance) {
                    Label(String(localized: "Dark"), systemImage: "moon.fill").tag(ThemeAppearance.dark)
                    Label(String(localized: "Light"), systemImage: "sun.max.fill").tag(ThemeAppearance.light)
                }
                .pickerStyle(.segmented)
                LabeledContent(String(localized: "Tint")) {
                    TintSlider(tint: paletteSelection.tint)
                }
            }
        } header: {
            Text(String(localized: "Command Palette"))
        } footer: {
            Text(String(localized: """
            The command palette (⌘K) floats over the photo. Give it its own theme to set it \
            apart from the panels, for example a light palette over a dark editor.
            """))
            .formFooter()
        }
    }

    private var paletteSelection: Binding<ThemeSelection> {
        Binding(
            get: { theme.paletteSelection ?? theme.selection },
            set: { theme.paletteSelection = $0 },
        )
    }
}

private struct AboutSettings: View {
    let checksForUpdates: Binding<Bool>?
    let showsWhatsNew: Binding<Bool>?
    let engine: (any EditingEngine)?
    private let info = Bundle.main.infoDictionary ?? [:]

    var body: some View {
        VStack(spacing: 6) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 112, height: 112)
                .padding(.bottom, 6)
            Text(info["CFBundleDisplayName"] as? String ?? "Redlamp")
                .font(.title2.weight(.semibold))
            Text(version)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            if let checksForUpdates {
                Toggle(String(localized: "Automatically check for updates"), isOn: checksForUpdates)
                    .padding(.top, 4)
            }
            if let showsWhatsNew {
                Toggle(String(localized: "Show what's new after updates"), isOn: showsWhatsNew)
            }
            Text(String(localized: "Redlamp develops your raw photos without ever touching the originals."))
                .multilineTextAlignment(.center)
                .padding(.top, 10)
            #if !REDLAMP_APP_STORE
                Link(String(localized: "Support Redlamp"), destination: SettingsView.supportURL)
                    .padding(.top, 4)
            #endif
            if let engine {
                Button(String(localized: "Acknowledgements and Trademarks")) {
                    AcknowledgementsWindowController.show(engine: engine)
                }
                .buttonStyle(.link)
            }
            if let copyright = info["NSHumanReadableCopyright"] as? String {
                Text(copyright)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
        .padding(.horizontal, 32)
    }

    private var version: String {
        let short = info["CFBundleShortVersionString"] as? String ?? "–"
        let build = info["CFBundleVersion"] as? String
        return build
            .map { String(localized: "Version \(String(describing: short)) (\(String(describing: $0)))") } ??
            String(localized: "Version \(String(describing: short))")
    }
}

extension Text {
    func formFooter() -> some View {
        font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct AssistantSettings: View {
    let model: EditorModel
    @State private var failed = false
    private var session: DesktopSession {
        model.assistant
    }

    var body: some View {
        Form {
            Section {
                Toggle("Allow local MCP access requests", isOn: Binding(get: { session.listening }, set: { enabled in
                    failed = false
                    if enabled {
                        do { try session.listen(model) } catch { failed = true; return }
                    } else {
                        session.disableRequests()
                    }
                    UserDefaults.standard.set(enabled, forKey: DesktopSession.preference)
                }))
                if failed {
                    Text("Could not start a local session. Reopen the photo and try again.").foregroundStyle(.red)
                }
                LabeledContent("Status", value: session.status)
                if session.external || session.pending != nil {
                    Button("Disconnect", role: .destructive) { session.stop() }
                }
            } header: {
                Text("MCP")
            } footer: {
                Text("Each connection needs your approval. Turning this off immediately disconnects external clients.")
            }
            Section {
                Button("View AI activity") { model.onShowAssistant?() }
                Button("Clear activity") { session.clearHistory() }.disabled(session.history.isEmpty)
            } footer: {
                Text("Only the last 40 events are kept in memory. No photos, paths or instructions are logged.")
            }
        }
        .formStyle(.grouped)
    }
}
