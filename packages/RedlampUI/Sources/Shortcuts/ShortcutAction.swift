import SwiftUI

/// A key plus modifiers, as typed. `key` is the unshifted character or a named key.
public struct KeyCombo: Hashable, Sendable {
    public enum Key: Hashable, Sendable {
        case character(Character)
        case tab, escape, delete, space, left, right, up, down
        /// fn ← and fn → on a laptop's keyboard.
        case home, end
        case function(Int)
    }

    public var key: Key
    public var shift: Bool
    public var option: Bool
    public var command: Bool
    /// Only a preset's or a person's keys have it (Photo Mechanic rates with ⌃1 to ⌃5).
    public var control: Bool

    public init(_ key: Key, shift: Bool = false, option: Bool = false, command: Bool = false, control: Bool = false) {
        self.key = key
        self.shift = shift
        self.option = option
        self.command = command
        self.control = control
    }

    public static func char(
        _ character: Character,
        shift: Bool = false,
        option: Bool = false,
        command: Bool = false,
        control: Bool = false,
    ) -> KeyCombo {
        KeyCombo(.character(character), shift: shift, option: option, command: command, control: control)
    }

    /// `⇧⌘C`, `Tab`, `F6`, `←`.
    public var display: String {
        keys.joined()
    }

    /// One entry per key, modifiers first: `["⇧", "⌘", "C"]`, as keycaps draw them.
    public var keys: [String] {
        var keys: [String] = []
        if control {
            keys.append("⌃")
        }
        if option {
            keys.append("⌥")
        }
        if shift {
            keys.append("⇧")
        }
        if command {
            keys.append("⌘")
        }
        switch key {
        case let .character(character): keys.append(character == " " ? "Space" : String(character).uppercased())
        case .tab: keys.append("Tab")
        case .escape: keys.append("Esc")
        case .delete: keys.append("⌫")
        case .space: keys.append("Space")
        case .left: keys.append("←")
        case .right: keys.append("→")
        case .up: keys.append("↑")
        case .down: keys.append("↓")
        case .home: keys.append("Home")
        case .end: keys.append("End")
        case let .function(number): keys.append("F\(number)")
        }
        return keys
    }

    /// The SwiftUI shortcut for menu items (only combos with ⌘ go through menus).
    public var keyboardShortcut: KeyboardShortcut? {
        guard command else { return nil }
        var modifiers: EventModifiers = [.command]
        if shift {
            modifiers.insert(.shift)
        }
        if option {
            modifiers.insert(.option)
        }
        if control {
            modifiers.insert(.control)
        }
        switch key {
        case let .character(character): return KeyboardShortcut(KeyEquivalent(character), modifiers: modifiers)
        case .left: return KeyboardShortcut(.leftArrow, modifiers: modifiers)
        case .right: return KeyboardShortcut(.rightArrow, modifiers: modifiers)
        case .up: return KeyboardShortcut(.upArrow, modifiers: modifiers)
        case .down: return KeyboardShortcut(.downArrow, modifiers: modifiers)
        case .home: return KeyboardShortcut(.home, modifiers: modifiers)
        case .end: return KeyboardShortcut(.end, modifiers: modifiers)
        // A menu item matches the Delete key's U+007F, not SwiftUI's `.delete`, U+0008.
        case .delete: return KeyboardShortcut(KeyEquivalent("\u{7F}"), modifiers: modifiers)
        default: return nil
        }
    }
}

public enum ShortcutCategory: String, CaseIterable, Sendable {
    case modules = "Modules"
    case library = "Library"
    case view = "View"
    case panels = "Panels"
    case navigation = "Navigation"
    case develop = "Develop"
    case tools = "Tools"
    case masking = "Masking"
    case rating = "Rating & Flags"
    case file = "File & Edit"
}

/// Every shortcut of the Library and Develop modules, modelled on Lightroom Classic.
///
/// Single source of truth: the key monitor, the menus and the Keyboard Shortcuts sheet all
/// read this. Shortcuts for tools that are not built yet are listed with their phase, so the
/// full map is visible from day one.
public enum ShortcutAction: String, CaseIterable, Sendable, Identifiable {
    /// Modules
    case libraryModule, developModule, previousModule, gridView, loupeView, compareView, surveyView

