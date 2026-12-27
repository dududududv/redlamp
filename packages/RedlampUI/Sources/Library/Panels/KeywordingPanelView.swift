import AppKit
import RedlampDesign
import RedlampLibrary

/// The Keywording panel (LIB-21): the keywords of the photos selected as full paths, as tokens (LIB-45), those
/// only some of them have greyed with how many; a field that adds keywords, completing them from the library's
/// keywords and synonyms in a list under it and making new ones; and the keyword set ⌥1 to ⌥9 apply, chosen here,
/// its populated shortcuts shown in their original order, each naming its key, with the painter's
/// button beside it (`KeywordPainterButton`).
final class KeywordingPanelView: PanelStackView, NSTextFieldDelegate {
    private let panels: LibraryPanels
    private let summary = PanelControls.note("")
    private let progress = NSProgressIndicator()
    private let tokens = KeywordTokensView()
    /// Below the tokens, how many keywords they leave out.
    private let more = PanelControls.note("")
    private let entry = PanelControls.field(placeholder: String(localized: "Add Keywords"))
    private let completions = KeywordCompletionList()
    private let sets = NSPopUpButton()
    private let shortcuts: KeywordShortcuts
    private var displayedNames: [String] = []
    private var matches: [KeywordCompletion.Match] = []
    private var highlighted: Int?
    private var trackers: [Tracker] = []
    private var shown: (rows: [String], set: String?) = ([], nil)

    init(panels: LibraryPanels) {
        self.panels = panels
        shortcuts = KeywordShortcuts { [weak panels] number in
            _ = panels?.applyKeywordSet(number)
        }
        super.init(spacing: 8)
        setAccessibilityIdentifier("keywording")
        progress.style = .bar
        progress.controlSize = .small
        progress.isIndeterminate = false
        progress.isHidden = true
        more.isHidden = true
        tokens.isHidden = true
        shortcuts.isHidden = true
        tokens.onRemove = { [weak panels] path in _ = panels?.remove(path) }
        tokens.onHeightChange = { [weak self] delta in self?.rowsChanged(by: delta) }
        entry.delegate = self
        entry.setAccessibilityIdentifier("keywording.entry")
        entry.toolTip = String(localized: "Keywords separated by commas; a keyword inside another as Places > Portugal")
        completions.isHidden = true
        completions.onChoose = { [weak self] place in
            guard let self, matches.indices.contains(place) else { return }
            complete(with: matches[place])
            commit()
        }
        sets.controlSize = .regular
        sets.font = PanelControls.font
        sets.target = self
        sets.action = #selector(chooseSet)
        sets.setAccessibilityIdentifier("keywording.sets")
        sets.lineBreakMode = .byTruncatingTail
        addFullWidth(summary)
        addFullWidth(progress)
        addFullWidth(tokens)
        addFullWidth(more)
        addFullWidth(entry)
        addFullWidth(completions)
        let painter = KeywordPainterButton(model: panels.model)
        // The set's name is cut short before the painter's button is.
        sets.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        painter.setContentCompressionResistancePriority(.required, for: .horizontal)
        painter.setContentHuggingPriority(.required, for: .horizontal)
        addFullWidth(PanelControls.form([(String(localized: "Keyword Set"), PanelControls.row([sets, painter]))]))
        addFullWidth(shortcuts)
        stack.setCustomSpacing(4, after: progress)
        stack.setCustomSpacing(4, after: tokens)
        stack.setCustomSpacing(4, after: entry)
        stack.setCustomSpacing(12, after: completions)
    }

    override func height(forWidth width: CGFloat) -> CGFloat {
        tokens.place(in: width)
        shortcuts.prepare(for: width)
        return super.height(forWidth: width)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        trackers.forEach { $0.cancel() }
        trackers = []
        guard window != nil else { return }
        trackers = [
            Tracker { [weak self] in
                guard let self else { return }
                showSelection(panels.selection)
            },
            Tracker { [weak self] in
                guard let self else { return }
                showSets(panels.keywordSets, active: panels.activeSet, selection: panels.selection)
            },
            Tracker { [weak self] in
                guard let self else { return }
                showProgress(panels.progress)
            },
        ]
    }

    // MARK: - Showing

    /// The keywords of the photos selected, as tokens kept from one selection to the next (`KeywordTokensView`),
    /// which say when their height changes, so the panel isn't measured again for a held arrow key's every photo.
    private func showSelection(_ selection: PanelSelection) {
        MetadataPanelView.set(summary, to: Self.summary(of: selection))
        let enabled = selection.isAvailable && !selection.ids.isEmpty
        if entry.isEnabled != enabled {
            entry.isEnabled = enabled
        }
        let all = selection.orderedKeywords
        let ordered = all.prefix(Self.rowLimit)
        let rows = ordered.map { "\($0.path.text) \($0.count)" } + ["\(all.count)", "\(selection.ids.count)"]
        guard rows != shown.rows else { return }
        shown.rows = rows
        let wasHidden = tokens.isHidden
        tokens.isHidden = ordered.isEmpty
        tokens.show(ordered, of: selection.ids.count)
        if wasHidden != tokens.isHidden {
            rowsChanged()
        }
        more
            .stringValue =
            String(localized: "and \(String(describing: all.count - ordered.count)) more, in the Keyword List")
        let hidesMore = all.count <= ordered.count
        if more.isHidden != hidesMore {
            more.isHidden = hidesMore
            rowsChanged()
        }
    }

