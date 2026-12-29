import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import RedlampEngineAPI
import UniformTypeIdentifiers

/// A local test account with an explicit, bounded proxy transfer. The edit exchange has no
/// URL parameter for an original. One actor serializes all writers to this isolated mailbox.
public actor LocalEditAccount {
    public enum Failure: Error, Equatable {
        case offline, wrongAccount, wrongOriginal, corruptProxy, missingAsset
    }

    private let root: URL
    private let id: UUID
    public var connected = true
    public func setConnected(_ value: Bool) {
        connected = value
    }

    public init(root: URL, id: UUID) throws {
        self.id = id
        self.root = root.appending(path: id.uuidString)
        try FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: true)
    }

    public func share(_ photo: OfflinePhoto) throws {
        try authorize(photo.account)
        let target = root.appending(path: photo.asset.uuidString)
        try photo.copyToNewFolder(target)
    }

    public func download(asset: UUID, account: UUID, to folder: URL) throws -> OfflinePhoto {
        try authorize(account)
        let source = try OfflinePhoto(opening: root.appending(path: asset.uuidString))
        guard source.account == id, source.asset == asset else { throw Failure.missingAsset }
        try source.copyToNewFolder(folder)
        return try OfflinePhoto(opening: folder)
    }

    public func exchange(_ photo: OfflinePhoto) throws -> EditReplica {
        try authorize(photo.account)
        let server = try OfflinePhoto(opening: root.appending(path: photo.asset.uuidString))
        guard server.ticket == photo.ticket else { throw Failure.wrongOriginal }
        let joined = try server.receive(photo.replica())
        // A retry after interruption here will join the same revisions.
        return try photo.receive(joined)
    }

    private func authorize(_ account: UUID) throws {
        guard account == id else { throw Failure.wrongAccount }
        guard connected else { throw Failure.offline }
    }
}

/// Local files under a fresh, per-device folder. Never persist the original URL or a source bookmark.
/// Folder writes in this prototype have one owner per device.
public struct OfflinePhoto: Sendable {
    fileprivate struct Ticket: Codable, Equatable, Sendable {
        let account: UUID
        let asset: UUID
        let original: Data
        let proxy: Data
    }

    fileprivate let ticket: Ticket
    private let folder: URL
    public var account: UUID {
        ticket.account
    }

    public var asset: UUID {
        ticket.asset
    }

    public var proxyURL: URL {
        folder.appending(path: "preview.jpg")
    }

    private var edits: URL {
        folder.appending(path: "revisions.json")
    }

    public init(account: UUID, original: URL, preview: CGImage, initial: PortableEdit, in folder: URL) throws {
        guard max(preview.width, preview.height) <= 1600 else { throw LocalEditAccount.Failure.corruptProxy }
        let encoded = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(encoded, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw LocalEditAccount.Failure.corruptProxy }
        CGImageDestinationAddImage(
            destination,
            preview,
            [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary,
        )
        guard CGImageDestinationFinalize(destination) else { throw LocalEditAccount.Failure.corruptProxy }
        let data = encoded as Data
        ticket = try Ticket(
            account: account,
            asset: UUID(),
            original: Self.digest(original),
            proxy: Data(SHA256.hash(data: data)),
        )
        self.folder = folder
        try write(to: folder, preview: data, edits: EditReplica(asset: asset, initial: initial).encoded())
    }

    public init(opening folder: URL) throws {
        self.folder = folder
        let url = folder.appending(path: "ticket.json")
        ticket = try JSONDecoder().decode(Ticket.self, from: Data(contentsOf: url))
        guard ticket.original.count == 32, try Self.digest(proxyURL) == ticket.proxy else {
            throw LocalEditAccount.Failure.corruptProxy
        }
        _ = try replica()
    }

    private static func digest(_ url: URL) throws -> Data {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while let bytes = try file.read(upToCount: 1024 * 1024), !bytes.isEmpty {
            try Task.checkCancellation()
            hash.update(data: bytes)
        }
        return Data(hash.finalize())
    }

    public func replica() throws -> EditReplica {
        let copy = try EditReplica(decoding: Data(contentsOf: edits, options: .mappedIfSafe))
        guard copy.asset == asset else { throw PortableEdit.Failure.unrelated }
        return copy
    }

    public enum Availability: Equatable, Sendable {
        case proxy
        case conflict([EditReplica.Revision])
        case missingProfile
    }

    public func availability(profiles: [BaseLookReference] = []) throws -> Availability {
        let branches = try replica().heads
        guard branches.count == 1, let head = branches.first else { return .conflict(branches) }
        do {
            _ = try head.edit.look.resolve(among: profiles)
            return .proxy
        } catch PortableEdit.Failure.missingProfile {
            return .missingProfile
        }
    }

    /// The account and local editor can share a device folder. Serialize read-modify-write,
    /// and require the editor to name the exact revision it displayed before the gesture.
    private static let writeLock = NSLock()

    @discardableResult
    public func commit(_ edit: PortableEdit, basedOn revision: Data) throws -> EditReplica.Revision {
        try Self.writeLock.withLock {
            var copy = try replica()
            guard copy.heads.map(\.id) == [revision] else { throw PortableEdit.Failure.conflict }
            try copy.commit(edit)
            guard let next = copy.heads.first else { throw PortableEdit.Failure.invalid }
            try save(copy)
            return next
        }
    }

    public func resolve(choosing id: Data, among presented: [EditReplica.Revision]) throws {
        try Self.writeLock.withLock {
            var copy = try replica()
            guard copy.heads == presented else { throw PortableEdit.Failure.conflict }
            try copy.resolve(choosing: id)
            try save(copy)
        }
    }

    fileprivate func receive(_ other: EditReplica) throws -> EditReplica {
        try Self.writeLock.withLock {
            let copy = try replica().joining(other)
            try save(copy)
            return copy
        }
    }

    private func save(_ copy: EditReplica) throws {
        guard copy.asset == asset else { throw PortableEdit.Failure.unrelated }
        try copy.encoded().write(to: edits, options: .atomic)
    }

    /// A proxy can be displayed offline, but it must never stand in for an original at export.
    public func exportRecipe(
        for original: URL,
        local: Sidecar,
        profiles: [BaseLookReference] = [],
    ) throws -> EditRecipe {
        try reconnected(to: original, local: local, profiles: profiles).recipe
    }

    public func reconnected(to original: URL, local: Sidecar, profiles: [BaseLookReference] = []) throws -> Sidecar {
        let branches = try replica().heads
        guard branches.count == 1, let revision = branches.first else { throw PortableEdit.Failure.conflict }
        guard try Self.digest(original) == ticket.original else { throw LocalEditAccount.Failure.wrongOriginal }
        return try revision.edit.applying(to: local, profiles: profiles)
    }

    fileprivate func copyToNewFolder(_ target: URL) throws {
        let bytes = try Data(contentsOf: proxyURL)
        guard Data(SHA256.hash(data: bytes)) == ticket.proxy else { throw LocalEditAccount.Failure.corruptProxy }
        try write(to: target, preview: bytes, edits: replica().encoded())
    }

    private func write(to target: URL, preview: Data, edits: Data) throws {
        let staging = target.deletingLastPathComponent().appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: staging) }
        try JSONEncoder().encode(ticket).write(to: staging.appending(path: "ticket.json"))
        try preview.write(to: staging.appending(path: "preview.jpg"))
        try edits.write(to: staging.appending(path: "revisions.json"))
        try FileManager.default.moveItem(at: staging, to: target)
    }
}
