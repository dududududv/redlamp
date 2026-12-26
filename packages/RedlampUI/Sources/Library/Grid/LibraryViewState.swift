import AppKit
import Foundation
import Observation
import RedlampCanvas
import RedlampLibrary

/// How the grid's cells look, cycled by J as in Lightroom Classic.
public enum GridCellStyle: String, CaseIterable, Sendable, Codable {
    /// The thumbnail and its badges.
    case compact
    /// The photo's name, date and camera settings above the thumbnail, and its badges below it.
    case expanded
    /// Thumbnails alone.
    case none

    /// J's next style: compact, expanded, none, and round again.
    public var next: GridCellStyle {
        switch self {
        case .compact: .expanded
        case .expanded: .none
        case .none: .compact
        }
    }

    public var title: String {
        switch self {
        case .compact: String(localized: "Compact")
        case .expanded: String(localized: "Expanded")
        case .none: String(localized: "Thumbnails Only")
        }
    }
}

/// The grid's thumbnail size: a cell's width in points.
public enum GridSize {
    public static let range: ClosedRange<Double> = 80 ... 400
    public static let standard: Double = 124
    /// The sizes = and - step through.
    static let steps: [Double] = [80, 96, 112, 124, 144, 168, 196, 228, 264, 304, 352, 400]

    static func larger(than size: Double) -> Double {
        steps.first { $0 > size + 0.5 } ?? range.upperBound
    }

    static func smaller(than size: Double) -> Double {
        steps.last { $0 < size - 0.5 } ?? range.lowerBound
    }
}

/// Fit follows the window. Fixed scales count display pixels per photo pixel.
public enum LoupeZoom: Hashable, Sendable {
    case fit
    case actual
    case scale(CGFloat)
    /// While only a thumbnail is known, keep the requested factor relative to Fit.
    /// The thumbnail dimensions are not the dimensions of the original.
    case relative(CGFloat)

    func resolved(at fit: CGFloat?) -> LoupeZoom {
        guard case let .relative(factor) = self, let fit, fit > 0 else { return self }
        let scale = min(fit * factor, max(11, fit * 2))
        return abs(scale - 1) < 0.0001 ? .actual : .scale(scale)
    }

    func pixelScale(at fit: CGFloat?) -> CGFloat? {
        switch self {
        case .fit: nil
        case .actual: 1
        case let .scale(value): value
        case let .relative(factor): fit.map { $0 * factor }
        }
    }

    public var title: String {
        switch self {
        case .fit: String(localized: "Fit")
        case .actual: "1:1"
        case let .relative(factor): Double(factor).formatted(.number.precision(.fractionLength(0 ... 2))) + "×"
        case let .scale(value): Double(value).formatted(.percent.precision(.fractionLength(0)))
        }
    }
}

enum PhotoResolution: Equatable {
    case preview, loading, full, failed

    var message: String? {
        switch self {
        case .preview, .full: nil
        case .loading: String(localized: "Loading full resolution…")
        case .failed: String(localized: "Full resolution unavailable. Click 1:1 to retry.")
        }
    }
}

