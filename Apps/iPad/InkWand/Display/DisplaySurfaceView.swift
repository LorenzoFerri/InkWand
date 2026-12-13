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
                // `resizable()` stretches the whole frame into the fixed rect.
                // A UIViewRepresentable UIImageView instead reported its intrinsic
                // size (the decoded frame's pixel size), overflowed the rect, and
                // the rounded clip centre-cropped the picture — twice.
                Image(uiImage: image)
                    .resizable()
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

