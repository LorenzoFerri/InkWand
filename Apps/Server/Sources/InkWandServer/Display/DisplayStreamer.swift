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
/// frame is small enough that three or four in parallel reach the refresh rate.
///
/// Completions are *not* sent in capture order. Parallel captures finish out of order,
/// so a streamer that only accepts the highest sequence at capture **start** throws
/// away a third of the finished frames on USB (measured: 60 captures/s, 45 sent/s).
/// Instead every finished frame replaces the pending one and a pacer sends the newest
/// at the profile's frame rate.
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
    /// Frames the socket writer threw away because it was still busy. Diagnostics only.
    private let socketDrops: () -> UInt64
    /// Frames the socket writer actually wrote. The adaptation tunes against this:
    /// over the USB tunnel (iproxy) the writer falls far behind the pacer, and
    /// tuning against the pacer's emit count never notices (measured: 53 emitted/s
    /// vs ~12 written/s, with the stream staying at 60 fps q0.60).
    private let deliveredFrames: () -> UInt64
    private let environment: [String: String]
    private let transportProfile: DisplayProfile
    private let regionRefreshInterval: TimeInterval = 5

    private var running = false
    private var control: DisplayControl?
    private var activeCaptures = 0
    /// Completion order, not capture start: only finished frames can be sent.
    private var sequence: UInt64 = 0
    private var pendingFrame: PendingDisplayFrame?
    private var lastSentAt: Date = .distantPast
    private var drainScheduled = false
    private var lastStatsAt: Date = .distantPast
    private var framesSent: UInt64 = 0
    /// A finished frame was replaced by an even newer one before it could be sent.
    private var framesReplaced: UInt64 = 0
    private var didReportFailure = false
    private var cachedRegion: DisplayRegion?
    private var regionResolvedAt: Date = .distantPast

    /// Quality actually in use, which may step down when the link cannot keep up.
    private var currentProfile: DisplayProfile
    private var tuningWindowStart = Date()
    private var tuningWindowSent: UInt64 = 0
    private var tuningWindowDelivered: UInt64 = 0
    private var tuningWindowDrops: UInt64 = 0
    private var tuningBelowCount = 0

    private struct PendingDisplayFrame {
        var sequence: UInt64
        var jpeg: Data
        var width: Int
        var height: Int
        var capturedAt: Double
    }

    init(
        transport: String,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        regionProvider: @escaping () -> DisplayRegion,
        sendDisplayFrame: @escaping (InkMessage) -> Void,
        sendControl: @escaping (InkMessage) throws -> Void,
        socketDrops: @escaping () -> UInt64 = { 0 },
        deliveredFrames: @escaping () -> UInt64 = { 0 }
    ) {
        self.environment = environment
        self.regionProvider = regionProvider
        self.sendDisplayFrame = sendDisplayFrame
        self.sendControl = sendControl
        self.socketDrops = socketDrops
        self.deliveredFrames = deliveredFrames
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
            pendingFrame = nil
            lastSentAt = .distantPast
            tuningWindowStart = Date()
            tuningWindowSent = framesSent
            tuningWindowDelivered = deliveredFrames()
            tuningWindowDrops = socketDrops()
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
            pendingFrame = nil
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
        pendingFrame = nil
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
            accept(frame: frame, capturedAt: capturedAt)
        } catch {
            reportFailure(error: error, region: region)
        }
    }

    /// Hands a finished frame to the serial queue that owns the send state.
    private func accept(frame: CapturedFrame, capturedAt: Double) {
        queue.async { [weak self] in
            self?.store(frame: frame, capturedAt: capturedAt)
        }
    }

    private func store(frame: CapturedFrame, capturedAt: Double) {
        lock.lock()
        guard running else {
            lock.unlock()
            return
        }
        sequence &+= 1
        if pendingFrame != nil {
            // A newer frame arrived before the pacer could send the previous one.
            framesReplaced += 1
        }
        pendingFrame = PendingDisplayFrame(
            sequence: sequence,
            jpeg: frame.jpeg,
            width: frame.width,
            height: frame.height,
            capturedAt: capturedAt
        )
        lock.unlock()

        if let ready = takePending(force: false) {
            emit(ready)
        }
    }

    /// Takes the newest finished frame if the pacer is due, otherwise schedules itself
    /// for the moment it becomes due.
    private func takePending(force: Bool) -> PendingDisplayFrame? {
        lock.lock()
        guard running, let pending = pendingFrame else {
            lock.unlock()
            return nil
        }
        let now = Date()
        let interval = 1.0 / normalizedFPS(currentProfile.framesPerSecond)
        let due = lastSentAt.addingTimeInterval(interval)
        if !force, now < due {
            if !drainScheduled {
                drainScheduled = true
                let delay = due.timeIntervalSince(now)
                lock.unlock()
                queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self else { return }
                    self.lock.lock()
                    self.drainScheduled = false
                    self.lock.unlock()
                    if let ready = self.takePending(force: true) {
                        self.emit(ready)
                    }
                }
                return nil
            }
            lock.unlock()
            return nil
        }
        pendingFrame = nil
        lastSentAt = now
        framesSent += 1
        lock.unlock()
        return pending
    }

    private func emit(_ frame: PendingDisplayFrame) {
        sendDisplayFrame(.displayFrame(DisplayFrame(
            sequence: frame.sequence,
            width: Double(frame.width),
            height: Double(frame.height),
            capturedAt: frame.capturedAt,
            jpeg: frame.jpeg
        )))
    }

    private func releaseCaptureSlot() {
        lock.lock()
        activeCaptures = max(0, activeCaptures - 1)
        let profile = currentProfile
        let isRunning = running
        lock.unlock()

        // Refill right away instead of waiting for the next tick: at 60 fps the tick
        // interval is as long as the gap between completions and would drain the pool.
        guard isRunning else { return }
        queue.async { [weak self] in
            self?.fillPipeline(profile: profile)
        }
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
        let deliveredNow = deliveredFrames()
        let dropsNow = socketDrops()
        let sentInWindow = framesSent - tuningWindowSent
        let deliveredInWindow = deliveredNow - tuningWindowDelivered
        let droppedInWindow = dropsNow - tuningWindowDrops
        tuningWindowSent = framesSent
        tuningWindowDelivered = deliveredNow
        tuningWindowDrops = dropsNow
        tuningWindowStart = Date()
        // What the iPad actually receives, not what the pacer emitted: over USB
        // the socket writer is the bottleneck and the pacer cannot see it.
        let achievedFPS = Double(deliveredInWindow) / elapsed
        let dropRatio = sentInWindow > 0
            ? Double(droppedInWindow) / Double(sentInWindow)
            : 0
        let isRunning = running
        let degradedProfile = currentProfile.degraded()
        if achievedFPS < profile.framesPerSecond * 0.6, isRunning {
            tuningBelowCount += 1
        } else {
            tuningBelowCount = 0
        }
        // A queue replacing frames wholesale (drop ratio over 15%) is losing
        // smoothness right now; step down this window, so the stream converges
        // through the USB tunnel's throughput instead of staying choppy.
        let shouldDegrade = (tuningBelowCount >= 2 || dropRatio > 0.15)
            && degradedProfile != currentProfile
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

    private func reportFailure(error: Error, region: DisplayRegion) {
        lock.lock()
        let shouldReport = !didReportFailure
        didReportFailure = true
        running = false
        pendingFrame = nil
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
        let replaced = framesReplaced
        let profile = currentProfile
        if isDue {
            lastStatsAt = now
        }
        lock.unlock()

        guard isDue else { return }
        let socketDropCount = socketDrops()
        let deliveredCount = deliveredFrames()
        ServerLog.info(
            "display frame stats sent=\(sent) delivered=\(deliveredCount) replaced=\(replaced) socketDropped=\(socketDropCount) "
                + "q\(String(format: "%.2f", profile.quality)) "
                + "\(Int(profile.framesPerSecond))fps"
        )
    }

    private func normalizedFPS(_ fps: Double) -> Double {
        min(60, max(1, fps.isFinite ? fps : 15))
    }
}