/// The Library module's view: the grid's thumbnail size and cell style, its Group By and moments'
/// Tighter–Looser setting, and the loupe's zoom, and each source's view as it was last left (its size,
/// cell style, grouping, the photo at the top of the grid and the selection), for the 25 latest
/// sources, as Lightroom Classic remembers them, and across launches.
@MainActor
@Observable
public final class LibraryViewState {
    public internal(set) var thumbnailSize = GridSize.standard
    public internal(set) var cellStyle = GridCellStyle.compact
    public internal(set) var loupeZoom = LoupeZoom.fit
    @ObservationIgnored var activeFitScale: (() -> CGFloat?)?
    var surveyZoom = LoupeZoom.fit
    var surveyResolution = PhotoResolution.preview
    var loupeResolution = PhotoResolution.preview
    var compareResolution: [CompareSide: PhotoResolution] = [:]
    /// What the grid groups the source's photos by (LIB-41).
    public internal(set) var groupKey = GroupKey.ungrouped
    /// Moments' Tighter–Looser setting, from `MomentSetting.tightest` to `loosest`.
    public internal(set) var looseness = 0
    /// The grid's groups, made as the grid or a group's action first asks for them.
    @ObservationIgnored var groups: LibraryGroups?
    /// The stacks the grid and the filmstrip show (LIB-28), made as they or a stack's action first ask for them.
    @ObservationIgnored var stacks: LibraryStacks?
    /// Which stacks of the source shown its view kept open, for stacks made after it was shown.
    @ObservationIgnored var restoredStacks: LibraryStacks.Openness?
    /// The photo at the top of the grid as it was last scrolled.
    @ObservationIgnored var topPhoto: URL?
    /// Where a source's grid goes back to when it's shown: set as the source's view is restored, and
    /// taken by the grid.
    var restoredTop: URL?
    /// Shows photos in Finder; the regression suite counts them instead.
    @ObservationIgnored @_spi(Harness) public var revealInFinder: @MainActor ([URL]) -> Void = { urls in
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    @ObservationIgnored private var views: [SourceView] = []
    @ObservationIgnored private let defaults: UserDefaults?

    static let keptSources = 25
    /// The photos of a source's selection it keeps; a larger selection keeps its first ones.
    static let keptSelection = 2000
    private static let viewsKey = "library.views"
    private static let sizeKey = "library.thumbnailSize"
    private static let styleKey = "library.cellStyle"
    private static let groupKeyKey = "library.groupBy"
    private static let loosenessKey = "library.looseness"

    /// A source's view as it was left. Photos are kept by path, so the view outlives the photos' IDs. A view
    /// kept before Group By has neither of its fields, and was ungrouped; one kept before its stacks were has
    /// none, and leaves them as they are.
    struct SourceView: Codable, Equatable {
        var source: String
        var size: Double
        var style: GridCellStyle
        var top: String?
        var selected: [String]
        var active: String?
        var group: GroupKey?
        var looseness: Int?
        /// Which of its stacks were open (LIB-28).
        var stacks: LibraryStacks.Openness?
    }

    init(defaults: UserDefaults?) {
        self.defaults = defaults
        guard let defaults else { return }
        if defaults.object(forKey: Self.sizeKey) != nil {
            thumbnailSize = min(
                max(defaults.double(forKey: Self.sizeKey), GridSize.range.lowerBound),
                GridSize.range.upperBound,
            )
        }
        cellStyle = defaults.string(forKey: Self.styleKey).flatMap(GridCellStyle.init) ?? .compact
        groupKey = defaults.string(forKey: Self.groupKeyKey).flatMap(GroupKey.init) ?? .ungrouped
        looseness = MomentSetting(looseness: defaults.integer(forKey: Self.loosenessKey)).looseness
        if let data = defaults.data(forKey: Self.viewsKey),
           let saved = try? JSONDecoder().decode([SourceView].self, from: data) {
            views = saved
        }
    }

    func setThumbnailSize(_ size: Double) {
        let size = min(max(size, GridSize.range.lowerBound), GridSize.range.upperBound)
        guard size != thumbnailSize else { return }
        thumbnailSize = size
        defaults?.set(size, forKey: Self.sizeKey)
    }

    func setCellStyle(_ style: GridCellStyle) {
        guard style != cellStyle else { return }
        cellStyle = style
        defaults?.set(style.rawValue, forKey: Self.styleKey)
    }

    /// As in Develop, step through Fit, its two smaller views and the fixed pixel ratios.
    func steppedZoom(from zoom: LoupeZoom, larger: Bool) -> LoupeZoom? {
        guard let fit = activeFitScale?(), fit.isFinite, fit > 0 else {
            let current = zoom.pixelScale(at: 1) ?? 1
            let factor = min(11, max(0.25, current * (larger ? 2 : 0.5)))
            guard factor != current else { return nil }
            return factor == 1 ? .fit : .relative(factor)
        }
        let scale = zoom.pixelScale(at: fit) ?? fit
        let ratios = CanvasController.zoomRatios.map { CGFloat($0) }.filter { $0 > fit * 1.001 }
        let steps = [fit / 4, fit / 2, fit] + ratios
        let next = larger ? steps.first { $0 > scale * 1.001 } : steps.last { $0 < scale * 0.999 }
        guard let next else { return nil }
        if next == fit {
            return .fit
        }
        return next == 1 ? .actual : .scale(next)
    }

    func setLoupeZoom(_ zoom: LoupeZoom) {
        guard zoom != loupeZoom else { return }
        loupeZoom = zoom
    }

    func setGroupKey(_ key: GroupKey) {
        guard key != groupKey else { return }
        groupKey = key
        defaults?.set(key.rawValue, forKey: Self.groupKeyKey)
        groups?.regroup()
    }

    func setLooseness(_ value: Int) {
        let value = MomentSetting(looseness: value).looseness
        guard value != looseness else { return }
        looseness = value
        defaults?.set(value, forKey: Self.loosenessKey)
        groups?.regroup()
    }

    /// Keeps `source`'s view as it's left: the grid as it is, its stacks open as they are, and these photos selected.
    func remember(_ source: String, selection: [URL], active: URL?) {
        let view = SourceView(
            source: source, size: thumbnailSize, style: cellStyle, top: topPhoto?.path,
            selected: selection.prefix(Self.keptSelection).map(\.path), active: active?.path, group: groupKey,
            looseness: looseness, stacks: stacks?.openness ?? restoredStacks,
        )
        restoredStacks = nil
        views.removeAll { $0.source == source }
        views.append(view)
        if views.count > Self.keptSources {
            views.removeFirst(views.count - Self.keptSources)
        }
        topPhoto = nil
        save()
    }

    /// The photos `source`'s view was left with: its active, top and selected photos, and its open stacks' tops.
    func keptPhotos(of source: String) -> [URL] {
        guard let view = views.last(where: { $0.source == source }) else { return [] }
        let paths = [view.active, view.top].compactMap(\.self) + view.selected + (view.stacks?.others.map(\.path) ?? [])
        return paths.map { URL(fileURLWithPath: $0, isDirectory: false) }
    }

    /// `source`'s view as it was left, its size, cell style, grouping and open stacks shown again, and the grid
    /// going back to its top photo; nil for a source not seen lately, which is grouped as it starts
    /// (`startingGroupKey(of:)`).
    func restore(_ source: String) -> SourceView? {
        guard let view = views.last(where: { $0.source == source }) else {
            setGroupKey(Self.startingGroupKey(of: source))
            return nil
        }
        setThumbnailSize(view.size)
        setCellStyle(view.style)
        setGroupKey(view.group ?? .ungrouped)
        setLooseness(view.looseness ?? 0)
        restoredTop = view.top.map { URL(fileURLWithPath: $0) }
        if let openness = view.stacks {
            if let stacks {
                stacks.restore(openness)
            } else {
                restoredStacks = openness
            }
        }
        return view
    }

    /// How a source is grouped the first time it's shown, or once its view is forgotten (DEC-69): Previous Import, a
    /// shoot just come in, by moment; every other source ungrouped until a grouping is chosen for it.
    static func startingGroupKey(of source: String) -> GroupKey {
        source == LibrarySource.previousImport.key ? .moment : .ungrouped
    }

    private func save() {
        guard let defaults, let data = try? JSONEncoder().encode(views) else { return }
        defaults.set(data, forKey: Self.viewsKey)
    }
}
