import Foundation
import RedlampLibrary

/// What the Apple Photos window shows (LIB-54), worked out from its model: one page at a time, the buttons in its
/// bottom bar, and the line beside them.
struct ApplePhotosScreen: Equatable {
    enum Page: Equatable {
        /// Asking for access, or why there's none.
        case access
        /// Reading albums, or counting them, with a line saying which.
        case working
        /// The albums, and To.
        case setup
        case review
        case progress
        case result
    }

    struct Button: Equatable {
        enum Kind: String, CaseIterable {
            case back, allow, openSettings, review, importPhotos, addAlbums, stop, resume, undo, showInLibrary, done
        }

        var kind: Kind
        var title: String
        var isEnabled = true
        var isDefault = false
    }

    /// An album's or a folder's row in the setup's lists.
    struct Album: Equatable, Identifiable {
        var id: String
        var title: String
        var depth: Int
        var isFolder: Bool
        var count: Int?
        var check: ApplePhotosImportModel.Check
        /// Kept in place already (LIB-62), its box dimmed with In Library beside it: an album, or a folder once
        /// every album in it is.
        var isKept = false
        var help: String?
    }

    struct Group: Equatable, Identifiable {
        var id: String
        var title: String
        var note: String?
        var albums: [Album]
    }

    /// A titled card of lines.
    struct Section: Equatable, Identifiable {
        var id: String
        var title: String
        var lines: [String]
    }

    struct Progress: Equatable {
        var title: String
        var done: Int
        var total: Int
        var fraction: Double
        var lines: [String]
    }

    var page: Page
    /// The setup's way, Keep in Photos or Copy into a Folder (LIB-62).
    var way: ApplePhotosImportModel.Way?
    var heading = ""
    var message: [String] = []
    var groups: [Group] = []
    var chosenLine = ""
    var includesHidden = false
    var follows = true
    /// Include hidden photos and Follow these albums, which only copying has.
    var options = true
    var sections: [Section] = []
    var stages: [ProgressStage] = []
    var progress: Progress?
    var problem: String?
    var buttons: [Button] = []
    var barNote = ""
}

extension ApplePhotosImportModel {
    var screen: ApplePhotosScreen {
        var screen: ApplePhotosScreen = switch phase {
        case .checking:
            ApplePhotosScreen(page: .working, heading: String(localized: "Checking access to Photos…"))
        case .access:
            accessScreen
        case .loading:
            ApplePhotosScreen(page: .working, heading: String(localized: "Reading Photos’ albums…"))
        case .choosing:
            setupScreen
        case .counting:
            ApplePhotosScreen(
                page: .working, heading: String(localized: "Counting what the albums chosen hold…"),
                message: [String(localized: "Nothing is copied until you import.")],
            )
        case .reviewing:
            reviewScreen
        case .importing, .stopping:
            progressScreen
        case .imported, .undoing, .undone:
            resultScreen
        }
        screen.problem = problem
        return screen
    }

    // MARK: - Access

    private var accessScreen: ApplePhotosScreen {
        let settings = String(localized: "System Settings › Privacy & Security › Photos")
        let open = ApplePhotosScreen.Button(
            kind: .openSettings,
            title: String(localized: "Open System Settings"),
            isDefault: true,
        )
        switch access {
        case .notDetermined:
            return ApplePhotosScreen(
                page: .access, heading: String(localized: "Allow Redlamp to read Photos"),
                message: [
                    String(
                        localized: "Redlamp shows the photos in the albums you choose from Photos where they are, or copies them ",
                    )
                        + String(localized: "into a folder. It only reads your Photos library and never changes it."),
                    String(
                        localized: "macOS asks you once. You can change your answer in \(String(describing: settings)).",
                    ),
                ],
                buttons: [.init(kind: .allow, title: String(localized: "Continue"), isDefault: true)],
                barNote: String(localized: "Continue asks macOS for access to Photos."),
            )
        case .denied:
            return ApplePhotosScreen(
                page: .access, heading: String(localized: "Redlamp isn’t allowed to read Photos"),
                message: [
                    String(localized: "Access to Photos was turned off for Redlamp, so it can’t see your albums."),
                    String(
                        localized: "To add albums from Photos, turn Redlamp on in \(String(describing: settings)), then come back to this window.",
                    ),
                ],
                buttons: [open],
            )
        case .restricted:
            return ApplePhotosScreen(
                page: .access, heading: String(localized: "Photos is restricted on this Mac"),
                message: [
                    String(
                        localized: "A profile or Screen Time on this Mac keeps apps from reading Photos, so Redlamp can’t add its ",
                    )
                        + "albums.",
                    String(localized: "Whoever manages this Mac can allow it in \(String(describing: settings))."),
                ],
                buttons: [open],
            )
        case .limited, .authorized:
            return ApplePhotosScreen(
                page: .access, heading: String(localized: "Redlamp can read only some of your photos"),
                message: [
                    String(
                        localized: "Access to Photos is limited for Redlamp: it can read only the photos chosen for it, and none of ",
                    )
                        + String(localized: "your albums."),
                    String(
                        localized: "To add albums, choose Full Access for Redlamp in \(String(describing: settings)), then come back to this window.",
                    ),
                ],
                buttons: [open],
            )
        }
    }

