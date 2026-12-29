import CoreGraphics
import Foundation
import RedlampDocument
import RedlampEngine
import RedlampEngineAPI
import Testing

extension PhotoSessionTests {
    /// Three isolated roles on one Metal host. Physical iOS color management and iCloud are
    /// deliberately not inferred from agreement between these independent sessions.
    @Test func `round trip with pressure mask and conflict`() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? manager.removeItem(at: root) }
        let accountID = UUID()
        let account = try LocalEditAccount(root: root, id: accountID)
        let original = root.appending(path: "Mac.ARW")
        try manager.copyItem(at: Self.sample, to: original)
        let mac = try RedlampEngine()
        _ = try await mac.open(original)
        let proxy = try await mac.renderStill(StillRequest(recipe: EditRecipe(), maxLongEdge: 640))
        await mac.releaseResources()
        var local = Sidecar(recipe: EditRecipe())
        local.recipe[.exposure] = 0.25
        let desktop = try OfflinePhoto(
            account: accountID,
            original: original,
            preview: proxy,
            initial: PortableEdit(local),
            in: root.appending(path: "desktop"),
        )
        try await account.share(desktop)
        let tablet = try await account.download(
            asset: desktop.asset,
            account: accountID,
            to: root.appending(path: "tablet"),
        )
        let phone = try await account.download(
            asset: desktop.asset,
            account: accountID,
            to: root.appending(path: "phone"),
        )
        let ipad = PhotoSession(root: root.appending(path: "iPad"))
        let iphone = PhotoSession(root: root.appending(path: "iPhone"))
        await ipad.open(original)
        let padURL = try #require(ipad.image)
        let padEdit = try tablet.reconnected(to: padURL, local: ipad.document)
        ipad.edit { $0 = padEdit }
        ipad.paint(BrushStroke(
            points: [ImagePoint(x: 0.4, y: 0.4), ImagePoint(x: 0.6, y: 0.55)],
            pressures: [0.2, 1],
            size: 0.04,
        ))
        await ipad.waitForPreview()
        let start = try #require(tablet.replica().heads.first)
        let painted = try tablet.commit(PortableEdit(ipad.document), basedOn: start.id)
        #expect(painted.generation == 2)
        _ = try await account.exchange(tablet)
        await ipad.memoryWarning()

        let onPhone = try await account.exchange(phone)
        #expect(onPhone.heads == [painted])
        await iphone.open(original)
        let phoneURL = try #require(iphone.image)
        let incoming = try phone.reconnected(to: phoneURL, local: iphone.document)
        iphone.edit { $0 = incoming }
        iphone.crop(aspect: 1.5)
        iphone.choose(.landscape)
        iphone.judge(rating: 5)
        iphone.toggle(.pick)
        await iphone.waitForPreview()
        let picked = try phone.commit(PortableEdit(iphone.document), basedOn: painted.id)
        #expect(picked.generation == 3)
        _ = try await account.exchange(phone)
        _ = try await account.exchange(desktop)
        _ = try await account.exchange(tablet)
        await iphone.memoryWarning()

        // The Mac and phone edit the same field while disconnected. Retry must not
        // remove a branch, and neither branch may be exported until explicitly chosen.
        await account.setConnected(false)
        var first = picked.edit, second = picked.edit
        first[.exposure] = 0.75
        second[.exposure] = -0.5
        let wanted = try desktop.commit(first, basedOn: picked.id)
        try phone.commit(second, basedOn: picked.id)
        await account.setConnected(true)
        _ = try await account.exchange(desktop)
        let divergent = try await account.exchange(phone)
        let retried = try await account.exchange(phone)
        #expect(divergent.heads == retried.heads && retried.heads.count == 2)
        #expect(throws: PortableEdit.Failure.conflict) { try phone.reconnected(to: phoneURL, local: iphone.document) }
        try phone.resolve(choosing: wanted.id, among: divergent.heads)
        let resolved = try await account.exchange(phone)
        let returned = try await account.exchange(desktop)
        let onPad = try await account.exchange(tablet)
        #expect(try returned.encoded() == resolved.encoded())
        #expect(try onPad.encoded() == resolved.encoded())
        #expect(returned.heads.map(\.generation) == [5])
        local = try desktop.reconnected(to: original, local: local)
        try SidecarStore().save(local, for: original)
        let loaded = try SidecarStore().loadThrowing(for: original)
        let saved = try #require(loaded)
        #expect(saved.metadata?.rating == 5 && saved.metadata?.flag == .pick && saved.recipe.masks.count == 1)
        _ = try await mac.open(original)
        let reference = try await mac.renderStill(StillRequest(recipe: saved.recipe, maxLongEdge: 1536))
        let pixels = try #require(reference.dataProvider?.data)
        await mac.releaseResources()
        for (session, replica) in [(ipad, tablet), (iphone, phone)] {
            await session.recover()
            let url = try #require(session.image)
            let next = try replica.reconnected(to: url, local: session.document)
            session.edit { $0 = next }
            await session.waitForPreview()
            let frame = try #require(session.preview)
            #expect(session.error == nil && session.document.recipe.processVersion == saved.recipe.processVersion)
            #expect(frame.width == reference.width && frame.height == reference.height)
            #expect(frame.colorSpace?.name == reference.colorSpace?.name)
            #expect(frame.dataProvider?.data == pixels)
            await session.memoryWarning()
        }
    }
}
