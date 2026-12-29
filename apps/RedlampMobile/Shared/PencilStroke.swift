import CoreGraphics
import RedlampEngineAPI

/// Invert the current aspect fit, viewport and crop before persisting oriented image coordinates.
struct PencilStroke {
    var stroke = BrushStroke(points: [], size: 0.035, feather: 65)
    let canvas: CGSize
    let pixels: CGSize
    let viewport: Viewport
    let crop: CropRect

    @discardableResult
    mutating func append(_ location: CGPoint, force: CGFloat, maximum: CGFloat) -> Bool {
        let fit = Viewport.fit(pixels, in: canvas)
        guard fit.width > 0, fit.height > 0, force.isFinite, maximum > 0, maximum.isFinite else { return false }
        let x = 0.5 + (location.x - canvas.width / 2 - viewport.offset.width) / (fit.width * viewport.scale)
        let y = 0.5 + (location.y - canvas.height / 2 - viewport.offset.height) / (fit.height * viewport.scale)
        guard (0 ... 1).contains(x), (0 ... 1).contains(y) else { return false }
        stroke.points.append(ImagePoint(x: crop.left + x * crop.width, y: crop.top + y * crop.height))
        stroke.pressures.append(min(1, max(0, force / maximum)))
        return true
    }
}
