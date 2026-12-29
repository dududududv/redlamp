import Foundation
import RedlampDocument
import Testing
@testable import RedlampUI

struct HotFolderTests {
    @Test func settlement() {
        let start = ContinuousClock.now
        let a = PhotoEntry(url: URL(fileURLWithPath: "/a.jpg"), size: 10)
        let b = PhotoEntry(url: URL(fileURLWithPath: "/b.jpg"), size: 10)
        let c = PhotoEntry(url: b.url, size: 99)
        var intake = CaptureIntake(existing: [a])
        #expect(intake.ready([a, b], at: start).isEmpty)
        #expect(intake.ready([a, c], at: start + .seconds(2)).isEmpty)
        #expect(intake.ready([a, c], at: start + .seconds(3)).isEmpty)
        #expect(intake.ready([a, c], at: start + .seconds(4)) == [c])
        intake.accepted.insert(c.url)
        #expect(intake.ready([a, c], at: start + .seconds(9)).isEmpty)
        #expect(!intake.waiting)
    }
}

extension HotFolderTests {
    @Test func `incomplete file waits for another change`() {
        let start = ContinuousClock.now
        let entry = PhotoEntry(url: URL(fileURLWithPath: "/partial.jpg"), size: 80)
        var intake = CaptureIntake(existing: [])
        _ = intake.ready([entry], at: start)
        intake.deferInvalid(entry)
        #expect(!intake.waiting)
        #expect(intake.ready([entry], at: start + .seconds(10)).isEmpty)
        let finished = PhotoEntry(url: entry.url, size: 82)
        _ = intake.ready([finished], at: start + .seconds(11))
        #expect(intake.ready([finished], at: start + .seconds(14)) == [finished])
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["REDLAMP_COMPOSITE_SAMPLES"] != nil))
    func `local raw`() throws {
        let path = try #require(ProcessInfo.processInfo.environment["REDLAMP_COMPOSITE_SAMPLES"])
        let list = try FolderScanner.list(URL(fileURLWithPath: path))
        let photos = list.photos.filter { $0.url.pathExtension.lowercased() == "arw" }
        try #require(photos.count >= 2)
        for photo in photos.prefix(2) {
            #expect(CaptureIntake.complete(photo))
        }
    }
}
