import RedlampDesign
import SwiftUI

/// Use the same selection shape for text and symbol segments. Keep the label inside the
/// glass so the material never samples the selected text as part of the backdrop.
struct InspectorSegments<Option: CaseIterable & Hashable, Content: View>: View {
    let title: String
    @Binding var selection: Option
    @ViewBuilder let content: (Option) -> Content

    @Namespace private var glass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GlassEffectContainer(spacing: 0) {
            HStack(spacing: 0) {
                ForEach(Array(Option.allCases), id: \.self) { choice in
                    let selected = selection == choice
                    Button { selection = choice } label: {
                        let label = content(choice)
                            .font(.system(size: 12, weight: selected ? .semibold : .regular))
                            .foregroundStyle(selected ? Theme.value : Theme.label)
                            .frame(maxWidth: .infinity, minHeight: 24)
                            .contentShape(Capsule())
                        if selected {
                            label.glassEffect(.regular.interactive())
                                .glassEffectID("selection", in: glass)
                        } else {
                            label
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(2)
            .background(Theme.well, in: Capsule())
            .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: selection)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }
}

/// The selected value of an inspector menu, including long profile names.
struct InspectorMenuLabel: View {
    let value: String
    var symbol: String?

    var body: some View {
        HStack(spacing: 6) {
            if let symbol {
                Image(systemName: symbol).foregroundStyle(Theme.label)
            }
            Text(value).foregroundStyle(Theme.value).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
            Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Theme.label)
        }
        .font(Typography.inspectorLabel.font)
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, minHeight: 26)
        .background(Theme.selection, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .contentShape(Rectangle())
    }
}

/// An option of a `ChoiceMenu`: its name, and the glyph shown beside it.
protocol MenuChoice: Hashable {
    var name: String { get }
    var symbol: String { get }
}

/// A choice among a few options, as a pop-up menu showing each option's glyph beside its name:
/// unlike a segmented control, it keeps its row's label column and never truncates a name.
struct ChoiceMenu<Choice: MenuChoice>: View {
    let title: String
    @Binding var selection: Choice
    let choices: [Choice]

    init(_ title: String, selection: Binding<Choice>, choices: [Choice]) {
        self.title = title
        _selection = selection
        self.choices = choices
    }

    @Environment(\.controlSize) private var controlSize

    private var picker: some View {
        Picker(title, selection: $selection) {
            ForEach(choices, id: \.self) { choice in
                Label(choice.name, systemImage: choice.symbol).tag(choice)
            }
        }
        .labelsHidden()
    }

    var body: some View {
        if controlSize == .mini {
            picker.pickerStyle(.menu).fixedSize()
        } else {
            Menu {
                picker.pickerStyle(.inline)
            } label: {
                InspectorMenuLabel(value: selection.name, symbol: selection.symbol)
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(.plain)
            .accessibilityLabel(title)
            .accessibilityValue(selection.name)
        }
    }
}

extension ChoiceMenu where Choice: CaseIterable {
    init(_ title: String, selection: Binding<Choice>) {
        self.init(title, selection: selection, choices: Array(Choice.allCases))
    }
}
