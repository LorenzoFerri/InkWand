import Dispatch
import Foundation
import InkWandCore

final class TabletSessionCoordinator: @unchecked Sendable {
    struct SessionStatus: Equatable {
        var isConnected: Bool
        var deviceName: String?
        var transport: String?

        static let disconnected = SessionStatus(isConnected: false, deviceName: nil, transport: nil)
    }

    private let lock = NSLock()
    /// Display setup shells out to the compositor and runs the streamer, so it must
    /// never execute while `lock` is held (NSLock is not recursive).
    private let displayControlQueue = DispatchQueue(label: "inkwand.display-control")
    private let mapper = TabletMapper()
    private let device: PenInputDevice
    private let padDevice: PadInputDevice
    private let touchDevice: TouchInputDevice
    private let inputMapper: DesktopInputMapper
    private let authenticator: TabletSessionAuthenticator
    private let verbose: Bool
    private let stalePenReleaseMinimumAge: TimeInterval = 0.05
    private let inputSettleDelay: TimeInterval = 0.015
    private var activeSessionID = UUID()
    private var activeTransport = "none"
    private var activeDeviceName: String?
    private var didReceiveHello = false
    private var activeTool: PencilTool?
    /// `true` while the Krita plugin owns the pen/eraser state. The virtual stylus
    /// then stays a pen, so the native eraser tip cannot flip the same switch again.
    private var kritaOwnsTool = false
    private var inputCounters = InputCounters()
    private var sampleTiming = PenSampleTimingDiagnostics()
    private var sessionIsActive = false
    private let kritaBridge: KritaPadBridge?
    var displayStreamerForTesting: DisplayStreamer? { lock.withLock { displayStreamer } }
    private var displayStreamer: DisplayStreamer?
    var activeModeForTesting: DeviceMode { lock.withLock { activeMode } }
    private var activeMode: DeviceMode = .graphicsTablet

    init(
        device: PenInputDevice,
        padDevice: PadInputDevice,
        touchDevice: TouchInputDevice,
        inputMapper: DesktopInputMapper,
        authenticator: TabletSessionAuthenticator,
        kritaBridge: KritaPadBridge? = nil,
        verbose: Bool
    ) {
        self.device = device
        self.padDevice = padDevice
        self.touchDevice = touchDevice
        self.inputMapper = inputMapper
        self.authenticator = authenticator
        self.kritaBridge = kritaBridge
        self.verbose = verbose
    }

    var onSessionStatusChanged: (() -> Void)?

    var maxX: Int32 { mapper.maxX }
    var maxY: Int32 { mapper.maxY }
    var maxPressure: Int32 { mapper.maxPressure }
    var hasActiveTabletSession: Bool { lock.withLock { sessionIsActive } }
    var sessionStatus: SessionStatus {
        lock.withLock {
            guard sessionIsActive else {
                return .disconnected
            }

            return SessionStatus(
                isConnected: true,
                deviceName: activeDeviceName,
                transport: activeTransport
            )
        }
    }

    @discardableResult
    func runSession(_ client: TabletClient, transport: String) -> Bool {
        var sessionID: UUID?
        var isAuthenticated = false
        defer {
            stopDisplayStreamLocked(reason: nil)
            lock.lock()
            lock.unlock()
        }

        do {
            try client.readMessages { [weak self] message in
                guard let self else { return }

                if !isAuthenticated {
                    isAuthenticated = try self.authenticator.handlePreflight(message, client: client)
                    if !isAuthenticated, self.verbose {
                        ServerLog.info("rejected unauthenticated \(transport) message")
                    }
                    return
                }

                if case let .hello(hello) = message, sessionID == nil {
                    sessionID = self.beginSession(deviceName: hello.deviceName, transport: transport)
                    self.activateDisplayModeIfNeeded(hello: hello, client: client)
                }

                guard let activeSessionID = sessionID else {
                    if self.verbose {
                        ServerLog.info("ignoring \(transport) message before hello")
                    }
                    return
                }

                try self.handle(message, sessionID: activeSessionID, transport: transport, client: client)
            }
        } catch {
            if verbose, sessionID != nil {
                ServerLog.info("\(transport) session ended: \(error)")
            }
        }

        client.close()
        if let sessionID {
            endSession(sessionID)
            return true
        }

        return false
    }

    func releaseAndDestroy() {
        lock.lock()
        defer { lock.unlock() }
        _ = try? device.release(timestamp: 0)
        try? padDevice.release()
        try? touchDevice.release(timestamp: 0)
        device.destroy()
        padDevice.destroy()
        touchDevice.destroy()
    }

