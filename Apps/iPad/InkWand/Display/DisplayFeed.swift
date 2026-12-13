import InkWandCore
import UIKit

/// High-frequency state of the video feed.
///
/// Deliberately separate from `TabletConnection`: the image changes up to 60 times
/// per second, and publishing that through the connection invalidated the whole
/// SwiftUI scene (control deck, banners, settings) on every frame. Only
/// `DisplaySurfaceView` observes this object; the rest of the UI is untouched by
/// the stream.
final class DisplayFeed: ObservableObject {
    @Published private(set) var image: UIImage?
    @Published private(set) var status: DisplayStatus?

    /// Presented frames since the stream started. Not published - it changes on
    /// every frame and nothing in the deck needs it live.
    private(set) var frameCount: UInt64 = 0
    /// Frames per second over the last measurement window. Not published either;
    /// auto-tuning reads it inside the connection.
    private(set) var framesPerSecond: Double = 0

    /// Swaps in a frame. Main thread only.
    func present(image newImage: UIImage, frameCount newFrameCount: UInt64, framesPerSecond newFPS: Double) {
        image = newImage
        frameCount = newFrameCount
        framesPerSecond = newFPS
    }

    /// Main thread only.
    func apply(status newStatus: DisplayStatus?) {
        status = newStatus
    }

    /// Main thread only.
    func clear() {
        image = nil
        status = nil
        frameCount = 0
        framesPerSecond = 0
    }
}
