import Foundation
import RedlampLibrary

/// What Library Health's sheet and menus say of a check's batch (LIB-40), in plain words: what it does and to how
/// many photos, what stays, and how to take it back.
enum HealthWords {
    /// "Move 14 copies to the Trash?", "Rename 2 photos to their formats' extensions?"
    static func question(_ check: HealthCheck, count: Int, kinds: Set<PhotoRecord.Kind> = []) -> String {
        if case .extensions = check {
            return count == 1 ? String(localized: "Rename 1 photo to its format's extension?")
                : String(localized: "Rename \(String(describing: number(count))) photos to their formats' extensions?")
        }
        return String(
            localized: "Move \(String(describing: number(count))) \(String(describing: things(check, count: count, kinds: kinds))) to the Trash?",
        )
    }

    /// The menu's item for the batch: "Move 14 Copies to the Trash…", "Rename 2 Photos…".
    static func menuTitle(_ check: HealthCheck, count: Int, kinds: Set<PhotoRecord.Kind> = []) -> String {
        if case .extensions = check {
            return String(
                localized: "Rename \(String(describing: number(count))) Photo\(String(describing: count == 1 ? "" : "s"))…",
            )
        }
        let things = things(check, count: count, kinds: kinds).split(separator: " ")
            .map { $0 == "of" || $0 == "and" ? String($0) : $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")
        return String(
            localized: "Move \(String(describing: number(count))) \(String(describing: things)) to the Trash…",
        )
    }

    /// The batch's button.
    static func action(_ check: HealthCheck) -> String {
        if case .extensions = check {
            return String(localized: "Rename")
        }
        return String(localized: "Move to Trash")
    }

    /// "14 copies in 9 groups, 182 MB", "3 files, 4 KB".
    static func count(_ check: HealthCheck, count: Int, groups: Int, bytes: Int64) -> String {
        let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        switch check {
        case .duplicates:
            return String(
                localized: "\(String(describing: number(count))) cop\(String(describing: count == 1 ? "y" : "ies")) in \(String(describing: number(groups))) group\(String(describing: groups == 1 ? "" : "s")), ",
            )
                + size
        case .damaged:
            return String(
                localized: "\(String(describing: number(count))) file\(String(describing: count == 1 ? "" : "s")), \(String(describing: size))",
            )
        case .pairs, .missing, .extensions:
            return String(
                localized: "\(String(describing: number(count))) photo\(String(describing: count == 1 ? "" : "s")), \(String(describing: size))",
            )
        }
    }

    /// What the batch does, and what stays.
    static func what(_ check: HealthCheck) -> String {
        switch check {
        case .duplicates:
            String(
                localized: "Each is byte for byte the same as a copy that stays, so every photo keeps one copy. Every copy, the one ",
            )
                +
                String(
                    localized: "kept included, is read whole again just before anything moves, and a copy's sidecar and .xmp go ",
                )
                + String(localized: "with it.")
        case .pairs(.keepJPEG):
            String(
                localized: "Each is the raw beside a JPEG or HEIC that stays, as the rule for raw and JPEG pairs is to keep the ",
            )
                + String(localized: "JPEG. A raw's sidecar and .xmp go with it, an .xmp the pair shares included.")
        case .pairs:
            String(
                localized: "Each is the JPEG or HEIC beside a raw that stays, as the rule for raw and JPEG pairs is to keep the ",
            )
                + String(localized: "raw. Its sidecar and .xmp go with it; an .xmp the pair shares stays with the raw.")
        case .damaged:
            String(
                localized: "They can't be read, are empty, aren't images or end before their data does. Nothing is repaired, and ",
            )
                + String(localized: "each file's sidecar and .xmp go with it.")
        case .missing:
            String(
                localized: "Their files went from their folders outside Redlamp, or they're no longer in Apple Photos. Locate… finds ",
            )
                + String(localized: "a file again, and Remove from Library takes a photo out.")
        case .extensions:
            String(
                localized: "Each gets the extension of the format it holds, as IMG_1.JPG holding HEIC becomes IMG_1.HEIC, its ",
            )
                + String(localized: "sidecar, .xmp and pair following.")
        }
    }

    /// How to take the batch back.
    static func undo(_ check: HealthCheck) -> String {
        if case .extensions = check {
            return String(localized: "Undo (⌘Z) gives them their names back.")
        }
        return String(
            localized: "Nothing is deleted: Undo (⌘Z) brings them back, and so does Put Back in Recently Trashed while they're in the Trash.",
        )
    }

    /// What the batch leaves where it is: the findings listed apart that aren't chosen, and those it proposes
    /// nothing for. Empty when it leaves nothing.
    static func leftOut(_ findings: HealthFindings, choosing chosen: Set<Int64> = []) -> String {
        var decided = 0
        var own = 0
        var nothing = 0
        for finding in findings.findings where !chosen.contains(finding.photo) {
            switch (finding.apart, finding.proposal) {
            case (.decided?, _): decided += 1
            case (.own?, _): own += 1
            case (nil, nil): nothing += 1
            default: break
            }
        }
        var parts: [String] = []
        if decided > 0 {
            parts
                .append(
                    String(
                        localized: "\(String(describing: number(decided))) \(String(describing: decided == 1 ? String(localized: "is") : String(localized: "are"))) rated, flagged or labelled, and a ",
                    )
                        + String(localized: "proposal never acts on a photo you've decided on"),
                )
        }
        if own > 0 {
            parts
                .append(
                    String(
                        localized: "\(String(describing: number(own))) \(String(describing: own == 1 ? String(localized: "has") : String(localized: "have"))) an edit, keywords, a title, caption, rating, ",
                    )
                        + String(localized: "flag or label the other half doesn't"),
                )
        }
        if nothing > 0 {
            if case .extensions = findings.check {
                parts
                    .append(
                        String(
                            localized: "\(String(describing: number(nothing))) can't take \(String(describing: nothing == 1 ? String(localized: "its") : String(localized: "their"))) format's name, as ",
                        )
                            +
                            String(
                                localized: "it's taken in \(String(describing: nothing == 1 ? String(localized: "its") : String(localized: "their"))) folder",
                            ),
                    )
            } else {
                parts
                    .append(
                        String(
                            localized: "\(String(describing: number(nothing))) can't be read for want of permission, which isn't damage",
                        ),
                    )
            }
        }
        guard !parts.isEmpty else { return "" }
        let total = decided + own + nothing
        let listed = parts.count > 1 ? parts.dropLast()
            .joined(separator: "; ") + String(localized: "; and ") + (parts.last ?? "")
            : parts[0]
        return String(
            localized: "\(String(describing: number(total))) \(String(describing: total == 1 ? String(localized: "stays") : String(localized: "stay"))) where \(String(describing: total == 1 ? String(localized: "it is") : String(localized: "they are"))): ",
        )
            + listed + "."
    }

    /// The choice of the photos selected that the check lists apart: "Also move the 2 selected photos listed apart".
    static func choice(_ check: HealthCheck, count: Int) -> String {
        let verb = if case .extensions = check {
            "rename"
        } else {
            "move"
        }
        return String(
            localized: "Also \(String(describing: verb)) the \(String(describing: count == 1 ? String(localized: "selected photo") : "\(number(count)) selected photos")) listed apart",
        )
    }

    /// The batch's progress: its check first, then "Moving 1,204 of 10,000…".
    static func progress(_ check: HealthCheck, done: Int, total: Int) -> String {
        guard done > 0 else {
            if case .duplicates = check {
                return String(localized: "Reading every copy whole again before anything moves…")
            }
            return String(localized: "Checking the photos again before anything moves…")
        }
        let verb = if case .extensions = check {
            String(localized: "Renaming")
        } else {
            String(localized: "Moving")
        }
        return String(
            localized: "\(String(describing: verb)) \(String(describing: number(done))) of \(String(describing: number(total)))…",
        )
    }

    /// What's being checked before the sheet can say what the batch does.
    static func planning(_ check: HealthCheck) -> String {
        if case .duplicates = check {
            return String(localized: "Reading the copies whole to confirm them…")
        }
        return String(localized: "Checking the photos…")
    }

    /// Keep Anyway's change, as Undo and the activity log name it: "Keep 2 Groups of Copies Anyway".
    static func keptAnyway(_ check: HealthCheck.Kind, photos: Int, groups: Int) -> String {
        if check == .duplicates {
            return String(
                localized: "Keep \(String(describing: number(groups))) Group\(String(describing: groups == 1 ? "" : "s")) of Copies Anyway",
            )
        }
        return String(
            localized: "Keep \(String(describing: number(photos))) Photo\(String(describing: photos == 1 ? "" : "s")) Anyway",
        )
    }

    /// List Again's change: "List 3 Photos Again".
    static func listedAgain(photos: Int) -> String {
        String(
            localized: "List \(String(describing: number(photos))) Photo\(String(describing: photos == 1 ? "" : "s")) Again",
        )
    }

    /// Locate…'s offer of the others: "Relink the 3 other missing photos found beside it?"
    static func relinkOthers(_ count: Int) -> String {
        count == 1 ? String(localized: "Relink the other missing photo found beside it?")
            : String(localized: "Relink the \(String(describing: number(count))) other missing photos found beside it?")
    }

    /// Why: "IMG_0002.ARW and 2 others, missing from Shoot, are in Found under their names, with the same content."
    static func foundBeside(_ names: [String], from folder: String, in found: String) -> String {
        let first = names.first ?? ""
        let named = names
            .count == 1 ? first :
            String(
                localized: "\(String(describing: first)) and \(String(describing: number(names.count - 1))) other\(String(describing: names.count == 2 ? "" : "s"))",
            )
        return String(
            localized: "\(String(describing: named)), missing from \(String(describing: folder)), \(String(describing: names.count == 1 ? String(localized: "is") : String(localized: "are"))) in \(String(describing: found)) under ",
        )
            +
            String(
                localized: "\(String(describing: names.count == 1 ? String(localized: "its name") : String(localized: "their names"))), with the same content.",
            )
    }

    /// Locate…'s alert when the file chosen isn't the photo: "IMG_0001.ARW wasn't relinked".
    static func notRelinked(_ name: String) -> String {
        String(localized: "“\(String(describing: name))” wasn't relinked")
    }

    /// Why, from what Locate… found: "The file chosen, “A.ARW”, can't be it: it isn't the same photo: its content
    /// differs."
    static func notRelinked(because problem: MissingLocation.Problem, file: String) -> String {
        String(
            localized: "The file chosen, “\(String(describing: file))”, can't be it: \(String(describing: problem)).",
        )
    }

    /// What a batch that stopped did, in a sentence.
    static func failure(_ error: any Error) -> String {
        switch error as? HealthError {
        case let .changed(paths):
            let names = paths.prefix(3).joined(separator: "; ")
            return String(
                localized: "Nothing was moved: \(String(describing: names))\(String(describing: paths.count > 3 ? ", and \(number(paths.count - 3)) more" : "")).",
            )
        case .nothingToDo:
            return String(localized: "Nothing was moved: the check has nothing left to act on.")
        default:
            return LibraryService.describe(error) + "."
        }
    }

    /// The things the batch moves, by check: String(localized: "copies"), "JPEGs", "halves of raw and JPEG pairs",
    /// "damaged files".
    private static func things(_ check: HealthCheck, count: Int, kinds: Set<PhotoRecord.Kind>) -> String {
        let one = count == 1
        switch check {
        case .duplicates: return one ? String(localized: "copy") : String(localized: "copies")
        case .damaged: return one ? String(localized: "damaged file") : String(localized: "damaged files")
        case .missing, .extensions: return one ? String(localized: "photo") : String(localized: "photos")
        case .pairs:
            switch kinds {
            case [.jpeg]: return one ? "JPEG" : String(localized: "JPEGs")
            case [.heic]: return one ? "HEIC" : String(localized: "HEICs")
            case [.raw]: return one ? String(localized: "raw") : String(localized: "raws")
            default: return one ? String(localized: "half of a raw and JPEG pair") :
                String(localized: "halves of raw and JPEG pairs")
            }
        }
    }

    static func number(_ count: Int) -> String {
        count.formatted(.number.locale(Locale(identifier: "en_US")))
    }
}
