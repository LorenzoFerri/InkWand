import CoreGraphics
import UIKit

/// Geometry shared by the pen surface and the streamed video.
///
/// Both have to use the exact same rectangle. The pen reports normalised
/// coordinates across that rectangle and the server maps them across the captured
/// screen region, so any difference between the two rectangles shows up as the
/// stroke landing offset from the pen tip.
enum SurfaceGeometry {
    static let outerPadding: CGFloat = 16
    static let controlDeckReservedHeight: CGFloat = 92
    static let defaultAspectRatio: CGFloat = 16.0 / 9.0

    /// The drawable area inside `bounds`: a centred box with `aspectRatio`, inset by
    /// the outer padding and, optionally, kept clear of the control deck.
    static func contentRect(
        in bounds: CGRect,
        aspectRatio: CGFloat,
        reservesControlDeckSpace: Bool = false,
        controlsPosition: ControlsPosition = .top,
        safeAreaInsets: UIEdgeInsets = .zero
    ) -> CGRect {
        let availableBounds = bounds.insetBy(dx: outerPadding, dy: outerPadding)
        guard availableBounds.width > 0, availableBounds.height > 0 else { return .zero }

        let targetAspect = aspectRatio > 0 ? aspectRatio : defaultAspectRatio

        let controlSafeInset = switch controlsPosition {
        case .top:
            safeAreaInsets.top
        case .bottom:
            safeAreaInsets.bottom
        }
        let reservedControls = reservesControlDeckSpace
            ? min(controlDeckReservedHeight + controlSafeInset, availableBounds.height * 0.30)
            : 0
        let reservedInsets: UIEdgeInsets = switch controlsPosition {
        case .top:
            UIEdgeInsets(top: reservedControls, left: 0, bottom: 0, right: 0)
        case .bottom:
            UIEdgeInsets(top: 0, left: 0, bottom: reservedControls, right: 0)
        }
        let contentBounds = availableBounds.inset(by: reservedInsets)
        guard contentBounds.width > 0, contentBounds.height > 0 else { return .zero }

        let currentAspect = contentBounds.width / contentBounds.height
        if currentAspect < targetAspect {
            let height = contentBounds.width / targetAspect
            let y = reservedControls > 0
                ? (controlsPosition == .top ? contentBounds.minY : contentBounds.maxY - height)
                : contentBounds.minY + (contentBounds.height - height) / 2
            return CGRect(
                x: contentBounds.minX,
                y: y,
                width: contentBounds.width,
                height: height
            )
        }

        let width = contentBounds.height * targetAspect
        return CGRect(
            x: contentBounds.minX + (contentBounds.width - width) / 2,
            y: contentBounds.minY,
            width: width,
            height: contentBounds.height
        )
    }
}
