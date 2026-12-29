import Foundation
import RedlampDocument
import RedlampEngineAPI
import RedlampRecipes
import Synchronization

/// The photographer's Adobe camera profiles in the Base Look menu (TON-51, TON-52): those Camera
/// Raw installs, and files they choose, read where they are and never copied (DEC-85).
public extension EditorModel {
    /// The files and folders chosen with Choose Camera Profiles…, as bookmarks.
    static let chosenCameraProfilesKey = "app.redlamp.chosenCameraProfiles"

    /// The chosen files and folders where they are now; those that can't be found are left out.
    /// Each one's access starts once and lasts as long as the app runs, since the engine reads
    /// them whenever a photo from their camera renders.
    static func chosenCameraProfiles(in defaults: UserDefaults?) -> [URL] {
        (defaults?.array(forKey: chosenCameraProfilesKey) as? [Data] ?? []).compactMap { bookmark in
            guard let url = FolderAccess.resolve(bookmark)?.url else { return nil }
            startedCameraProfiles.withLock { started in
                if started.insert(url.standardizedFileURL.path).inserted {
                    FolderAccess.start(url)
                }
            }
            return url
        }
    }

    private static let startedCameraProfiles = Mutex<Set<String>>([])

    /// Lists the open photo's camera's profiles again: when it opens, and after files are chosen.
    func refreshCameraProfiles() async {
        guard let visit = currentVisit else { return }
        let catalog = await engine.cameraProfileCatalog()
        guard currentVisit == visit else { return }
        cameraProfileLooks = catalog.looks
        unavailableProfiles = catalog.unavailable
        cameraProfilesPhoto = visit.url
    }

    /// Adds `.dcp` and `.xmp` files, or folders of them, the photographer chose, and lists the
    /// photo's profiles again. Files that can't be used are named in `cameraProfileIssues`.
    func chooseCameraProfiles(_ urls: [URL]) async {
        var accepted: [URL] = []
        var issues: [String] = []
        for url in urls {
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                accepted.append(url)
            } else if let issue = await engine.cameraProfileIssue(url) {
                issues.append("“\(url.lastPathComponent)” \(issue).")
            } else {
                accepted.append(url)
            }
        }
        // A library kept in memory only (in tests) remembers nothing across launches.
        let defaults = library.defaults
        let kept = Self.chosenCameraProfiles(in: defaults)
        let added = accepted.filter { url in !kept.contains { $0.standardizedFileURL == url.standardizedFileURL } }
        if !added.isEmpty {
            let bookmarks = (kept + added).compactMap { FolderAccess.bookmark(for: $0, readOnly: true) }
            defaults?.set(bookmarks, forKey: Self.chosenCameraProfilesKey)
            engine.setChosenCameraProfiles(defaults == nil ? kept + added : Self.chosenCameraProfiles(in: defaults))
        }
        cameraProfileIssues = issues
        await refreshCameraProfiles()
    }

    /// The photographer's profiles for the open photo, in the menu's sections: Adobe Raw, Camera
    /// Matching, each creative group, and their own.
    var cameraProfileSections: [(name: String, looks: [CameraProfileLook])] {
        var sections: [(name: String, looks: [CameraProfileLook])] = []
        for look in cameraProfileLooks {
            let name = switch look.group {
            case .adobeRaw: BaseLookFolders.adobeRaw
            case .cameraMatching: BaseLookFolders.cameraMatching
            case let .creative(group): group
            case let .own(group): group ?? String(localized: "Your Profiles")
            }
            if let index = sections.firstIndex(where: { $0.name == name }) {
                sections[index].looks.append(look)
            } else {
                sections.append((name, [look]))
            }
        }
        return sections
    }

    /// The Redlamp look that renders in place of the edit's Adobe profile, when it isn't on this Mac.
    var cameraProfileStandIn: BuiltInBaseLook? {
        guard baseLook.isAdobeProfile, isBaseLookMissing else { return nil }
        return baseLook.adobeStandIn
    }
}

extension UnavailableCameraProfile {
    var explanation: String {
        switch reason {
        case .needsPhotoTables: String(localized: "Requires per-photo tables from Camera Raw")
        case let .missingBase(name): String(localized: "Missing base DCP") + " · " + name
        }
    }

    var detail: String {
        name + " — " + explanation
    }
}

extension CameraProfileLook {
    /// Earlier renders share the same menu item. Only an explicit selection upgrades the edit.
    func matches(_ saved: BaseLookReference) -> Bool {
        reference.isSameAdobeLook(as: saved) || previousReferences.contains { $0.isSameAdobeLook(as: saved) }
    }

    var supportLabel: String {
        leftOut.isEmpty ? String(localized: "Full parameter support") : String(localized: "Partial support")
    }

    var menuTitle: String {
        reference.name + " · " + supportLabel
    }

    var supportDetail: String {
        let fields = leftOut.isEmpty ? "" : "\n" + String(localized: "Not applied") + " · " + leftOut
            .joined(separator: ", ")
        return supportLabel + fields + "\n" + summary
    }

    /// As the browser and the palette list looks: without a table, which the engine bakes.
    var package: BaseLookPackage {
        BaseLookPackage(
            id: reference.id, version: reference.version, name: reference.name, summary: supportDetail,
            parameters: isMonochrome ? BaseLookParameters(contrast: 1, saturation: 1, warmth: 0, isMonochrome: true)
                : .identity,
        )
    }
}
