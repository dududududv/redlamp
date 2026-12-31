import AppKit
import RedlampCanvas
import RedlampDesign
import RedlampDocument

/// A filmstrip photo's context menu (`docs/plans/2026-10-02-copy-paste-sync-design.md`), as in
/// Lightroom and Finder: on a selected photo, the Photo menu's copy, paste and sync items, in
/// Library renaming and moving, and in either module Move to Trash (LIB-46), acting on the selection as they do
/// there; on any other photo, copying from it, pasting onto it or moving it to the Trash alone, without opening it.
/// In Library, a photo kept in Apple Photos has Remove from Library… in place of renaming and moving, and Move to
/// Trash dimmed (LIB-62). Both modules offer rating, flag, labels and mark. Library adds Stacking;
/// the grid's menu has its own. A photo in Recently Trashed has Put Back's instead (`TrashMenu`).
@MainActor
enum FilmstripMenu {
    /// Ignore the outgoing frame while a new photo opens.
    static func canvasMenu(model: EditorModel) -> NSMenu? {
        guard model.module == .develop, !model.isModalDialogOpen, model.opening == nil,
              let address = model.activeAddress, model.info?.url == address.url,
              model.openVersion == address.version else { return nil }
        return menu(for: address, model: model, culling: true)
    }

    static func menu(for photo: URL, model: EditorModel, culling: Bool = false) -> NSMenu? {
        menu(for: PhotoAddress(url: photo), model: model, culling: culling)
    }

    /// `address` is the cell's photo, a file's own edit or one of its versions (LIB-48): culling, copying and pasting
    /// settings and Move to Trash reach it, and what acts on files reaches its file.
    static func menu(for address: PhotoAddress, model: EditorModel, culling: Bool = false) -> NSMenu? {
        let photo = address.url
        if let trashed = TrashMenu.menu(for: photo, model: model) {
            return trashed
        }
        let menu = NSMenu()
        menu.autoenablesItems = false
        if culling {
            if model.module == .develop, !model.isModalDialogOpen {
                addDevelopItems(for: address, model: model, to: menu)
            }
            add(LibraryGridMenu.culling(for: address, model: model), to: menu)
            if model.module == .library, !model.isModalDialogOpen {
                add([LibraryGridMenu.stacking(for: photo, model: model)], to: menu)
            }
        }
        if address == model.activeAddress || model.library.photoID(of: address)
            .map(model.photoSelection.contains) == true {
            let kept = model.canRemoveKeptInApplePhotos(photo)
            let groups: [[ShortcutAction]] = [
                [.copySettings, .copySettingsAgain, .pasteSettings, .pastePrevious],
                [.syncSettings, .syncSettingsAgain, .undoSync, .toggleAutoSync],
                kept ? [.copyToFolder, .downloadOriginals]
                    : [.renamePhotos, .moveToFolder, .copyToFolder, .downloadOriginals, .moveToTrash],
            ]
            for group in groups {
                let actions = group.filter { action in
                    model.canPerform(action) && (action != .toggleAutoSync || model.isMultiSelecting)
                }
                let keptItems = kept && group == groups.last ? keptInPhotos(photo, model: model) : []
                add(actions.map { item(for: $0, model: model) } + keptItems, to: menu)
            }
        } else if !model.isModalDialogOpen {
            var items = [
                NSMenuItem(title: ShortcutAction.copySettings.title) {
                    Task { await model.chooseSettingsToCopy(from: address) }
                },
                NSMenuItem(title: ShortcutAction.copySettingsAgain.title) {
                    Task { await model.copySettings(from: address) }
                },
            ]
            if model.allowsBatchEdits, model.hasClipboard {
                items.append(NSMenuItem(title: ShortcutAction.pasteSettings.title) {
                    model.pasteSettings(onto: address)
                })
            }
            add(items, to: menu)
            if model.canPerform(.undoSync) {
                add([NSMenuItem(title: ShortcutAction.undoSync.title) { model.perform(.undoSync) }], to: menu)
            }
            if model.canRemoveKeptInApplePhotos(photo) {
                add(keptInPhotos(photo, model: model), to: menu)
            } else if model.canMoveToTrash {
                add([trash(address, model: model)], to: menu)
            }
        }
        return menu.items.isEmpty ? nil : menu
    }

