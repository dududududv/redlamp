import Foundation
import RedlampDocument
import RedlampEngineAPI

/// History: this session's steps, undo and redo through them, and the photo's earlier sessions.
public extension EditorModel {
    var canUndo: Bool {
        historyIndex > 0
    }

    var canRedo: Bool {
        historyIndex < history.count - 1
    }

    /// Develop's step before this one, on the open photo. ⌘Z and ⇧⌘Z go to the newest change of either module
    /// (`EditorModel+LibraryUndo`), this among them.
    func undo() {
        commandPalette?.endBurst()
        endNudgeRun()
        guard canUndo else { return }
        goToHistory(historyIndex - 1)
    }

    func redo() {
        commandPalette?.endBurst()
        endNudgeRun()
        guard canRedo else { return }
        goToHistory(historyIndex + 1)
    }

    /// Clears the history of the edit open, this session's and its earlier ones saved with the photo; the photo's
    /// other edits keep theirs.
    func clearHistory() {
        guard opening == nil, assistant.driver == nil else { return }
        history = [HistoryStep(action: .clear, title: String(localized: "History Cleared"), recipe: recipe)]
        historyIndex = 0
        settingsSync.endRun()
        historyTask?.cancel()
        earlierSessions = []
        clearsSavedHistory = true
        saveNow()
    }

    /// Brings back a step of an earlier session as a new step of this one, so earlier sessions
    /// never change.
    func restoreHistory(_ step: HistoryStep, from session: HistorySession) {
        let started = session.started.formatted(date: .abbreviated, time: .shortened)
        commit(step.recipe, .restore, String(localized: "Restored")) { _ in started }
    }
}

extension EditorModel {
    /// Records the edit as a step, with the photo's exposure anchor from process 16 if it has none
    /// (`withPhotoAnchor`). With `value`, the step shows the value it changed in `previous` and now,
    /// or only now when they read the same. `autoSyncs` false for a step that reaches the rest of
    /// the selection another way; `anchors` false for an edit taken as another writer left it.
    func recordHistory(
        _ action: HistoryAction,
        _ title: String,
        from previous: EditRecipe? = nil,
        value: ((EditRecipe) -> String)? = nil,
        autoSyncs: Bool = true,
        anchors: Bool = true,
        handoff: HistoryStep.Handoff? = nil,
    ) {
        guard opening == nil else { return }
        let mark = handoff ?? assistant.historyMark ?? (editStart == nil ? nil : editHandoff)
        if anchors {
            anchorChangedEdit()
        }
        let after = value?(recipe)
        let before = previous.flatMap { value?($0) }
        let prior = history.indices.contains(historyIndex) ? history[historyIndex].recipe : previous
        defer {
            // A paste reaches the selection itself.
            if mark == nil, autoSyncs, action != .paste, let prior {
                autoSync(from: prior)
            }
        }
        if historyIndex < history.count - 1 {
            settingsSync.forget(history[(historyIndex + 1)...].map(\.id))
            history.removeSubrange((historyIndex + 1)...)
        }
        history.append(HistoryStep(
            action: action, title: title, before: before == after ? nil : before, after: after, recipe: recipe,
            handoff: mark,
        ))
        if history.count > 500 {
            history.removeFirst(history.count - 500)
        }
        historyIndex = history.count - 1
        developStepRecorded()
        activity.record(.edit, history[historyIndex].name)
    }

    /// Records a slider's change as a step: "Exposure", 0.00 → +0.50.
    func recordStep(for parameter: ParameterID, from previous: EditRecipe) {
        let spec = parameter.spec
        if parameter.isSpotScoped {
            let spot = selectedSpotID
            recordHistory(
                .retouch,
                String(localized: "Spot \(String(describing: spec.label))"),
                from: previous,
            ) { recipe in
                spec.formatted(recipe.spots.first { $0.id == spot }?[parameter] ?? spec.defaultValue)
            }
        } else if parameter.isPointColorScoped {
            recordPointColorStep(for: parameter, from: previous)
        } else if parameter.isMaskScoped {
            let mask = selectedMaskID
            let component = selectedComponentID
            recordHistory(
                .mask(nil),
                "\(selectedMask?.name ?? String(localized: "Mask")) \(spec.label)",
                from: previous,
            ) { recipe in
                spec.formatted(Self.maskValue(parameter, in: recipe, mask: mask, component: component))
            }
        } else {
            recordHistory(.adjustment(parameter), parameter.displayName, from: previous) {
                spec.formatted($0[parameter])
            }
        }
    }
}

