import Foundation
import RedlampEngineAPI

/// Subject, Sky, Background, People and Depth Range: computed by the engine, kept as bitmaps,
/// and only recomputed when the user asks (Update AI Masks).
public extension EditorModel {
    /// Whether the Create New Mask menu can make `kind` for this photo.
    func canCreateMask(_ kind: MaskKind) -> Bool {
        guard kind.isAvailable else { return false }
        return !kind.isAI || availableAIMaskKinds.contains(kind)
    }

    /// The People parts the menus offer, in Lightroom's order.
    var availablePersonParts: [PersonPart] {
        PersonPart.allCases.filter(offeredPersonParts.contains)
    }

    /// Asks the engine which AI masks and People parts it can make for the open photo, off the
    /// main actor: the first ask builds the model catalogue, which can take seconds. An open People
    /// picker then works out again which parts need a model, as it may have opened before the answer.
    func refreshAvailableMasks() async {
        guard let visit = currentVisit else { return }
        let engine = engine
        let (kinds, parts) = await Task.detached(priority: .userInitiated) {
            (engine.availableMaskKinds(), engine.availablePersonParts())
        }.value
        guard currentVisit == visit else { return }
        availableAIMaskKinds = kinds
        offeredPersonParts = parts
        if peoplePicker != nil {
            await refreshPartsNeedingModel()
        }
    }

    /// Computes an AI mask: a new mask, or a component of `target` with `operation`. People
    /// adds one component per person (one for all of them when subtracting or intersecting).
    func createAIMask(
        _ kind: MaskKind, part: PersonPart = .entirePerson, landscape: LandscapeClass = .vegetation,
        operation: MaskOperation = .add, addingTo target: UUID? = nil,
    ) async {
        guard let visit = currentVisit, aiMaskProgress == nil else { return }
        guard target != nil || hasRoomForMask(recipe.masks) else { return }
        activeTool = .masking
        cancelDrawing()
        aiMaskProgress = kind
        maskMessage = nil
        defer { aiMaskProgress = nil }
        let request = MaskRequest(
            kind: kind, part: part, combined: target != nil && operation != .add, landscape: landscape,
        )
        do {
            let masks = try await engine.computeMasks(request)
            guard currentVisit == visit else { return }
            guard !masks.isEmpty else {
                let error: MaskComputationError = kind == .landscape ? .notFound(landscape)
                    : kind == .people && part != .entirePerson ? .notFound(part) : .nothingFound(kind)
                maskMessage = error.description
                return
            }
            var next = recipe
            let components = masks.enumerated().map { index, mask in
                MaskComponent(
                    shape: kind == .depthRange ? .depthRange(DepthRangeMask(depth: mask)) : .ai(mask),
                    operation: index == 0 && target != nil ? operation : .add,
                )
            }
            let title = kind == .people && part != .entirePerson ? part.name
                : kind == .landscape ? landscape.name : kind.name
            if let target, let index = next.masks.firstIndex(where: { $0.id == target }) {
                next.masks[index].components += components
                selectedMaskID = target
                commit(next, .mask(kind), "\(operation.name) \(title)")
            } else {
                guard hasRoomForMask(next.masks) else { return }
                let mask = MaskLayer(name: title, components: components)
                next.masks.append(mask)
                selectedMaskID = mask.id
                commit(next, .mask(kind), String(localized: "New \(String(describing: title))"))
            }
            selectedComponentID = components.last?.id
        } catch {
            guard currentVisit == visit else { return }
            maskMessage = (error as? MaskComputationError)?.description ?? error.localizedDescription
        }
    }

