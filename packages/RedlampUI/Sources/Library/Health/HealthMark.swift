import Foundation
import RedlampLibrary

/// What the grid draws on a photo of a Library Health check's list (LIB-40): the check's proposal for it, drawn
/// apart from the user's own flags and never written as one, and what the check found, in a word for the cell's
/// badge and in a sentence for its tooltip and VoiceOver.
struct HealthMark: Hashable, Sendable {
    enum Proposal: Hashable, Sendable {
        /// The check's batch moves it to the Trash.
        case trash
        /// The copy its duplicate group keeps.
        case keep
        /// The check's batch renames it.
        case rename
        /// Listed apart: the batch leaves it out unless the user chooses it.
        case leftOut
        /// The check proposes nothing for it.
        case none
    }

    let finding: HealthFinding
    let proposal: Proposal
    /// The badge's word: "To Trash", "Keep", "Left Out", "Empty", "→ .heic".
    let word: String
    /// A file of the folder shown, rather than of a check's list (`init(unreadable:)`).
    let isInFolder: Bool

    /// Framed as a proposal the check's batch carries out.
    var isFramed: Bool {
        proposal == .trash || proposal == .rename
    }

    /// What's wrong with it is that Redlamp may not read it, so nothing is proposed for it.
    var isForbidden: Bool {
        guard case let .damage(damage) = finding.reason else { return false }
        return damage.isForbidden
    }

    /// A file of the folder shown that can't be read (LIB-40): what's wrong in its word, "Unreadable" or "No Access",
    /// and nothing drawn as proposed, since no check's batch is shown with it; `finding` says what's wrong.
    init(unreadable finding: HealthFinding) {
        self.finding = finding
        (proposal, word, isInFolder) = (.none, Self.damageWord(finding) ?? String(localized: "Unreadable"), true)
    }

    init(_ finding: HealthFinding) {
        self.finding = finding
        isInFolder = false
        let damage = Self.damageWord(finding)
        if finding.apart != nil {
            (proposal, word) = (.leftOut, damage ?? String(localized: "Left Out"))
            return
        }
        switch finding.proposal {
        case .trash: (proposal, word) = (.trash, damage ?? String(localized: "To Trash"))
        case .keep: (proposal, word) = (.keep, String(localized: "Keep"))
        case let .rename(name): (proposal, word) = (.rename, "→ ." + (name as NSString).pathExtension)
        case nil:
            switch finding.reason {
            case .wrongExtension: (proposal, word) = (.none, String(localized: "Name Taken"))
            case .missing, .notInPhotos: (proposal, word) = (.none, String(localized: "Missing"))
            default: (proposal, word) = (.none, damage ?? String(localized: "Found"))
            }
        }
    }

    /// What the check found and what it proposes, in a sentence: "the JPEG beside IMG_1.ARW: to the Trash, and
    /// IMG_1.ARW stays".
    var sentence: String {
        let reason = finding.reason.description
        switch proposal {
        case .trash:
            guard case let .pairHalf(_, kept) = finding.reason
            else { return String(localized: "\(String(describing: reason)): to the Trash") }
            return String(
                localized: "\(String(describing: reason)): to the Trash, and \(String(describing: kept)) stays",
            )
        case .keep:
            return reason
        case .rename:
            return String(
                localized: "\(String(describing: reason)): renamed \(String(describing: finding.proposal?.renamed ?? ""))",
            )
        case .leftOut:
            let why = switch finding.apart {
            case let .own(decisions)?: HealthApart.own(decisions).description.replacingOccurrences(
                    of: String(localized: "has its own"), with: String(localized: "it has its own"),
                )
            default: String(localized: "it's rated, flagged or labelled")
            }
            return String(
                localized: "\(String(describing: reason)): left out of the batch, as \(String(describing: why))",
            )
        case .none where isInFolder:
            return reason
        case .none:
            switch finding.reason {
            case .wrongExtension:
                return String(
                    localized: "\(String(describing: reason)): nothing is proposed, as its format's name is taken in its folder",
                )
            case .missing:
                return String(
                    localized: "\(String(describing: reason)): Locate… finds it again, and Remove from Library takes it out",
                )
            case .notInPhotos:
                return String(
                    localized: "\(String(describing: reason)): Remove from Library takes it out, and Photos isn't changed",
                )
            default:
                return String(localized: "\(String(describing: reason)): nothing is proposed, as it isn't damaged")
            }
        }
    }

    /// A damaged file's damage in a word: the badge says what's wrong with it, and its frame whether it's proposed.
    private static func damageWord(_ finding: HealthFinding) -> String? {
        guard case let .damage(damage) = finding.reason else { return nil }
        switch damage {
        case .unreadable: return damage.isForbidden ? String(localized: "No Access") : String(localized: "Unreadable")
        case .empty: return String(localized: "Empty")
        case .unrecognised: return String(localized: "Not an Image")
        case .endsEarly: return String(localized: "Ends Early")
        }
    }
}