    /// Keywords shown at most: a selection of thousands can have hundreds.
    static let rowLimit = 40

    static func summary(of selection: PanelSelection) -> String {
        if !selection.isAvailable {
            return selection
                .count == 0 ? String(localized: "No photo selected") :
                String(localized: "Keywords need the folder in the library")
        }
        let count = selection.ids.count
        switch count {
        case 0: return String(localized: "No photo selected")
        case 1: return selection
            .count > 1 ? String(localized: "On 1 of \(String(describing: selection.count)) selected photos") :
            String(localized: "On the active photo")
        default: return String(
                localized: "On \(String(describing: count.formatted(.number.locale(Locale(identifier: "en_US"))))) selected photos",
            )
        }
    }

    private func showSets(_ all: [KeywordSet], active: KeywordSet?, selection: PanelSelection) {
        let names = all.map(\.name)
        if displayedNames != names || sets.itemTitles != all.map(\.displayTitle) {
            displayedNames = names
            sets.removeAllItems()
            for set in all {
                let item = NSMenuItem(title: set.displayTitle, action: nil, keyEquivalent: "")
                item.representedObject = set.name
                sets.menu?.addItem(item)
            }
        }
        sets.isEnabled = !all.isEmpty
        if let active, let index = all.firstIndex(where: { $0.name == active.name }),
           sets.indexOfSelectedItem != index {
            sets.selectItem(at: index)
        }
        sets.toolTip = active?.displayTitle
        if shortcuts.show(active, selection: selection) {
            shortcuts.isHidden = shortcuts.isEmpty
            rowsChanged()
        }
    }

    private func showProgress(_ shown: PanelProgress?) {
        if progress.isHidden != (shown == nil) {
            progress.isHidden = shown == nil
            rowsChanged()
        }
        progress.setAccessibilityElement(shown != nil)
        if let shown {
            progress.maxValue = Double(max(shown.total, 1))
            progress.doubleValue = Double(shown.done)
            progress
                .toolTip =
                String(
                    localized: "\(String(describing: shown.title)): \(String(describing: shown.done)) of \(String(describing: shown.total))",
                )
        }
    }

    @objc private func chooseSet() {
        guard let name = sets.selectedItem?.representedObject as? String else { return }
        panels.chooseKeywordSet(name)
    }

    // MARK: - The field and its completions

    func controlTextDidChange(_: Notification) {
        matches = panels.completions(entry.stringValue)
        highlighted = nil
        showCompletions()
    }

    func control(_: NSControl, textView _: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveDown(_:)) where !matches.isEmpty:
            highlighted = min((highlighted ?? -1) + 1, matches.count - 1)
            showCompletions()
            return true
        case #selector(NSResponder.moveUp(_:)) where !matches.isEmpty:
            highlighted = highlighted.map { max($0 - 1, 0) }
            showCompletions()
            return true
        case #selector(NSResponder.insertTab(_:)) where !matches.isEmpty:
            complete(with: matches[highlighted ?? 0])
            return true
        case #selector(NSResponder.insertNewline(_:)):
            if let highlighted, matches.indices.contains(highlighted) {
                complete(with: matches[highlighted])
            }
            commit()
            return true
        case #selector(NSResponder.cancelOperation(_:)) where !matches.isEmpty:
            matches = []
            showCompletions()
            return true
        default:
            return false
        }
    }

    /// The term being typed replaced by `match`'s path, written as the field reads it.
    private func complete(with match: KeywordCompletion.Match) {
        var terms = entry.stringValue.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        let path = match.path.names.joined(separator: " > ")
        if terms.isEmpty {
            terms = [path]
        } else {
            terms[terms.count - 1] = (terms.count > 1 ? " " : "") + path
        }
        entry.stringValue = terms.joined(separator: ",")
        entry.currentEditor()?.moveToEndOfDocument(nil)
        matches = []
        showCompletions()
    }

    private func commit() {
        let text = entry.stringValue
        guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        if panels.addKeywords(text) || panels.hasEverywhere(entered: text) {
            entry.stringValue = ""
        }
        matches = []
        showCompletions()
    }

    private func showCompletions() {
        let wasHidden = completions.isHidden
        completions.show(matches, highlighted: highlighted)
        completions.isHidden = matches.isEmpty
        if !wasHidden || !matches.isEmpty {
            rowsChanged()
        }
    }
}

