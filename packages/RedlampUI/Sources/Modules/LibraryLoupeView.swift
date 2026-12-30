import AppKit
import QuartzCore
import RedlampDesign
import RedlampDocument
import RedlampLibrary

/// The Library loupe (E): the active photo large, from its thumbnail at once and its screen-size preview
/// once that's decoded, with its name, date and camera settings above it as an expanded grid cell has
/// them, and its rating, flag, label and mark beside them as they change (LIB-15). Z, Space or a click
/// zoom it to 1:1, where the preview shows at the photo's full size until the photo itself is decoded off
/// the main thread. A pinch zooms around the pointer, a drag or trackpad scroll pans, and Z or a click fits again. An
/// edited photo shows its edit once the
/// library has rendered it, and until then its embedded preview, marked in its corner as a grid cell is
/// (LIB-17). It reads nothing while it isn't shown. LIB-16 adds Compare and Survey. The judging tools (LIB-38)
/// draw over the photo, their buttons in the caption row; with the following loupe on, the photo itself is decoded
/// as for 1:1, for the lens to magnify. The caption row also shows the loupe's own Auto Advance, on until it's turned
/// off there (DEC-68), and turns it on or off. It's drawn on Develop's canvas grey (`PhotoSurround`), its caption row
/// in the surround's colours (`LibraryLook.surroundTokens`).
final class LibraryLoupeView: NSView, ThemeFollowing {
    private static let inset: CGFloat = 20
    private static let captionHeight: CGFloat = 34
    private static let captionFont = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)

    private let model: EditorModel
    private let photo = CALayer()
    private let mark = CALayer()
    private let name = NSTextField(labelWithString: "")
    private let caption = NSTextField(labelWithString: "")
    let badges = LoupeBadgesView()
    let judging: JudgingOverlay
    let judgingBar: JudgingBar
    let autoAdvance = ToolbarButton(symbol: "arrow.right.to.line", identifier: "library.loupe.autoAdvance")
    private let details: PhotoDetailsCache
    /// The shown photo's details, which the caption shows as much of as its width does.
    private var captionDetails: PhotoDetails?
    private var trackers: [Tracker] = []
    private var editObservation: LibraryObservation?
    private var libraryObservation: LibraryObservation?
    /// The photo shown, a file's own or one of its versions (LIB-48), and whether its preview, and at 1:1 the photo
    /// itself, are in.
    private var shown: PhotoAddress?
    private(set) var showsPreview = false
    var showsFullPhoto: Bool {
        detail.state == .full
    }

    /// The edit the image shows, nil for the photo's embedded preview or the photo itself.
    private(set) var shownEdit: EditDigest?
    /// The photo's size in pixels, from the index or its header, else from the image shown.
    private(set) var pixelSize: CGSize?
    /// At 1:1, the point of the photo at the view's middle, 0 ... 1 across and down.
    private(set) var focus = CGPoint(x: 0.5, y: 0.5)
    private var drag: (start: CGPoint, focus: CGPoint, moved: Bool)?
    private let detail = FullPhotoLoad()
    private var rawFit: Task<Void, Never>?
    private var rawSource: PhotoPreviews.RawSource?
    private(set) var showsRawPreview = false
    private var provisional = false
    private var generation = 0

    init(model: EditorModel) {
        self.model = model
        details = PhotoDetailsCache(library: model.library)
        judging = JudgingOverlay(model: model, view: .loupe)
        judgingBar = JudgingBar(model: model, prefix: "library.loupe.judging")
        super.init(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        detail.onChange = { [weak self] state in
            guard let self else { return }
            model.libraryViews.loupeResolution = state
            if state == .failed, model.module == .library, model.libraryView == .loupe {
                model.setLoupeZoom(.fit)
            }
            updateMark()
        }
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        layer?.masksToBounds = true
        photo.contentsGravity = .resize
        photo.minificationFilter = .trilinear
        photo.actions = LibraryGridCell.noActions
        layer?.addSublayer(photo)
        mark.actions = LibraryGridCell.noActions
        mark.isHidden = true
        layer?.addSublayer(mark)
        name.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        caption.font = Self.captionFont
        followTheme()
        for label in [name, caption] {
            label.lineBreakMode = .byTruncatingMiddle
            addSubview(label)
        }
        addSubview(badges)
        addSubview(judgingBar)
        autoAdvance.onPress = { model.perform(.autoAdvance) }
        autoAdvance.onSurround = true
        addSubview(autoAdvance)
        judging.install(in: self, above: photo)
        judging.histogram.setAccessibilityIdentifier("library.loupe.histogram")
        judging.shownImage = { [weak self] in self?.image }
        judging.onChange = { [weak self] in self?.updateMark() }
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityIdentifier("library.loupe")
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var isFlipped: Bool {
        true
    }

    override var wantsUpdateLayer: Bool {
        true
    }

    override func updateLayer() {}

    func followTheme() {
        name.textColor = LibraryLook.surroundTokens.value.nsColor
        caption.textColor = LibraryLook.surroundTokens.label.nsColor
    }

    /// The image on screen, for the tests.
    var image: CGImage? {
        photo.contents.map { $0 as! CGImage } // swiftlint:disable:this force_cast
    }

    /// The photo's frame, for the tests.
    var photoFrame: CGRect {
        photo.frame
    }

    /// An edited photo the library renders shows an image without its edit, and is marked so.
    var showsUneditedPreview: Bool {
        guard image != nil, shownEdit == nil, let shown, let item = item(shown) else { return false }
        return model.editRenders.renders(item) || (rawSource != nil && !showsRawPreview && !showsFullPhoto)
    }

    /// The row of the photo `photo` names, while it's shown and read.
    private func item(_ photo: PhotoAddress) -> LibraryItem? {
        model.library.index(of: photo).flatMap { model.library.items.row($0) }
    }

    /// The photo the loupe shows: the selection's active photo, a file's own or one of its versions, while it's of the
    /// active photo's file; else the file's own.
    static func shownPhoto(_ selection: URL?, active: Int64?, in library: FolderLibrary) -> PhotoAddress? {
        guard let selection else { return nil }
        if let active, let photo = library.address(ofPhoto: active), photo.url == selection {
            return photo
        }
        return PhotoAddress(url: selection)
    }

    private var zoom: LoupeZoom {
        model.libraryViews.loupeZoom
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        trackers.forEach { $0.cancel() }
        trackers = []
        editObservation = nil
        libraryObservation = nil
        judging.stop()
        guard window != nil else { return show(nil) }
        editObservation = model.editRenders.observe { [weak self] photos in self?.editsShown(photos) }
        libraryObservation = model.library.observe { [weak self] diff in self?.libraryChanged(diff) }
        judging.start()
        trackers = [
            Tracker { [weak self] in
                guard let self else { return }
                let (selection, active) = (model.selection, model.photoSelection.active)
                guard model.module == .library, model.libraryView == .loupe else { return show(nil) }
                show(Self.shownPhoto(selection, active: active, in: model.library))
            },
            Tracker { [weak self] in
                guard let self else { return }
                guard model.module == .library, model.libraryView == .loupe else {
                    detail.cancelPending()
                    return
                }
                zoomChanged()
            },
            Tracker { [weak self] in
                guard let self else { return }
                let on = model.autoAdvance(in: .loupe)
                autoAdvance.isOn = on
                autoAdvance
                    .toolTip =
                    String(
                        localized: "Auto Advance in the Loupe: \(String(describing: on ? String(localized: "on") : String(localized: "off")))",
                    )
            },
        ]
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas where area.owner === self {
            removeTrackingArea(area)
        }
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
        ))
    }

    /// Child controls can forward gestures up the responder chain.
    private func overTools(_ event: NSEvent) -> Bool {
        let point = convert(event.locationInWindow, from: nil)
        return (!judgingBar.isHidden && judgingBar.frame.contains(point))
            || (!autoAdvance.isHidden && autoAdvance.frame.contains(point))
    }

    override func mouseMoved(with event: NSEvent) {
        if overTools(event) {
            judging.pointerExited()
        } else {
            judging.pointerMoved(to: convert(event.locationInWindow, from: nil))
        }
    }

    override func mouseExited(with _: NSEvent) {
        judging.pointerExited()
    }

    /// Develop's Show Sensor Clipping key, which the key monitor leaves to the view in Library.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard model.isSensorClippingKey(event), model.libraryView == .loupe, isInShownModule(model) else {
            return super.performKeyEquivalent(with: event)
        }
        model.toggleSensorClipping()
        return true
    }

    override func keyDown(with event: NSEvent) {
        guard model.isSensorClippingKey(event), model.libraryView == .loupe, isInShownModule(model) else {
            return super.keyDown(with: event)
        }
        model.toggleSensorClipping()
    }

    override func layout() {
        super.layout()
        let size = LoupeBadgesView.size
        let middle = stacksTools ? Self.captionHeight + JudgingBar.height / 2 : Self.captionHeight / 2
        badges.frame = CGRect(
            x: bounds.width - Self.inset - size.width, y: middle - size.height / 2, width: size.width,
            height: size.height,
        )
        autoAdvance.frame = CGRect(
            x: badges.frame.minX - Self.inset - 28, y: middle - JudgingBar.height / 2, width: 28,
            height: JudgingBar.height,
        )
        let tools = judgingBar.width
        judgingBar.frame = CGRect(
            x: autoAdvance.frame.minX - 12 - tools, y: middle - JudgingBar.height / 2, width: tools,
            height: JudgingBar.height,
        )
        let width = max((stacksTools ? bounds.width : judgingBar.frame.minX) - Self.inset * 2, 0)
        name.frame = CGRect(x: Self.inset, y: 2, width: width, height: name.intrinsicContentSize.height)
        caption.frame = CGRect(x: Self.inset, y: 18, width: width, height: caption.intrinsicContentSize.height)
        showCaption(captionDetails)
        layoutPhoto()
    }

    // MARK: - Trackpad and mouse

    override func magnify(with event: NSEvent) {
        guard !overTools(event) else { return }
        magnify(by: 1 + event.magnification, at: convert(event.locationInWindow, from: nil))
    }

    func magnify(by factor: CGFloat, at point: CGPoint) {
        guard shown != nil, let pixels = Self.laidOut(pixelSize, image: image),
              let next = LoupeGesture.zoom(
                  frame: photo.frame, bounds: bounds, fitArea: fitArea, pixels: pixels,
                  backing: window?.backingScaleFactor ?? 2, factor: factor, at: point, knownSize: pixelSize != nil,
              ) else { return }
        focus = next.focus
        model.setLoupeZoom(next.zoom)
        // The next gesture event can arrive before the observation tracker runs.
        layoutPhoto()
    }

    override func smartMagnify(with event: NSEvent) {
        guard !overTools(event) else { return }
        toggleZoom(at: convert(event.locationInWindow, from: nil))
    }

    override func scrollWheel(with event: NSEvent) {
        guard !overTools(event) else { return }
        guard event.hasPreciseScrollingDeltas, zoom != .fit else {
            return super.scrollWheel(with: event)
        }
        pan(by: CGPoint(x: event.scrollingDeltaX, y: event.scrollingDeltaY))
    }

    func pan(by delta: CGPoint) {
        guard zoom != .fit, let next = LoupeGesture.pan(frame: photo.frame, bounds: bounds, by: delta) else { return }
        focus = next
        layoutPhoto()
    }

    override var acceptsFirstResponder: Bool {
        true
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        drag = (convert(event.locationInWindow, from: nil), focus, false)
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        defer { judging.pointerMoved(to: point) }
        guard var drag, zoom != .fit else { return }
        let moved = CGPoint(x: point.x - drag.start.x, y: point.y - drag.start.y)
        if !drag.moved, hypot(moved.x, moved.y) < 3 {
            return
        }
        drag.moved = true
        self.drag = drag
        let size = photo.frame.size
        guard size.width > 0, size.height > 0 else { return }
        focus = CGPoint(
            x: min(max(drag.focus.x - moved.x / size.width, 0), 1),
            y: min(max(drag.focus.y - moved.y / size.height, 0), 1),
        )
        layoutPhoto()
    }

    /// A click without a drag zooms to 1:1 where it landed, or fits the photo again.
    override func mouseUp(with event: NSEvent) {
        defer { drag = nil }
        guard let drag, !drag.moved, model.selection != nil else { return }
        toggleZoom(at: convert(event.locationInWindow, from: nil))
    }

    private func toggleZoom(at point: CGPoint) {
        guard shown != nil else { return }
        if zoom == .fit {
            let frame = photo.frame
            if frame.width > 0, frame.height > 0 {
                focus = CGPoint(
                    x: min(max((point.x - frame.minX) / frame.width, 0), 1),
                    y: min(max((point.y - frame.minY) / frame.height, 0), 1),
                )
            }
        }
        model.toggleLoupeZoom()
        zoomChanged()
    }
}