    /// Starts an AI mask, asking first when its model needs downloading (App Review 4.2.3: the
    /// size is shown and nothing downloads without consent): a People part as much as a mask
    /// kind. Landscape opens its picker. Sky first offers the models that make it better.
    func startAIMask(
        _ kind: MaskKind, part: PersonPart = .entirePerson, landscape: LandscapeClass = .vegetation,
        operation: MaskOperation = .add, addingTo target: UUID? = nil,
    ) async {
        guard let visit = currentVisit else { return }
        let needed = await engine.modelNeeded(for: kind, part: part)
        guard visit == currentVisit else { return }
        if let model = needed {
            // A shortcut can start this outside Masking, where the consent prompt isn't visible.
            if activeTool != .masking {
                activeTool = .masking
            }
            pendingModel = (model, kind, part, landscape)
            drawingOperation = operation
            drawingTarget = target
            return
        }
        let offered = await modelsToOffer(for: kind)
        guard visit == currentVisit else { return }
        if !offered.isEmpty {
            if activeTool != .masking {
                activeTool = .masking
            }
            offeredModels = (offered, kind)
            drawingOperation = operation
            drawingTarget = target
            return
        }
        if kind == .objects {
            armObjectSelection(operation: operation, addingTo: target)
        } else if kind == .landscape {
            openLandscapePicker(target.map { .component(operation, target: $0) } ?? .new)
        } else {
            await createAIMask(kind, part: part, landscape: landscape, operation: operation, addingTo: target)
        }
    }

    /// The user agreed: downloads the pending model, then carries on with the mask.
    func downloadPendingModel() async {
        guard let (model, kind, part, landscape) = pendingModel, let visit = currentVisit else { return }
        let operation = drawingOperation
        let target = drawingTarget
        pendingModel = nil
        modelDownloadProgress = 0
        maskMessage = nil
        defer { modelDownloadProgress = nil }
        do {
            try await engine.downloadModel(model.id) { [weak self] fraction in
                Task { @MainActor [weak self] in self?.modelDownloadProgress = fraction }
            }
            await refreshAvailableMasks()
            modelDownloadProgress = nil
            guard currentVisit == visit, peoplePicker == nil else { return }
            await startAIMask(kind, part: part, landscape: landscape, operation: operation, addingTo: target)
        } catch {
            maskMessage =
                String(
                    localized: "\(String(describing: model.name)) couldn't be downloaded: \(String(describing: error))",
                )
        }
    }

    static let skyModelsDeclinedKey = "app.redlamp.skyModelsDeclined"

    /// The models to offer before making `kind`: Sky's while any is missing, until the user says
    /// Not Now.
    func modelsToOffer(for kind: MaskKind) async -> [ModelInfo] {
        guard kind == .sky, !skyModelsDeclined else { return [] }
        return await engine.modelsImproving(kind)
    }

    /// Whether picking `kind` asks first: for a model it needs, or with models that make it better.
    func asksBeforeMaking(_ kind: MaskKind) async -> Bool {
        if await engine.modelNeeded(for: kind) != nil {
            return true
        }
        return await !modelsToOffer(for: kind).isEmpty
    }

    /// The user agreed: downloads the offered models in turn, then makes the mask with them.
    func downloadOfferedModels() async {
        guard let (models, kind) = offeredModels, let visit = currentVisit else { return }
        let operation = drawingOperation
        let target = drawingTarget
        offeredModels = nil
        modelDownloadProgress = 0
        maskMessage = nil
        defer { modelDownloadProgress = nil }
        let total = Double(max(models.map(\.downloadBytes).reduce(0, +), 1))
        var done = 0
        for offered in models {
            let (before, bytes) = (Double(done), Double(offered.downloadBytes))
            do {
                try await engine.downloadModel(offered.id) { [weak self] fraction in
                    Task { @MainActor [weak self] in self?.modelDownloadProgress = (before + fraction * bytes) / total }
                }
            } catch {
                maskMessage =
                    String(
                        localized: "\(String(describing: offered.name)) couldn't be downloaded: \(String(describing: error))",
                    )
                return
            }
            done += offered.downloadBytes
        }
        await refreshAvailableMasks()
        modelDownloadProgress = nil
        guard currentVisit == visit else { return }
        await createAIMask(kind, operation: operation, addingTo: target)
    }