    private func beginSession(deviceName: String, transport: String) -> UUID {
        lock.lock()
        activeSessionID = UUID()
        activeTransport = transport
        activeDeviceName = deviceName
        didReceiveHello = false
        inputCounters = InputCounters()
        sampleTiming = PenSampleTimingDiagnostics()
        sessionIsActive = true
        _ = try? device.release(timestamp: 0)
        try? padDevice.release()
        try? touchDevice.release(timestamp: 0)
        activeTool = nil
        kritaOwnsTool = false
        activeMode = .graphicsTablet
        let sessionID = activeSessionID
        lock.unlock()

        ServerLog.info("Accepted \(transport) tablet session.")
        onSessionStatusChanged?()
        return sessionID
    }

    private func endSession(_ sessionID: UUID) {
        stopDisplayStreamLocked(reason: nil)
        lock.lock()
        guard sessionID == activeSessionID else {
            lock.unlock()
            return
        }

        _ = try? device.release(timestamp: 0)
        try? padDevice.release()
        try? touchDevice.release(timestamp: 0)
        logSessionSummary()
        didReceiveHello = false
        activeTransport = "none"
        activeDeviceName = nil
        activeTool = nil
        kritaOwnsTool = false
        activeMode = .graphicsTablet
        sessionIsActive = false
        lock.unlock()

        ServerLog.info("Tablet session disconnected.")
        onSessionStatusChanged?()
    }