extension EditorModel {
    struct AgentRun: Identifiable {
        let id: UUID
        let start: UUID
        let date: Date
        var rounds: Int
        var outcome: String?
        let hasBaseline: Bool
    }

    /// Newest first, scoped by the history loader to this photo and version.
    var agentRuns: [AgentRun] {
        var seen = Set<UUID>()
        var runs: [AgentRun] = []
        func visit(_ steps: ArraySlice<HistoryStep>) {
            guard steps.contains(where: { $0.handoff != nil }) else { return }
            let ids = Set(steps.map(\.id))
            for step in steps.reversed() {
                guard let mark = step.handoff else { continue }
                if mark.role == .restore {
                    seen.insert(mark.task)
                } else if runs.last?.id == mark.task {
                    if mark.role == .agent {
                        runs[runs.count - 1].rounds += 1
                    }
                } else if seen.insert(mark.task).inserted {
                    runs.append(AgentRun(
                        id: mark.task,
                        start: mark.start,
                        date: mark.started,
                        rounds: mark.role == .agent ? 1 : 0,
                        outcome: mark.outcome, hasBaseline: ids.contains(mark.start),
                    ))
                }
            }
        }
        visit(history.prefix(historyIndex + 1))
        for session in earlierSessions where session.versionID == openVersion {
            visit(session.steps[...])
        }
        return runs.filter { $0.rounds > 0 }
    }

    /// Read the original values from the recorded edits themselves. Treat each manual
    /// handoff as one net change, and every subsequent change outside the run as final.
    func agentRecovery(_ id: UUID) -> (before: EditRecipe, restored: EditRecipe)? {
        guard let run = agentRuns.first(where: { $0.id == id }), run.hasBaseline else { return nil }
        var before: EditRecipe?
        var prior: EditRecipe?
        var automated: EditRecipe?
        var originals: [ParameterID: Double] = [:]
        func protect(_ next: EditRecipe) {
            guard let automated else { return }
            originals = originals.filter { automated[$0.key] == next[$0.key] }
        }
        func visit(_ steps: ArraySlice<HistoryStep>) {
            for step in steps {
                if step.id == run.start {
                    before = step.recipe
                }
                guard before != nil else { continue }
                if let mark = step.handoff, mark.task == id {
                    if mark.role == .agent, let prior {
                        protect(prior)
                        for key in AdjustmentReview.controls
                            where prior[key] != step.recipe[key] && originals[key] == nil {
                            originals[key] = prior[key]
                        }
                        automated = step.recipe
                    }
                } else {
                    if let prior {
                        protect(prior)
                    }
                    protect(step.recipe)
                }
                prior = step.recipe
            }
        }
        for session in earlierSessions.reversed() where session.versionID == openVersion {
            visit(session.steps[...])
        }
        visit(history.prefix(historyIndex + 1))
        guard let before, automated != nil else { return nil }
        protect(recipe)
        var restored = recipe
        for (key, value) in originals {
            restored[key] = value
        }
        if restored != recipe {
            var unanchored = restored
            unanchored.exposureAnchor = before.exposureAnchor
            if unanchored == before {
                restored = before
            }
        }
        return (before, restored)
    }

    func restoreAgentRun(_ id: UUID) {
        guard assistant.driver == nil, DesktopSession.available(self), !isReadOnly, !isModalDialogOpen,
              editStart == nil, let run = agentRuns.first(where: { $0.id == id }),
              let recovery = agentRecovery(id), recovery.restored != recipe else { return }
        let previous = recipe
        assistant.dismissDelivery()
        commit(
            recovery.restored,
            .restore,
            String(localized: "Restore before agent edits"),
            autoSyncs: false,
            anchors: false,
            handoff: .init(task: id, start: run.start, started: run.date, role: .restore),
        )
        assistantSliders.show(from: previous, to: recipe, fields: AdjustmentReview.controls)
    }
}
