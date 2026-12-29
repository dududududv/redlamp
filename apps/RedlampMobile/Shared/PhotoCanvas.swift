import SwiftUI

struct PhotoCanvas: View {
    let image: CGImage
    @Binding var viewport: Viewport
    var step: (Int) -> Void = { _ in }
    @GestureState private var pinch: MagnifyGesture.Value?
    @GestureState private var drag = CGSize.zero

    var body: some View {
        GeometryReader { proxy in
            let canvas = proxy.size
            let fit = Viewport.fit(CGSize(width: image.width, height: image.height), in: canvas)
            let current = transform(pinch, drag, fit, canvas)
            Image(decorative: image, scale: 1)
                .resizable().frame(width: fit.width, height: fit.height)
                .scaleEffect(current.scale).offset(current.offset)
                .frame(width: canvas.width, height: canvas.height)
                .clipped().contentShape(Rectangle())
                .gesture(MagnifyGesture().updating($pinch) { value, state, _ in state = value }
                    .onEnded { viewport = transform($0, .zero, fit, canvas) })
                .simultaneousGesture(DragGesture().updating($drag) { value, state, _ in state = value.translation }
                    .onEnded {
                        if viewport.scale == 1, pinch == nil, abs($0.translation.width) > 48,
                           abs($0.translation.width) > 1.5 * abs($0.translation.height) {
                            step($0.translation.width < 0 ? 1 : -1)
                        } else {
                            viewport = transform(nil, $0.translation, fit, canvas)
                        }
                    })
                .onTapGesture(count: 2) { viewport = viewport.scale > 1 ? Viewport() : Viewport(scale: 2) }
                .onChange(of: canvas) { viewport = transform(nil, .zero, fit, canvas) }
                .accessibilityElement().accessibilityLabel("照片")
                .accessibilityValue("\(Int(current.scale * 100))%")
        }
    }

    private func transform(
        _ pinch: MagnifyGesture.Value?,
        _ drag: CGSize,
        _ fit: CGSize,
        _ canvas: CGSize,
    ) -> Viewport {
        let focus = pinch?.startAnchor ?? .center
        return viewport.transformed(
            magnification: pinch?.magnification ?? 1,
            anchor: CGPoint(
                x: (focus.x - 0.5) * canvas.width,
                y: (focus.y - 0.5) * canvas.height,
            ),
            drag: drag,
            image: fit,
            canvas: canvas,
        )
    }
}
