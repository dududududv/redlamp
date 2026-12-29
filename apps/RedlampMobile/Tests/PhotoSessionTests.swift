import Foundation
import RedlampDocument
import RedlampEngineAPI
import Testing

@Suite(.serialized)
@MainActor
struct PhotoSessionTests {
    static var sample: URL {
        let path = ProcessInfo.processInfo.environment["REDLAMP_COMPOSITE_SAMPLES"]
        if let path {
            return URL(fileURLWithPath: path).appending(path: "QA00.ARW")
        }
        return URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appending(path: "../../../tests/fixtures/raw/_DSC0009.ARW").standardizedFileURL
    }

    @Test func `open change undo and restore`() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = PhotoSession(root: root)
        await session.open(Self.sample)
        #expect(session.error == nil)
        let before = try #require(session.preview)
        #expect(session.image != Self.sample)
        session.edit { $0.recipe[.exposure] = 0.5 }
        await session.waitForPreview()
        let after = try #require(session.preview)
        #expect(before.dataProvider?.data != after.dataProvider?.data)
        session.undo()
        await session.waitForPreview()
        #expect(session.document.recipe[.exposure] == 0)
        #expect(session.preview?.dataProvider?.data == before.dataProvider?.data)
        session.edit { $0.recipe[.exposure] = -0.75 }
        await session.waitForPreview()
        let restored = PhotoSession(root: root)
        await restored.resume()
        #expect(restored.error == nil)
        #expect(restored.document.recipe[.exposure] == -0.75)
        #expect(restored.preview?.dataProvider?.data == session.preview?.dataProvider?.data)
    }

    @Test func `zoom at finger and clamp`() {
        let canvas = CGSize(width: 800, height: 800)
        let image = Viewport.fit(CGSize(width: 1200, height: 600), in: canvas)
        let zoom = Viewport().transformed(
            magnification: 2,
            anchor: CGPoint(x: 130, y: 100),
            drag: .zero,
            image: image,
            canvas: canvas,
        )
        #expect(zoom.offset == CGSize(width: -130, height: 0))
        let pan = zoom.transformed(
            magnification: 1,
            anchor: .zero,
            drag: CGSize(width: 900, height: -900),
            image: image,
            canvas: canvas,
        )
        #expect(pan.offset == CGSize(width: 400, height: 0))
        #expect(pan
            .transformed(magnification: 0.1, anchor: .zero, drag: .zero, image: image, canvas: canvas) == Viewport())
    }
}

import SwiftUI

extension PhotoSessionTests {
    @Test func `canvas renders different regions at zoom`() throws {
        let width = 120
        let ctx = try #require(CGContext(
            data: nil,
            width: width,
            height: 80,
            bitsPerComponent: 8,
            bytesPerRow: 4 * width,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
        ))
        ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 60, height: 80))
        ctx.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        ctx.fill(CGRect(x: 60, y: 0, width: 60, height: 80))
        let image = try #require(ctx.makeImage())
        func sample(_ offset: CGFloat) throws -> [UInt8] {
            let viewport = Viewport(scale: 2, offset: CGSize(width: offset, height: 0))
            let view = PhotoCanvas(image: image, viewport: .constant(viewport)).frame(width: 120, height: 80)
            let frame = try #require(ImageRenderer(content: view).cgImage)
            ctx.draw(frame, in: CGRect(x: 0, y: 0, width: width, height: 80))
            let pixel = try #require(ctx.data).assumingMemoryBound(to: UInt8.self).advanced(by: (40 * width + 60) * 4)
            return [pixel[0], pixel[2]]
        }
        let left = try sample(60), right = try sample(-60)
        #expect(left[0] > 200 && left[1] < 10)
        #expect(right[1] > 200 && right[0] < 10)
    }
}
