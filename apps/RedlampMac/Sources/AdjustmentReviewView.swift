import RedlampEngineAPI
import RedlampUI
import SwiftUI

struct AdjustmentReviewView: View {
    let review: AdjustmentReview
    let draft: AdjustmentReview.Draft
    @State private var failed = false
    @State private var edit: Task<Void, Never>?

    var body: some View {
        if review.batch.preparing {
            Section {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Comparing selection locally…")
                    Spacer()
                    Text(verbatim: review.batch.completed.formatted()).monospacedDigit()
                    Button("Cancel") { edit?.cancel(); review.batch.reset() }
                }
            }
        } else if !review.batch.items.isEmpty {
            batchPanel
        } else {
            single
        }
    }

    private var single: some View {
        Section {
            HStack(spacing: 10) {
                image(draft.before, title: "Before")
                if let reference = draft.reference {
                    image(reference, title: "Reference photo")
                }
                image(draft.after, title: "After")
            }
            if draft.reference != nil {
                Button("Use this reference again") { edit?.cancel(); review.reject() }
                    .accessibilityIdentifier("assistant.reference.retry")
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
            if review.canPrepareBatch {
                Button("Compare selected photos locally") {
                    edit = Task {
                        failed = false
                        do { try await review.prepareBatch() }
                        catch {
                            if !Task.isCancelled {
                                failed = true
                            }
                        }
                    }
                }
                .accessibilityIdentifier("assistant.batch.prepare")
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
    }

    private var batchPanel: some View {
        let batch = review.batch
        return Section {
            HStack {
                Button("Back") { batch.reset(); failed = false }
                Spacer()
                Text(verbatim: "\(batch.included.count) / \(batch.items.count)").monospacedDigit()
                Button("Apply checked edits") {
                    do { try review.applyBatch() } catch { failed = true }
                }
                .disabled(batch.included.isEmpty).buttonStyle(.borderedProminent)
                .accessibilityIdentifier("assistant.batch.apply")
            }
            if failed {
                Text("Preview failed. The original edit is unchanged.").foregroundStyle(.red)
            }
            ForEach(batch.groups, id: \.self) { group in
                HStack {
                    Text("Lighting group \(group)").font(.headline)
                    Spacer()
                    Button("Select safe frames") { batch.selectSuggested(in: group, include: true) }
                    Button("Clear group") { batch.selectSuggested(in: group, include: false) }
                }.buttonStyle(.borderless)
                if group != 1 {
                    Text("Different lighting · excluded by default").font(.caption).foregroundStyle(.secondary)
                }
                ForEach(batch.items.filter { $0.group == group }) { item in
                    batchRow(item, batch: batch)
                }
            }
            Button("Reject") { review.reject() }
        } header: {
            Text("Review selection")
        } footer: {
            Text(
                "Groups are estimates. Each photo keeps its white balance. Only suggested frames from the first group start checked.",
            )
        }
    }

    private func batchRow(_ item: AdjustmentBatch.Item, batch: AdjustmentBatch) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Toggle(isOn: Binding(
                    get: { batch.included.contains(item.id) },
                    set: { batch.include(item, $0) },
                )) {
                    Text(verbatim: item.id.url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                }.toggleStyle(.checkbox).disabled(item.fields.isEmpty)
                Spacer()
                if let score = item.sharpness {
                    Text("Sharpness \(Int((score * 100).rounded()))").monospacedDigit()
                } else {
                    Text("Sharpness unavailable").foregroundStyle(.secondary)
                }
            }
            HStack {
                Text("Group brightness difference")
                Spacer()
                Text(item.difference, format: .number.precision(.fractionLength(1)).sign(strategy: .always()))
                    .monospacedDigit()
            }.font(.caption).foregroundStyle(.secondary)
            if item.outlier {
                Label("Exposure outlier · excluded by default", systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
            }
            if item.pick {
                Label(
                    item
                        .focus == .afPoint ? "Pick · sharpest at focus point" :
                        "Pick · sharpest in shared region",
                    systemImage: "star.fill",
                )
                .foregroundStyle(.tint)
            }
            HStack(spacing: 8) {
                image(item.before, title: "Before")
                image(item.after, title: "After")
            }
            ForEach(item.fields, id: \.self) { field in
                HStack {
                    Text(field.spec.label)
                    Spacer()
                    Text(item.base[field], format: .number.precision(.fractionLength(0 ... 2)))
                    Image(systemName: "arrow.right").foregroundStyle(.secondary)
                    Text(item.candidate[field], format: .number.precision(.fractionLength(0 ... 2)))
                }.monospacedDigit().font(.callout)
            }
            HStack {
                Text("Near clipping")
                Spacer()
                Text(item.clipBefore, format: .percent.precision(.fractionLength(2)))
                Image(systemName: "arrow.right")
                Text(item.clipAfter, format: .percent.precision(.fractionLength(2)))
            }.font(.caption).monospacedDigit().foregroundStyle(item.clipping ? Color.orange : Color.secondary)
            if item.reduced {
                Text("Half strength to protect highlights").font(.caption)
            }
            if item.edited {
                Text("Existing edit · excluded by default").font(.caption)
            }
        }.padding(.vertical, 6)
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
