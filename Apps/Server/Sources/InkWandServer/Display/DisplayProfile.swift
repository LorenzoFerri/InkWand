import Foundation
import InkWandCore

/// What the video stream may spend, decided by the transport it runs on.
///
/// USB looks like the cheap tunnel, but it runs through iproxy/usbmuxd, which
/// measured only ~5 MB/s of wire throughput — less than Wi-Fi delivers. At
/// 1920x1080 q0.60 the writer fell to ~12 fps while the pacer emitted 53/s, so
/// USB looked choppier than Wi-Fi despite the higher target rate. The USB
/// profile therefore starts at a frame size the tunnel can carry and lets the
/// streamer's adaptation (tuned on delivered frames) find the sustainable rate;
/// Wi-Fi keeps its modest profile and only a couple of captures run at once.
///
/// Both numbers are upper bounds, not targets: the iPad asks for what it wants and
/// this clamps the wish to what the link can realistically carry.
struct DisplayProfile: Equatable, Sendable {
    var maxWidth: Int
    var maxHeight: Int
    var framesPerSecond: Double
    var quality: Double
    /// Concurrent captures. Capture is bound by the compositor's frame cadence, so a
    /// single in-flight capture caps at ~30 fps; the pool is what reaches 60.
    var captureSlots: Int

    /// Measured on a 1920x1080 Hyprland output: one capture costs 16-33 ms of wall
    /// clock because it waits for a compositor frame, three in parallel sustain 60 fps
    /// at ~0.6 core of CPU, and 1600x900 q60 frames are ~120 KB each.
    ///
    /// USB runs one capture more than the frame rate needs: parallel captures finish out
    /// of order, and the spare slot keeps a demoted frame from having to wait for the
    /// next capture.
    static func forTransport(_ transport: String) -> DisplayProfile {
        switch transport.uppercased() {
        case "USB":
            return DisplayProfile(
                maxWidth: 1600,
                maxHeight: 1200,
                framesPerSecond: 45,
                quality: 0.50,
                captureSlots: 4
            )
        default:
            return DisplayProfile(
                maxWidth: 1600,
                maxHeight: 1200,
                framesPerSecond: 30,
                quality: 0.60,
                captureSlots: 2
            )
        }
    }

    /// Clamps the iPad's request to this profile.
    ///
    /// A request of 0 means "no preference" and keeps the profile value.
    func clamped(_ control: DisplayControl) -> DisplayProfile {
        DisplayProfile(
            maxWidth: control.maxWidth > 0
                ? max(Self.minimumWidth, min(maxWidth, Int(control.maxWidth.rounded())))
                : maxWidth,
            maxHeight: control.maxHeight > 0
                ? max(Self.minimumHeight, min(maxHeight, Int(control.maxHeight.rounded())))
                : maxHeight,
            framesPerSecond: control.framesPerSecond > 0
                ? max(1, min(framesPerSecond, control.framesPerSecond))
                : framesPerSecond,
            quality: control.quality > 0
                ? max(0.1, min(quality, control.quality))
                : quality,
            captureSlots: captureSlots
        )
    }

    /// One step down for a link that cannot keep up: quality first (it costs the most
    /// bytes per frame), then the frame rate.
    func degraded() -> DisplayProfile {
        var next = self
        if next.quality > Self.minimumQuality + 0.001 {
            next.quality = max(Self.minimumQuality, next.quality - 0.10)
        } else if next.framesPerSecond > Self.minimumFPS + 0.001 {
            next.framesPerSecond = max(Self.minimumFPS, next.framesPerSecond - 5)
        }
        return next
    }

    static let minimumWidth = 320
    static let minimumHeight = 240
    static let minimumQuality = 0.35
    static let minimumFPS = 10.0
}