    private func handle(_ message: InkMessage, sessionID: UUID, transport: String, client: TabletClient) throws {
        lock.lock()
        defer { lock.unlock() }

        guard sessionID == activeSessionID else {
            return
        }

        switch message {
        case .authRequest, .authResponse, .pairingRequest, .pairingResponse, .encrypted:
            if verbose {
                ServerLog.info("ignoring \(transport) auth message after session activation")
            }

        case let .hello(hello):
            guard hello.protocolVersion == inkWandProtocolVersion else {
                throw ServerError.unsupportedProtocolVersion(hello.protocolVersion)
            }
            didReceiveHello = true
            ServerLog.info("Connected to \(hello.deviceName) via \(transport) (\(Int(hello.canvasWidth))x\(Int(hello.canvasHeight))).")
            // A repeated hello is how the iPad reports a mode switch mid-session.
            // The stream lifecycle must follow it, but stream teardown takes the
            // state lock (not recursive), so it hops onto the display queue.
            if hello.mode != activeMode {
                activeMode = hello.mode
                let coordinator = self
                displayControlQueue.async { coordinator.applyModeChange(hello.mode) }
            }

        case let .sample(sample):
            guard didReceiveHello else {
                if verbose {
                    ServerLog.info("ignoring \(transport) sample before hello")
                }
                return
            }
            inputMapper.mapStylusIfNeeded()
            var event = mapper.map(sample)
            // A sample carries the tool that was active when its stroke began, so a
            // PEN/ERASE change mid-stroke only arrives as its own `.tool` message.
            // The latest explicit selection wins for the rest of the stroke; trusting
            // the stale per-sample tool would switch the virtual pen straight back.
            if sample.phase != .began, let activeTool, event.tool != activeTool {
                event.tool = activeTool
            }
            if kritaOwnsTool {
                // The plugin switched Krita's eraser mode; the sample's tool only mirrors
                // the iPad selection. Keep the virtual stylus a pen so the native eraser
                // tip cannot toggle the same state a second time.
                event.tool = .pen
            }
            inputCounters.samples += 1
            if inputCounters.samples == 1 {
                ServerLog.info("First pen sample received phase=\(sample.phase.rawValue) tool=\(event.tool.rawValue) x=\(event.x) y=\(event.y) p=\(event.pressure) transport=\(transport)")
            }
            sampleTiming.record(sample: sample, mappedEvent: event, transport: transport)

            if sample.phase == .cancelled {
                guard device.isTouchActive else {
                    logInputEvent("ignored sample \(sample.phase.rawValue) without active pen transport=\(transport)")
                    return
                }
                try device.release(timestamp: sample.timestamp)
                activeTool = nil

                if verbose {
                    ServerLog.info("sample \(sample.phase.rawValue) full release transport=\(transport)")
                }
                return
            }

            if sample.phase == .ended {
                guard device.isTouchActive else {
                    logInputEvent("ignored sample \(sample.phase.rawValue) without active pen transport=\(transport)")
                    return
                }
                try device.liftTouch(tool: event.tool, timestamp: sample.timestamp)
                if !kritaOwnsTool {
                    activeTool = device.keepsToolInProximityAfterLift ? event.tool : nil
                }

                if verbose {
                    ServerLog.info("sample \(sample.phase.rawValue) lift transport=\(transport)")
                }
                return
            }

            if sample.phase == .began {
                try touchDevice.release(timestamp: sample.timestamp)
                if !kritaOwnsTool {
                    if let activeTool, activeTool != event.tool {
                        try device.switchTool(to: event.tool, timestamp: sample.timestamp)
                    }
                    activeTool = event.tool
                }
            }

            try device.emitDownOrMove(event)

            if verbose {
                ServerLog.info("sample \(sample.phase.rawValue) tool=\(event.tool.rawValue) x=\(event.x) y=\(event.y) p=\(event.pressure) tx=\(event.tiltX) ty=\(event.tiltY) transport=\(transport)")
            }

        case .cancel:
            try device.release(timestamp: 0)
            try touchDevice.release(timestamp: 0)
            try padDevice.release()
            inputCounters.cancels += 1
            logInputEvent("cancel transport=\(activeTransport)")

        case let .tool(tool):
            guard didReceiveHello else {
                if verbose {
                    ServerLog.info("ignoring \(transport) tool before hello")
                }
                return
            }

            try touchDevice.release(timestamp: 0)
            let deliveredByPlugin = kritaBridge?.send(.tool(tool)) ?? false
            if deliveredByPlugin {
                // Krita sets its eraser mode; pin the virtual stylus to the pen tip so
                // the two mechanisms never own the same switch.
                try device.switchTool(to: .pen, timestamp: 0)
            } else {
                try device.switchTool(to: tool, timestamp: 0)
            }
            kritaOwnsTool = deliveredByPlugin
            activeTool = tool
            inputCounters.tools += 1

            logInputEvent("tool \(tool.rawValue) via \(deliveredByPlugin ? "krita-plugin" : "virtual-stylus") transport=\(activeTransport)")

            if verbose {
                ServerLog.info("tool \(tool.rawValue) via \(deliveredByPlugin ? "krita-plugin" : "virtual-stylus") transport=\(activeTransport)")
            }

        case let .pad(action):
            guard didReceiveHello else {
                if verbose {
                    ServerLog.info("ignoring \(transport) pad before hello")
                }
                return
            }

            try prepareForPadAction(action)
            let deliveredByPlugin = kritaBridge?.send(.pad(action)) ?? false
            if !deliveredByPlugin {
                try padDevice.emit(action)
            }
            inputCounters.pads += 1
            logInputEvent("pad \(action.rawValue) via \(deliveredByPlugin ? "krita-plugin" : "virtual-keys") transport=\(activeTransport)")

            if verbose {
                ServerLog.info("pad \(action.rawValue) via \(deliveredByPlugin ? "krita-plugin" : "virtual-keys") transport=\(activeTransport)")
            }

        case let .touchFrame(touches):
            guard didReceiveHello else {
                if verbose {
                    ServerLog.info("ignoring \(transport) touch frame before hello")
                }
                return
            }

            try handleTouchFrame(touches)

        case let .displayControl(control):
            guard didReceiveHello else {
                if verbose {
                    ServerLog.info("ignoring \(transport) displayControl before hello")
                }
                return
            }
            guard activeMode == .graphicsDisplay else {
                if verbose {
                    ServerLog.info("ignoring displayControl in tablet mode")
                }
                return
            }
            // `handle` runs with the state lock held; display work locks
            // independently and shells out, so it hops onto its own queue.
            let coordinator = self
            displayControlQueue.async { coordinator.handleDisplayControl(control, client: client) }

        case .displayFrame, .displayStatus:
            if verbose {
                ServerLog.info("ignoring server-only display message from \(transport)")
            }
        }
    }

    private func handleTouchFrame(_ touches: [TouchSample]) throws {
        guard !touches.isEmpty else { return }
        guard touchDevice.shouldProcessTouchInput else {
            inputCounters.ignoredTouches += touches.count
            for touch in touches where touch.phase != .moved {
                logInputEvent("ignored touch \(touch.phase.rawValue) id=\(touch.id) transport=\(activeTransport)")
            }
            return
        }

        if let touch = touches.first(where: { $0.phase == .began || $0.phase == .moved }) {
            if touchDevice.shouldReleasePenBeforeTouchInput {
                try releasePenBeforeTouch(timestamp: touch.timestamp, reason: "touch \(touch.phase.rawValue)")
            }
        }

        inputMapper.mapTouchIfNeeded()
        try touchDevice.emitFrame(touches)
        inputCounters.touches += touches.count

        for touch in touches where touch.phase != .moved {
            logInputEvent("touch \(touch.phase.rawValue) id=\(touch.id) transport=\(activeTransport)")
        }

        if verbose {
            for touch in touches {
                ServerLog.info("touch \(touch.phase.rawValue) id=\(touch.id) x=\(touch.x) y=\(touch.y) p=\(touch.pressure) w=\(touch.width) h=\(touch.height) transport=\(activeTransport)")
            }
        }
    }