    // MARK: - Setup

    private var setupScreen: ApplePhotosScreen {
        let albums = chosenAlbums
        let estimate = albums.reduce(0) { $0 + ($1.estimatedCount ?? 0) }
        let chosenLine = albums.isEmpty
            ? String(localized: "No albums chosen.")
            :
            String(
                localized: "\(String(describing: Self.count(albums.count, "album"))) chosen, about \(String(describing: Self.count(estimate, "photo"))).",
            )
        var screen = ApplePhotosScreen(
            page: .setup, way: way, groups: groups, chosenLine: chosenLine, includesHidden: includesHidden,
            follows: follows,
        )
        switch way {
        case .keep:
            screen.options = false
            screen.buttons = [.init(
                kind: .addAlbums,
                title: String(localized: "Add Albums"),
                isEnabled: !albums.isEmpty,
                isDefault: true,
            )]
            screen.barNote = if !albums.isEmpty {
                String(localized: "Their photos list in the Apple Photos section as they’re read. Photos is only read.")
            } else if kept.isEmpty {
                String(localized: "Choose the albums to add.")
            } else {
                String(localized: "Choose the albums to add: those In Library are kept already.")
            }
        case .copy:
            screen.buttons = [.init(
                kind: .review,
                title: String(localized: "Review"),
                isEnabled: !albums.isEmpty,
                isDefault: true,
            )]
            screen.barNote = albums.isEmpty
                ? String(localized: "Choose the albums to import.")
                : String(localized: "Review counts what comes across before anything is copied. Photos is only read.")
        }
        return screen
    }

    /// The albums in Photos' folders, then smart albums, then shared albums, each group as Photos orders it.
    private var groups: [ApplePhotosScreen.Group] {
        guard let tree else { return [] }
        func row(_ collection: ApplePhotosCollection, depth: Int) -> ApplePhotosScreen.Album {
            let isFolder = collection.kind == .folder
            let inside = isFolder ? albums(in: collection.id) : []
            let count = isFolder ? inside.reduce(0) { $0 + ($1.estimatedCount ?? 0) } : collection.estimatedCount
            let isKept = isFolder
                ? !inside.isEmpty && inside.allSatisfy { kept.contains($0.id) }
                : kept.contains(collection.id)
            let help: String? = switch (isKept, way) {
            case (
                true,
                .keep,
            ): String(localized: "In the library: Remove from Library… in the Apple Photos section takes it out")
            case (
                true,
                .copy,
            ): String(localized: "Kept in Photos: Copy to Folder… in the Apple Photos section copies it with its edits")
            case (false, _): isFolder ? String(localized: "Chooses every album in this folder") : nil
            }
            return ApplePhotosScreen.Album(
                id: collection.id, title: collection.title, depth: depth, isFolder: isFolder, count: count,
                check: check(of: collection.id), isKept: isKept, help: help,
            )
        }
        func rows(under parent: String?, depth: Int) -> [ApplePhotosScreen.Album] {
            tree.children(of: parent).flatMap { collection -> [ApplePhotosScreen.Album] in
                switch collection.kind {
                case .album: return [row(collection, depth: depth)]
                case .folder:
                    let inside = rows(under: collection.id, depth: depth + 1)
                    return inside.isEmpty ? [] : [row(collection, depth: depth)] + inside
                case .smartAlbum, .sharedAlbum: return []
                }
            }
        }
        let smart = tree.collections.filter { $0.kind == .smartAlbum }.map { row($0, depth: 0) }
        let shared = tree.collections.filter { $0.kind == .sharedAlbum }.map { row($0, depth: 0) }
        var groups = [ApplePhotosScreen.Group(
            id: "albums", title: String(localized: "Albums"),
            note: access == .limited
                ?
                String(
                    localized: "Access to Photos is limited: Redlamp can read only the photos chosen for it, as one album. Full ",
                )
                +
                String(
                    localized: "Access for Redlamp in System Settings › Privacy & Security › Photos shows your albums.",
                )
                : nil,
            albums: rows(under: nil, depth: 0),
        )]
        if !smart.isEmpty {
            groups.append(.init(
                id: "smart", title: String(localized: "Smart Albums"),
                note: way == .keep
                    ? String(localized: "Each holds the photos its rules find in Photos, now and later.")
                    : String(localized: "Each becomes a collection of the photos it holds now."),
                albums: smart,
            ))
        }
        if !shared.isEmpty {
            groups.append(.init(
                id: "shared", title: String(localized: "Shared Albums"),
                note: String(
                    localized: "Reduced copies, not the originals: Photos keeps shared albums’ photos smaller.",
                ),
                albums: shared,
            ))
        }
        return groups
    }

