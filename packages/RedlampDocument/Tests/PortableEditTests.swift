import Foundation
import RedlampEngineAPI
import Testing
@testable import RedlampDocument

struct PortableEditTests {
    private let original = PortableEdit(Sidecar(recipe: EditRecipe()))

    @Test func `concurrent changes converge in both directions`() throws {
        let base = try EditReplica(asset: UUID(), initial: original)
        var mac = base
        var tablet = try EditReplica(decoding: base.encoded())
        var a = original, b = original
        a[.exposure] = 0.75
        a.rating = 4
        b[.contrast] = 41
        b.flag = .pick
        b.crop = CropRect(left: 0.2, top: 0, right: 1, bottom: 1)
        try mac.commit(a)
        try tablet.commit(b)
        let merged = try mac.joining(tablet)
        let head = try #require(merged.heads.first)
        #expect(merged.heads.count == 1 && head.generation == 3)
        #expect(head.edit[.exposure] == 0.75 && head.edit[.contrast] == 41)
        #expect(head.edit.rating == 4 && head.edit.flag == .pick && head.edit.crop == b.crop)
        let bytes = try merged.encoded()
        #expect(try tablet.joining(mac).encoded() == bytes)
        #expect(try merged.joining(mac).encoded() == bytes)
        #expect(try EditReplica(decoding: bytes).encoded() == bytes)
    }

    @Test func `competing versions survive restart and require an explicit choice`() throws {
        var phone = try EditReplica(asset: UUID(), initial: original)
        var mac = phone
        var a = original, b = original
        a[.exposure] = 0.5
        b[.exposure] = -0.25
        try phone.commit(a)
        try mac.commit(b)
        var both = try EditReplica(decoding: phone.joining(mac).encoded())
        #expect(Set(both.heads.map { $0.edit[.exposure] }) == [0.5, -0.25])
        #expect(throws: PortableEdit.Failure.conflict) { try both.commit(a) }
        try both.resolve(choosing: #require(mac.heads.first).id)
        #expect(try both.joining(phone).heads.map(\.edit) == [b])
        #expect(try EditReplica(decoding: both.encoded()).heads == both.heads)
    }

    @Test func `exchange contains no original metadata or local profile data`() throws {
        var source = Sidecar(recipe: EditRecipe())
        source.recipe.baseLook = BaseLookReference(
            id: "local/privateProfile",
            name: "privateSurname",
            contentHash: "privateHash",
        )
        source.metadata = PhotoMetadata(rating: 3, originalName: "/Users/privateName/IMG.ARW")
        source.unknownFields["privatePayload"] = .string("raw data")
        let edit = PortableEdit(source)
        let bytes = try EditReplica(asset: UUID(), initial: edit).encoded()
        let text = String(decoding: bytes, as: UTF8.self)
        for marker in ["private", "/Users", "raw data", "IMG.ARW"] {
            #expect(!text.contains(marker))
        }
        #expect(throws: PortableEdit.Failure.missingProfile) { try edit.applying(to: Sidecar(recipe: EditRecipe())) }
        let restored = try edit.applying(to: source)
        #expect(restored.recipe.baseLook == source.recipe.baseLook)
        #expect(restored.metadata == source.metadata)
        #expect(restored.unknownFields == source.unknownFields)
        source.recipe.baseLook.contentHash = "changed"
        #expect(throws: PortableEdit.Failure.missingProfile) { try edit.applying(to: source) }
    }

    @Test func `no silent replacement or out of range changes`() throws {
        var copy = try EditReplica(asset: UUID(), initial: original)
        let unrelated = try EditReplica(asset: UUID(), initial: original)
        #expect(throws: PortableEdit.Failure.unrelated) { try copy.joining(unrelated) }
        let bytes = try copy.encoded()
        var illegal = original
        illegal[.exposure] = .nan
        #expect(throws: PortableEdit.Failure.invalid) { try copy.commit(illegal) }
        illegal = original
        illegal.crop.left = 1
        #expect(throws: PortableEdit.Failure.invalid) { try copy.commit(illegal) }
        illegal = original
        illegal.rating = 6
        #expect(throws: PortableEdit.Failure.invalid) { try copy.commit(illegal) }
        try copy.commit(original)
        #expect(try copy.encoded() == bytes)
        let forged = String(decoding: bytes, as: UTF8.self).replacingOccurrences(
            of: "\"generation\":1",
            with: "\"generation\":8",
        )
        #expect(throws: PortableEdit.Failure.invalid) { try EditReplica(decoding: Data(forged.utf8)) }
    }

    @Test func `independent roots cannot replace one another`() throws {
        let asset = UUID()
        let a = try EditReplica(asset: asset, initial: original)
        var alternate = original
        alternate.flag = .reject
        let b = try EditReplica(asset: asset, initial: alternate)
        let both = try EditReplica(decoding: a.joining(b).encoded())
        #expect(both.heads.count == 2)
    }
}

extension PortableEditTests {
    @Test func `nonportable mask never silently disappears`() throws {
        var local = Sidecar(recipe: EditRecipe())
        local.recipe.masks = [MaskLayer(name: "private", components: [])]
        #expect(throws: PortableEdit.Failure.unsupportedMask) { try PortableEdit(local).validate() }
        #expect(throws: PortableEdit.Failure.unsupportedMask) { try original.applying(to: local) }
    }
}
