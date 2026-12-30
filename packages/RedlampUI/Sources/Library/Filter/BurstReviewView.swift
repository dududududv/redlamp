import AppKit
import RedlampDocument
import RedlampLibrary

/// A fixed recommendation and one alternative at a time. Only the two
/// displayed previews are retained, even for very long bursts.
final class BurstReviewView: NSViewController {
    private typealias Candidate = LibrarySoftFrames.Candidate
    private let source: LibrarySoftFrames
    private let review: LibrarySoftFrames.Review
    private let frames: [Candidate]
    private var selected: Set<Int64>
    private var index = 1
    private var expired = false
    private var hints = [Int: BurstPortrait]()
    private var tasks = [Int: Task<Void, Never>]()
    private weak var popover: NSPopover?

    private let pictures = [NSImageView(), NSImageView()]
    private let names = [NSTextField(labelWithString: ""), NSTextField(labelWithString: "")]
    private let notes = [NSTextField(labelWithString: ""), NSTextField(labelWithString: "")]
    private let picks = [NSButton(), NSButton()]
    private let previous = NSButton(), next = NSButton(), apply = NSButton()
    private let position = NSTextField(labelWithString: "")
    private let status = NSTextField(labelWithString: "")

    init?(source: LibrarySoftFrames, review: LibrarySoftFrames.Review, popover: NSPopover) {
        let frames = source.candidates(for: review)
        guard frames.count > 1, frames.first?.photo == review.photo else { return nil }
        self.source = source
        self.frames = frames
        self.review = review
        self.popover = popover
        selected = [review.photo]
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError()
    }

    override func loadView() {
        let title = NSTextField(labelWithString: String(localized: "Review Burst"))
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        let reason = NSTextField(labelWithString: review.reason)
        reason.textColor = .secondaryLabelColor
        let heading = NSStackView(views: [title, reason])
        heading.alignment = .firstBaseline
        let pair = NSStackView()
        pair.spacing = 16
        for side in 0 ... 1 {
            let picture = pictures[side]
            picture.imageScaling = .scaleProportionallyUpOrDown
            picture.wantsLayer = true
            picture.layer?.cornerRadius = 9
            picture.layer?.masksToBounds = true
            picture.widthAnchor.constraint(equalToConstant: 296).isActive = true
            picture.heightAnchor.constraint(equalToConstant: 198).isActive = true
            let pick = picks[side]
            pick.tag = side
            pick.target = self
            pick.action = #selector(toggle(_:))
            pick.setAccessibilityIdentifier("burst.toggle.\(side)")
            pick.bezelStyle = .rounded
            let label = names[side]
            label.font = .systemFont(ofSize: 12, weight: .medium)
            label.lineBreakMode = .byTruncatingMiddle
            let note = notes[side]
            note.font = .systemFont(ofSize: 11)
            note.textColor = .secondaryLabelColor
            for field in [label, note] {
                field.widthAnchor.constraint(equalToConstant: 296).isActive = true
                field.alignment = .center
            }
            let column = NSStackView(views: [picture, label, note, pick])
            column.orientation = .vertical
            column.spacing = 6
            pair.addArrangedSubview(column)
        }
        for (button, direction) in [(previous, -1), (next, 1)] {
            let back = direction < 0
            let name = back ? String(localized: "Previous candidate") : String(localized: "Next candidate")
            button.image = NSImage(
                systemSymbolName: back ? "chevron.left" : "chevron.right",
                accessibilityDescription: name,
            )
            button.toolTip = name
            button.setAccessibilityIdentifier(back ? "burst.previous" : "burst.next")
            button.tag = direction
            button.bezelStyle = .rounded
            button.keyEquivalent = String(UnicodeScalar(back ? NSLeftArrowFunctionKey : NSRightArrowFunctionKey)!)
            button.keyEquivalentModifierMask = []
            button.target = self
            button.action = #selector(moveCandidate(_:))
        }
        position.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        let skip = NSButton(title: String(localized: "Skip Burst"), target: self, action: #selector(skipBurst))
        skip.setAccessibilityIdentifier("burst.skip")
        apply.target = self
        apply.action = #selector(keep)
        apply.bezelStyle = .rounded
        apply.keyEquivalent = "\r"
        apply.setAccessibilityIdentifier("burst.apply")
        let footer = NSStackView(views: [previous, position, next, NSView(), skip, apply])
        footer.widthAnchor.constraint(equalToConstant: 608).isActive = true
        status.font = .systemFont(ofSize: 12)
        status.textColor = .secondaryLabelColor
        let stack = NSStackView(views: [heading, pair, status, footer])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 18, bottom: 16, right: 18)
        stack.spacing = 12
        view = stack
        show(0, at: 0)
        show(index, at: 1)
        update()
        // Stack fitting can omit the trailing inset for leading alignment.
        preferredContentSize = NSSize(
            width: 608 + stack.edgeInsets.left + stack.edgeInsets.right,
            height: stack.fittingSize.height,
        )
        stack.setFrameSize(preferredContentSize)
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        for task in tasks.values {
            task.cancel()
        }
        for picture in pictures {
            picture.image = nil
        }
        hints.removeAll()
    }

