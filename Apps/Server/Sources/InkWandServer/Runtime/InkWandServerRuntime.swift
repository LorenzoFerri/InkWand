import Dispatch
import Foundation
import InkWandCore

final class InkWandServerRuntime: @unchecked Sendable {
    static var defaultServerName: String {
        Host.current().localizedName ?? Host.current().name ?? "InkWand"
    }

    enum State: Equatable {
        case stopped
        case starting
        case ready
        case failed(String)

        var title: String {
            switch self {
            case .stopped:
                return "Not running"
            case .starting:
                return "Starting..."
            case .ready:
                return "Ready"
            case .failed:
                return "Needs attention"
            }
        }
    }

    private let lock = NSLock()
    private var port: UInt16
    private var serverName: String
    private var verbose: Bool
    private var enableUSB: Bool
    private var enableWiFi: Bool
    private var isRunning = false
    private var pairingCode: ActivePairingCode?
    private var trustStore: TrustStore?
    private var pairingManager: PairingManager?
    private var authenticator: TabletSessionAuthenticator?
    private var coordinator: TabletSessionCoordinator?
    private var wifiListener: WiFiTabletListener?
    private var udpDiscovery: UDPDiscoveryResponder?
    private var publisher: ServicePublisher?
    private var tunnel: USBMuxTunnel?
    private var pairingTimer: DispatchSourceTimer?
    private let pairingNotifier = DesktopPairingNotifier()
    private var notifiedPairingRequestIDs = Set<String>()

    var onChange: (() -> Void)?

    private(set) var state: State = .stopped {
        didSet { notifyChanged() }
    }

    init(port: UInt16 = 24817, serverName: String = InkWandServerRuntime.defaultServerName, verbose: Bool = false, enableUSB: Bool = true, enableWiFi: Bool = true) {
        self.port = port
        self.serverName = serverName
        self.verbose = verbose
        self.enableUSB = enableUSB
        self.enableWiFi = enableWiFi
    }

    var currentPort: UInt16 { lock.withLock { port } }
    var currentServerName: String { lock.withLock { trustStore?.localName ?? serverName } }
    var serverID: String { lock.withLock { trustStore?.localID ?? "" } }
    var currentPairingCode: ActivePairingCode? { lock.withLock { pairingCode } }
    var trustedPeers: [TrustedPeer] { lock.withLock { trustStore?.allPeers() ?? [] } }
    var pendingPairingRequests: [PendingPairingRequest] { lock.withLock { pairingManager?.pendingApprovals() ?? [] } }
    var activeTabletSession: TabletSessionCoordinator.SessionStatus {
        lock.withLock { coordinator?.sessionStatus ?? .disconnected }
    }

    func start(pairing: Bool = false) throws {
        lock.lock()
        if isRunning {
            lock.unlock()
            if pairing {
                _ = beginPairing()
            }
            return
        }
        state = .starting
        lock.unlock()

        do {
            guard port < UInt16.max else {
                throw ValidationFailure("--port must be lower than 65535 because InkWand uses the next local port for USB tunneling.")
            }
            guard enableUSB || enableWiFi else {
                throw ValidationFailure("At least one transport must be enabled.")
            }

            let paths = ProductPaths.default
            let store = try TrustStore(url: paths.trustStoreURL, defaultLocalName: serverName)
            store.localName = serverName
            let manager = PairingManager(store: store)
            let sessionAuthenticator = TabletSessionAuthenticator(pairingManager: manager, trustStore: store)
            sessionAuthenticator.onPairingRequestsChanged = { [weak self] in
                self?.publishNotificationsForNewPairingRequests()
                self?.notifyChanged()
            }
            let keyboardLayout = KeyboardLayout.detect()
            ServerLog.info("Keyboard layout for pad bindings: \(keyboardLayout.rawValue)")
            let bindingStore = try PadBindingStore(url: paths.bindingStoreURL, detectedLayout: keyboardLayout)
            let kritaBridge = KritaPadBridge()
            if let kritaBridge {
                ServerLog.info("Krita pad plugin bridge: \(KritaPadBridge.host):\(kritaBridge.portNumber)")
            } else {
                ServerLog.info("Krita pad plugin bridge disabled (INKWAND_KRITA_BRIDGE=0)")
            }
            let mapper = TabletMapper()
            let inputDevices = try Self.makeInputDevices(mapper: mapper, bindingStore: bindingStore, verbose: verbose)
            let sessionCoordinator = TabletSessionCoordinator(
                device: inputDevices.pen,
                padDevice: inputDevices.pad,
                touchDevice: inputDevices.touch,
                inputMapper: inputDevices.mapper,
                authenticator: sessionAuthenticator,
                kritaBridge: kritaBridge,
                verbose: verbose
            )
            sessionCoordinator.onSessionStatusChanged = { [weak self] in
                self?.notifyChanged()
            }

            let advertisedPort = port
            let listener = enableWiFi ? WiFiTabletListener(port: port, verbose: verbose, coordinator: sessionCoordinator) : nil
            let discovery = enableWiFi ? UDPDiscoveryResponder(
                advertisementProvider: {
                    ServerAdvertisement(
                        serverID: sessionAuthenticator.serverID,
                        name: sessionAuthenticator.serverName,
                        port: advertisedPort,
                        pairingAvailable: sessionAuthenticator.pairingAvailable
                    )
                },
                verbose: verbose
            ) : nil

            try listener?.start()
            discovery?.start()
            let usbLocalPort = port + 1
            let activeTunnel = enableUSB ? USBMuxTunnel.startBestEffort(localPort: usbLocalPort, devicePort: port, verbose: verbose) : nil
            let activePublisher = enableWiFi ? ServicePublisher.startBestEffort(name: serverName, port: port, verbose: verbose) : nil

            lock.lock()
            isRunning = true
            trustStore = store
            pairingManager = manager
            authenticator = sessionAuthenticator
            coordinator = sessionCoordinator
            wifiListener = listener
            udpDiscovery = discovery
            tunnel = activeTunnel
            publisher = activePublisher
            state = .ready
            lock.unlock()

            if enableUSB {
                startUSBConnectorLoop(port: usbLocalPort, coordinator: sessionCoordinator)
            }

            if pairing {
                _ = beginPairing()
            }
        } catch {
            lock.lock()
            isRunning = false
            state = .failed(userFacingError(error))
            lock.unlock()
            throw error
        }
    }

