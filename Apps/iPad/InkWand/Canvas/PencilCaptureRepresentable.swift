import SwiftUI

struct PencilCaptureRepresentable: UIViewRepresentable {
    let connection: TabletConnection
    let controlsPosition: ControlsPosition
    let reservesControlDeckSpace: Bool
    let isDisplayMode: Bool
    var displayAspectRatio: CGFloat = SurfaceGeometry.defaultAspectRatio

    func makeUIView(context: Context) -> PencilSurfaceView {
        let view = PencilSurfaceView()
        view.connection = connection
        view.controlsPosition = controlsPosition
        view.reservesControlDeckSpace = reservesControlDeckSpace
        view.isDisplayMode = isDisplayMode
        view.displayAspectRatio = displayAspectRatio
        return view
    }

    func updateUIView(_ uiView: PencilSurfaceView, context: Context) {
        uiView.connection = connection
        uiView.controlsPosition = controlsPosition
        uiView.reservesControlDeckSpace = reservesControlDeckSpace
        uiView.isDisplayMode = isDisplayMode
        uiView.displayAspectRatio = displayAspectRatio
    }
}