// MARK: - Displaying the active photo

extension LibraryLoupeView {
    private func show(_ photo: PhotoAddress?) {
        guard photo != shown else { return }
        generation &+= 1
        rawFit?.cancel()
        rawFit = nil
        provisional = false
        rawSource = nil
        showsRawPreview = false
        shown = photo
        showsPreview = false
        detail.reset()
        pixelSize = nil
        guard let photo, let item = item(photo) else {
            setImage(nil)
            name.stringValue = ""
            showCaption(nil)
            badges.metadata = nil
            setAccessibilityLabel(nil)
            return
        }
        rawSource = source(for: item)
        badges.metadata = item.metadata
        name.stringValue = item.name
        showCaption(nil)
        setAccessibilityLabel(item.name)
        showDetails(of: item)
        details.request([item]) { [weak self] _ in
            guard let self, shown == photo else { return }
            showDetails(of: item)
        }
        let edit = model.editRenders.shownEdit(for: item)
        if let preview = model.previews.cachedPreview(photo) {
            setImage(preview.image, edit: preview.edit)
            showsPreview = true
            if preview.edit != edit {
                requestPreview(of: item)
            }
        } else {
            let thumbnail = model.thumbnailLoader.cachedThumbnail(item)
            setImage(thumbnail?.image, edit: thumbnail?.edit)
            if thumbnail.map({ $0.edit != edit }) ?? true {
                model.thumbnailLoader.request(item) { [weak self, generation] image in
                    guard let self, self.generation == generation, shown == photo, !showsPreview, !showsFullPhoto,
                          let image else { return }
                    setImage(image, edit: edit)
                }
            }
            requestPreview(of: item)
        }
        if zoom != .fit || model.libraryJudging.magnification != nil {
            loadFullPhoto(item)
        } else {
            loadRawFit(item)
        }
    }