    /// Library
    case swapCompared, makeSelect
    case cycleGridStyle, largerThumbnails, smallerThumbnails, showInFinder, showPhotosInSubfolders
    case moveToTrash, showRecentlyTrashed, putBack, putBackBatch
    case showAllPhotographs, showPreviousImport, showMarked, showRejected
    case newCollection, newSmartCollection, newCollectionSet, addToCollection, addToTargetCollection
    case removeFromCollection
    case toggleFilterBar, toggleFilters, lockFilters
    case sortByFolder, sortByCaptureTime, sortByName, sortByRating, sortByEditTime, sortByModified, sortByFileSize
    case reverseSort
    case groupByNone, groupByMoment, groupByDay, groupByFolder, groupByCamera, groupByLens, groupByOrientation
    case groupByMomentCamera, tighterMoments, looserMoments, toggleGroup, openAllGroups, closeAllGroups
    case unpickedMoments
    case toggleStack, stackPhotos, unstackPhotos, moveToStackTop, openAllStacks, closeAllStacks
    case removeFromStack, splitStack, moveUpInStack, moveDownInStack
    case keywordSet1, keywordSet2, keywordSet3, keywordSet4, keywordSet5, keywordSet6, keywordSet7, keywordSet8
    case keywordSet9
    case importKeywords, exportKeywords, editCaptureTime
    case renamePhotos, moveToFolder, copyToFolder, downloadOriginals, keywordPainter, moveEditsAndMetadata
    case acceptHealthProposals, keepAnyway, listAgain, locateMissingPhoto, removeMissingPhotos

    // View
    case beforeAfter, nextCompareLayout, previousCompareLayout
    case toggleZoom, zoomIn, zoomOut
    case clipping, rawClipping, colorAssessment, softProof, labReadout, infoOverlay, lightsOut, fullScreenPreview,
         toggleToolbar
    case cycleDevelopBackground, cycleDevelopBackgroundBack

    // Panels
    case toggleSidePanels, toggleAllPanels, toggleFilmstrip, toggleLeftPanel, toggleRightPanel
    case panelBasic, panelToneCurve, panelColorMixer, panelColorGrading, panelDetail
    case panelLens, panelTransform, panelEffects, panelCalibration

    /// Navigation
    case previousPhoto, nextPhoto, firstPhoto, lastPhoto, selectAllPhotos, deselectOtherPhotos, previousGroup, nextGroup

    // Develop
    case undo, redo, copySettings, copySettingsAgain, pasteSettings, pastePrevious, resetAll
    case syncSettings, syncSettingsAgain, retryFailedSync, undoSync, toggleAutoSync
    case autoTone, autoWhiteBalance, toggleBlackAndWhite, whiteBalanceSelector, calibrateFromTarget
    case newSnapshot, newPreset, createVersion
    case previousSetting, nextSetting, increaseSetting, decreaseSetting, findAdjustment

    // Tools
    case editTool, cropTool, healTool, maskingTool, cropAspectLock, rotateLeft, rotateRight
    case brushMask, linearMask, radialMask, colorRangeMask, luminanceRangeMask, depthRangeMask

    /// Masking
    case maskOverlay, maskOverlayColor, maskPins, deleteMask, cancel

    // Rating & flags
    case rating0, rating1, rating2, rating3, rating4, rating5
    case decreaseRating, increaseRating
    case flagPick, flagReject, unflag
    case labelRed, labelYellow, labelGreen, labelBlue, labelPurple, clearLabel
    case toggleMark, autoAdvance

    /// File & Edit
    case openFolder, importPhotos, export, exportWithPrevious, mergeFocusStack, editFocusStack, showShortcuts
    case importFromLightroom, importFromApplePhotos, convertLightroomEdits
    case filmLooks
    case commandPalette, sendFeedback
    case testCamera

    public var id: String {
        rawValue
    }

