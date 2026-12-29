import AppKit

/// The photos the loupe, Compare and Survey show in a window, for the regression suite: where each is drawn and the
/// image drawn there, found by the identifier its view carries (`library.loupe`, `library.compare.select`,
/// `survey.<name>`, and a version's `survey.<name>:<version name>`).
@_spi(Harness) public enum LibraryPhotoFrames {
    /// The views read each photo's size from its own header, as they do for a folder the library hasn't indexed yet,
    /// which the library takes over before a check could find it listed.
    @MainActor public static var readsHeaders = false

    public struct Shown: Sendable, Equatable, CustomStringConvertible {
        public let filename: String?
        /// A preview or the full photo has replaced any temporary thumbnail.
        public let ready: Bool
        /// Where the photo is drawn in its view, in points.
        public let frame: CGRect
        /// The image drawn there, in pixels.
        public let contents: CGImage?
        public var image: CGSize? {
            contents.map { CGSize(width: $0.width, height: $0.height) }
        }

        /// The photo's size in pixels as the view has it, from the index or the photo's header.
        public let pixelSize: CGSize?
        /// The image is the library's render of the photo's edit.
        public let showsEdit: Bool
        /// At 1:1: the image is the photo itself.
        public let showsFullPhoto: Bool
        /// The selected RAW has replaced its camera JPEG with sensor pixels.
        public var showsRawPreview = false

        public var description: String {
            func size(_ size: CGSize?) -> String {
                size.map { "\(Int($0.width.rounded())) × \(Int($0.height.rounded()))" } ?? "none"
            }
            return "drawn at \(size(frame.size)) points, the image \(size(image)) pixels, the photo \(size(pixelSize))"
                + (showsEdit ? ", its edit" : "") + (showsFullPhoto ? ", the photo itself" : "")
        }
    }

    @MainActor public static func shown(_ identifier: String, in window: NSWindow) -> Shown? {
        func search(_ view: NSView) -> Shown? {
            guard !view.isHidden, view.alphaValue > 0 else { return nil }
            if view.accessibilityIdentifier() == identifier {
                if let loupe = view as? LibraryLoupeView {
                    return Shown(
                        filename: loupe.accessibilityLabel(), ready: loupe.showsPreview || loupe.showsFullPhoto,
                        frame: loupe.photoFrame, contents: loupe.image, pixelSize: loupe.pixelSize,
                        showsEdit: loupe.shownEdit != nil, showsFullPhoto: loupe.showsFullPhoto,
                        showsRawPreview: loupe.showsRawPreview,
                    )
                }
                if let photo = view as? ComparePhotoView {
                    return Shown(
                        filename: photo.address?.url.lastPathComponent,
                        ready: photo.shownEdge > 0 || photo.showsFullPhoto,
                        frame: photo.photoFrame, contents: photo.image, pixelSize: photo.pixelSize,
                        showsEdit: photo.shownEdit != nil, showsFullPhoto: photo.showsFullPhoto,
                    )
                }
            }
            return view.subviews.lazy.compactMap(search).first
        }
        return (window.contentView?.superview ?? window.contentView).flatMap(search)
    }
}
