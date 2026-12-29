import Foundation
import RedlampEngineAPI
import Testing
@testable import RedlampRecipes

/// The Base Looks Redlamp ships: compressed in the bundle, listed by an index of their
/// details, and each table read the first time its look is used.
struct BundledBaseLookTests {
    @Test func `the bundled looks ship compressed, and the index lists each one`() {
        let bundle = BuiltInBaseLooks.bundle
        let plain = (bundle.urls(forResourcesWithExtension: "json", subdirectory: nil) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("base-") || $0.lastPathComponent.hasPrefix("stock-") }
        #expect(plain.isEmpty)
        #expect((bundle.urls(forResourcesWithExtension: "lzfse", subdirectory: nil) ?? []).isEmpty)
        let files = bundle.urls(forResourcesWithExtension: "lzma", subdirectory: nil) ?? []
        #expect(!files.isEmpty)
        #expect(files.count == BuiltInBaseLooks.resources.count)
    }

    @Test func `every bundled look's details match its file, and its table decodes to its hash`() throws {
        let files = BuiltInBaseLooks.bundle.urls(forResourcesWithExtension: "lzma", subdirectory: nil) ?? []
        let decoded = try files.map(BuiltInBaseLooks.decode)
        let listed = BuiltInBaseLooks.read()
        #expect(!listed.isEmpty)
        #expect(Set(decoded) == Set(listed))
        for package in listed {
            let table = try #require(try package.definition().table)
            #expect(table.contentHash == package.table?.sha256)
        }
    }

    @Test func `listing the bundled looks reads no table, and using a look reads only its own, keeping no text`(
    ) throws {
        let looks = BuiltInBaseLooks.read()
        #expect(looks.contains { $0.table != nil })
        _ = looks.map(\.reference)
        _ = BuiltInBaseLooks.newest(looks)
        _ = Set(looks)
        #expect(looks.allSatisfy { ($0.table?.reads ?? 0) == 0 })

        let look = try #require(looks.first { $0.table != nil })
        let definition = try look.definition()
        #expect(definition.table?.contentHash == look.table?.sha256)
        #expect(looks.count(where: { ($0.table?.reads ?? 0) > 0 }) == 1)

        // The text isn't kept once its table is decoded.
        _ = try look.definition()
        #expect(look.table?.reads == 2)
    }

    @Test func `installing a look writes it compressed and lists it in the folder's index`() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "bundled-looks-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let package = try BaseLookPackage(
            id: "redlamp/test", name: "Test", slot: "test",
            table: LookTable(size: 3) { SIMD3($0.x * 0.9, $0.y, $0.z) },
        )
        try BuiltInBaseLooks.install(package, as: "base-test", in: folder)
        let file = folder.appending(path: "base-test.look.lzma")
        #expect(FileManager.default.fileExists(atPath: file.path))
        #expect(try BuiltInBaseLooks.decode(file) == package)
        #expect(BuiltInBaseLooks.installed("base-test", in: folder) == package)
        #expect(BuiltInBaseLooks.read(from: folder) == [package])
    }

    @Test func `a file that isn't a bundled look, or whose table is cut short, isn't read`() throws {
        let other = try (Data("{}".utf8) as NSData).compressed(using: .lzma) as Data
        #expect(throws: BundledLookFile.ReadError.notALook) { try BundledLookFile.decode(other) }

        let package = try BaseLookPackage(id: "redlamp/test", name: "Test", table: LookTable(size: 3) { $0 })
        let whole = try (BundledLookFile.encode(package) as NSData).decompressed(using: .lzma) as Data
        let cut = try (whole.dropLast(2) as NSData).compressed(using: .lzma) as Data
        #expect(throws: BundledLookFile.ReadError.badTable) { try BundledLookFile.decode(cut) }
    }
}

extension BundledBaseLookTests {
    @Test func `soft cinema`() throws {
        let design = try StarterPackLooks.softCinema()
        let look = try #require(BuiltInBaseLooks.package(id: design.id, version: 1))
        #expect(look.slot == nil)
        #expect(BuiltInBaseLooks.package(slot: "cinema")?.id == "redlamp/film/cinema")
        let table = try #require(try look.definition().table)
        let expected = try #require(try design.definition().table)
        #expect(table.size == expected.size)
        let worst = zip(table.values, expected.values).map { abs(Float($0) - Float($1)) }.max() ?? 0
        #expect(worst < 0.002)
        var last: Float = -1
        for index in 0 ... 1024 {
            let y = Float(index) / 1024
            let output = table.sample(.init(repeating: y))
            #expect(output.x > last)
            #expect(output.max() - output.min() < 0.0006)
            last = output.x
        }
        for skin: SIMD3<Float> in [[0.72, 0.49, 0.4], [0.38, 0.24, 0.18]] {
            let result = table.sample(skin)
            #expect(result.x > result.y && result.y > result.z)
            #expect(abs(result.x - skin.x) < 0.045)
        }
        #expect(table.sample(.init(repeating: 0.08)).x > 0.08)
        #expect(table.sample(.init(repeating: 1)).x < 1)
        for color: SIMD3<Float> in [[0.91, 0.12, 0.09], [0.1, 0.8, 0.12], [0.12, 0.3, 0.9]] {
            let result = table.sample(color)
            #expect(result.max() - result.min() < color.max() - color.min())
            #expect(result.max() - result.min() > 0.4)
        }
    }
}