    public var category: ShortcutCategory {
        switch self {
        case .libraryModule, .developModule, .previousModule, .gridView, .loupeView, .compareView, .surveyView:
            .modules
        case .swapCompared, .makeSelect,
             .cycleGridStyle, .largerThumbnails, .smallerThumbnails, .showInFinder, .showPhotosInSubfolders,
             .moveToTrash, .showRecentlyTrashed, .putBack, .putBackBatch,
             .showAllPhotographs, .showPreviousImport, .showMarked, .showRejected,
             .newCollection, .newSmartCollection, .newCollectionSet, .addToCollection, .addToTargetCollection,
             .removeFromCollection,
             .toggleFilterBar, .toggleFilters, .lockFilters, .sortByFolder, .sortByCaptureTime, .sortByName,
             .sortByRating, .sortByEditTime, .sortByModified, .sortByFileSize, .reverseSort,
             .groupByNone, .groupByMoment, .groupByDay, .groupByFolder, .groupByCamera, .groupByLens,
             .groupByOrientation, .groupByMomentCamera, .tighterMoments, .looserMoments, .toggleGroup,
             .openAllGroups, .closeAllGroups, .unpickedMoments,
             .toggleStack, .stackPhotos, .unstackPhotos, .moveToStackTop, .openAllStacks, .closeAllStacks,
             .removeFromStack, .splitStack, .moveUpInStack, .moveDownInStack,
             .keywordSet1, .keywordSet2, .keywordSet3, .keywordSet4, .keywordSet5, .keywordSet6, .keywordSet7,
             .keywordSet8, .keywordSet9, .importKeywords, .exportKeywords, .editCaptureTime, .renamePhotos,
             .moveToFolder, .copyToFolder, .downloadOriginals, .keywordPainter, .moveEditsAndMetadata,
             .acceptHealthProposals, .keepAnyway, .listAgain, .locateMissingPhoto, .removeMissingPhotos,
             .convertLightroomEdits:
            .library
        case .beforeAfter, .nextCompareLayout, .previousCompareLayout,
             .toggleZoom, .zoomIn, .zoomOut, .clipping, .rawClipping, .colorAssessment, .softProof, .labReadout,
             .infoOverlay,
             .lightsOut, .fullScreenPreview, .toggleToolbar, .cycleDevelopBackground,
             .cycleDevelopBackgroundBack:
            .view
        case .toggleSidePanels, .toggleAllPanels, .toggleFilmstrip, .toggleLeftPanel, .toggleRightPanel,
             .panelBasic, .panelToneCurve, .panelColorMixer, .panelColorGrading, .panelDetail,
             .panelLens, .panelTransform, .panelEffects, .panelCalibration:
            .panels
        case .previousPhoto, .nextPhoto, .firstPhoto, .lastPhoto, .selectAllPhotos, .deselectOtherPhotos,
             .previousGroup, .nextGroup:
            .navigation
        case .undo, .redo, .copySettings, .copySettingsAgain, .pasteSettings, .pastePrevious, .resetAll, .autoTone,
             .syncSettings, .syncSettingsAgain, .retryFailedSync, .undoSync, .toggleAutoSync,
             .autoWhiteBalance, .toggleBlackAndWhite, .whiteBalanceSelector, .calibrateFromTarget, .newSnapshot,
             .newPreset, .createVersion, .previousSetting, .nextSetting, .increaseSetting, .decreaseSetting,
             .findAdjustment:
            .develop
        case .editTool, .cropTool, .healTool, .maskingTool, .cropAspectLock, .rotateLeft, .rotateRight, .brushMask,
             .linearMask,
             .radialMask, .colorRangeMask, .luminanceRangeMask, .depthRangeMask:
            .tools
        case .maskOverlay, .maskOverlayColor, .maskPins, .deleteMask, .cancel:
            .masking
        case .rating0, .rating1, .rating2, .rating3, .rating4, .rating5, .decreaseRating, .increaseRating,
             .flagPick, .flagReject, .unflag, .labelRed, .labelYellow, .labelGreen, .labelBlue, .labelPurple,
             .clearLabel, .toggleMark, .autoAdvance:
            .rating
        case .openFolder, .importPhotos, .export, .exportWithPrevious, .mergeFocusStack, .editFocusStack,
             .showShortcuts, .filmLooks, .commandPalette, .sendFeedback:
            .file
        case .importFromLightroom, .importFromApplePhotos:
            .file
        case .testCamera:
            .file
        }
    }

