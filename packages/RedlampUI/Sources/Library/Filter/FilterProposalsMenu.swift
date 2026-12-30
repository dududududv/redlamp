import AppKit
import RedlampDesign
import RedlampLibrary

/// The Attribute section's Proposals menu (LIB-42): what the soft-frame check proposes, or Off; its proposed picks,
/// soft frames and the frames Changed by You, each as the filter's term; and Accept Proposals. One control: the
/// section has no room for more in a window 1,600 points wide.
final class FilterProposalsMenu: NSPopUpButton {
    enum Choice: Int, CaseIterable {
        case off = 1, onePerMoment, bestTwo, runsOnly
        case proposed = 10, soft, changedByYou
        case accept = 20
        case acceptBurst, ignoreBurst, restoreBurst, reviewBurst

        /// The mode it shows proposals in, for the first four.
        var mode: SoftFrames.Mode?? {
            switch self {
            case .off: .some(nil)
            case .onePerMoment: .onePerMoment
            case .bestTwo: .bestTwo
            case .runsOnly: .runsOnly
            default: nil
            }
        }

        var trait: LibraryQuery.Trait? {
            switch self {
            case .proposed: .proposed
            case .soft: .soft
            case .changedByYou: .changedByYou
            default: nil
            }
        }

        var title: String {
            switch self {
            case .off: String(localized: "Off")
            case .onePerMoment, .bestTwo, .runsOnly: mode??.title ?? ""
            case .proposed, .soft, .changedByYou: trait?.title ?? ""
            case .accept: String(localized: "Accept Proposals")
            case .reviewBurst: String(localized: "Review Burst…")
            case .acceptBurst: String(localized: "Pick This Burst’s Recommendation")
            case .ignoreBurst: String(localized: "Ignore This Burst")
            case .restoreBurst: String(localized: "Undo Last Ignored Burst")
            }
        }
    }

    weak var reviewSource: LibrarySoftFrames?
    private let detail = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let explanation = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private var popover: NSPopover?
    private var review: LibrarySoftFrames.Review?

    var onChoose: ((Choice) -> Void)?

    init() {
        super.init(frame: .zero, pullsDown: true)
        controlSize = .small
        font = Typography.caption.nsFont
        bezelStyle = .flexiblePush
        isBordered = false
        toolTip =
            String(
                localized: "Soft frames: the sharpest frame of each burst or moment at the camera's focus point, proposed until ",
            )
            + String(localized: "accepted")
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: String(localized: "Proposals"), action: nil, keyEquivalent: ""))
        for choice in Choice.allCases {
            if choice == .proposed || choice == .accept {
                menu.addItem(.separator())
            }
            if choice == .acceptBurst {
                menu.addItem(.separator())
                menu.addItem(detail)
                menu.addItem(explanation)
                detail.isEnabled = false
                explanation.isEnabled = false
            }
            let item = NSMenuItem(title: choice.title, action: #selector(chose(_:)), keyEquivalent: "")
            item.tag = choice.rawValue
            item.target = self
            menu.addItem(item)
        }
        menu.autoenablesItems = false
        self.menu = menu
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(refreshReview),
            name: NSPopUpButton.willPopUpNotification,
            object: self,
        )
        refreshReview()
        setAccessibilityIdentifier("library.filter.proposals")
        setAccessibilityLabel(String(localized: "Proposals"))
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// Checks the mode proposals are shown in, or Off, and the terms the filter has.
    func update(shown mode: SoftFrames.Mode?, terms: Set<LibraryQuery.Trait>) {
        for item in itemArray {
            guard let choice = Choice(rawValue: item.tag) else { continue }
            let on = choice.mode.map { $0 == mode } ?? choice.trait.map(terms.contains) ?? false
            item.state = on ? .on : .off
        }
    }

    /// The item of `choice`, for the regression suite to choose.
    func item(_ choice: Choice) -> NSMenuItem? {
        itemArray.first { $0.tag == choice.rawValue }
    }

    @objc func refreshReview() {
        review = reviewSource?.currentBurst()
        detail.title = review
            .map { String(localized: "Recommended · \($0.name)") } ??
            String(localized: "Select a measured burst in Bursts Only")
        explanation.title = review?.reason ?? ""
        explanation.isHidden = review == nil
        item(.reviewBurst)?.isEnabled = review.map { (reviewSource?.candidates(for: $0).count ?? 0) > 1 } ?? false
        item(.acceptBurst)?.isEnabled = review != nil
        item(.ignoreBurst)?.isEnabled = review != nil
        item(.restoreBurst)?.isEnabled = reviewSource?.canRestoreBurst == true
    }

    @objc private func chose(_ item: NSMenuItem) {
        if let choice = Choice(rawValue: item.tag) {
            switch choice {
            case .reviewBurst:
                guard let reviewSource, let review, window != nil else { return }
                let panel = NSPopover()
                guard let controller = BurstReviewView(source: reviewSource, review: review, popover: panel)
                else { return }
                panel.behavior = .transient
                panel.contentViewController = controller
                panel.contentSize = controller.view.frame.size
                popover = panel
                panel.show(relativeTo: bounds, of: self, preferredEdge: .minY)
            case .acceptBurst: if let review {
                    reviewSource?.acceptBurst(review)
                }
            case .ignoreBurst: if let review {
                    reviewSource?.ignore(review.pick)
                }
            case .restoreBurst: reviewSource?.restoreBurst()
            default: onChoose?(choice)
            }
        }
    }
}
