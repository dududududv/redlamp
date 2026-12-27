// Run only inside the temporary volume-index.sh fixture.
import CoreGraphics
import Foundation
import RedlampDocument
@testable import RedlampLibrary

struct Failure: Error { let message: String }
func check(_ ok: Bool, _ message: String) throws {
    if !ok {
        throw Failure(message: message)
    }
}

let fm = FileManager.default
let base = URL(filePath: fm.currentDirectoryPath, directoryHint: .isDirectory)
guard base.lastPathComponent.hasPrefix("redlamp-index."), fm.fileExists(atPath: "disk.dmg") else { exit(2) }
setbuf(stdout, nil)
let mode = CommandLine.arguments[1]
let photos = base.appending(path: "volume/shoot", directoryHint: .isDirectory)
let old = photos.appending(path: "0.jpg")
let renamed = photos.appending(path: "renamed.jpg")
let index = try await LibraryIndex.open(at: base.appending(path: "Index.sqlite"))
let cache = PhotoStore(root: base.appending(path: "previews"))
func sample(_ n: Int) throws -> Data {
    let canvas = CGContext(
        data: nil,
        width: 192,
        height: 128,
        bitsPerComponent: 8,
        bytesPerRow: 768,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue,
    )!
    canvas.setFillColor(red: CGFloat(n) / 255, green: 0.3, blue: 0.8, alpha: 1)
    canvas.fill(CGRect(x: 0, y: 0, width: 192, height: 128))
    return ThumbnailPacks.encode(canvas.makeImage()!)!
}

if mode == "init" {
    try fm.createDirectory(at: photos, withIntermediateDirectories: true)
    for i in 0 ..< 120 {
        try sample(i).write(to: photos.appending(path: "\(i).jpg"), options: .withoutOverwriting)
    }
}

if mode == "reconnect" {
    try fm.moveItem(at: old, to: renamed)
    try sample(240).write(to: photos.appending(path: "1.jpg"))
}

let idFile = base.appending(path: "id")
if mode != "offline" {
    let scanner = LibraryIndexer(index: index)
    var summary: LibraryIndexerSummary?
    for await event in scanner.index([photos]) {
        if case let .finished(result) = event {
            summary = result
        }
    }
    guard let s = summary else { throw Failure(message: "index failed") }
    print(mode, "inserted", s.photosInserted, "updated", s.photosUpdated, "moved", s.photosMoved, "read", s.headsRead)
    let count = try await index.read { try $0.photoCount() }
    try check(count == 120, "duplicate")
    if mode == "reconnect" {
        try check(s.photosMoved == 1 && s.photosInserted == 0 && s.headsRead == 1, "incremental")
    }
    if mode == "restart" {
        try check(s.headsRead == 0 && s.photosInserted == 0, "restart")
    }
}

let target = ["init", "offline"].contains(mode) ? old : renamed
let lookup = mode == "offline" ? try Int64(String(contentsOf: idFile, encoding: .utf8)) : nil
guard let row = try await index.read({
    reader in if let lookup {
        return try reader.photo(id: lookup)
    }
    return try reader.photo(path: LibraryIndexer.path(target)) }) else {
    try await print(index.read { try $0.roots().map(\.path) }, target.path)
    throw Failure(message: "missing index row")
}

guard
    let key = row.contentKey.flatMap(ContentKey.init(data:)) else { throw Failure(message: "missing content key") }
if mode == "init" {
    let id = row.id
    _ = try await index.write { try $0.setOrganising([.rating(5), .flag(.pick)], forPhotos: [id]) }
    try Data(String(id).utf8).write(to: idFile)
    let bytes = try Data(contentsOf: old)
    for tier in [PhotoStore.Tier.grid, .preview] {
        try check(cache.store(bytes, for: key, tier: tier, size: row.size, modified: row.modified), "cache")
    }
} else {
    if mode == "offline" {
        try check(!fm.fileExists(atPath: old.path), "still mounted")
    }
    try check(
        String(contentsOf: idFile, encoding: .utf8) == String(row.id) && row.rating == 5 && row.flag == .pick,
        "identity, rating or flag",
    )
    for tier in [PhotoStore.Tier.grid, .preview] {
        try check(cache.data(for: key, tier: tier).flatMap(ThumbnailPacks.decode)?.width == 192, "preview")
    }
    print(mode, "identity, flags, grid and preview OK")
}

cache.close()
await index.close()