    public var title: String {
        switch self {
        case .libraryModule: String(localized: "Library")
        case .developModule: String(localized: "Develop")
        case .previousModule: String(localized: "Previous Module")
        case .gridView: String(localized: "Grid")
        case .loupeView: String(localized: "Loupe")
        case .compareView: String(localized: "Compare")
        case .surveyView: String(localized: "Survey")
        case .swapCompared: String(localized: "Swap Select and Candidate")
        case .makeSelect: String(localized: "Make Select")
        case .cycleGridStyle: String(localized: "Cycle Grid View Style")
        case .largerThumbnails: String(localized: "Increase Thumbnail Size")
        case .smallerThumbnails: String(localized: "Decrease Thumbnail Size")
        case .showInFinder: String(localized: "Show in Finder")
        case .showPhotosInSubfolders: String(localized: "Show Photos in Subfolders")
        case .moveToTrash: String(localized: "Move to Trash")
        case .showRecentlyTrashed: String(localized: "Show Recently Trashed")
        case .putBack: String(localized: "Put Back")
        case .putBackBatch: String(localized: "Put Back Whole Batch")
        case .showAllPhotographs: String(localized: "Show All Photographs")
        case .showPreviousImport: String(localized: "Show Previous Import")
        case .showMarked: String(localized: "Show Marked")
        case .showRejected: String(localized: "Show Rejected")
        case .newCollection: String(localized: "New Collection…")
        case .newSmartCollection: String(localized: "New Smart Collection…")
        case .newCollectionSet: String(localized: "New Collection Set…")
        case .addToCollection: String(localized: "Add to Collection…")
        case .addToTargetCollection: String(localized: "Add to Target Collection")
        case .removeFromCollection: String(localized: "Remove from Collection")
        case .toggleFilterBar: String(localized: "Show / Hide Filter Bar")
        case .toggleFilters: String(localized: "Enable Filters")
        case .lockFilters: String(localized: "Lock Filters")
        case .sortByFolder: String(localized: "Sort by Folder Order")
        case .sortByCaptureTime: String(localized: "Sort by Capture Time")
        case .sortByName: String(localized: "Sort by File Name")
        case .sortByRating: String(localized: "Sort by Rating")
        case .sortByEditTime: String(localized: "Sort by Edit Time")
        case .sortByModified: String(localized: "Sort by Modified Date")
        case .sortByFileSize: String(localized: "Sort by File Size")
        case .reverseSort: String(localized: "Reverse Sort Order")
        case .groupByNone: String(localized: "No Grouping")
        case .groupByMoment: String(localized: "Group by Moment")
        case .groupByDay: String(localized: "Group by Day")
        case .groupByFolder: String(localized: "Group by Folder")
        case .groupByCamera: String(localized: "Group by Camera")
        case .groupByLens: String(localized: "Group by Lens")
        case .groupByOrientation: String(localized: "Group by Orientation")
        case .groupByMomentCamera: String(localized: "Group by Moment, then Camera")
        case .tighterMoments: String(localized: "Tighter Moments")
        case .looserMoments: String(localized: "Looser Moments")
        case .toggleGroup: String(localized: "Open / Close Group")
        case .openAllGroups: String(localized: "Open All Groups")
        case .closeAllGroups: String(localized: "Close All Groups")
        case .unpickedMoments: String(localized: "Only Moments without a Pick")
        case .toggleStack: String(localized: "Open / Close Stack")
        case .stackPhotos: String(localized: "Group into Stack")
        case .unstackPhotos: String(localized: "Unstack")
        case .moveToStackTop: String(localized: "Move to Top of Stack")
        case .openAllStacks: String(localized: "Open All Stacks")
        case .closeAllStacks: String(localized: "Close All Stacks")
        case .removeFromStack: String(localized: "Remove from Stack")
        case .splitStack: String(localized: "Split Stack")
        case .moveUpInStack: String(localized: "Move Up in Stack")
        case .moveDownInStack: String(localized: "Move Down in Stack")
        case .keywordSet1, .keywordSet2, .keywordSet3, .keywordSet4, .keywordSet5, .keywordSet6, .keywordSet7,
             .keywordSet8, .keywordSet9:
            String(localized: "Keyword Set: Keyword \(String(describing: keywordSetNumber ?? 0))")
        case .importKeywords: String(localized: "Import Keywords…")
        case .exportKeywords: String(localized: "Export Keywords…")
        case .editCaptureTime: String(localized: "Edit Capture Time…")
        case .renamePhotos: String(localized: "Rename Photos…")
        case .moveToFolder: String(localized: "Move to Folder…")
        case .copyToFolder: String(localized: "Copy to Folder…")
        case .downloadOriginals: String(localized: "Download Originals")
        case .keywordPainter: String(localized: "Keyword Painter")
        case .moveEditsAndMetadata: String(localized: "Move Edits and Metadata…")
        case .acceptHealthProposals: String(localized: "Accept Health Proposals…")
        case .keepAnyway: String(localized: "Keep Anyway")
        case .listAgain: String(localized: "List Again in Library Health")
        case .locateMissingPhoto: String(localized: "Locate…")
        case .removeMissingPhotos: String(localized: "Remove from Library")
        case .beforeAfter: String(localized: "Before / After")
        case .nextCompareLayout: String(localized: "Next Before / After Layout")
        case .previousCompareLayout: String(localized: "Previous Before / After Layout")
        case .toggleZoom: String(localized: "Toggle Zoom (Fit ↔ 100%)")
        case .zoomIn: String(localized: "Zoom In")
        case .zoomOut: String(localized: "Zoom Out")
        case .clipping: String(localized: "Show Clipping")
        case .rawClipping: String(localized: "Show Sensor Clipping")
        case .softProof: String(localized: "Soft Proof…")
        case .colorAssessment: String(localized: "Color Assessment View")
        case .labReadout: String(localized: "Show L*a*b* Values")
        case .infoOverlay: String(localized: "Cycle Info Overlay")
        case .lightsOut: String(localized: "Cycle Lights Out")
        case .cycleDevelopBackground: String(localized: "Next Background Color")
        case .cycleDevelopBackgroundBack: String(localized: "Previous Background Color")
        case .fullScreenPreview: String(localized: "Full Screen Preview")
        case .toggleToolbar: String(localized: "Show / Hide Toolbar")
        case .toggleSidePanels: String(localized: "Hide Side Panels")
        case .toggleAllPanels: String(localized: "Hide All Panels")
        case .toggleFilmstrip: String(localized: "Show / Hide Filmstrip")
        case .toggleLeftPanel: String(localized: "Show / Hide Left Panel")
        case .toggleRightPanel: String(localized: "Show / Hide Right Panel")
        case .panelBasic: String(localized: "Basic Panel")
        case .panelToneCurve: String(localized: "Tone Curve Panel")
        case .panelColorMixer: String(localized: "Color Mixer Panel")
        case .panelColorGrading: String(localized: "Color Grading Panel")
        case .panelDetail: String(localized: "Detail Panel")
        case .panelLens: String(localized: "Lens Corrections Panel")
        case .panelTransform: String(localized: "Transform Panel")
        case .panelEffects: String(localized: "Effects Panel")
        case .panelCalibration: String(localized: "Calibration Panel")
        case .previousPhoto: String(localized: "Previous Photo")
        case .nextPhoto: String(localized: "Next Photo")
        case .firstPhoto: String(localized: "First Photo")
        case .lastPhoto: String(localized: "Last Photo")
        case .previousGroup: String(localized: "Previous Group")
        case .nextGroup: String(localized: "Next Group")
        case .undo: String(localized: "Undo")
        case .redo: String(localized: "Redo")
        case .copySettings: String(localized: "Copy Settings…")
        case .copySettingsAgain: String(localized: "Copy Settings with Last Choice")
        case .syncSettings: String(localized: "Sync Settings…")
        case .syncSettingsAgain: String(localized: "Sync Settings with Last Choice")
        case .retryFailedSync: String(localized: "Retry Failed Sync Items")
        case .undoSync: String(localized: "Undo Sync Settings")
        case .toggleAutoSync: String(localized: "Auto Sync")
        case .selectAllPhotos: String(localized: "Select All Photos")
        case .deselectOtherPhotos: String(localized: "Deselect Other Photos")
        case .pasteSettings: String(localized: "Paste Settings")
        case .pastePrevious: String(localized: "Paste Settings from Previous")
        case .resetAll: String(localized: "Reset All Settings")
        case .autoTone: String(localized: "Auto Settings")
        case .autoWhiteBalance: String(localized: "Auto White Balance")
        case .toggleBlackAndWhite: String(localized: "Convert to Black & White")
        case .whiteBalanceSelector: String(localized: "White Balance Selector")
        case .calibrateFromTarget: String(localized: "Calibrate from Target")
        case .newSnapshot: String(localized: "New Snapshot")
        case .newPreset: String(localized: "New Recipe…")
        case .createVersion: String(localized: "Create Version")
        case .previousSetting: String(localized: "Select Previous Setting")
        case .nextSetting: String(localized: "Select Next Setting")
        case .increaseSetting: String(localized: "Increase Setting (⇧ larger)")
        case .decreaseSetting: String(localized: "Decrease Setting (⇧ larger)")
        case .editTool: String(localized: "Edit Tool")
        case .cropTool: String(localized: "Crop & Straighten")
        case .healTool: String(localized: "Healing")
        case .maskingTool: String(localized: "Masking")
        case .cropAspectLock: String(localized: "Lock Crop Aspect")
        case .rotateLeft: String(localized: "Rotate Left")
        case .rotateRight: String(localized: "Rotate Right")
        case .brushMask: String(localized: "Brush Mask")
        case .linearMask: String(localized: "Linear Gradient Mask")
        case .radialMask: String(localized: "Radial Gradient Mask")
        case .colorRangeMask: String(localized: "Color Range Mask")
        case .luminanceRangeMask: String(localized: "Luminance Range Mask")
        case .depthRangeMask: String(localized: "Depth Range Mask")
        case .maskOverlay: String(localized: "Show / Hide Mask Overlay")
        case .maskOverlayColor: String(localized: "Cycle Mask Overlay Color")
        case .maskPins: String(localized: "Show / Hide Pins or Spots")
        case .deleteMask: String(localized: "Delete Selected Mask or Spot")
        case .cancel: String(localized: "Cancel / Leave Tool")
        case .rating0: String(localized: "Clear Rating")
        case .rating1: String(localized: "1 Star")
        case .rating2: String(localized: "2 Stars")
        case .rating3: String(localized: "3 Stars")
        case .rating4: String(localized: "4 Stars")
        case .rating5: String(localized: "5 Stars")
        case .decreaseRating: String(localized: "Decrease Rating")
        case .increaseRating: String(localized: "Increase Rating")
        case .flagPick: String(localized: "Flag as Pick")
        case .flagReject: String(localized: "Flag as Rejected")
        case .unflag: String(localized: "Unflag")
        case .labelRed: String(localized: "Red Label")
        case .labelYellow: String(localized: "Yellow Label")
        case .labelGreen: String(localized: "Green Label")
        case .labelBlue: String(localized: "Blue Label")
        case .labelPurple: String(localized: "Purple Label")
        case .clearLabel: String(localized: "No Label")
        case .toggleMark: String(localized: "Mark / Unmark")
        case .autoAdvance: String(localized: "Auto Advance")
        case .openFolder: String(localized: "Open Folder…")
        case .importPhotos: String(localized: "Import Photos…")
        case .importFromLightroom: String(localized: "Import from Lightroom Classic…")
        case .importFromApplePhotos: String(localized: "Add Albums from Apple Photos…")
        case .convertLightroomEdits: String(localized: "Convert Lightroom Edits…")
        case .export: String(localized: "Export…")
        case .exportWithPrevious: String(localized: "Export with Previous")
        case .mergeFocusStack: String(localized: "Merge to Focus Stack…")
        case .editFocusStack: String(localized: "Edit Focus Stack…")
        case .showShortcuts: String(localized: "Keyboard Shortcuts")
        case .filmLooks: String(localized: "Open Film Looks")
        case .findAdjustment: String(localized: "Find Adjustment…")
        case .commandPalette: String(localized: "Command Palette…")
        case .testCamera: String(localized: "Test Your Camera…")
        case .sendFeedback: String(localized: "Report a Bug or Send Feedback…")
        }
    }