    // MARK: - Review

    private var reviewScreen: ApplePhotosScreen {
        guard let census else { return ApplePhotosScreen(page: .review) }
        let report = census.report
        let photos = report.photos
        return ApplePhotosScreen(
            page: .review,
            heading: photos == 0
                ? String(localized: "Nothing new to import")
                :
                String(
                    localized: "\(String(describing: Self.count(photos, "photo"))) from \(String(describing: Self.count(census.albums.count, "album")))",
                ),
            sections: Self.reviewSections(report),
            buttons: [
                .init(kind: .back, title: String(localized: "Back")),
                .init(
                    kind: .importPhotos,
                    title: photos == 0 ? String(localized: "Import") :
                        String(localized: "Import \(String(describing: Self.count(photos, "Photo")))"),
                    isEnabled: canImport, isDefault: true,
                ),
            ],
            barNote: photos == 0
                ? String(localized: "Every photo in these albums is in the library already, or left out.")
                : String(localized: "Photos is only read: nothing in it changes. Undo Import takes the import back."),
        )
    }

    /// The report as Review shows it: what comes across, what stays in Photos and why, and the fields this Mac's
    /// PhotoKit gives, with those macOS 27 would add.
    static func reviewSections(_ report: ApplePhotosReport) -> [ApplePhotosScreen.Section] {
        var across: [String] = []
        let size = report.bytes.map { ", " + ImportFormat.size($0) } ?? ""
        across.append(
            String(
                localized: "\(String(describing: count(report.photos, "photo"))) copied as \(String(describing: count(report.files, "file")))\(String(describing: size)), ",
            )
                + String(localized: "\(String(describing: count(report.libraryPhotos, "photo"))) in the library"),
        )
        if report.pairs > 0 {
            across
                .append(
                    String(
                        localized: "\(String(describing: count(report.pairs, "RAW+JPEG pair"))), each kept together under one name",
                    ),
                )
        }
        if report.raws > 0 {
            across.append(
                String(
                    localized: "\(String(describing: count(report.raws, "raw"))) on \(String(describing: report.raws == 1 ? String(localized: "its") : String(localized: "their"))) own",
                )
                    +
                    (report
                        .dngs > 0 ? String(localized: ", \(String(describing: report.dngs)) of them DNG (ProRAW)") :
                        ""),
            )
        }
        if report.edited > 0 {
            across.append(
                String(
                    localized: "\(String(describing: count(report.edited, "photo"))) edited in Photos: each original, with Photos’ version stacked ",
                )
                    + String(localized: "over it"),
            )
        }
        if report.editedWithoutRendering > 0 {
            across.append(
                String(
                    localized: "\(String(describing: count(report.editedWithoutRendering, "edited photo"))) without Photos’ version: only the original",
                ),
            )
        }
        if report.livePhotos > 0 {
            across
                .append(
                    String(
                        localized: "\(String(describing: count(report.livePhotos, "Live Photo"))), as \(String(describing: report.livePhotos == 1 ? String(localized: "its") : String(localized: "their"))) still",
                    ),
                )
        }
        if report.bursts > 0 {
            across.append(
                String(
                    localized: "\(String(describing: count(report.bursts, "burst"))): \(String(describing: count(report.burstFrames, "frame"))) shown or picked in ",
                )
                    + String(localized: "Photos, stacked"),
            )
        }
        if report.favorites > 0 {
            across
                .append(
                    String(localized: "\(String(describing: count(report.favorites, "favourite"))), flagged as picks"),
                )
        }
        if report.fields.contains(.rating) {
            across.append(
                String(
                    localized: "\(String(describing: count(report.rated, "rating"))), \(String(describing: count(report.captioned, "caption"))) and keywords on ",
                )
                    + "\(count(report.withKeywords, "photo"))",
            )
        }
        if report.inSeveralAlbums > 0 {
            across
                .append(
                    String(
                        localized: "\(String(describing: count(report.inSeveralAlbums, "photo"))) in more than one album: copied once",
                    ),
                )
        }
        if report.sharedCopies > 0 {
            across
                .append(
                    String(
                        localized: "\(String(describing: count(report.sharedCopies, "photo"))) from shared albums: reduced copies, not originals",
                    ),
                )
        }
        if report.hiddenIncluded > 0 {
            across
                .append(
                    String(
                        localized: "\(String(describing: count(report.hiddenIncluded, "hidden photo"))), as you chose",
                    ),
                )
        }
        across.append(String(localized: "Each album becomes a collection, and Photos’ folders collection sets."))

        var left: [String] = []
        if report.videosLeft > 0 {
            left
                .append(
                    String(localized: "\(String(describing: count(report.videosLeft, "video"))): Redlamp edits photos"),
                )
        }
        if report.hiddenLeft > 0 {
            left
                .append(
                    String(
                        localized: "\(String(describing: count(report.hiddenLeft, "hidden photo"))): Include hidden photos brings them",
                    ),
                )
        }
        if report.burstFramesLeft > 0 {
            left
                .append(
                    String(
                        localized: "\(String(describing: count(report.burstFramesLeft, "burst frame"))) not picked in Photos",
                    ),
                )
        }
        if report.alreadyImported > 0 {
            left
                .append(
                    String(
                        localized: "\(String(describing: count(report.alreadyImported, "photo"))) an earlier import brought",
                    ),
                )
        }
        if report.otherLeft > 0 {
            left
                .append(
                    String(
                        localized: "\(String(describing: count(report.otherLeft, "item"))) that \(String(describing: report.otherLeft == 1 ? String(localized: "isn’t a photo") : String(localized: "aren’t photos")))",
                    ),
                )
        }
        left
            .append(
                String(localized: "Titles, people and pets, memories and Recently Deleted: PhotoKit doesn’t give them"),
            )
        if report.withLocation > 0 {
            left.append(
                String(
                    localized: "Places: \(String(describing: count(report.withLocation, "photo"))) placed in Photos keep the GPS their files hold; a ",
                )
                    + String(localized: "place set only in Photos stays there"),
            )
        }

        var fields = [String(localized: "This Mac gives ") + list(report.fields.map(word)) + "."]
        if !report.fromMacOS27.isEmpty {
            fields.append(String(localized: "macOS 27 would add ") + list(report.fromMacOS27.map(word)) + ".")
        }
        return [
            .init(id: "across", title: String(localized: "Comes across"), lines: across),
            .init(id: "left", title: String(localized: "Stays in Photos"), lines: left),
            .init(id: "fields", title: String(localized: "Fields"), lines: fields),
        ]
    }

