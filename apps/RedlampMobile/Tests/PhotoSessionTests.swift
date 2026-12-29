import Foundation
import ImageIO
import RedlampDocument
import RedlampEngineAPI
import SwiftUI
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

extension PhotoSessionTests {
    @Test func `pressure mask persists and memory warning stops export`() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = PhotoSession(root: root)
        await session.open(Self.sample)
        let before = try #require(session.preview)
        var brush = PencilStroke(
            canvas: CGSize(width: 800, height: 600),
            pixels: CGSize(width: 1200, height: 600),
            viewport: Viewport(),
            crop: .full,
        )
        let outside = brush.append(CGPoint(x: 400, y: 1), force: 1, maximum: 4)
        #expect(!outside)
        let light = brush.append(CGPoint(x: 400, y: 300), force: 1, maximum: 4)
        #expect(light)
        let heavy = brush.append(CGPoint(x: 500, y: 300), force: 8, maximum: 4)
        #expect(heavy)
        #expect(brush.stroke.pressures == [0.25, 1])
        session.paint(brush.stroke)
        await session.waitForPreview()
        #expect(session.preview?.dataProvider?.data != before.dataProvider?.data)
        session.exportCopy()
        #expect(session.exporting)
        await Task.yield()
        await session.memoryWarning()
        #expect(session.preview == nil && session.suspended && !session.exporting && session.shareURL == nil)
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "Shares").path))
        await session.recover()
        #expect(session.preview != nil && !session.suspended)
        let shape = try #require(session.document.recipe.masks.first?.components.first?.shape)
        guard case let .brush(loaded) = shape else { Issue.record("Missing pressure mask"); return }
        #expect(loaded.strokes == [brush.stroke])
        session.exportCopy()
        session.cancelExport()
        await session.waitForExport()
        #expect(session.shareURL == nil && !session.exporting)
    }

    @Test func `brush mapping after rotation and split`() throws {
        for canvas in [
            CGSize(width: 320, height: 750),
            CGSize(width: 1024, height: 768),
            CGSize(width: 768, height: 1024),
        ] {
            var brush = PencilStroke(
                canvas: canvas,
                pixels: CGSize(width: 1200, height: 800),
                viewport: Viewport(scale: 2),
                crop: CropRect(left: 0.2, top: 0.1, right: 0.6, bottom: 0.9),
            )
            let center = brush.append(CGPoint(x: canvas.width / 2, y: canvas.height / 2), force: 2, maximum: 3)
            #expect(center)
            let point = try #require(brush.stroke.points.first)
            #expect(abs(point.x - 0.4) < 0.0001 && abs(point.y - 0.5) < 0.0001)
        }
    }
}

extension PhotoSessionTests {
    @Test func `rating and flag follow the photo across restarts`() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = PhotoSession(root: root)
        await session.open([Self.sample, Self.sample])
        #expect(session.photos.count == 2 && session.position == 0)
        session.judge(rating: 5)
        session.toggle(.pick)
        await session.select(1)
        #expect(session.document.metadata?.flag == nil && session.position == 1)
        session.judge(rating: 2)
        session.toggle(.reject)
        await session.select(2)
        #expect(session.position == 1)
        let restored = PhotoSession(root: root)
        await restored.resume()
        #expect(restored.position == 1 && restored.document.metadata?.rating == 2)
        #expect(restored.document.metadata?.flag == .reject)
        await restored.select(0)
        #expect(restored.position == 0 && restored.document.metadata?.rating == 5)
        #expect(restored.document.metadata?.flag == .pick)
        restored.toggle(.pick)
        #expect(restored.document.metadata?.flag == nil)
        restored.undo()
        #expect(restored.document.metadata?.flag == .pick)
        let files = restored.photos
        await restored.open([Self.sample, root.appending(path: "missing.ARW")])
        #expect(restored.error != nil && restored.photos == files)
        let directories = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        #expect(directories.filter { UUID(uuidString: $0.lastPathComponent) != nil }.count == 2)
    }

    @Test func `review fits compact width`() throws {
        for editing in [true, false] {
            let strip = ReviewStrip(session: PhotoSession(), editing: .constant(editing))
                .environment(\.locale, Locale(identifier: "zh-Hans")).fixedSize()
            let image = try #require(ImageRenderer(content: strip).cgImage)
            #expect(image.width <= 320 && image.height <= 60)
        }
    }
}

extension PhotoSessionTests {
    @Test func `crop look and share survive recovery`() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = PhotoSession(root: root)
        let sample = Self.sample.deletingLastPathComponent().appending(path: "QA02.ARW")
        let url = FileManager.default.fileExists(atPath: sample.path) ? sample : Self.sample
        await session.open(url)
        let original = try #require(session.image)
        session.crop(aspect: 1)
        session.choose(.vivid)
        session.edit { $0.recipe[.exposure] = 0.35 }
        await session.waitForPreview()
        let expected = session.document.recipe
        #expect(expected.baseLook.id == BuiltInBaseLook.vivid.rawValue && !expected.crop.isFull)
        await session.memoryWarning()
        await session.recover()
        #expect(session.document.recipe == expected)
        session.exportCopy()
        await session.waitForExport()
        #expect(session.error == nil)
        let copy = try #require(session.shareURL)
        #expect(copy != original)
        let source = try #require(CGImageSourceCreateWithURL(copy as CFURL, nil))
        let decoded = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(abs(decoded.width - decoded.height) <= 1 && max(decoded.width, decoded.height) == 2560)
        let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any])
        #expect(properties[kCGImagePropertyGPSDictionary as String] == nil)
        #expect(FileManager.default.contentsEqual(atPath: url.path, andPath: original.path))
        session.clearShare()
        #expect(!FileManager.default.fileExists(atPath: copy.path))
        session.crop(aspect: nil)
        #expect(session.document.recipe.crop.isFull)
        await session.waitForPreview()
    }
}