    private func source(for item: LibraryItem) -> PhotoPreviews.RawSource? {
        guard model.editRenders.makeEngine != nil, !model.editRenders.renders(item) else { return nil }
        return PhotoPreviews.RawSource(item)
    }

    /// An embedded preview is useful while scrubbing. Only the selected RAW gets a
    /// sensor render, never its read-ahead neighbours. Existing edited previews use
    /// the library's digest-indexed store.
    private func loadRawFit(_ item: LibraryItem) {
        guard let rawSource, rawFit == nil, !showsFullPhoto, !showsRawPreview else { return }
        rawFit = Task { [weak self, model, generation] in
            if model.previews.developed?.key.source != rawSource {
                do { try await Task.sleep(for: .milliseconds(45)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            let result = await model.fullPhoto(
                for: item,
                expectedSize: nil,
                space: nil,
                fitEdge: PhotoPreviews.pixelSize,
                provisional: { [weak self] image in
                    guard let self, self.generation == generation, rawFit != nil, shown == item.address,
                          model.module == .library, model.libraryView == .loupe, model.selection == item.url,
                          self.rawSource == rawSource, let current = self.item(item.address),
                          source(for: current) == rawSource, zoom == .fit, !showsFullPhoto,
                          !showsRawPreview else { return }
                    provisional = true
                    showsPreview = true
                    setImage(image, edit: nil)
                },
            )
            guard let self, !Task.isCancelled, self.generation == generation else { return }
            rawFit = nil
            guard let result, shown == item.address, model.module == .library, model.libraryView == .loupe,
                  model.selection == item.url, self.rawSource == rawSource,
                  let current = self.item(item.address), source(for: current) == rawSource,
                  zoom == .fit, !showsFullPhoto else { return }
            provisional = false
            pixelSize = result.pixelSize
            showsRawPreview = true
            showsPreview = true
            setImage(result.image, edit: result.edit)
        }
    }

    private func requestPreview(of item: LibraryItem) {
        let edit = model.editRenders.shownEdit(for: item)
        model.previews.request(item) { [weak self, generation] preview in
            guard let self, self.generation == generation, shown == item.address,
                  !showsFullPhoto, !showsRawPreview, !provisional, let preview,
                  edit == model.editRenders.shownEdit(at: item.address) else { return }
            setImage(preview, edit: edit)
            showsPreview = true
        }
    }

    /// The shown photo's badges, as a culling change or the library leaves them.
    private func libraryChanged(_ diff: LibraryDiff) {
        guard let shown, diff.reset || model.library.index(of: shown).map(diff.updated.contains) == true else { return }
        let current = item(shown)
        badges.metadata = current?.metadata
        if let current, rawSource != source(for: current) {
            show(nil)
            show(shown)
        }
    }

    /// The previews of these photos show another edit: the one shown is asked for again.
    private func editsShown(_ photos: [PhotoAddress]) {
        guard let shown, photos.contains(shown), let item = item(shown) else { return }
        let edit = model.editRenders.shownEdit(for: item)
        if rawSource != nil || source(for: item) != nil {
            show(nil)
            show(shown)
            return
        }
        if showsFullPhoto, edit == shownEdit {
            if zoom == .fit, model.libraryJudging.magnification == nil {
                zoomChanged()
            }
            updateMark()
            return
        }
        if showsFullPhoto, shownEdit != nil {
            // The previous render's dimensions may include a crop or rotation.
            pixelSize = nil
        }
        detail.reset()
        requestPreview(of: item)
        if model.libraryView == .loupe, model.module == .library {
            zoomChanged()
        }
    }

    private func showDetails(of item: LibraryItem) {
        guard let details = details.details(for: item.url) else { return }
        showCaption(details)
        if let width = details.width, let height = details.height, width > 0, height > 0, !showsFullPhoto,
           !showsRawPreview {
            pixelSize = CGSize(width: width, height: height)
            layoutPhoto()
        }
    }

    private func setImage(_ image: CGImage?, edit: EditDigest? = nil) {
        photo.contents = image
        shownEdit = image == nil ? nil : edit
        layoutPhoto()
        judging.imageChanged()
    }

    private func updateMark() {
        let marked = showsUneditedPreview
        let notices = [detail.state.message, marked ? String(localized: "Unedited preview") : nil]
        let value = (notices.compactMap(\.self) + judging.spoken).joined(separator: ", ")
        setAccessibilityValue(value.isEmpty ? nil : value)
        let size = GridBadges.Kind.uneditedPreview.size
        let visible = photo.frame.intersection(bounds)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        mark.isHidden = !marked || visible.width < size.width * 3 || visible.height < size.height * 3
        if !mark.isHidden {
            let scale = window?.backingScaleFactor ?? 2
            mark.contents = GridBadges.image(.uneditedPreview, scale: scale)
            mark.contentsScale = scale
            mark.frame = CGRect(
                x: visible.maxX - size.width - 8, y: visible.maxY - size.height - 8, width: size.width,
                height: size.height,
            )
        }
        CATransaction.commit()
    }

    // MARK: - Zoom

    private func zoomChanged() {
        if zoom != .fit || model.libraryJudging.magnification != nil {
            if !showsFullPhoto, zoom != .fit || detail.state != .failed, let shown, let item = item(shown) {
                loadFullPhoto(item)
            }
        } else {
            detail.cancelPending()
            // Fit can use the preview again. Keep the rendered pixels on screen
            // until a preview of the same edit is available.
            if let shown, let item = item(shown) {
                if rawSource != nil {
                    // Keep the full sensor image until the smaller one is ready.
                    if showsFullPhoto {
                        showsRawPreview = false
                        detail.reset()
                    }
                    loadRawFit(item)
                } else if showsFullPhoto, shownEdit == model.editRenders.shownEdit(for: item) {
                    detail.reset()
                    requestPreview(of: item)
                }
            }
        }
        layoutPhoto()
    }

    private func loadFullPhoto(_ item: LibraryItem) {
        rawFit?.cancel()
        rawFit = nil
        detail.start(item, model: model, size: pixelSize, space: window?.colorSpace?.cgColorSpace) { [weak self] full in
            guard let self else { return }
            pixelSize = CGSize(width: full.image.width, height: full.image.height)
            if rawSource != nil {
                generation &+= 1
                showsRawPreview = true
            }
            setImage(full.image, edit: full.edit)
            if case .relative = zoom, model.libraryView == .loupe {
                model.setLoupeZoom(zoom.resolved(at: fitScale))
            }
        }
    }

    var fitScale: CGFloat? {
        guard let size = Self.laidOut(pixelSize, image: image), size.width > 0, size.height > 0 else { return nil }
        return min(fitArea.width / size.width, fitArea.height / size.height) * (window?.backingScaleFactor ?? 2)
    }

    private var stacksTools: Bool {
        bounds.width - judgingBar.width - LoupeBadgesView.size.width - Self.inset * 4 - 40 < 160
    }

    private var headerHeight: CGFloat {
        Self.captionHeight + (stacksTools ? JudgingBar.height + 4 : 0)
    }

    private var fitArea: CGRect {
        CGRect(
            x: Self.inset, y: headerHeight, width: max(bounds.width - Self.inset * 2, 1),
            height: max(bounds.height - headerHeight - Self.inset, 1),
        )
    }

    private func layoutPhoto() {
        let area = fitArea
        let size = Self.laidOut(pixelSize, image: image) ?? area.size
        guard size.width > 0, size.height > 0 else { return }
        let frame: CGRect
        if let pixelScale = zoom.pixelScale(at: fitScale) {
            let scale = pixelScale / (window?.backingScaleFactor ?? 2)
            let shown = CGSize(width: size.width * scale, height: size.height * scale)
            // The caption offsets Fit by seven points. Keep that centre until
            // the photo reaches the bottom edge, then let it fill the view.
            let offset = min(area.midY - bounds.midY, max(0, (bounds.height - shown.height) / 2))
            frame = CGRect(
                x: Self.placed(shown.width, in: bounds.width, focus: focus.x),
                y: Self.placed(shown.height, in: bounds.height, focus: focus.y) + offset,
                width: shown.width, height: shown.height,
            )
        } else {
            let fit = min(area.width / size.width, area.height / size.height)
            let fitted = CGSize(width: size.width * fit, height: size.height * fit)
            frame = CGRect(
                x: area.midX - fitted.width / 2, y: area.midY - fitted.height / 2, width: fitted.width,
                height: fitted.height,
            )
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        photo.frame = frame
        photo.contentsScale = window?.backingScaleFactor ?? 2
        CATransaction.commit()
        updateMark()
        judging.show(shown?.url, edit: shownEdit, pixelSize: pixelSize)
        judging.place(JudgingPlacement(photoFrame: frame, bounds: bounds, scale: window?.backingScaleFactor ?? 2))
    }

    /// The size a photo is laid out at, Compare's and Survey's too: its size in pixels, unless the image shown is
    /// another shape, as an edit's crop or turn makes it, then the image's shape at the photo's long edge; the image's
    /// own size while the photo's isn't known.
    static func laidOut(_ pixelSize: CGSize?, image: CGImage?) -> CGSize? {
        guard let image, image.width > 0, image.height > 0 else { return pixelSize }
        let shape = CGFloat(image.width) / CGFloat(image.height)
        guard let pixelSize, pixelSize.width > 0, pixelSize.height > 0 else {
            return CGSize(width: image.width, height: image.height)
        }
        guard abs(pixelSize.width / pixelSize.height / shape - 1) > 0.01 else { return pixelSize }
        let edge = max(pixelSize.width, pixelSize.height)
        return shape < 1 ? CGSize(width: edge * shape, height: edge) : CGSize(width: edge, height: edge / shape)
    }

    /// Where a side `length` long goes in `extent` with the point `focus` along it in the middle: centred
    /// when it's shorter, else never leaving a gap at either end.
    static func placed(_ length: CGFloat, in extent: CGFloat, focus: CGFloat) -> CGFloat {
        guard length > extent else { return (extent - length) / 2 }
        return min(max(extent / 2 - focus * length, extent - length), 0)
    }

    /// What the caption shows of `details` in a frame `width` wide: their date and settings, whole fields left out
    /// from the end until the rest fits.
    static func caption(_ details: PhotoDetails, width: CGFloat) -> String {
        details.caption { text in
            captionMeasure.stringValue = text
            return captionMeasure.intrinsicContentSize.width <= width
        }
    }

    /// A label set up as the caption is, to measure what it shows.
    private static let captionMeasure: NSTextField = {
        let label = NSTextField(labelWithString: "")
        label.font = captionFont
        return label
    }()

    private func showCaption(_ details: PhotoDetails?) {
        captionDetails = details
        let text = details.map { Self.caption($0, width: caption.frame.width) } ?? ""
        if caption.stringValue != text {
            caption.stringValue = text
        }
    }
}

/// Work from the displayed frame, including any clamping at the image edges.
/// Reversing a pan at an edge therefore moves the photo immediately.
enum LoupeGesture {
    static func zoom(
        frame: CGRect, bounds: CGRect, fitArea: CGRect, pixels: CGSize, backing: CGFloat,
        factor: CGFloat, at point: CGPoint, knownSize: Bool,
    ) -> (zoom: LoupeZoom, focus: CGPoint)? {
        guard factor.isFinite, factor > 0, factor != 1, frame.width > 0, frame.height > 0,
              pixels.width > 0, pixels.height > 0, backing > 0 else { return nil }
        let fit = min(fitArea.width / pixels.width, fitArea.height / pixels.height) * backing
        let current = frame.width / pixels.width * backing
        guard fit.isFinite, fit > 0 else { return nil }
        let upper = knownSize ? max(11, fit * 2) : 11 * fit
        var scale = min(current * factor, upper)
        if factor < 1, current < fit - 0.0001 {
            // After keyboard zoom-out, continue smoothly down to the same
            // quarter-Fit limit. A small original at 1:1 must not jump up to Fit.
            let lower: CGFloat = knownSize && fit > 1 && current >= 1 ? 1 : fit / 4
            guard current > lower else { return nil }
            scale = max(lower, scale)
        } else if scale <= fit + 0.0001, factor < 1 {
            return (.fit, CGPoint(x: 0.5, y: 0.5))
        }
        let zoom: LoupeZoom = if knownSize {
            abs(scale - 1) < 0.0001 ? .actual : .scale(scale)
        } else {
            .relative(scale / fit)
        }
        let ratio = scale / backing
        let x = (point.x - frame.minX) / frame.width + (bounds.midX - point.x) / (pixels.width * ratio)
        let y = (point.y - frame.minY) / frame.height + (bounds.midY - point.y) / (pixels.height * ratio)
        return (zoom, CGPoint(x: min(max(x, 0), 1), y: min(max(y, 0), 1)))
    }

    static func pan(frame: CGRect, bounds: CGRect, by delta: CGPoint) -> CGPoint? {
        guard frame.width > 0, frame.height > 0, delta != .zero,
              delta.x.isFinite, delta.y.isFinite else { return nil }
        func axis(_ origin: CGFloat, _ length: CGFloat, _ extent: CGFloat, _ offset: CGFloat) -> CGFloat {
            guard length > extent else { return 0.5 }
            let start = min(0, max(extent - length, origin + offset))
            return (extent / 2 - start) / length
        }
        return CGPoint(
            x: axis(frame.minX - bounds.minX, frame.width, bounds.width, delta.x),
            y: axis(frame.minY - bounds.minY, frame.height, bounds.height, delta.y),
        )
    }
}

/// The loupe's rating, flag, label and mark, drawn as a grid cell's are, on the photo's surround (Compare's and
/// Survey's
/// too), and said to VoiceOver.
final class LoupeBadgesView: NSView, ThemeFollowing {
    static let size = CGSize(width: 104, height: 16)
    private let rating = CALayer()
    private let flag = CALayer()
    private let label = CALayer()
    private let mark = CALayer()

    var metadata: PhotoMetadata? {
        didSet {
            if metadata != oldValue {
                show()
            }
        }
    }

    init() {
        super.init(frame: CGRect(origin: .zero, size: Self.size))
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        for badge in [rating, flag, label, mark] {
            badge.actions = LibraryGridCell.noActions
            badge.isHidden = true
            layer?.addSublayer(badge)
        }
        label.cornerRadius = 2.5
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityIdentifier("library.loupe.badges")
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// Its rating's places are drawn in the theme's colours.
    func followTheme() {
        show()
    }

    override var isFlipped: Bool {
        true
    }

    override var wantsUpdateLayer: Bool {
        true
    }

    override func updateLayer() {}

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        show()
    }

    /// `3 stars, Pick, Red, Marked`, as VoiceOver and the regression suite read it.
    var summary: String {
        guard let metadata else { return "" }
        let flag = metadata.flag.map { $0 == .pick ? String(localized: "Pick") : String(localized: "Rejected") }
        let label = metadata.label.map { NSLocalizedString($0.rawValue.capitalized, comment: "") } ?? metadata
            .customLabel
        return [
            metadata
                .rating == 1 ? String(localized: "1 star") :
                String(localized: "\(String(describing: metadata.rating)) stars"), flag, label,
            metadata.mark ? String(localized: "Marked") : nil,
        ].compactMap(\.self).joined(separator: ", ")
    }

    /// From the right: the mark, the flag, the label and the stars.
    private func show() {
        let scale = window?.backingScaleFactor ?? 2
        let width = Self.size.width
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        setAccessibilityValue(summary)
        guard let metadata else {
            [rating, flag, label, mark].forEach { $0.isHidden = true }
            return
        }
        func place(_ badge: CALayer, _ kind: GridBadges.Kind?, x: CGFloat) {
            badge.isHidden = kind == nil
            guard let kind else { return }
            let size = kind.size
            badge.contents = GridBadges.image(kind, scale: scale, onSurround: true)
            badge.contentsScale = scale
            badge.frame = CGRect(x: x, y: (Self.size.height - size.height) / 2, width: size.width, height: size.height)
        }
        place(mark, metadata.mark ? .mark : nil, x: width - 16)
        place(flag, metadata.flag.map { $0 == .pick ? .pick : .reject }, x: width - 34)
        let colour = GridBadges.color(of: metadata)
        label.isHidden = colour == nil
        label.backgroundColor = colour?.cgColor
        label.frame = CGRect(x: width - 50, y: 3, width: 10, height: 10)
        place(rating, .ratingSlots(metadata.rating), x: 0)
    }
}