    /// The keys as customised (`ShortcutKeymap`), the first shown as the action's key.
    public var combos: [KeyCombo] {
        ShortcutKeymap.current.combos(for: self)
    }

    /// The keys Redlamp comes with, the first shown as primary: Lightroom Classic's.
    public var defaultCombos: [KeyCombo] {
        switch self {
        case .libraryModule: [.char("1", option: true, command: true)]
        case .developModule: [.char("2", option: true, command: true)]
        case .previousModule: [KeyCombo(.up, option: true, command: true)]
        case .gridView: [.char("g")]
        case .loupeView: [.char("e")]
        case .compareView: [.char("c")]
        case .surveyView: [.char("n")]
        // Compare's, as Lightroom Classic's ↓ and ↑ there (`isLibraryOnly`).
        case .swapCompared: [KeyCombo(.down)]
        case .makeSelect: [KeyCombo(.up)]
        // The Library's own meanings of Develop's J, = and - (`isLibraryOnly`).
        case .cycleGridStyle: [.char("j")]
        case .largerThumbnails: [.char("=")]
        case .smallerThumbnails: [.char("-")]
        case .showInFinder: [.char("r", command: true)]
        // In Library, where Develop's Before / After key shows the filter bar, as in Lightroom Classic.
        case .toggleFilterBar: [.char("\\")]
        case .toggleFilters: [.char("l", command: true)]
        case .showPhotosInSubfolders, .showRecentlyTrashed, .putBackBatch, .lockFilters, .sortByFolder,
             .sortByCaptureTime, .sortByName, .sortByRating, .sortByEditTime, .sortByModified, .sortByFileSize,
             .reverseSort, .showAllPhotographs, .showPreviousImport, .showRejected: []
        // Lightroom Classic's Show Quick Collection.
        case .showMarked: [.char("b", command: true)]
        // Lightroom Classic's, in Library, where Develop's New Snapshot and Delete Mask don't reach.
        case .newCollection: [.char("n", command: true)]
        case .removeFromCollection: [KeyCombo(.delete)]
        case .newSmartCollection, .newCollectionSet, .addToCollection, .addToTargetCollection: []
        // Lightroom Classic's keys for the active keyword set's nine keywords.
        case .keywordSet1: [.char("1", option: true)]
        case .keywordSet2: [.char("2", option: true)]
        case .keywordSet3: [.char("3", option: true)]
        case .keywordSet4: [.char("4", option: true)]
        case .keywordSet5: [.char("5", option: true)]
        case .keywordSet6: [.char("6", option: true)]
        case .keywordSet7: [.char("7", option: true)]
        case .keywordSet8: [.char("8", option: true)]
        case .keywordSet9: [.char("9", option: true)]
        case .importKeywords, .exportKeywords, .editCaptureTime: []
        // The Finder's Move to Trash and Lightroom Classic's Delete, each where the actions it gives them to don't take
        // them (`givesKeys`).
        case .moveToTrash: [KeyCombo(.delete, command: true), KeyCombo(.delete)]
        // Finder's Put Back, in the Trash.
        case .putBack: [KeyCombo(.delete, command: true)]
        // Lightroom Classic has no Group By; its menus, the grid's toolbar and headers, and the palette have them.
        case .groupByNone, .groupByMoment, .groupByDay, .groupByFolder, .groupByCamera, .groupByLens,
             .groupByOrientation, .groupByMomentCamera, .tighterMoments, .looserMoments, .toggleGroup, .openAllGroups,
             .closeAllGroups, .unpickedMoments: []
        // Lightroom Classic's Collapse / Expand Stack, Group into Stack, Unstack and Move to Top of Stack.
        case .toggleStack: [.char("s")]
        case .stackPhotos: [.char("g", command: true)]
        case .unstackPhotos: [.char("g", shift: true, command: true)]
        case .moveToStackTop: [.char("s", shift: true)]
        case .openAllStacks, .closeAllStacks, .removeFromStack, .splitStack: []
        // Lightroom Classic's Move Up and Move Down in Stack, in Library, where ⇧[ and ⇧] don't step the rating and
        // advance as they do in Develop (`isLibraryOnly`).
        case .moveUpInStack: [.char("[", shift: true)]
        case .moveDownInStack: [.char("]", shift: true)]
        case .renamePhotos: [KeyCombo(.function(2))]
        case .moveToFolder, .copyToFolder, .downloadOriginals, .moveEditsAndMetadata, .acceptHealthProposals,
             .keepAnyway, .listAgain, .locateMissingPhoto, .removeMissingPhotos: []
        // Lightroom Classic's Enable Painting.
        case .keywordPainter: [.char("k", option: true, command: true)]
        case .beforeAfter: [.char("\\")]
        case .nextCompareLayout: [.char("y")]
        case .previousCompareLayout: [.char("y", shift: true)]
        case .toggleZoom: [.char("z"), KeyCombo(.space)]
        case .zoomIn: [.char("=", command: true), .char("=", shift: true, command: true), .char("+", command: true)]
        case .zoomOut: [.char("-", command: true)]
        case .clipping: [.char("j")]
        case .rawClipping: [.char("j", option: true)]
        case .softProof: []
        case .colorAssessment: [.char("l", shift: true)]
        case .labReadout: []
        case .infoOverlay: [.char("i")]
        case .lightsOut: [.char("l")]
        case .cycleDevelopBackground: [.char("l", option: true)]
        case .cycleDevelopBackgroundBack: [.char("l", shift: true, option: true)]
        case .fullScreenPreview: [.char("f")]
        case .toggleToolbar: [.char("t"), KeyCombo(.function(5))]
        case .toggleSidePanels: [KeyCombo(.tab)]
        case .toggleAllPanels: [KeyCombo(.tab, shift: true)]
        case .toggleFilmstrip: [KeyCombo(.function(6))]
        case .toggleLeftPanel: [KeyCombo(.function(7))]
        // ⌥⌘→ as Lightroom Classic has it on the Mac, its menu item's.
        case .toggleRightPanel: [KeyCombo(.function(8)), KeyCombo(.right, option: true, command: true)]
        case .panelBasic: [.char("1", command: true)]
        case .panelToneCurve: [.char("2", command: true)]
        case .panelColorMixer: [.char("3", command: true)]
        case .panelColorGrading: [.char("4", command: true)]
        case .panelDetail: [.char("5", command: true)]
        case .panelLens: [.char("6", command: true)]
        case .panelTransform: [.char("7", command: true)]
        case .panelEffects: [.char("8", command: true)]
        case .panelCalibration: [.char("9", command: true)]
        case .previousPhoto: [KeyCombo(.left), KeyCombo(.left, command: true)]
        case .nextPhoto: [KeyCombo(.right), KeyCombo(.right, command: true)]
        // ⌘← and ⌘→ are already the previous and next photo's (#376).
        case .firstPhoto: [KeyCombo(.home)]
        case .lastPhoto: [KeyCombo(.end)]
        case .previousGroup: [KeyCombo(.left, option: true)]
        case .nextGroup: [KeyCombo(.right, option: true)]
        case .undo: [.char("z", command: true)]
        case .redo: [.char("z", shift: true, command: true)]
        case .copySettings: [.char("c", shift: true, command: true)]
        case .copySettingsAgain: [.char("c", shift: true, option: true, command: true)]
        case .syncSettings: [.char("s", shift: true, command: true)]
        case .syncSettingsAgain: [.char("s", shift: true, option: true, command: true)]
        case .retryFailedSync, .undoSync: []
        case .toggleAutoSync: [.char("a", shift: true, option: true, command: true)]
        // Lightroom's ⌘A and ⌘D with Option, which their menu items carry: the Edit menu's Select All carries ⌘A, and
        // keeps it for text fields. ⌘A is Select All Photos' as well wherever else the editor has the keys
        // (`Keymap.sharedWithText`, #543).
        case .selectAllPhotos: [.char("a", option: true, command: true), .char("a", command: true)]
        case .deselectOtherPhotos: [.char("d", option: true, command: true)]
        case .pasteSettings: [.char("v", shift: true, command: true)]
        case .pastePrevious: [.char("v", option: true, command: true)]
        case .resetAll: [.char("r", shift: true, command: true)]
        case .autoTone: [.char("u", command: true)]
        case .autoWhiteBalance: [.char("u", shift: true, command: true)]
        case .toggleBlackAndWhite: [.char("v")]
        case .whiteBalanceSelector: [.char("w")]
        case .calibrateFromTarget: []
        case .newSnapshot: [.char("n", command: true)]
        case .newPreset: [.char("n", shift: true, command: true)]
        case .createVersion: [.char("'", command: true)]
        case .previousSetting: [.char(",")]
        case .nextSetting: [.char(".")]
        case .increaseSetting: [.char("=")]
        case .decreaseSetting: [.char("-")]
        case .editTool: [.char("d")]
        case .cropTool: [.char("r")]
        case .healTool: [.char("q")]
        case .maskingTool: [.char("w", shift: true)]
        case .cropAspectLock: [.char("a")]
        case .rotateLeft: [.char("[", command: true)]
        case .rotateRight: [.char("]", command: true)]
        case .brushMask: [.char("k")]
        case .linearMask: [.char("m")]
        case .radialMask: [.char("m", shift: true)]
        case .colorRangeMask: [.char("j", shift: true)]
        case .luminanceRangeMask: [.char("q", shift: true)]
        case .depthRangeMask: [.char("z", shift: true)]
        case .maskOverlay: [.char("o")]
        case .maskOverlayColor: [.char("o", shift: true)]
        case .maskPins: [.char("h")]
        case .deleteMask: [KeyCombo(.delete)]
        case .cancel: [KeyCombo(.escape)]
        case .rating0: [.char("0")]
        case .rating1: [.char("1")]
        case .rating2: [.char("2")]
        case .rating3: [.char("3")]
        case .rating4: [.char("4")]
        case .rating5: [.char("5")]
        case .decreaseRating: [.char("[")]
        case .increaseRating: [.char("]")]
        case .flagPick: [.char("p")]
        case .flagReject: [.char("x")]
        case .unflag: [.char("u")]
        case .labelRed: [.char("6")]
        case .labelYellow: [.char("7")]
        case .labelGreen: [.char("8")]
        case .labelBlue: [.char("9")]
        case .labelPurple, .clearLabel, .autoAdvance: []
        case .toggleMark: [.char("b")]
        case .openFolder: [.char("o", command: true)]
        case .importPhotos: [.char("i", shift: true, command: true)]
        case .export: [.char("e", shift: true, command: true)]
        case .exportWithPrevious: [.char("e", shift: true, option: true, command: true)]
        case .mergeFocusStack, .editFocusStack, .sendFeedback: []
        case .importFromLightroom, .importFromApplePhotos: []
        case .convertLightroomEdits: []
        case .showShortcuts: [.char("/", command: true)]
        case .filmLooks: [.char("l", shift: true, command: true)]
        case .findAdjustment: [.char("f", command: true)]
        case .commandPalette: [.char("k", command: true)]
        case .testCamera: []
        }
    }

