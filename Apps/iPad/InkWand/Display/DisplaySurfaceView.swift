import InkWandCore
import SwiftUI
import UIKit

/// Renders the streamed screen.
///
/// The view is placed on the exact rectangle the pen surface uses, so a stroke
/// lands under the pen tip. Frames arrive as already-decoded `CGImage`s and are
/// swapped into a `UIImageView` layer without SwiftUI re-layout.
struct DisplaySurfaceView: View {
    @ObservedObject var feed: DisplayFeed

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
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
        .clipped()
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
        view.contentMode = .scaleAspectFit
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
}