    private static func word(_ field: ApplePhotosField) -> String {
        switch field {
        case .favorite: String(localized: "favourites")
        case .date: String(localized: "dates")
        case .originalName: String(localized: "original names")
        case .albums: String(localized: "albums")
        case .location: String(localized: "places")
        case .rating: String(localized: "ratings")
        case .caption: String(localized: "captions")
        case .keywords: String(localized: "keywords")
        }
    }

    static func list(_ words: [String]) -> String {
        guard let last = words.last else { return String(localized: "none") }
        return words.count == 1 ? last : words.dropLast().joined(separator: ", ") + String(localized: " and ") + last
    }

    // MARK: - Progress

    private var progressScreen: ApplePhotosScreen {
        let stage = progress?.stage ?? .census
        var screen = ApplePhotosScreen(
            page: .progress,
            heading: isFollowUp ? String(localized: "Importing the new photos in the albums followed") :
                String(localized: "Importing"),
            stages: stages(now: stage, stopped: false),
            buttons: [.init(
                kind: .stop,
                title: phase == .stopping ? String(localized: "Stopping…") : String(localized: "Stop"),
                isEnabled: phase == .importing,
            )],
        )
        let photos = progress?.photos ?? total
        let done = progress.map { $0.done + $0.failed } ?? 0
        var lines: [String] = []
        if let progress, progress.stage == .staging || progress.stage == .copying {
            if let bytes = progress.bytes, bytes > 0 {
                lines
                    .append(
                        String(
                            localized: "\(String(describing: ImportFormat.size(progress.written))) of \(String(describing: ImportFormat.size(bytes)))",
                        ),
                    )
            }
            if progress.downloading > 0 {
                lines
                    .append(
                        String(
                            localized: "Downloading \(String(describing: Self.count(progress.downloading, "photo"))) from iCloud",
                        ),
                    )
            }
            if progress.failed > 0 {
                lines
                    .append(
                        String(
                            localized: "\(String(describing: Self.count(progress.failed, "photo"))) Photos couldn’t give",
                        ),
                    )
            }
        }
        screen.progress = ApplePhotosScreen.Progress(
            title: Self.title(of: stage), done: done, total: photos,
            fraction: photos > 0 ? min(Double(done) / Double(photos), 1) : 0, lines: lines,
        )
        screen.barNote = phase == .stopping
            ? String(localized: "Stopping: the photos being copied finish, and Resume takes up where it stopped.")
            :
            String(
                localized: "Stop ends it once the photos being copied are done. Closing the window lets it carry on.",
            )
        return screen
    }

