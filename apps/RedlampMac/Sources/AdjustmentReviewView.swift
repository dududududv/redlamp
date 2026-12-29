import RedlampEngineAPI
import RedlampUI
import SwiftUI

struct AdjustmentReviewView: View {
    let review: AdjustmentReview
    let draft: AdjustmentReview.Draft
    @State private var failed = false
    @State private var edit: Task<Void, Never>?

    var body: some View {
        Section {
            HStack(spacing: 10) {
                image(draft.before, title: "Before")
                image(draft.after, title: "After")
            }
            ForEach(draft.fields, id: \.self) { field in
                HStack {
                    Text(field.spec.label)
                    Spacer()
                    Text(draft.base[field], format: .number.precision(.fractionLength(0 ... 2)))
                        .foregroundStyle(.secondary)
                    Image(systemName: "arrow.right").foregroundStyle(.tertiary)
                    Text(draft.recipe[field], format: .number.precision(.fractionLength(0 ... 2)))
                        .frame(minWidth: 45, alignment: .trailing)
                    Stepper(field.spec.label) {
                        update(field, step: field.spec.step)
                    } onDecrement: {
                        update(field, step: -field.spec.step)
                    }
                    .labelsHidden()
                    .disabled(review.rendering)
                    .accessibilityIdentifier("assistant.adjust." + field.rawValue)
                }
                .monospacedDigit()
            }
            if failed {
                Text("Preview failed. The original edit is unchanged.").foregroundStyle(.red)
            }
            HStack {
                Button("Reject") { edit?.cancel(); review.reject() }
                    .accessibilityIdentifier("assistant.reject")
                Spacer()
                if review.rendering {
                    ProgressView().controlSize(.small)
                }
                Button("Apply to current photo") { review.accept() }
                    .accessibilityIdentifier("assistant.accept")
                    .disabled(!review.canAccept || failed)
                    .buttonStyle(.borderedProminent)
            }
        } footer: {
            Text("Only the current photo will change. Undo once with ⌘Z.")
        }
        .onDisappear { edit?.cancel() }
    }

    private func image(_ image: CGImage, title: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Image(decorative: image, scale: 1).resizable().scaledToFit()
                .frame(maxWidth: .infinity, maxHeight: 200).clipShape(.rect(cornerRadius: 8))
            Text(title).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func update(_ field: ParameterID, step: Double) {
        let range = field.spec.range
        let value = min(range.upperBound, max(range.lowerBound, draft.recipe[field] + step))
        edit?.cancel()
        edit = Task {
            failed = false
            do { try await review.revise(field, to: value) }
            catch {
                if !Task.isCancelled {
                    failed = true
                }
            }
        }
    }
}