    private func prepareForPadAction(_ action: PadAction) throws {
        switch action {
        case .undo, .redo, .brushSmaller, .brushLarger, .opacityLower, .opacityHigher:
            let releasedPen = try device.release(timestamp: 0)
            try touchDevice.release(timestamp: 0)
            try padDevice.release()
            if releasedPen {
                Thread.sleep(forTimeInterval: inputSettleDelay)
                logStateRepair("released active pen before pad \(action.rawValue)")
            }

        case .panBegan:
            try touchDevice.release(timestamp: 0)
            try padDevice.release()
            let releasedPen = try device.releaseIfStale(minimumAge: stalePenReleaseMinimumAge, timestamp: 0)
            if releasedPen {
                Thread.sleep(forTimeInterval: inputSettleDelay)
                logStateRepair("released stale pen before pad \(action.rawValue)")
            }

        case .panEnded:
            break
        }
    }

    private func releasePenBeforeTouch(timestamp: UInt64, reason: String) throws {
        let releasedHover = try device.releaseHover(timestamp: timestamp)
        if releasedHover {
            Thread.sleep(forTimeInterval: inputSettleDelay)
            logStateRepair("released hover pen before \(reason)")
            return
        }

        let releasedPen = try device.release(timestamp: timestamp)
        guard releasedPen else { return }

        Thread.sleep(forTimeInterval: inputSettleDelay)
        logStateRepair("released pen before \(reason)")
    }

    private func logStateRepair(_ message: String) {
        if verbose {
            ServerLog.info("\(message) transport=\(activeTransport)")
        }
    }

    private func logInputEvent(_ message: String) {
        guard !verbose else { return }
        ServerLog.info(message)
    }

    private func logSessionSummary() {
        guard !verbose, inputCounters.hasInput else { return }
        ServerLog.info(
            "session input summary samples=\(inputCounters.samples) touches=\(inputCounters.touches) ignoredTouches=\(inputCounters.ignoredTouches) pads=\(inputCounters.pads) tools=\(inputCounters.tools) cancels=\(inputCounters.cancels)"
        )
        sampleTiming.logSummary(transport: activeTransport)
    }

    private func activateDisplayModeIfNeeded(hello: TabletHello, client: TabletClient) {
        lock.lock()
        activeMode = hello.mode
        let mode = hello.mode
        lock.unlock()

        guard mode == .graphicsDisplay else {
            return
        }

        let region = DisplayRegionResolver.resolve()
        let status = DisplayStatus(
            streaming: false,
            sourceX: Double(region.x),
            sourceY: Double(region.y),
            sourceWidth: Double(region.width),
            sourceHeight: Double(region.height),
            message: "Bereit"
        )
        do {
            try client.sendMessage(.displayStatus(status))
        } catch {
            ServerLog.info("display status send failed: \(error)")
        }
    }

    private func handleDisplayControl(_ control: DisplayControl, client: TabletClient) {
        let region = DisplayRegionResolver.resolve()
        switch control.action {
        case .start, .update:
            let streamer = ensureDisplayStreamer(client: client)
            if control.action == .start {
                streamer.start(control: control)
            } else {
                streamer.update(control: control)
                streamer.start(control: control)
            }
            let status = DisplayStatus(
                streaming: true,
                sourceX: Double(region.x),
                sourceY: Double(region.y),
                sourceWidth: Double(region.width),
                sourceHeight: Double(region.height),
                message: control.action == .start ? "Stream gestartet" : "Stream aktualisiert"
            )
            try? client.sendMessage(.displayStatus(status))
        case .stop:
            stopDisplayStreamLocked(reason: "client stop")
            let status = DisplayStatus(
                streaming: false,
                sourceX: Double(region.x),
                sourceY: Double(region.y),
                sourceWidth: Double(region.width),
                sourceHeight: Double(region.height),
                message: "Stream gestoppt"
            )
            try? client.sendMessage(.displayStatus(status))
        }
    }