    /// Not Now: the mask is made with what's on this Mac, and Sky's models aren't offered here again.
    func declineOfferedModels() async {
        guard let (_, kind) = offeredModels else { return }
        let operation = drawingOperation
        let target = drawingTarget
        offeredModels = nil
        skyModelsDeclined = true
        await createAIMask(kind, operation: operation, addingTo: target)
    }

    func declinePendingModel() {
        if let pending = pendingModel, pending.kind == .people {
            peoplePicker?.parts.remove(pending.part)
        }
        pendingModel = nil
        drawingTarget = nil
    }

    /// The AI components of the edit.
    var aiMaskCount: Int {
        masks.flatMap(\.components).count { component in
            switch component.shape {
            case .ai, .depthRange: true
            default: false
            }
        }
    }

    /// Recomputes every AI mask of the edit (of the masks `in`, when given) with today's models,
    /// keeping each component's place, operation and inversion. A person is matched by their index.
    func updateAIMasks(in masks: Set<UUID>? = nil) async {
        guard let visit = currentVisit, aiMaskProgress == nil else { return }
        aiMaskProgress = .subject
        maskMessage = nil
        defer { aiMaskProgress = nil }
        let input = recipe
        let (next, failed) = await Self.recomputingAIMasks(input, in: masks, engine: engine)
        guard currentVisit == visit, recipe == input else { return }
        if failed > 0 {
            maskMessage =
                String(
                    localized: "\(String(describing: failed)) AI mask\(String(describing: failed == 1 ? "" : "s")) couldn't be updated and kept their previous result.",
                )
        }
        commit(next, .mask(nil), String(localized: "Update AI Masks"))
    }

    /// `recipe` with its AI masks (those of the masks `in`, when given) computed again by `engine`
    /// for the photo it has open, Refine Edge strokes and all; and how many couldn't be, which keep
    /// their previous result.
    static func recomputingAIMasks(
        _ recipe: EditRecipe, in masks: Set<UUID>?, engine: any EditingEngine,
    ) async -> (recipe: EditRecipe, failed: Int) {
        var next = recipe
        var results: [MaskRequest: [AIMask]] = [:]
        var failed = 0
        for layer in next.masks.indices where masks?.contains(next.masks[layer].id) ?? true {
            for index in next.masks[layer].components.indices {
                let shape = next.masks[layer].components[index].shape
                let old: AIMask
                switch shape {
                case let .ai(mask): old = mask
                case let .depthRange(range): old = range.depth
                default: continue
                }
                let request = MaskRequest(updating: old)
                if results[request] == nil {
                    results[request] = await (try? engine.computeMasks(request)) ?? []
                }
                let found = results[request] ?? []
                // A missing person must never hand their adjustments or
                // painted corrections to whoever now happens to be first.
                let fallback = old.kind == .people && old.instance != nil ? nil : found.first
                guard let fresh = found.first(where: { $0.instance == old.instance }) ?? fallback else {
                    failed += 1
                    continue
                }
                if case var .depthRange(range) = shape {
                    range.depth = fresh
                    next.masks[layer].components[index].shape = .depthRange(range)
                } else {
                    var fresh = fresh
                    fresh.feather = old.feather
                    fresh.edge = old.edge
                    fresh.unknownFields.merge(old.unknownFields) { current, _ in current }
                    // Each overlapping stroke sees the previous result, just
                    // as on the canvas. Never publish a partial replay.
                    do {
                        for stroke in old.refinements ?? [] {
                            fresh.bitmap = try await engine.refineMaskEdges(fresh.bitmap, along: [stroke])
                        }
                    } catch {
                        failed += 1
                        continue
                    }
                    fresh.refinements = old.refinements
                    next.masks[layer].components[index].shape = .ai(fresh)
                }
            }
        }
        return (next, failed)
    }
}