/// Fit only occupied shortcuts into the panel, retaining each original key.
/// Frames and measured height come from the same calculation, including at
/// fractional sidebar widths. No NSGridView column constraints are needed.
private final class KeywordShortcuts: NSView {
    private var buttons: [KeywordShortcutButton] = []
    private var visible: [KeywordShortcutButton] = []
    private var measuredWidth: CGFloat?
    private lazy var height = heightAnchor.constraint(equalToConstant: 0)
    private static let gap = Metrics.panelRowSpacing
    private static let rowHeight = Metrics.controlRowMinHeight

    init(apply: @escaping @MainActor (Int) -> Void) {
        super.init(frame: .zero)
        height.isActive = true
        for number in 1 ... KeywordSet.size {
            let button = KeywordShortcutButton(number: number, apply: apply)
            button.isHidden = true
            addSubview(button)
            buttons.append(button)
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var isFlipped: Bool {
        true
    }

    var isEmpty: Bool {
        visible.isEmpty
    }

    func show(_ set: KeywordSet?, selection: PanelSelection) -> Bool {
        var occupied: [KeywordShortcutButton] = []
        for (index, button) in buttons.enumerated() {
            guard let path = set?.keyword(forShortcut: index + 1) else {
                button.isHidden = true
                button.isEnabled = false
                continue
            }
            occupied.append(button)
            let selected = selection.hasEverywhere(path) == true
            button.isHidden = false
            button.isEnabled = !selection.ids.isEmpty
            button.state = selected ? .on : .off
            button.toolTip = "⌥\(index + 1)  \(path.displayName)"
            button.setAccessibilityLabel(path.displayName)
            if button.title != path.name {
                button.title = path.name
            }
        }
        guard visible != occupied else { return false }
        visible = occupied
        prepare(for: bounds.width)
        needsLayout = true
        return true
    }

    private func columns(_ width: CGFloat) -> Int {
        min(max(1, visible.count), max(1, min(3, Int((max(width, 0) + Self.gap) / 84))))
    }

    func prepare(for width: CGFloat) {
        if measuredWidth != width {
            measuredWidth = width
            needsLayout = true
        }
        let count = columns(width)
        let rows = (visible.count + count - 1) / count
        let total = CGFloat(rows) * Self.rowHeight + CGFloat(max(0, rows - 1)) * Self.gap
        if height.constant != total {
            height.constant = total
        }
    }

    override func layout() {
        super.layout()
        // On a 1x display AppKit can round the stack outwards by half a point.
        // Use the panel's measured width for the column count and clamp the trailing edge.
        let width = min(bounds.width, measuredWidth ?? bounds.width)
        let count = columns(measuredWidth ?? width)
        let pitch = (width + Self.gap) / CGFloat(count)
        for (index, button) in visible.enumerated() {
            let column = CGFloat(index % count)
            let x = (column * pitch).rounded()
            let y = CGFloat(index / count) * (Self.rowHeight + Self.gap)
            let end = ((column + 1) * pitch).rounded() - Self.gap
            button.frame = CGRect(x: x, y: y, width: max(0, min(width, end) - x), height: Self.rowHeight)
        }
    }
}

/// Keep the keyboard hint separate so a long keyword cannot truncate it.
/// NSButton retains keyboard, accessibility and press handling.
private final class KeywordShortcutButton: NSButton {
    private let number: Int
    private let apply: @MainActor (Int) -> Void

    init(number: Int, apply: @escaping @MainActor (Int) -> Void) {
        self.number = number
        self.apply = apply
        super.init(frame: .zero)
        setButtonType(.pushOnPushOff)
        isBordered = false
        target = self
        action = #selector(pressed)
        setAccessibilityIdentifier("keywording.set.\(number)")
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    @objc private func pressed() {
        apply(number)
    }

    override func draw(_: NSRect) {
        let selected = state == .on
        let fill = selected ? Palette.accent.withAlphaComponent(isHighlighted ? 0.31 : 0.18)
            : (isHighlighted ? Palette.well : Palette.wellRest).nsColor
        fill.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: Metrics.cardRadius, yRadius: Metrics.cardRadius).fill()
        let key = NSAttributedString(string: "⌥\(number)", attributes: [
            .font: Typography.caption.nsFont,
            .foregroundColor: isEnabled ? Palette.secondaryLabel.nsColor : Palette.tertiaryLabel.nsColor,
        ])
        let inset: CGFloat = 7
        let right = bounds.maxX - inset - ceil(key.size().width)
        key.draw(at: CGPoint(x: right, y: floor(bounds.midY - key.size().height / 2)))
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let label = NSAttributedString(string: title, attributes: [
            .font: PanelControls.font, .paragraphStyle: paragraph,
            .foregroundColor: isEnabled ? Palette.value.nsColor : Palette.tertiaryLabel.nsColor,
        ])
        let height = ceil(label.size().height)
        label.draw(in: CGRect(
            x: inset,
            y: floor(bounds.midY - height / 2),
            width: max(0, right - inset - 4),
            height: height,
        ))
    }
}