    /// The keyword ⌥1 to ⌥9 apply from the active keyword set (LIB-21); nil for every other action.
    public var keywordSetNumber: Int? {
        switch self {
        case .keywordSet1: 1
        case .keywordSet2: 2
        case .keywordSet3: 3
        case .keywordSet4: 4
        case .keywordSet5: 5
        case .keywordSet6: 6
        case .keywordSet7: 7
        case .keywordSet8: 8
        case .keywordSet9: 9
        default: nil
        }
    }

    /// For actions that also accept Shift as a modifier of their behaviour (rating keys
    /// advance to the next photo, setting nudges take larger steps).
    public var acceptsShift: Bool {
        switch self {
        case .rating0, .rating1, .rating2, .rating3, .rating4, .rating5, .decreaseRating, .increaseRating,
             .flagPick, .flagReject, .unflag, .labelRed, .labelYellow, .labelGreen, .labelBlue, .toggleMark,
             .increaseSetting, .decreaseSetting:
            true
        default:
            false
        }
    }

    /// Whether a held key runs the action once: each press of Move to Trash's is one batch, and the photo after it,
    /// active then, would go to the Trash with the key's next repeat.
    public var actsOncePerPress: Bool {
        self == .moveToTrash
    }

    /// Where the feature lands on the roadmap; `nil` once it works, as every action's does now.
    public var plannedPhase: String? {
        nil
    }