    func stop() {
        lock.lock()
        isRunning = false
        pairingTimer?.cancel()
        pairingTimer = nil
        pairingCode = nil
        let activeCoordinator = coordinator
        let activeListener = wifiListener
        let activeDiscovery = udpDiscovery
        let activePublisher = publisher
        let activeTunnel = tunnel
        coordinator = nil
        wifiListener = nil
        udpDiscovery = nil
        publisher = nil
        tunnel = nil
        state = .stopped
        lock.unlock()

        activeCoordinator?.releaseAndDestroy()
        activeListener?.stop()
        activeDiscovery?.stop()
        activePublisher?.stop()
        activeTunnel?.stop()
    }

    @discardableResult
    func beginPairing() -> ActivePairingCode? {
        lock.lock()
        guard let manager = pairingManager else {
            lock.unlock()
            return nil
        }
        let code = manager.beginPairing()
        pairingCode = code
        pairingTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        pairingTimer = timer
        lock.unlock()

        timer.schedule(deadline: .now(), repeating: 1.0)
        timer.setEventHandler { [weak self] in
            self?.refreshPairingCode()
        }
        timer.resume()
        notifyChanged()
        return code
    }

    func cancelPairing() {
        lock.lock()
        pairingManager?.cancelPairing()
        pairingTimer?.cancel()
        pairingTimer = nil
        pairingCode = nil
        lock.unlock()
        notifyChanged()
    }

    func revokePeer(id: String) {
        lock.lock()
        do {
            try trustStore?.revoke(peerID: id)
        } catch {
            ServerLog.info("Failed to revoke trusted peer \(id): \(error)")
        }
        lock.unlock()
        notifyChanged()
    }

    func approvePairingRequest(id: String) {
        lock.lock()
        do {
            try pairingManager?.approvePendingSecure(requestID: id)
            notifiedPairingRequestIDs.remove(id)
        } catch {
            ServerLog.info("Failed to approve pairing request \(id): \(error)")
        }
        lock.unlock()
        notifyChanged()
    }

    func rejectPairingRequest(id: String) {
        lock.lock()
        do {
            try pairingManager?.rejectPending(requestID: id)
            notifiedPairingRequestIDs.remove(id)
        } catch {
            ServerLog.info("Failed to reject pairing request \(id): \(error)")
        }
        lock.unlock()
        notifyChanged()
    }

    private func refreshPairingCode() {
        lock.lock()
        if let pairingCode, pairingCode.expiresAt <= Date() {
            self.pairingCode = nil
            pairingTimer?.cancel()
            pairingTimer = nil
        }
        lock.unlock()
        notifyChanged()
    }

    private func publishNotificationsForNewPairingRequests() {
        let requests = pendingPairingRequests
        let pendingIDs = Set(requests.map(\.requestID))

        lock.lock()
        notifiedPairingRequestIDs = notifiedPairingRequestIDs.intersection(pendingIDs)
        let newRequests = requests.filter { notifiedPairingRequestIDs.insert($0.requestID).inserted }
        lock.unlock()

        newRequests.forEach { request in
            pairingNotifier.notify(
                request: request,
                approve: { [weak self] in self?.approvePairingRequest(id: request.requestID) },
                reject: { [weak self] in self?.rejectPairingRequest(id: request.requestID) }
            )
        }
    }

