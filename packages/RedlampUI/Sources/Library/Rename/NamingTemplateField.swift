import AppKit
import RedlampLibrary

/// A naming template as it's typed (LIB-25), the one field Rename Photos and the import window share: a menu of
/// presets, the template's text, a menu of the tokens and modifiers that puts each where the cursor is, and the
/// template's error in words. With a store, the presets built in are followed by those saved, with Save as
/// Preset… and Delete; a text that matches none is Custom.
@MainActor
final class NamingTemplateField: NSObject, NSTextFieldDelegate {
    struct Preset {
        let title: String
        let template: NamingTemplate
        let options: NamingOptions?
        /// A saved preset's ID, for Delete.
        let saved: String?
    }

    let presets = NSPopUpButton()
    let field = GrowingTextField()
    let tokens = NSPopUpButton(frame: .zero, pullsDown: true)
    let error = NSTextField(wrappingLabelWithString: "")
    /// The text each time it changes here: typed, a token put in, or a preset chosen, with the preset's options.
    var onChange: ((String, NamingOptions?) -> Void)?
    /// What Save as Preset… keeps with the template.
    var options: () -> NamingOptions = { NamingOptions() }
    /// Asks for a new preset's name; nil when cancelled. Without it, Save as Preset… asks in an alert.
    var askName: ((@escaping @MainActor (String?) -> Void) -> Void)?

    private let builtIn: [Preset]
    private let store: NamingPresetStore?
    private var listed: [Preset] = []
    private let identifier: String
    private static let custom = -1
    private static let saveItem = -2
    private static let deleteItem = -3

    init(identifier: String, placeholder: String, presets: [(String, NamingTemplate)], store: NamingPresetStore?) {
        self.identifier = identifier
        builtIn = presets.map { Preset(title: $0.0, template: $0.1, options: nil, saved: nil) }
        self.store = store
        super.init()
        field.placeholderString = placeholder
        field.delegate = self
        field.setAccessibilityIdentifier(identifier)
        self.presets.target = self
        self.presets.action = #selector(presetChosen)
        self.presets.setAccessibilityIdentifier(identifier + ".preset")
        tokens.setAccessibilityIdentifier(identifier + ".tokens")
        tokens.menu = tokenMenu()
        error.textColor = .systemRed
        error.font = .systemFont(ofSize: 11)
        error.isHidden = true
        error.setAccessibilityIdentifier(identifier + ".error")
        reloadPresets()
    }

    /// The presets, the field with the tokens beside it, and the error, for a column.
    private(set) lazy var rows: [NSView] = {
        let row = NSStackView(views: [field, tokens])
        row.orientation = .horizontal
        row.spacing = 6
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        tokens.setContentHuggingPriority(.required, for: .horizontal)
        return [presets, row, error]
    }()

    /// The same for a narrow column: the presets with the tokens beside them, then the field across the column, so
    /// a template of dates has the room it needs, on two lines when one won't hold it; then the error.
    private(set) lazy var columnRows: [NSView] = {
        field.lines = 2
        let row = NSStackView(views: [presets, tokens])
        row.orientation = .horizontal
        row.spacing = 6
        presets.setContentHuggingPriority(.defaultLow, for: .horizontal)
        presets.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        tokens.setContentHuggingPriority(.required, for: .horizontal)
        return [row, field, error]
    }()

    /// The template's text; set while the field isn't being edited.
    var text: String {
        get { field.stringValue }
        set {
            if field.currentEditor() == nil, field.stringValue != newValue {
                field.stringValue = newValue
            }
            selectPreset()
        }
    }

    var isEditable = true {
        didSet {
            field.isEditable = isEditable
            presets.isEnabled = isEditable
            tokens.isEnabled = isEditable
        }
    }

    /// The template's error, in words; nil hides it.
    func show(error message: String?) {
        error.stringValue = message ?? ""
        error.isHidden = message == nil
    }

    // MARK: - Presets

    /// Lists the presets again: after one is saved or deleted.
    func reloadPresets() {
        listed = builtIn + (store?.saved ?? []).map {
            Preset(title: $0.name, template: $0.template, options: $0.options, saved: $0.id)
        }
        let menu = NSMenu()
        for (index, preset) in listed.enumerated() {
            if index == builtIn.count, index > 0 {
                menu.addItem(.separator())
            }
            menu.addItem(Self.item(preset.title, tag: index))
        }
        menu.addItem(.separator())
        menu.addItem(Self.item(String(localized: "Custom"), tag: Self.custom))
        if store != nil {
            menu.addItem(.separator())
            menu.addItem(Self.item(String(localized: "Save as Preset…"), tag: Self.saveItem))
            menu.addItem(Self.item(String(localized: "Delete Preset"), tag: Self.deleteItem))
        }
        presets.menu = menu
        presets.autoenablesItems = false
        selectPreset()
    }