    private static func title(of stage: ApplePhotosImport.Stage) -> String {
        switch stage {
        case .census: String(localized: "Reading albums")
        case .staging: String(localized: "From Photos")
        case .copying: String(localized: "Copying")
        case .finishing: String(localized: "Finishing")
        }
    }

    private func stages(now stage: ApplePhotosImport.Stage, stopped: Bool) -> [ProgressStage] {
        let order: [ApplePhotosImport.Stage] = [.census, .staging, .copying, .finishing]
        let place = order.firstIndex(of: stage) ?? 0
        return order.enumerated().map { index, each in
            let state: ProgressStage.State = index < place ? .done : index > place ? .next : stopped ? .stopped : .now
            let detail: String = switch (each, state) {
            case (.census, .done): Self.count(total, "photo")
            case (.staging, .now), (.copying, .now):
                progress
                    .map {
                        String(
                            localized: "\(String(describing: $0.done + $0.failed)) of \(String(describing: $0.photos))",
                        )
                    } ?? ""
            case (_, .done): String(localized: "done")
            default: ""
            }
            return ProgressStage(id: each.rawValue, title: Self.title(of: each), detail: detail, state: state)
        }
    }

    // MARK: - Result

    private var resultScreen: ApplePhotosScreen {
        if phase == .undoing {
            return ApplePhotosScreen(page: .result, heading: String(localized: "Taking the import back…"), barNote: "")
        }
        if phase == .undone, let undone {
            let taken = Set(undone.rollbacks.flatMap(\.rolledBack)).count
            return ApplePhotosScreen(
                page: .result, heading: String(localized: "The import is taken back"),
                sections: [.init(id: "undone", title: String(localized: "Taken back"), lines: [
                    String(
                        localized: "The copies of \(String(describing: Self.count(taken, "photo"))) are in the Trash and out of the library.",
                    ),
                    String(localized: "Photos is as it was: nothing in it changed."),
                ])],
                buttons: [.init(kind: .done, title: String(localized: "Done"), isDefault: true)],
                barNote: String(localized: "Done shows the albums again."),
            )
        }
        guard let outcome else {
            return ApplePhotosScreen(
                page: .result, heading: String(localized: "The import didn’t finish"),
                buttons: [.init(kind: .done, title: String(localized: "Done"), isDefault: true)],
            )
        }
        let stopped = outcome.state == .stopped
        let imported = outcome.imported
        let time = elapsed.map { String(localized: " in ") + ProgressText.duration($0 / .seconds(1)) } ?? ""
        var screen = ApplePhotosScreen(
            page: .result,
            heading: stopped
                ? String(localized: "Stopped with \(String(describing: Self.count(imported, "photo"))) imported")
                :
                String(
                    localized: "Imported \(String(describing: Self.count(imported, "photo"))) from Apple Photos\(String(describing: time))",
                ),
            stages: stopped ? stages(now: outcome.copy == nil ? .staging : .copying, stopped: true) : [],
        )
        var lines: [String] = []
        if let copy = outcome.copy {
            let edits = copy.verified - imported
            lines.append(
                String(localized: "\(String(describing: Self.count(copy.verified, "photo"))) in the library")
                    +
                    (edits > 0 ?
                        String(
                            localized: ", \(String(describing: Self.count(edits, "version"))) edited in Photos stacked over the originals",
                        ) :
                        ""),
            )
        }
        let albums = outcome.report.albums.values.reduce(0, +)
        if albums > 0 {
            lines
                .append(
                    String(localized: "In \(String(describing: Self.count(albums, "collection"))), one for each album"),
                )
        }
        if let destination = counted?.copying.destination {
            lines.append(String(localized: "Copied to \(String(describing: destination.path))"))
        }
        if counted?.follows == true, !stopped {
            lines
                .append(
                    String(
                        localized: "Their albums are followed: new photos in them show in the Library panel’s From Apple Photos",
                    ),
                )
        }
        var left: [String] = []
        for (_, message) in outcome.stagingFailures.sorted(by: { $0.key < $1.key }).prefix(5) {
            left.append(String(localized: "Photos couldn’t give a photo: \(String(describing: message))"))
        }
        if outcome.stagingFailures.count > 5 {
            left
                .append(
                    String(
                        localized: "Photos couldn’t give \(String(describing: Self.count(outcome.stagingFailures.count - 5, "more photo")))",
                    ),
                )
        }
        for failure in outcome.copy?.failures.prefix(5) ?? [] {
            left
                .append(
                    String(
                        localized: "\(String(describing: (failure.photo as NSString).lastPathComponent)) couldn’t be copied: \(String(describing: failure.message))",
                    ),
                )
        }
        if outcome.placesOnlyInPhotos > 0 {
            left.append(
                String(
                    localized: "\(String(describing: Self.count(outcome.placesOnlyInPhotos, "photo"))) placed only in Photos: the place stays there",
                ),
            )
        }
        let report = outcome.report
        let skipped = report.videosLeft + report.hiddenLeft + report.burstFramesLeft + report.otherLeft
        if skipped > 0 {
            left
                .append(
                    String(
                        localized: "\(String(describing: Self.count(skipped, "item"))) left in Photos, as Review said",
                    ),
                )
        }
        if stopped {
            left.append(String(localized: "The rest are still in Photos: Resume takes up where it stopped"))
        }
        screen.sections = [.init(
            id: "imported",
            title: stopped ? String(localized: "Stopped") : String(localized: "Imported"),
            lines: lines,
        )]
        if !left.isEmpty {
            screen.sections.append(.init(id: "left", title: String(localized: "Left in Photos"), lines: left))
        }
        var buttons: [ApplePhotosScreen.Button] = []
        if imported > 0 {
            buttons.append(.init(kind: .undo, title: String(localized: "Undo Import"), isEnabled: canUndo))
            buttons.append(.init(kind: .showInLibrary, title: String(localized: "Show in Library")))
        }
        if stopped {
            buttons.append(.init(kind: .resume, title: String(localized: "Resume")))
        }
        buttons.append(.init(kind: .done, title: String(localized: "Done"), isDefault: true))
        screen.buttons = buttons
        screen
            .barNote = imported > 0 ?
            String(localized: "Undo Import moves the copies to the Trash and takes them out of the library.") : ""
        return screen
    }
}