    private func startUSBConnectorLoop(port: UInt16, coordinator: TabletSessionCoordinator) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self, weak coordinator] in
            var lastWaitingMessage = Date.distantPast
            // The tunnel endpoint is localhost, so a rejected/closed attempt is
            // cheap. Retry quickly so a freshly launched app is picked up in well
            // under a second instead of after an exponential backoff (up to 30s).
            var retryDelay = 0.5
            let maxRetryDelay = 5.0

            while self?.isRuntimeRunning == true {
                guard let coordinator else { return }
                if coordinator.hasActiveTabletSession {
                    Thread.sleep(forTimeInterval: 0.25)
                    continue
                }

                // If the iproxy child died (common when the device is unplugged/replugged),
                // restart it so USB can recover without restarting the whole server.
                if self?.ensureUSBTunnelRunning(localPort: port) == false {
                    let now = Date()
                    if now.timeIntervalSince(lastWaitingMessage) >= 5 {
                        ServerLog.info("USB tunnel is not running on 127.0.0.1:\(port). Install/start libimobiledevice (macOS: brew install libimobiledevice) or keep an iproxy running.")
                        lastWaitingMessage = now
                    }
                    Thread.sleep(forTimeInterval: 1.0)
                    continue
                }

                let client = TabletClient(host: "127.0.0.1", port: port, verbose: false)

                do {
                    try client.connect()
                    _ = coordinator.runSession(client, transport: "USB")
                    retryDelay = 0.5
                } catch {
                    let now = Date()
                    if now.timeIntervalSince(lastWaitingMessage) >= 5 {
                        ServerLog.info("Waiting for USB InkWand connection on 127.0.0.1:\(port)...")
                        if self?.verbose == true {
                            ServerLog.info("last USB state: \(error)")
                        }
                        lastWaitingMessage = now
                    }
                    retryDelay = min(retryDelay * 1.8, maxRetryDelay)
                }

                Thread.sleep(forTimeInterval: retryDelay)
            }
        }
    }

    /// Ensures an iproxy tunnel exists for USB mode. Returns false when USB was requested
    /// but no tunnel could be started (the connector loop can keep waiting/retrying).
    private func ensureUSBTunnelRunning(localPort: UInt16) -> Bool {
        lock.lock()
        let requested = enableUSB
        let existing = tunnel
        let activePort = port
        let verbose = self.verbose
        lock.unlock()

        guard requested else { return false }
        if let existing, existing.isRunning {
            return true
        }

        let restarted = USBMuxTunnel.startBestEffort(localPort: localPort, devicePort: activePort, verbose: verbose)
        lock.lock()
        if isRunning, enableUSB {
            if let restarted {
                tunnel = restarted
            } else if tunnel?.isRunning != true {
                tunnel = nil
            }
        } else {
            restarted?.stop()
        }
        let ok = tunnel?.isRunning == true
        lock.unlock()
        // It's still possible a user has their own iproxy running; allow the connector to try.
        return ok || restarted == nil
    }

    private var isRuntimeRunning: Bool {
        lock.withLock { isRunning }
    }

    private static func makeInputDevices(mapper: TabletMapper, bindingStore: PadBindingStore, verbose: Bool) throws -> InputDeviceSet {
        #if os(Linux)
        return InputDeviceSet(
            pen: try UInputPenDevice(maxX: mapper.maxX, maxY: mapper.maxY, maxPressure: mapper.maxPressure),
            touch: try UInputTouchDevice(maxX: mapper.maxX, maxY: mapper.maxY),
            pad: try UInputPadDevice(bindingMap: try bindingStore.load().validating(allowedKeyCodes: LinuxInput.keyEsc...LinuxInput.keyMicMute)),
            mapper: XInputDeviceMapper(verbose: verbose)
        )
        #elseif os(macOS)
        _ = bindingStore
        MacPrivacyPermissions.requestInputPermissions(verbose: verbose)
        MacPrivacyPermissions.requestScreenCaptureAccess(verbose: verbose)
        ServerLog.info("Using macOS CoreGraphics tablet-point input backend.")
        let pen = MacTabletEventPenDevice(maxX: mapper.maxX, maxY: mapper.maxY, maxPressure: mapper.maxPressure)
        return InputDeviceSet(
            pen: MacPenEventPacer(target: pen),
            touch: MacTouchDevice(verbose: verbose),
            pad: MacPadDevice(),
            mapper: MacInputDeviceMapper()
        )
        #elseif os(Windows)
        _ = bindingStore
        ServerLog.info("Using Windows SendInput tablet backend (basic pen/mouse emulation; pressure/tilt not exposed as native tablet).")
        return InputDeviceSet(
            pen: WindowsPenInputDevice(maxX: mapper.maxX, maxY: mapper.maxY, maxPressure: mapper.maxPressure),
            touch: WindowsTouchInputDevice(),
            pad: WindowsPadDevice(),
            mapper: WindowsInputDeviceMapper()
        )
        #else
        throw ValidationFailure("InkWandServer does not support virtual input devices on this platform.")
        #endif
    }

    private func notifyChanged() {
        DispatchQueue.main.async { [onChange] in
            onChange?()
        }
    }

    private func userFacingError(_ error: Error) -> String {
        let text = String(describing: error)
        if text.contains("uinput") || text.contains("/dev/uinput") {
            return "InkWand cannot access /dev/uinput. Run the one-time input permission setup, then reopen the app."
        }
        return text
    }
}

private struct ValidationFailure: Error, CustomStringConvertible {
    var description: String

    init(_ description: String) {
        self.description = description
    }
}