    private func ensureDisplayStreamer(client: TabletClient) -> DisplayStreamer {
        lock.lock()
        if let displayStreamer {
            lock.unlock()
            return displayStreamer
        }
        let transport = activeTransport
        lock.unlock()
        let streamer = DisplayStreamer(
            transport: transport,
            regionProvider: { DisplayRegionResolver.resolve() },
            sendDisplayFrame: { [weak client] message in
                client?.enqueueDisplayFrame(message)
            },
            sendControl: { [weak client] message in
                guard let client else { return }
                try client.sendMessage(message)
            },
            socketDrops: { [weak client] in
                client?.droppedDisplayFrameCount ?? 0
            },
            deliveredFrames: { [weak client] in
                client?.writtenDisplayFrameCount ?? 0
            }
        )
        lock.lock()
        displayStreamer = streamer
        lock.unlock()
        return streamer
    }

    /// Applies a device mode reported by a repeated hello.
    ///
    /// Never called with the state lock held: it takes the lock and stops the
    /// streamer, which must not happen from inside `handle`.
    func applyModeChange(_ mode: DeviceMode) {
        switch mode {
        case .graphicsTablet:
            stopDisplayStreamLocked(reason: "mode switch to graphics tablet")
        case .graphicsDisplay:
            // The iPad follows a display-mode hello with displayControl(.start).
            break
        }
    }

    private func stopDisplayStreamLocked(reason: String?) {
        lock.lock()
        let streamer = displayStreamer
        displayStreamer = nil
        lock.unlock()
        streamer?.stop()
        if let reason, verbose {
            ServerLog.info("display stream stop: \(reason)")
        }
    }

}

private struct InputCounters {
    var samples = 0
    var touches = 0
    var pads = 0
    var tools = 0
    var cancels = 0
    var ignoredTouches = 0

    var hasInput: Bool {
        samples + touches + pads + tools + cancels + ignoredTouches > 0
    }
}

private struct PenSampleTimingDiagnostics {
    private static let gapThresholdNanoseconds: UInt64 = 25_000_000

    private var lastHostTimestamp: UInt64?
    private var lastSampleTimestamp: UInt64?
    private var strokeSampleCount = 0
    private var maxHostGap: UInt64 = 0
    private var maxSampleGap: UInt64 = 0
    private var totalHostGap: UInt64 = 0
    private var totalSampleGap: UInt64 = 0
    private var gapCount: UInt64 = 0
    private var largeGapCount: UInt64 = 0

    mutating func record(sample: PencilSample, mappedEvent: MappedPenEvent, transport: String) {
        let hostTimestamp = DispatchTime.now().uptimeNanoseconds

        if sample.phase == .began {
            strokeSampleCount = 0
            lastHostTimestamp = nil
            lastSampleTimestamp = nil
        }

        defer {
            lastHostTimestamp = hostTimestamp
            lastSampleTimestamp = sample.timestamp

            if sample.phase == .ended || sample.phase == .cancelled {
                strokeSampleCount = 0
            } else {
                strokeSampleCount += 1
            }
        }

        guard sample.phase == .moved, strokeSampleCount > 0 else { return }
        guard let previousHostTimestamp = lastHostTimestamp, let previousSampleTimestamp = lastSampleTimestamp else { return }

        let hostGap = hostTimestamp >= previousHostTimestamp ? hostTimestamp - previousHostTimestamp : 0
        let sampleGap = sample.timestamp >= previousSampleTimestamp ? sample.timestamp - previousSampleTimestamp : 0

        maxHostGap = max(maxHostGap, hostGap)
        maxSampleGap = max(maxSampleGap, sampleGap)
        totalHostGap &+= hostGap
        totalSampleGap &+= sampleGap
        gapCount &+= 1

        if hostGap >= Self.gapThresholdNanoseconds || sampleGap >= Self.gapThresholdNanoseconds {
            largeGapCount &+= 1
        }
    }

    func logSummary(transport: String) {
        guard gapCount > 0 else { return }
        ServerLog.info(
            "pen timing summary avgHost=\(Self.ms(totalHostGap / gapCount))ms maxHost=\(Self.ms(maxHostGap))ms avgSample=\(Self.ms(totalSampleGap / gapCount))ms maxSample=\(Self.ms(maxSampleGap))ms gaps=\(gapCount) largeGaps=\(largeGapCount) transport=\(transport)"
        )
    }

    private static func ms(_ nanoseconds: UInt64) -> String {
        String(format: "%.2f", Double(nanoseconds) / 1_000_000.0)
    }
}
