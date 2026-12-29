import Foundation
import ImageIO
import RedlampDocument
import RedlampEngineAPI
import Testing
import UniformTypeIdentifiers
@testable import RedlampEngine

@Suite(.serialized)
struct OfflinePhotoTests {
    static var samples: [URL] {
        if let path = ProcessInfo.processInfo.environment["REDLAMP_COMPOSITE_SAMPLES"] {
            return ["QA00.ARW", "QA02.ARW"].map { URL(fileURLWithPath: path).appending(path: $0) }
        }
        return Array(EngineSmokeTests.fixtures.prefix(1))
    }

    @Test(.enabled(if: EngineSmokeTests.canRender), arguments: samples)
    func `reconnect and render`(_ original: URL) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let user = UUID()
        let account = try LocalEditAccount(root: root, id: user)
        let engine = try RedlampEngine()
        let info = try await engine.open(original)
        #expect(info.isRaw)
        let small = try await engine.renderStill(StillRequest(recipe: EditRecipe(), maxLongEdge: 640))
        await engine.releaseResources()
        let local = Sidecar(recipe: EditRecipe())
        var a = PortableEdit(local)
        let mac = try OfflinePhoto(
            account: user,
            original: original,
            preview: small,
            initial: a,
            in: root.appending(path: "mac"),
        )
        try await account.share(mac)
        let folder = root.appending(path: "tablet")
        await #expect(throws: LocalEditAccount.Failure.wrongAccount) {
            try await account.download(asset: mac.asset, account: UUID(), to: folder)
        }
        let tablet = try await account.download(asset: mac.asset, account: user, to: folder)
        await account.setConnected(false)
        let proxy = try await engine.open(tablet.proxyURL)
        #expect(!proxy.isRaw && max(proxy.pixelSize.width, proxy.pixelSize.height) == 640)
        var b = a
        b[.exposure] = 0.5
        let initialID = try #require(tablet.replica().heads.first).id
        try tablet.commit(b, basedOn: initialID)
        #expect(throws: PortableEdit.Failure.conflict) { try tablet.commit(a, basedOn: initialID) }
        a.rating = 4
        try mac.commit(a, basedOn: initialID)
        let restarted = try OfflinePhoto(opening: folder)
        await #expect(throws: LocalEditAccount.Failure.offline) { try await account.exchange(restarted) }
        #expect(throws: LocalEditAccount.Failure.wrongOriginal) {
            try restarted.exportRecipe(for: restarted.proxyURL, local: local)
        }
        await account.setConnected(true)
        _ = try await account.exchange(mac)
        let joined = try await account.exchange(restarted)
        let merged = try #require(joined.heads.first)
        #expect(merged.edit.rating == 4 && merged.edit[.exposure] == 0.5)
        _ = try await account.exchange(mac)
        a = merged.edit
        b = merged.edit
        a[.exposure] = -1
        b[.exposure] = 0.75
        try mac.commit(a, basedOn: merged.id)
        try restarted.commit(b, basedOn: merged.id)
        _ = try await account.exchange(mac)
        let conflict = try await account.exchange(restarted)
        #expect(conflict.heads.count == 2)
        #expect(throws: PortableEdit.Failure.conflict) { try restarted.exportRecipe(for: original, local: local) }
        let keep = try #require(conflict.heads.first { $0.edit == b })
        #expect(try restarted.availability() == .conflict(conflict.heads))
        try restarted.resolve(choosing: keep.id, among: conflict.heads)
        let resolved = try #require(restarted.replica().heads.first)
        let restricted = BaseLookReference(id: "local/private", name: "local")
        b.look = PortableEdit.Look(restricted)
        let unavailable = try restarted.commit(b, basedOn: resolved.id)
        #expect(try restarted.availability() == .missingProfile)
        #expect(throws: PortableEdit.Failure.missingProfile) { try restarted.exportRecipe(for: original, local: local) }
        b.look = PortableEdit.Look(BuiltInBaseLook.color.reference)
        try restarted.commit(b, basedOn: unavailable.id)
        _ = try await account.exchange(restarted)
        let converged = try await account.exchange(mac)
        #expect(converged.heads.map(\.edit) == [b])
        let recipe = try mac.exportRecipe(for: original, local: local)
        #expect(recipe[.exposure] == 0.75)
        _ = try await engine.open(original)
        let image = try await engine.renderStill(StillRequest(recipe: recipe, maxLongEdge: 1536, purpose: .export))
        #expect(max(image.width, image.height) == 1536)
        let output = root.appending(path: "export.png")
        let destination = try #require(CGImageDestinationCreateWithURL(
            output as CFURL,
            UTType.png.identifier as CFString,
            1,
            nil,
        ))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        let source = try #require(CGImageSourceCreateWithURL(output as CFURL, nil))
        let read = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(read.width == image.width && read.height == image.height)
        try Data("corrupt".utf8).write(to: restarted.proxyURL)
        #expect(throws: LocalEditAccount.Failure.corruptProxy) { try OfflinePhoto(opening: folder) }
        await engine.releaseResources()
    }
}