    /// The preset whose template the text is, or Custom; Delete only for a saved one.
    private func selectPreset() {
        let template = try? NamingTemplate(parsing: field.stringValue)
        let index = template.flatMap { template in listed.lastIndex { $0.template == template } }
        presets.selectItem(withTag: index ?? Self.custom)
        presets.menu?.item(withTag: Self.deleteItem)?.isEnabled = index.map { listed[$0].saved != nil } ?? false
    }

    @objc private func presetChosen() {
        let tag = presets.selectedTag()
        switch tag {
        case Self.saveItem:
            selectPreset()
            askToSave()
        case Self.deleteItem:
            let template = try? NamingTemplate(parsing: field.stringValue)
            if let id = listed.last(where: { $0.template == template })?.saved {
                store?.delete(id)
            }
            reloadPresets()
        case 0 ..< listed.count:
            let preset = listed[tag]
            field.stringValue = preset.template.description
            changed(options: preset.options)
        default:
            break
        }
    }

    /// Saves the text and its options as a preset named `name`; false when the text doesn't read or the
    /// name is taken by a built-in preset.
    @discardableResult
    func save(as name: String) -> Bool {
        guard let store, let template = try? NamingTemplate(parsing: field.stringValue),
              store.save(name, template: template, options: options()) != nil
        else { return false }
        reloadPresets()
        return true
    }

