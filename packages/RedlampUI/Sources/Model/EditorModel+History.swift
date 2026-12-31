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
            let removed = history.count - 500
            settingsSync.trimHistory(history.prefix(removed), session: historySessionID)
            history.removeFirst(removed)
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
        let sessions = earlierSessions.filter { $0.versionID == openVersion }
        let visible = history.prefix(historyIndex + 1)
        // A restore whose baseline has been pruned can shadow an older value. Do not
        // offer to reconstruct a run across that gap. Newer runs remain independent.
        let retained = Set(visible.map(\.id)).union(sessions.flatMap { $0.steps.map(\.id) })
        var complete = true
        func visit(_ steps: ArraySlice<HistoryStep>) {
            guard steps.contains(where: { $0.handoff != nil }) else { return }
            let ids = Set(steps.map(\.id))
            for step in steps.reversed() {
                guard let mark = step.handoff else { continue }
                if mark.role == .restore {
                    seen.insert(mark.task)
                    if !retained.contains(mark.start) {
                        complete = false
                    }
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
                        outcome: mark.outcome, hasBaseline: complete && ids.contains(mark.start),
                    ))
                }
            }
        }
        visit(visible)
        for session in sessions {
            visit(session.steps[...])
        }
        return runs.filter { $0.rounds > 0 }
    }

    /// Replay only the changed controls, omitting the requested run and any runs already
    /// restored. A later absolute edit wins even when it returns to an earlier AI value.
    /// A restore step is bookkeeping: its snapshot must not reintroduce a removed run.
    func agentRecovery(_ id: UUID) -> (before: EditRecipe, restored: EditRecipe)? {
        guard let run = agentRuns.first(where: { $0.id == id }), run.hasBaseline else { return nil }
        var steps = earlierSessions.reversed().filter { $0.versionID == openVersion }.flatMap(\.steps)
        steps.append(contentsOf: history.prefix(historyIndex + 1))
        let indices = Dictionary(steps.indices.map { (steps[$0].id, $0) }, uniquingKeysWith: max)
        guard let start = indices[run.start] else { return nil }
        let before = steps[start].recipe
        // Rewind only across restores that overlap the requested run, including nested
        // dependencies. An earlier, completed restore is already part of its baseline.
        var omitted: Set<UUID> = [id]
        var origin = start
        var cursor = steps.count - 1
        while cursor > origin {
            if let mark = steps[cursor].handoff, mark.role == .restore {
                guard let prior = indices[mark.start], prior < cursor else { return nil }
                origin = min(origin, prior)
                omitted.insert(mark.task)
            }
            cursor -= 1
        }
        var actual = steps[origin].recipe
        var replay = actual
        var affected = Set<ParameterID>()
        var generated: [UUID: MaskLayer] = [:]
        var pristine: EditRecipe?
        var index = origin + 1
        while index < steps.count {
            let mark = steps[index].handoff
            // Collapse trial movements only within a single manual takeover. Old files
            // without a turn ID keep each manual edit separately.
            if let turn = mark?.turn, mark?.role == .manual {
                while index + 1 < steps.count, let next = steps[index + 1].handoff,
                      next.role == .manual, next.task == mark?.task, next.turn == turn {
                    index += 1
                }
            }
            let next = steps[index].recipe
            let excluded = mark.map { $0.role == .agent && omitted.contains($0.task) } ?? false
            if mark?.role != .restore {
                // A manually amended or referenced generated layer belongs to the user.
                if excluded, mark?.task == id {
                    for layer in next.masks
                        where generated[layer.id] != nil || !actual.masks.contains(where: { $0.id == layer.id }) {
                        generated[layer.id] = layer
                    }
                }
                let locked = steps[index].handoff?.locked
                for key in ParameterID.assistantGlobal
                    where actual[key] != next[key] || locked?.contains(key.rawValue) == true {
                    if !excluded {
                        replay[key] = next[key]
                        affected.remove(key)
                    } else if mark?.task == id {
                        affected.insert(key)
                    }
                }
                if !excluded, actual.whiteBalanceMode != next.whiteBalanceMode ||
                    actual[.temperature] != next[.temperature] || actual[.tint] != next[.tint] {
                    replay.whiteBalanceMode = next.whiteBalanceMode
                }
                if actual.exposureAnchor != next.exposureAnchor {
                    pristine = excluded ? actual : nil
                }
            }
            actual = next
            index += 1
        }
        var restored = recipe
        for key in affected where actual[key] == recipe[key] {
            restored[key] = replay[key]
        }
        if !generated.isEmpty {
            let referenced = Set(recipe.masks.flatMap(\.referencedMasks))
            restored.masks.removeAll { generated[$0.id] == $0 && !referenced.contains($0.id) }
        }
        // Parameter setters enable their panel. Never undo a later manual bypass.
        restored.panelsOff = recipe.panelsOff
        if restored[.temperature] != recipe[.temperature] || restored[.tint] != recipe[.tint] {
            // As-shot readings have camera precision, not the 50 K precision of the UI.
            // Replay the stored mode along with its values, including later manual edits.
            restored.whiteBalanceMode = replay.whiteBalanceMode
        }
        // Only remove the implicit first-edit anchor when returning to the pristine
        // recipe. A later target calibration belongs to the photographer.
        if let pristine, restored != recipe, recipe.exposureAnchor == actual.exposureAnchor {
            var candidate = restored
            candidate.exposureAnchor = pristine.exposureAnchor
            if candidate == pristine {
                restored = pristine
            }
        }
        return (before, restored)
    }

    var canRestoreAgentRun: Bool {
        assistant.code == nil && assistant.pending == nil && DesktopSession.currentPhotoReady(self) &&
            !isReadOnly && !isModalDialogOpen && editStart == nil
    }

    func restoreAgentRun(_ id: UUID) {
        guard canRestoreAgentRun, let run = agentRuns.first(where: { $0.id == id }),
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
        assistantSliders.show(from: previous, to: recipe, fields: ParameterID.assistantGlobal)
    }
}
