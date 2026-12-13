import Dispatch
import Foundation
import InkWandCore

/// Captures the mirrored monitor and pushes MJPEG frames to one tablet client.
///
/// One streamer exists per active session. It is created lazily when the iPad asks
/// for the graphics screen mode and is dropped as soon as the session ends.
///
/// Frames are produced by a small pool of concurrent captures instead of one capture
/// per tick. Capture cost is bound by the compositor's frame cadence (a single
/// in-flight capture tops out around 30 fps on a 60 Hz output), while the CPU cost per
/// frame is small enough that two or three in parallel reach the refresh rate.
final class DisplayStreamer: @unchecked Sendable {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "inkwand.display-streamer")
    private let captureQueue = DispatchQueue(
        label: "inkwand.display-capture",
        qos: .userInitiated,
        attributes: .concurrent
    )
    /// Droppable: video frames may be discarded when the link is busy.
    private let sendDisplayFrame: (InkMessage) -> Void
    /// Lossless: status and error messages must arrive.
    private let sendControl: (InkMessage) throws -> Void
    private let regionProvider: () -> DisplayRegion
    private let environment: [String: String]
    private let transportProfile: DisplayProfile
    private let regionRefreshInterval: TimeInterval = 5

    private var running = false
    private var control: DisplayControl?
    private var activeCaptures = 0
    private var sequence: UInt64 = 0
    private var lastSentSequence: UInt64 = 0
    private var lastStatsAt: Date = .distantPast
    private var framesSent: UInt64 = 0
    private var framesDropped: UInt64 = 0
    private var didReportFailure = false
    private var cachedRegion: DisplayRegion?
    private var regionResolvedAt: Date = .distantPast

    /// Quality actually in use, which may step down when the link cannot keep up.
    private var currentProfile: DisplayProfile
    private var tuningWindowStart = Date()
    private var tuningWindowSent: UInt64 = 0
    private var tuningBelowCount = 0

    init(
        transport: String,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        regionProvider: @escaping () -> DisplayRegion,
        sendDisplayFrame: @escaping (InkMessage) -> Void,
        sendControl: @escaping (InkMessage) throws -> Void
    ) {
        self.environment = environment
        self.regionProvider = regionProvider
        self.sendDisplayFrame = sendDisplayFrame
        self.sendControl = sendControl
        self.transportProfile = DisplayProfile.forTransport(transport)
        self.currentProfile = transportProfile
    }

    static func isEnabled(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        environment["INKWAND_DISPLAY_STREAM"] != "0"
    }

    /// The profile the stream is currently allowed to use.
    var effectiveProfile: DisplayProfile {
        lock.lock()
        defer { lock.unlock() }
        return currentProfile
    }

    func start(control: DisplayControl) {
        guard Self.isEnabled(environment: environment) else {
            ServerLog.info("display stream disabled (INKWAND_DISPLAY_STREAM=0)")
            return
        }
        lock.lock()
        self.control = control
        currentProfile = transportProfile.clamped(control)
        let shouldStart = !running
        running = true
        if shouldStart {
            // Re-resolve the monitor on every (re)start: the Krita window may have
            // moved to another screen since the last session.
            cachedRegion = nil
            didReportFailure = false
            tuningWindowStart = Date()
            tuningWindowSent = 0
            tuningBelowCount = 0
        }
        let profile = currentProfile
        lock.unlock()
        guard shouldStart else { return }

        let region = currentRegion()
        ServerLog.info(
            "display stream started (\(region.grimGeometry()) @ "
                + "\(Int(normalizedFPS(profile.framesPerSecond)))fps, "
                + "q\(String(format: "%.2f", profile.quality)), "
                + "\(profile.captureSlots) captures, transport \(transportProfile.maxWidth)x"
                + "\(transportProfile.maxHeight) cap)"
        )
        scheduleNext(after: 0)
    }

    func update(control: DisplayControl) {
        lock.lock()
        self.control = control
        currentProfile = transportProfile.clamped(control)
        let wasRunning = running
        if control.action == .stop {
            running = false
        }
        lock.unlock()
        if control.action == .stop, wasRunning {
            ServerLog.info("display stream stopped")
        }
    }

    func stop() {
        lock.lock()
        let wasRunning = running
        running = false
        control = nil
        lock.unlock()
        if wasRunning {
            ServerLog.info("display stream stopped")
        }
    }

    private func scheduleNext(after delay: TimeInterval) {
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.tick()
        }
    }

    private func tick() {
        lock.lock()
        let isRunning = running
        let profile = currentProfile
        lock.unlock()

        guard isRunning else { return }

        fillPipeline(profile: profile)
        adjustProfileIfNeeded(profile: profile)
        reportStatsIfDue()

        let interval = 1.0 / normalizedFPS(profile.framesPerSecond)
        scheduleNext(after: interval)
    }

    /// Tops the capture pool back up to its configured size.
    private func fillPipeline(profile: DisplayProfile) {
        lock.lock()
        let freeSlots = profile.captureSlots - activeCaptures
        if freeSlots > 0 {
            activeCaptures += freeSlots
        }
        let isRunning = running
        lock.unlock()

        guard isRunning, freeSlots > 0 else { return }
        for _ in 0..<freeSlots {
            captureQueue.async { [weak self] in
                self?.performCapture(profile: profile)
            }
        }
    }

    private func performCapture(profile: DisplayProfile) {
        defer { releaseCaptureSlot() }

        lock.lock()
        let isRunning = running
        lock.unlock()
        guard isRunning else { return }

        let sequence = nextSequence()
        let capturedAt = Date().timeIntervalSinceReferenceDate
        let region = currentRegion()

        do {
            guard region.isValid else { throw DisplayStreamerError.invalidRegion }
            guard let scaled = DisplayScaling.fit(
                region: region,
                maxWidth: profile.maxWidth,
                maxHeight: profile.maxHeight
            ) else {
                throw DisplayStreamerError.invalidRegion
            }
            let frame = try DisplayCapture.capture(
                capture: scaled,
                quality: profile.quality,
                environment: environment
            )
            deliver(frame: frame, sequence: sequence, capturedAt: capturedAt)
        } catch {
            reportFailure(error: error, region: region)
        }
    }

    /// Sends a finished frame unless a newer one already went out.
    private func deliver(frame: CapturedFrame, sequence: UInt64, capturedAt: Double) {
        lock.lock()
        let isNewest = sequence > lastSentSequence
        if isNewest {
            lastSentSequence = sequence
            framesSent += 1
        } else {
            framesDropped += 1
        }
        let isRunning = running
        lock.unlock()

        guard isNewest, isRunning else { return }
        sendDisplayFrame(.displayFrame(DisplayFrame(
            sequence: sequence,
            width: Double(frame.width),
            height: Double(frame.height),
            capturedAt: capturedAt,
            jpeg: frame.jpeg
        )))
    }

    private func releaseCaptureSlot() {
        lock.lock()
        activeCaptures = max(0, activeCaptures - 1)
        lock.unlock()
    }

    /// Steps quality, then frame rate, down while the link falls short of the target.
    ///
    /// Only used as a safety net: the profile already keeps Wi-Fi modest. Several
    /// consecutive bad windows are required so a single stall does not change anything.
    private func adjustProfileIfNeeded(profile: DisplayProfile) {
        lock.lock()
        let elapsed = Date().timeIntervalSince(tuningWindowStart)
        guard elapsed >= 2.0 else {
            lock.unlock()
            return
        }
        let sentInWindow = framesSent - tuningWindowSent
        tuningWindowSent = framesSent
        tuningWindowStart = Date()
        let achievedFPS = Double(sentInWindow) / elapsed
        let isRunning = running
        let degradedProfile = currentProfile.degraded()
        if achievedFPS < profile.framesPerSecond * 0.6, isRunning {
            tuningBelowCount += 1
        } else {
            tuningBelowCount = 0
        }
        let shouldDegrade = tuningBelowCount >= 3 && degradedProfile != currentProfile
        if shouldDegrade {
            currentProfile = degradedProfile
            tuningBelowCount = 0
        }
        let next = currentProfile
        lock.unlock()

        guard shouldDegrade else { return }
        ServerLog.info(
            "display stream adapting: \(Int(achievedFPS))fps of "
                + "\(Int(profile.framesPerSecond)) -> q\(String(format: "%.2f", next.quality)) "
                + "\(Int(next.framesPerSecond))fps"
        )
        try? sendControl(.displayStatus(DisplayStatus(
            streaming: true,
            message: "Qualität angepasst"
        )))
    }

    /// Resolves the mirrored monitor lazily. `regionProvider` shells out to
    /// `hyprctl`, so it must never run once per frame or while holding the lock.
    private func currentRegion() -> DisplayRegion {
        lock.lock()
        let cached = cachedRegion
        let resolvedAt = regionResolvedAt
        lock.unlock()

        if let cached, Date().timeIntervalSince(resolvedAt) < regionRefreshInterval {
            return cached
        }

        let fresh = regionProvider()
        lock.lock()
        cachedRegion = fresh
        regionResolvedAt = Date()
        lock.unlock()
        return fresh
    }

    private func nextSequence() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        sequence &+= 1
        return sequence
    }

    private func reportFailure(error: Error, region: DisplayRegion) {
        lock.lock()
        let shouldReport = !didReportFailure
        didReportFailure = true
        running = false
        lock.unlock()
        guard shouldReport else { return }

        ServerLog.info("display stream capture failed: \(error)")
        try? sendControl(.displayStatus(DisplayStatus(
            streaming: false,
            sourceX: Double(region.x),
            sourceY: Double(region.y),
            sourceWidth: Double(region.width),
            sourceHeight: Double(region.height),
            message: "Capture fehlgeschlagen: \(error)"
        )))
    }

    private func reportStatsIfDue() {
        lock.lock()
        let now = Date()
        let isDue = now.timeIntervalSince(lastStatsAt) >= 5
        let sent = framesSent
        let dropped = framesDropped
        let profile = currentProfile
        if isDue {
            lastStatsAt = now
            tuningWindowSent = framesSent
        }
        lock.unlock()

        guard isDue else { return }
        ServerLog.info(
            "display frame stats sent=\(sent) dropped=\(dropped) "
                + "q\(String(format: "%.2f", profile.quality)) "
                + "\(Int(profile.framesPerSecond))fps"
        )
    }

    private func normalizedFPS(_ fps: Double) -> Double {
        min(60, max(1, fps.isFinite ? fps : 15))
    }
}
