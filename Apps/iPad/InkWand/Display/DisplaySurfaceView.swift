import InkWandCore
import SwiftUI
import UIKit

/// Renders the streamed screen inside the tablet rectangle.
///
/// The frame is stretched into exactly the rectangle the pen surface uses in
/// graphics-tablet mode (`size` comes from the same `SurfaceGeometry.contentRect`
/// call), and the view is sized by it explicitly — never full-bleed. The computer's
/// screen is squashed into the tablet-shaped area on purpose: the pen maps `0...1`
/// across that rectangle and the server maps it across the captured screen, so
/// stretching keeps a stroke under the pen tip whatever aspect ratio the computer
/// has. The rounded border matches the tablet surface's active-area outline, so
/// the video sits visibly inside the same tablet-shaped area in both modes.
struct DisplaySurfaceView: View {
    @ObservedObject var feed: DisplayFeed
    let size: CGSize

    var body: some View {
        ZStack {
            Color.black

            if let image = feed.image {
                DisplayImageRenderView(image: image)
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "rectangle.on.rectangle")
                        .font(.system(size: 28, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.35))
                    Text(placeholderText)
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(.white.opacity(0.62))
                        .multilineTextAlignment(.center)
                }
                .padding(24)
            }
        }
        .frame(width: size.width, height: size.height)
        .background(Color.black)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(Color.white.opacity(0.18), lineWidth: 1)
        )
    }

    private var placeholderText: String {
        if let message = feed.status?.message, !message.isEmpty {
            return message
        }
        return L("Waiting for image…")
    }
}

/// `UIImageView` behind the feed: swapping `image` only changes layer contents, so
/// a new frame costs no SwiftUI layout pass.
private struct DisplayImageRenderView: UIViewRepresentable {
    let image: UIImage

    func makeUIView(context: Context) -> UIImageView {
        let view = UIImageView()
        view.contentMode = .scaleToFill
        view.backgroundColor = .black
        view.clipsToBounds = true
        view.layer.actions = [
            "contents": NSNull(),
            "bounds": NSNull(),
            "position": NSNull(),
        ]
        view.image = image
        return view
    }

    func updateUIView(_ uiView: UIImageView, context: Context) {
        guard uiView.image !== image else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        uiView.image = image
        CATransaction.commit()
    }

    /// Report the size SwiftUI proposed (the tablet rectangle), not the image's
    /// intrinsic size. Without this the `UIImageView` sizes to the decoded frame
    /// (e.g. 1600×900 pt), overflows the rectangle, and the rounded clip crops
    /// the outer parts of the picture away centre-crop style.
    func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiView: UIImageView,
        context: Context
    ) -> CGSize {
        CGSize(
            width: proposal.width ?? uiView.bounds.width,
            height: proposal.height ?? uiView.bounds.height
        )
    }
}