    private func askToSave() {
        let named: @MainActor (String?) -> Void = { [weak self] name in
            guard let self, let name else { return }
            if !save(as: name) {
                NSSound.beep()
            }
        }
        if let askName {
            return askName(named)
        }
        let alert = NSAlert()
        alert.messageText = String(localized: "Save the Template as a Preset")
        alert.informativeText = String(localized: "The preset keeps the template and its options.")
        let name = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        name.placeholderString = String(localized: "Preset Name")
        alert.accessoryView = name
        alert.addButton(withTitle: String(localized: "Save"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.window.initialFirstResponder = name
        let answer: @MainActor (NSApplication.ModalResponse) -> Void = { response in
            named(response == .alertFirstButtonReturn ? name.stringValue : nil)
        }
        if let window = field.window {
            alert.beginSheetModal(for: window) { response in MainActor.assumeIsolated { answer(response) } }
        } else {
            answer(alert.runModal())
        }
    }

    private static func item(_ title: String, tag: Int) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.tag = tag
        return item
    }

    // MARK: - Tokens

    /// Each token in its group, then the modifiers: the item puts the token's example in, which shows its values.
    private func tokenMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: String(localized: "Insert Token"), action: nil, keyEquivalent: ""))
        for category in NamingField.Category.allCases {
            let submenu = NSMenu(title: Self.title(of: category))
            for field in NamingField.allCases where field.category == category {
                submenu.addItem(insertItem(Self.title(of: field), field.example))
                if field == .text {
                    submenu.addItem(insertItem(String(localized: "Shoot Name"), "{text:shoot}"))
                }
            }
            let item = NSMenuItem(title: submenu.title, action: nil, keyEquivalent: "")
            item.submenu = submenu
            menu.addItem(item)
        }
        let modifiers = NSMenu(title: String(localized: "Modifiers"))
        for (title, text) in Self.modifiers {
            modifiers.addItem(insertItem(title, text))
        }
        menu.addItem(.separator())
        let item = NSMenuItem(title: modifiers.title, action: nil, keyEquivalent: "")
        item.submenu = modifiers
        menu.addItem(item)
        return menu
    }

    private func insertItem(_ title: String, _ text: String) -> NSMenuItem {
        let item = NSMenuItem(title: "\(title)    \(text)", action: #selector(insertChosen(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = text
        item.setAccessibilityIdentifier("\(identifier).token.\(text)")
        return item
    }

    @objc private func insertChosen(_ item: NSMenuItem) {
        guard let text = item.representedObject as? String else { return }
        insert(text)
    }

    /// Puts `token` where the cursor is, or at the end; a modifier just after a token goes inside it.
    func insert(_ token: String) {
        if field.currentEditor() == nil {
            field.window?.makeFirstResponder(field)
        }
        guard let editor = field.currentEditor() as? NSTextView else {
            var text = field.stringValue
            if token.hasPrefix("|"), text.hasSuffix("}"), !text.hasSuffix("}}") {
                text.insert(contentsOf: token, at: text.index(before: text.endIndex))
            } else {
                text += token
            }
            field.stringValue = text
            return changed(options: nil)
        }
        var range = editor.selectedRange()
        if range.location == NSNotFound {
            range = NSRange(location: (editor.string as NSString).length, length: 0)
        }
        let before = (editor.string as NSString).substring(to: range.location)
        if token.hasPrefix("|"), range.length == 0, before.hasSuffix("}"), !before.hasSuffix("}}") {
            range.location -= 1
        }
        editor.insertText(token, replacementRange: range)
        field.stringValue = editor.string
        changed(options: nil)
    }

    func controlTextDidChange(_: Notification) {
        changed(options: nil)
    }

    private var lastText: String?

    private func changed(options: NamingOptions?) {
        let text = field.stringValue
        guard text != lastText || options != nil else { return }
        lastText = text
        selectPreset()
        onChange?(text, options)
    }

    // MARK: - Names

    static let modifiers: [(String, String)] = [
        (String(localized: "Capitals"), "|upper"), (String(localized: "Small Letters"), "|lower"), (
            String(localized: "Title Case"),
            "|title",
        ),
        (String(localized: "Characters 1 to 4"), "|range:1..4"), (
            String(localized: "The Last Four Characters"),
            "|range:-4..",
        ),
        (String(localized: "Replace Text"), "|replace:IMG_:Photo-"), (
            String(localized: "Regular Expression"),
            "|regex:\"^IMG_(\\d+)$\":\"Photo $1\"",
        ),
        (String(localized: "When Empty"), "|default:Untitled"), (String(localized: "Text Before"), "|before:\"(\""), (
            String(localized: "Text After"),
            "|after:\" - \"",
        ),
    ]

    static func title(of category: NamingField.Category) -> String {
        switch category {
        case .dates: String(localized: "Dates")
        case .camera: String(localized: "Camera")
        case .metadata: String(localized: "Metadata")
        case .file: String(localized: "File")
        case .numbers: String(localized: "Numbers")
        case .text: String(localized: "Text")
        }
    }

    static func title(of field: NamingField) -> String {
        switch field {
        case .date, .modified, .now, .camera, .make, .model, .lens, .iso, .aperture, .shutter, .focal, .width, .height:
            photoTitle(of: field)
        case .title, .caption, .creator, .copyright, .city, .state, .country, .sublocation, .keywords, .rating, .label,
             .flag, .album:
            metadataTitle(of: field)
        case .name, .original, .number, .ext, .folder, .version, .sequence, .total, .counter, .text:
            fileTitle(of: field)
        }
    }

    private static func photoTitle(of field: NamingField) -> String {
        switch field {
        case .date: String(localized: "Date Taken")
        case .modified: String(localized: "Date Modified")
        case .now: String(localized: "Today")
        case .camera: String(localized: "Camera")
        case .make: String(localized: "Make")
        case .model: String(localized: "Model")
        case .lens: String(localized: "Lens")
        case .iso: "ISO"
        case .aperture: String(localized: "Aperture")
        case .shutter: String(localized: "Shutter Speed")
        case .focal: String(localized: "Focal Length")
        case .width: String(localized: "Width")
        case .height: String(localized: "Height")
        default: ""
        }
    }

    private static func metadataTitle(of field: NamingField) -> String {
        switch field {
        case .title: String(localized: "Title")
        case .caption: String(localized: "Caption")
        case .creator: String(localized: "Creator")
        case .copyright: String(localized: "Copyright")
        case .city: String(localized: "City")
        case .state: String(localized: "State / Province")
        case .country: String(localized: "Country")
        case .sublocation: String(localized: "Sublocation")
        case .keywords: String(localized: "Keywords")
        case .rating: String(localized: "Rating")
        case .label: String(localized: "Label")
        case .flag: String(localized: "Flag")
        case .album: String(localized: "Apple Photos Album")
        default: ""
        }
    }

    private static func fileTitle(of field: NamingField) -> String {
        switch field {
        case .name: String(localized: "File Name")
        case .original: String(localized: "Original File Name")
        case .number: String(localized: "Original Number Suffix")
        case .ext: String(localized: "Extension")
        case .folder: String(localized: "Folder Name")
        case .version: String(localized: "Version Name")
        case .sequence: String(localized: "Sequence")
        case .total: String(localized: "Total")
        case .counter: String(localized: "Counter")
        case .text: String(localized: "Custom Text")
        default: ""
        }
    }
}
