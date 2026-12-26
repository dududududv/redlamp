import Foundation

/// One entry in the hint bar: "Reset ⌘ ⌫".
@_spi(Harness) public struct PaletteHint: Hashable, Sendable {
    public var title: String
    public var keys: [String]
    /// A held ⇧ or ⌥.
    public var isActive = false

    public init(_ title: String, _ keys: [String], isActive: Bool = false) {
        self.title = title
        self.keys = keys
        self.isActive = isActive
    }
}

/// Text with keycaps in it, for tips and the line beside the hint bar.
@_spi(Harness) public enum PaletteTipPart: Hashable, Sendable {
    case text(String)
    case keys([String])
}

@_spi(Harness) public extension CommandPaletteModel {
    /// The keys that work right now, for the hint bar.
    var hints: [PaletteHint] {
        switch level {
        case let .slider(_, typed):
            return [
                PaletteHint("×10", ["⇧"], isActive: heldModifiers.contains(.shift)),
                PaletteHint(String(localized: "Fine"), ["⌥"], isActive: heldModifiers.contains(.option)),
                PaletteHint(String(localized: "Reset"), ["⌘", "⌫"]),
                PaletteHint(typed.isEmpty ? String(localized: "Done") : String(localized: "Set"), ["↵"]),
                PaletteHint(String(localized: "Back"), ["Esc"]),
            ]
        case let .list(page, _, _):
            var hints: [PaletteHint] = []
            if let page, page.previews, !rows.isEmpty {
                hints.append(PaletteHint(String(localized: "Preview"), ["↑", "↓"]))
            }
            if let item = selectedItem {
                hints.append(PaletteHint(item.kind.verb, ["↵"]))
                if page != .actions, rowActions(for: item).count > 1 {
                    hints.append(PaletteHint(String(localized: "Actions"), ["⌘", "↵"]))
                }
            }
            hints.append(PaletteHint(isNested ? String(localized: "Back") : String(localized: "Close"), ["Esc"]))
            return hints
        }
    }

    /// Beside the hint bar: a tip at the top level, where you are in a picker.
    var leading: [PaletteTipPart] {
        switch level {
        case .slider:
            return []
        case let .list(page?, _, _):
            if let title = previewingTitle {
                return [
                    .text(
                        String(
                            localized: "\(String(describing: page.title)) · Previewing \(String(describing: title))",
                        ),
                    ),
                ]
            }
            return [.text(page.title)]
        case let .list(nil, query, _):
            if scope == .sliders, query.isEmpty {
                return [
                    .text(String(localized: "Sliders only ·")),
                    .keys(["⌫"]),
                    .text(String(localized: "searches everything")),
                ]
            }
            return PaletteTips.all[tip % PaletteTips.all.count]
        }
    }
}

/// The tips the top level shows, a different one each time the palette opens: tricks no
/// single row shows.
@_spi(Harness) public enum PaletteTips {
    public static var all: [[PaletteTipPart]] {
        [
            [.text(String(localized: "Type a value after a name:")), .keys([String(localized: "exposure 0.7")])],
            [
                .keys(ShortcutAction.findAdjustment.combos.first?.keys ?? ["⌘", "F"]),
                .text(String(localized: "searches sliders only")),
            ],
            [.text(String(localized: "In a slider, type a name to jump to another"))],
            [.text(String(localized: "Arrow through looks and recipes to preview them"))],
            [.text(String(localized: "The keys beside a command work without the palette"))],
            [
                .text(String(localized: "Hold")),
                .keys(["⇧"]),
                .text(String(localized: "or")),
                .keys(["⌥"]),
                .text(String(localized: "for bigger or finer steps")),
            ],
            [.keys(["⌘", "↵"]), .text(String(localized: "shows what else a row can do"))],
        ]
    }

    static let defaultsKey = "commandPaletteNextTip"

    /// The tip to show now; the next call returns the one after it.
    public static func next(_ defaults: UserDefaults = .standard) -> Int {
        let index = defaults.integer(forKey: defaultsKey) % all.count
        defaults.set((index + 1) % all.count, forKey: defaultsKey)
        return index
    }

    /// Makes `index` the next tip shown (the harness's tip picker).
    public static func setNext(_ index: Int, _ defaults: UserDefaults = .standard) {
        defaults.set(index % all.count, forKey: defaultsKey)
    }
}

/// The palette's own keys, for the ⌘/ sheet, with ⌘K's and ⌘F's as customised.
@_spi(Harness) public enum PaletteKeyReference {
    public static var keys: [PaletteHint] {
        [
            PaletteHint(
                String(localized: "Open the command palette"),
                ShortcutAction.commandPalette.combos.first?.keys ?? [],
            ),
            PaletteHint(
                String(localized: "Search sliders only"),
                ShortcutAction.findAdjustment.combos.first?.keys ?? [],
            ),
        ].filter { !$0.keys.isEmpty } + fixed
    }

    private static let fixed: [PaletteHint] = [
        PaletteHint(String(localized: "Move the highlight, or preview a choice"), ["↑", "↓"]),
        PaletteHint(String(localized: "Adjust, run, open or apply"), ["↵"]),
        PaletteHint(String(localized: "What else the row can do"), ["⌘", "↵"]),
        PaletteHint(String(localized: "Back, or close"), ["Esc"]),
        PaletteHint(String(localized: "Slider: step"), ["←", "→"]),
        PaletteHint(String(localized: "Slider: ×10 or finer steps"), ["⇧", "⌥"]),
        PaletteHint(String(localized: "Slider: previous or next slider"), ["↑", "↓"]),
        PaletteHint(String(localized: "Slider: reset"), ["⌘", "⌫"]),
        PaletteHint(String(localized: "Slider: done"), ["↵"]),
    ]
}