    private static func addDevelopItems(for address: PhotoAddress, model: EditorModel, to menu: NSMenu) {
        add([
            LibraryGridMenu.openInLoupe(address, model: model),
            LibraryGridMenu.reveal(address.url, model: model),
        ], to: menu)
        // These commands operate on the loaded edit. Even a selected neighbour
        // may be a different version of the same file.
        guard address == model.activeAddress, model.opening == nil,
              model.info?.url == address.url, model.openVersion == address.version else { return }

        func actions(_ choices: [ShortcutAction]) -> [NSMenuItem] {
            choices.filter { model.canPerform($0) }.map { item(for: $0, model: model) }
        }
        let view = NSMenu(title: String(localized: "View"))
        view.autoenablesItems = false
        let scales: [(String, CanvasController.Zoom)] = [
            (String(localized: "Fit"), .fit), (String(localized: "Fill"), .fill),
            ("1:1", .oneToOne), ("2:1", .twoToOne),
        ]
        for (title, zoom) in scales {
            view.addItem(NSMenuItem(title: title, state: model.canvas.zoom == zoom ? .on : .off) {
                model.canvas.zoom = zoom
            })
        }
        add(actions([.beforeAfter, .clipping, .infoOverlay]), to: view)
        let edit = NSMenu(title: String(localized: "Edit"))
        edit.autoenablesItems = false
        add(actions([.autoTone, .autoWhiteBalance, .toggleBlackAndWhite]), to: edit)
        add(actions([.rotateLeft, .rotateRight]), to: edit)
        add(actions([.newSnapshot, .newPreset, .resetAll]), to: edit)
        let groups = [view, edit].filter { !$0.items.isEmpty }.map { group in
            let parent = NSMenuItem(title: group.title, action: nil, keyEquivalent: "")
            parent.submenu = group
            return parent
        }
        add(groups + actions([.createVersion, .export]), to: menu)
    }

    /// An action as the Photo menu has it, with its keys: here they do the same.
    private static func item(for action: ShortcutAction, model: EditorModel) -> NSMenuItem {
        let state: NSControl.StateValue = switch action {
        case .toggleAutoSync: model.settingsSync.isAutoSyncing ? .on : .off
        case .beforeAfter: model.showBefore ? .on : .off
        case .clipping: model.showClipping ? .on : .off
        case .toggleBlackAndWhite: model.treatment == .blackAndWhite ? .on : .off
        default: .off
        }
        let item = NSMenuItem(title: action.title, state: state) { model.perform(action) }
        if let (key, modifiers) = action.combos.first?.menuKeyEquivalent {
            item.keyEquivalent = key
            item.keyEquivalentModifierMask = modifiers
        }
        return item
    }

    /// For a photo kept in Apple Photos (LIB-62), or the selection it's in: Remove from Library…, and Move to Trash
    /// dimmed, which doesn't take it.
    private static func keptInPhotos(_ photo: URL, model: EditorModel) -> [NSMenuItem] {
        let remove = NSMenuItem(title: String(localized: "Remove from Library…")) {
            model.removeKeptInApplePhotos(photo)
        }
        remove.setAccessibilityIdentifier("library.menu.removeKeptInPhotos")
        let trash = NSMenuItem(title: ShortcutAction.moveToTrash.title, action: nil, keyEquivalent: "")
        if let (key, modifiers) = ShortcutAction.moveToTrash.combos.first?.menuKeyEquivalent {
            trash.keyEquivalent = key
            trash.keyEquivalentModifierMask = modifiers
        }
        trash.isEnabled = false
        return [remove, trash]
    }

    /// Move to Trash for `photo` alone, which isn't selected: a version alone leaves its file and other versions.
    private static func trash(_ photo: PhotoAddress, model: EditorModel) -> NSMenuItem {
        let item = NSMenuItem(title: ShortcutAction.moveToTrash.title) {
            model.moveToTrash(photo)
            model.activity.record(.action, ShortcutAction.moveToTrash.title)
        }
        if let (key, modifiers) = ShortcutAction.moveToTrash.combos.first?.menuKeyEquivalent {
            item.keyEquivalent = key
            item.keyEquivalentModifierMask = modifiers
        }
        return item
    }

    private static func add(_ items: [NSMenuItem], to menu: NSMenu) {
        guard !items.isEmpty else { return }
        if !menu.items.isEmpty {
            menu.addItem(.separator())
        }
        items.forEach(menu.addItem)
    }
}