    private func show(_ frame: Int, at side: Int) {
        let item = frames[frame]
        let detail = item.relative.map { "\(Int(($0 * 100).rounded()))%" } ?? "—"
        let role = side == 0 ? String(localized: "Recommended") : String(localized: "Candidate")
        names[side].stringValue = "\(role) · \(item.name) · \(detail)"
        names[side].toolTip = item.name
        pictures[side].image = nil
        pictures[side].setAccessibilityLabel(item.name)
        notes[side].stringValue = String(localized: "Loading preview…")
        tasks[side]?.cancel()
        let scheduler = source.scheduler
        tasks[side] = Task { [weak self] in
            let image = await BurstPortrait.preview(item.url, scheduler: scheduler)
            guard !Task.isCancelled else { return }
            guard let image else {
                self?.notes[side].stringValue = String(localized: "Preview unavailable")
                return
            }
            self?.pictures[side].image = NSImage(cgImage: image, size: .zero)
            let hint = try? await scheduler.run(.background) { BurstPortrait.inspect(image) }
            guard !Task.isCancelled, let self else { return }
            hints[frame] = hint
            notes[side].stringValue = Self.note(hint ?? .unknown)
            update()
        }
    }

    private static func note(_ hint: BurstPortrait) -> String {
        switch hint {
        case .unknown: String(localized: "Check the subject and framing")
        case .uncertain: String(localized: "Check eyes manually")
        case .multiple: String(localized: "Check each person")
        case .possibleBlink: String(localized: "Possible blink · check eyes")
        case .visible: String(localized: "Check expression")
        }
    }

    private func update() {
        guard !expired else { return }
        position.stringValue = "\(index) / \(frames.count - 1)"
        previous.isEnabled = index > 1
        next.isEnabled = index < frames.count - 1
        for side in 0 ... 1 {
            let on = selected.contains(frames[side == 0 ? 0 : index].photo)
            picks[side].title = on ? String(localized: "Selected to keep") : String(localized: "Select to keep")
            picks[side].image = NSImage(
                systemSymbolName: on ? "checkmark.circle.fill" : "circle",
                accessibilityDescription: nil,
            )
            picks[side].imagePosition = .imageLeading
            picks[side].contentTintColor = on ? .controlAccentColor : nil
        }
        status.stringValue = hints[0]?.expressionDiffers(from: hints[index] ?? .unknown) == true ?
            String(localized: "Expressions may differ. You can keep both.") :
            String(localized: "Relative detail only. Unselected frames stay unchanged.")
        apply.title = String(localized: "Keep Selected (\(selected.count))")
        apply.isEnabled = !selected.isEmpty
    }

    @objc private func moveCandidate(_ sender: NSButton) {
        let target = index + sender.tag
        guard target > 0, frames.indices.contains(target) else { return }
        index = target
        show(index, at: 1)
        update()
    }

    @objc private func toggle(_ sender: NSButton) {
        let photo = frames[sender.tag == 0 ? 0 : index].photo
        if !selected.insert(photo).inserted {
            selected.remove(photo)
        }
        update()
    }

    @objc private func skipBurst() {
        guard source.currentBurst() == review else { return stale() }
        source.ignore(review.pick)
        popover?.performClose(nil)
    }

    @objc private func keep() {
        guard source.keep(selected, from: review, displayed: frames) else { return stale() }
        popover?.performClose(nil)
    }

    private func stale() {
        expired = true
        for button in picks + [previous, next] {
            button.isEnabled = false
        }
        status.stringValue = String(localized: "Selection changed. Reopen the burst to review it.")
        apply.isEnabled = false
    }
}
