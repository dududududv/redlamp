import Darwin
import Foundation
import RedlampEngineAPI

/// What occupied an export name when it was chosen. The software tag alone
/// cannot tell the approved export apart from one that arrived later.
public enum ExportFileState: Sendable, Hashable {
    case absent
    case file(device: dev_t, inode: ino_t, size: off_t, seconds: Int, nanoseconds: Int)
    case unavailable

    public init(at url: URL) {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            self = errno == ENOENT ? .absent : .unavailable
            return
        }
        // Never follow a link or approve a file shared by multiple names.
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
            self = .unavailable
            return
        }
        self = .file(
            device: info.st_dev, inode: info.st_ino, size: info.st_size,
            seconds: info.st_ctimespec.tv_sec, nanoseconds: info.st_ctimespec.tv_nsec,
        )
    }
}

/// Where an export of one photo goes, once its name is made (`ExportNames`, in RedlampLibrary,
/// makes names from the settings' template).
public enum ExportDestination {
    /// The folder `settings` export `source` to.
    public static func folder(for source: URL, settings: ExportSettings) -> URL {
        settings.destinationFolder ?? source.deletingLastPathComponent()
    }

    /// The file `base` names in the folder `settings` export `source` to, with the format's
    /// extension, before any file there is read.
    public static func named(_ base: String, for source: URL, settings: ExportSettings) -> URL {
        folder(for: source, settings: settings)
            .appending(path: base, directoryHint: .notDirectory)
            .appendingPathExtension(settings.format.fileExtension)
    }

    /// `named`'s file, or the first free number when a photo has that name (see `isPhoto`), so no
    /// rule for existing files can replace one.
    public static func url(
        _ base: String, for source: URL, settings: ExportSettings, reading files: any FileInspecting,
    ) -> URL {
        let named = named(base, for: source, settings: settings)
        return isPhoto(named, source: source, reading: files) ? firstFree(named) : named
    }

    /// A sidecar reserves a name even while its photo is missing. Otherwise
    /// opening the new export would silently attach an unrelated edit.
    public static func occupied(_ url: URL, fileManager: FileManager = .default) -> Bool {
        fileManager.fileExists(atPath: url.path)
            || fileManager.fileExists(atPath: SidecarLocator.besidePhoto(url).path)
    }

    /// Whether the file at `url` is a photo an export must never replace: anything there but an
    /// earlier export (see `ExportMetadata.isExport`), and always `source` itself (whatever the
    /// letter case of the name), a raw file, or a file with Redlamp edits. `files` reads its tags.
    public static func isPhoto(
        _ url: URL, source: URL?, reading files: any FileInspecting, fileManager: FileManager = .default,
    ) -> Bool {
        if fileManager.fileExists(atPath: SidecarLocator.besidePhoto(url).path) {
            return true
        }
        guard fileManager.fileExists(atPath: url.path) else { return false }
        guard case .file = ExportFileState(at: url) else { return true }
        if let source, isSameFile(url, source) {
            return true
        }
        return SupportedFormats.isRaw(url)
            || !ExportMetadata.isExport(url, reading: files)
    }

    /// Through symbolic links; by path, ignoring letter case and Unicode normalisation, when the
    /// volume gives no file identifiers.
    private static func isSameFile(_ first: URL, _ second: URL) -> Bool {
        let first = first.resolvingSymlinksInPath()
        let second = second.resolvingSymlinksInPath()
        let key = URLResourceKey.fileResourceIdentifierKey
        if let one = try? first.resourceValues(forKeys: [key]).fileResourceIdentifier,
           let other = try? second.resourceValues(forKeys: [key]).fileResourceIdentifier {
            return one.isEqual(other)
        }
        return first.path.precomposedStringWithCanonicalMapping.lowercased()
            == second.path.precomposedStringWithCanonicalMapping.lowercased()
    }

    /// `url`, or the first of `name-2`, `name-3`… that doesn't exist and isn't `taken`.
    public static func firstFree(
        _ url: URL, taken: (URL) -> Bool = { _ in false }, fileManager: FileManager = .default,
    ) -> URL {
        guard occupied(url, fileManager: fileManager) || taken(url) else { return url }
        let folder = url.deletingLastPathComponent()
        let name = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        var number = 2
        while true {
            let candidate = folder.appending(path: "\(name)-\(number)", directoryHint: .notDirectory)
                .appendingPathExtension(ext)
            if !occupied(candidate, fileManager: fileManager), !taken(candidate) {
                return candidate
            }
            number += 1
        }
    }
}

public enum ExportError: Error, LocalizedError, Equatable {
    case cannotEncode(ExportFormat)
    /// Even the lowest quality is over the limit; `smallestKB` is what it came to.
    case fileSizeLimitUnreachable(format: ExportFormat, limitKB: Int, smallestKB: Int)
    case folderMissing(URL)
    case writeFailed(URL)
    /// The file is a photo, not an earlier export (see `ExportDestination.isPhoto`).
    case wouldReplacePhoto(URL)

    public var errorDescription: String? {
        switch self {
        case let .cannotEncode(format):
            String(localized: "The photo couldn't be encoded as \(String(describing: format.name)).")
        case let .fileSizeLimitUnreachable(format, limitKB, smallestKB):
            String(
                localized: "At this size the smallest \(String(describing: format.name)) is \(String(describing: smallestKB)) KB, over the \(String(describing: limitKB)) KB limit. ",
            )
                + String(localized: "Export it smaller, or raise the limit.")
        case let .folderMissing(folder):
            String(
                localized: "The folder “\(String(describing: folder.lastPathComponent))” isn't there any more. Choose another in the Export dialog.",
            )
        case let .writeFailed(url):
            String(localized: "“\(String(describing: url.lastPathComponent))” couldn't be written.")
        case let .wouldReplacePhoto(url):
            String(
                localized: "“\(String(describing: url.lastPathComponent))” is a photo, so the export wasn't written over it. Choose another name.",
            )
        }
    }
}
