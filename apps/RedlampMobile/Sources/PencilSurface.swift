import RedlampEngineAPI
import SwiftUI
import UIKit

struct PencilSurface: UIViewRepresentable {
    let pixels: CGSize
    let viewport: Viewport
    let crop: CropRect
    let commit: (BrushStroke) -> Void

    func makeUIView(context _: Context) -> StrokeView {
        let view = StrokeView()
        view.isOpaque = false
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ view: StrokeView, context _: Context) {
        view.configuration = self
    }

    final class StrokeView: UIView {
        var configuration: PencilSurface?
        private var pending: PencilStroke?
        private var trace = UIBezierPath()

        override func touchesBegan(_ touches: Set<UITouch>, with _: UIEvent?) {
            guard let touch = touches.first, touch.type == .pencil, let configuration else { return }
            pending = PencilStroke(
                canvas: bounds.size,
                pixels: configuration.pixels,
                viewport: configuration.viewport,
                crop: configuration.crop,
            )
            collect(touch)
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard let touch = touches.first, touch.type == .pencil else { return }
            for sample in event?.coalescedTouches(for: touch) ?? [touch] {
                collect(sample)
            }
        }

        private func collect(_ touch: UITouch) {
            guard pending?.canvas == bounds.size else { clear(); return }
            let point = touch.preciseLocation(in: self)
            guard pending?.append(point, force: touch.force, maximum: touch.maximumPossibleForce) == true
            else { return }
            if trace.isEmpty {
                trace.move(to: point)
            } else {
                trace.addLine(to: point)
            }
            setNeedsDisplay()
        }

        override func touchesEnded(_: Set<UITouch>, with _: UIEvent?) {
            defer { clear() }
            guard let pending, pending.canvas == bounds.size, !pending.stroke.points.isEmpty else { return }
            configuration?.commit(pending.stroke)
        }

        override func touchesCancelled(_: Set<UITouch>, with _: UIEvent?) {
            clear()
        }

        private func clear() {
            pending = nil
            trace.removeAllPoints()
            setNeedsDisplay()
        }

        override func draw(_: CGRect) {
            UIColor.systemOrange.withAlphaComponent(0.75).setStroke()
            trace.lineWidth = 4
            trace.lineCapStyle = .round
            trace.stroke()
        }
    }
}