    public var isAvailable: Bool {
        plannedPhase == nil
    }

    /// Whether every key the action has is ⌘'s, which the menu bar handles; the key monitor handles the rest.
    public var isMenuShortcut: Bool {
        let combos = combos
        return !combos.isEmpty && combos.allSatisfy(\.command)
    }

    /// The Keyboard Shortcuts sheet's groups: every action with a key.
    @_spi(Harness) public static var byCategory: [(ShortcutCategory, [ShortcutAction])] {
        let keymap = ShortcutKeymap.current
        return ShortcutCategory.allCases.map { category in
            (category, allCases.filter { $0.category == category && !keymap.combos(for: $0).isEmpty })
        }
    }

    /// Resolves a key press in Develop. Exact matches win; actions that accept Shift also match
    /// with Shift held (and receive `shifted == true`).
    public static func resolve(_ combo: KeyCombo) -> (action: ShortcutAction, shifted: Bool)? {
        resolve(combo, in: .develop)
    }

    /// Resolves a key press in `module`, where J, = and - mean what they mean there; of actions that share a key
    /// (`givesKeys`), the one `claims` says takes it now.
    public static func resolve(
        _ combo: KeyCombo, in module: AppModule, claims: (ShortcutAction) -> Bool = { _ in true },
    ) -> (action: ShortcutAction, shifted: Bool)? {
        ShortcutKeymap.current.resolve(combo, in: module, claims: claims)
    }
}
