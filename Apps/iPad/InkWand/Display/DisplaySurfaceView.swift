import InkWandCore
import SwiftUI
import UIKit

/// Renders the streamed screen.
///
/// The view covers the exact rectangle the pen surface uses, and the frame is
/// stretched into it (`scaleToFill`). The computer's screen is squashed into the
/// tablet-shaped area on purpose: the pen maps `0...1` across that rectangle and the
/// server maps it across the captured screen, so stretching keeps a stroke under the
/// pen tip whatever aspect ratio the computer has.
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
}
