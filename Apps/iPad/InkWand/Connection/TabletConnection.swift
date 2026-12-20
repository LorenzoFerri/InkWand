import Combine
import Darwin
import Foundation
import ImageIO
import InkWandCore
import Network
import UIKit

enum TabletConnectionMode: String, CaseIterable, Identifiable {
    case auto = "Auto"
    case usb = "USB"
    case wifi = "Wi-Fi"

    var id: String { rawValue }

    var symbolName: String {
        switch self {
        case .auto:
            return "wand.and.rays"
        case .usb:
            return "cable.connector"
        case .wifi:
            return "wifi"
        }
    }
}

enum TabletConnectionState: String {
    case searching = "Searching"
    case waiting = "Waiting"
    case connecting = "Connecting"
    case pairing = "Pairing"
    case authenticating = "Authenticating"
    case connected = "Connected"
    case failed = "Needs attention"
}

private enum ActiveTransport: String {
    case usb = "USB"
    case wifi = "Wi-Fi"
}

final class TabletConnection: ObservableObject, @unchecked Sendable {
    @Published private(set) var state: TabletConnectionState = .waiting
    @Published private(set) var activeTransportLabel: String = "None"
    @Published private(set) var detail: String = ""
    @Published private(set) var tool: PencilTool = .pen
    @Published private(set) var lastPressure: Double = 0
    @Published private(set) var lastTiltDegrees: Double = 0
    @Published private(set) var discoveredServers: [ServerAdvertisement] = []
    @Published private(set) var trustedServers: [TrustedPeer] = []
    /// Frames land here, not on the connection: a 60 fps image must not invalidate
    /// the whole scene.
    let displayFeed = DisplayFeed()
    @Published var selectedServerID: String? {
        didSet {
            UserDefaults.standard.set(selectedServerID, forKey: Self.selectedServerDefaultsKey)
            guard !isPersistingSelectedServerWithoutRestart else { return }
            restartTransports()
        }
    }
    @Published var mode: TabletConnectionMode {
        didSet {
            UserDefaults.standard.set(mode.rawValue, forKey: Self.modeDefaultsKey)
            restartTransports()
        }
    }
    @Published var deviceMode: DeviceMode {
        didSet {
            guard oldValue != deviceMode else { return }
            UserDefaults.standard.set(deviceMode.rawValue, forKey: Self.deviceModeDefaultsKey)
            handleDeviceModeChange(from: oldValue)
        }
    }

    private static let modeDefaultsKey = "InkWand.ConnectionMode"
    /// How long Auto mode gives USB before Wi-Fi auto-connects are released.
    private static let usbPreferenceGraceSeconds: TimeInterval = 3
    private static let selectedServerDefaultsKey = "InkWand.SelectedServerID"
    private static let deviceModeDefaultsKey = "inkwand.deviceMode"

    private let queue = DispatchQueue(label: "inkwand.tablet.connection", qos: .userInteractive)
    private let trustStore = TabletTrustStore()
    private var usbListener: NWListener?
    private var usbListenerFailureCount = 0
    private var wifiBrowser: NWBrowser?
    private var udpDiscoverySource: DispatchSourceRead?
    private var udpDiscoveryTimer: DispatchSourceTimer?
    private var udpDiscoveryFD: Int32 = -1
    private var connection: NWConnection?
    private var connectionTimeoutWorkItem: DispatchWorkItem?
    private var isCancellingTimedOutConnection = false
    private var activeTransport: ActiveTransport?
    private var didPublishConnected = false
    private var pendingWiFiEndpoint: NWEndpoint?
    private var pendingWiFiServer: ServerAdvertisement?
    /// Auto mode only: while `Date()` is before this deadline, Wi-Fi auto-connects
    /// wait so a present USB tunnel connects first (USB is server-initiated, so
    /// "test USB first" means holding Wi-Fi back for the grace window).
    private var usbPreferenceDeadline: Date?
    private var usbPreferenceWorkItem: DispatchWorkItem?
    private var activeServer: ServerAdvertisement?
    private var pendingAuthHandshake: SecureHandshake?
    private var pendingPairingHandshake: SecureHandshake?
    private var secureSession: SecureSession?
    private var isPreflightComplete = false
    private var receiveBuffer = Data()
    private var queuedPadActions: [PadAction] = []
    private var isPersistingSelectedServerWithoutRestart = false
    private var isWiFiConnecting = false
    private var canvasSize: CGSize = .zero
    private var currentTool: PencilTool = .pen
    private let deviceName = "iPad"
    private let port: UInt16

    private let displayDecodeQueue = DispatchQueue(label: "inkwand.tablet.display.decode", qos: .userInitiated)
    private var isDecodingDisplayFrame = false
    private var pendingDisplayFrame: DisplayFrame?
    private var displayFrameCountInternal: UInt64 = 0
    private var displayFPSWindowStart = Date()
    private var displayFPSWindowFrames = 0
    private var displayFPSInternal: Double = 0

    init(port: UInt16 = 24817) {
        self.port = port
        let storedMode = UserDefaults.standard.string(forKey: Self.modeDefaultsKey)
        self.mode = storedMode.flatMap(TabletConnectionMode.init(rawValue:)) ?? .auto
        let storedDeviceMode = UserDefaults.standard.string(forKey: Self.deviceModeDefaultsKey)
        self.deviceMode = storedDeviceMode.flatMap(DeviceMode.init(rawValue:)) ?? .graphicsTablet
        self.selectedServerID = UserDefaults.standard.string(forKey: Self.selectedServerDefaultsKey)
        refreshTrustedServers()
        restartTransports()
    }

    deinit {
        queue.sync {
            connection?.cancel()
            usbListener?.cancel()
            wifiBrowser?.cancel()
            stopUDPDiscovery()
        }
    }

    func updateCanvasSize(_ size: CGSize) {
        queue.async {
            self.canvasSize = size
            self.sendHello()
        }
    }

    func send(_ sample: PencilSample) {
        send([sample], publishTelemetry: true)
    }

    func send(_ samples: [PencilSample], publishTelemetry: Bool = true) {
        guard !samples.isEmpty else { return }

        if publishTelemetry, let sample = samples.last {
            publishStylusTelemetry(from: sample)
        }

        queue.async {
            guard self.connection != nil, self.isPreflightComplete else { return }
            if let activeTransport = self.activeTransport, !self.didPublishConnected {
                self.didPublishConnected = true
                self.publishState(.connected, transport: activeTransport.rawValue, detail: "")
            }
            for sample in samples {
                self.sendMessage(.sample(sample))
            }
        }
    }

    private func publishStylusTelemetry(from sample: PencilSample) {
        let pressure = max(0, min(sample.pressure, 1))
        let tilt = sample.altitude.map { altitude in
            max(0, min((.pi / 2 - altitude) * 180 / .pi, 90))
        } ?? 0

        DispatchQueue.main.async {
            self.lastPressure = sample.phase == .ended || sample.phase == .cancelled ? 0 : pressure
            self.lastTiltDegrees = sample.phase == .ended || sample.phase == .cancelled ? 0 : tilt
        }
    }

    func setMode(_ mode: TabletConnectionMode) {
        self.mode = mode
    }

    func setDeviceMode(_ mode: DeviceMode) {
        self.deviceMode = mode
    }

    func selectServer(_ server: ServerAdvertisement) {
        selectedServerID = server.serverID
    }

    func connectToServer(_ server: ServerAdvertisement) {
        selectedServerID = trustedPeer(for: server)?.peerID ?? server.serverID
    }

    func retrySelectedServer() {
        restartTransports()
    }

    /// A short, user-facing hint for USB setup failures.
    var usbSetupHint: String {
        "On the Mac: install libimobiledevice (brew install libimobiledevice), start InkWand server, then connect cable. Manual tunnel: iproxy \(port + 1):\(port)."
    }

    func forgetSelectedServer() {
        guard let selectedServerID else { return }
        trustStore.revoke(serverID: selectedServerID)
        self.selectedServerID = nil
        refreshTrustedServers()
    }

    func forgetTrustedServer(id: String) {
        trustStore.revoke(serverID: id)
        if selectedServerID == id {
            selectedServerID = nil
        }
        refreshTrustedServers()
    }

    func forgetAllTrustedServers() {
        trustStore.revokeAll()
        selectedServerID = nil
        refreshTrustedServers()
    }

    func isTrusted(_ server: ServerAdvertisement) -> Bool {
        trustedPeer(for: server) != nil
    }

    func trustedServerName(id: String) -> String? {
        trustStore.server(id: id)?.name
    }

    private func trustedPeer(for server: ServerAdvertisement) -> TrustedPeer? {
        trustStore.server(id: server.serverID) ?? trustStore.server(named: server.name)
    }

    func trust(serverID: String, name: String, token: String) {
        trustStore.trust(serverID: serverID, name: name, token: token)
        refreshTrustedServers()
    }

    func reconnectToTrustedServer(id: String) {
        selectedServerID = id
    }

    func requestPairingWithActiveServer() {
        sendPairingRequest(code: "")
    }

    func pairWithActiveServer(code: String) {
        sendPairingRequest(code: code)
    }

    private func sendPairingRequest(code: String) {
        queue.async {
            guard let activeServer = self.activeServer else {
                self.publishState(.searching, detail: "Choose a computer first")
                return
            }
            let handshake = try? SecureChannel.makeHandshake()
            self.pendingPairingHandshake = handshake
            let serverID = activeServer.serverID.hasPrefix("bonjour:") ? "" : activeServer.serverID
            self.sendMessage(
                .pairingRequest(
                    PairingRequest(
                        serverID: serverID,
                        clientID: self.trustStore.clientID,
                        clientName: self.trustStore.clientName,
                        code: code,
                        clientPublicKey: handshake?.publicKeyString,
                        clientNonce: handshake?.nonceString
                    )
                )
            )
            self.publishState(
                .pairing,
                transport: self.activeTransport?.rawValue ?? "Wi-Fi",
                detail: code.isEmpty ? "Approve the request on your computer" : "Checking pairing code"
            )
        }
    }

    private func refreshTrustedServers() {
        DispatchQueue.main.async {
            self.trustedServers = self.trustStore.allServers()
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }
    }

    @MainActor
    func setTool(_ nextTool: PencilTool) {
        guard currentTool != nextTool else { return }
        currentTool = nextTool
        tool = nextTool

        queue.async {
            guard self.isPreflightComplete else { return }
            self.sendMessage(.tool(nextTool))
        }
    }

    func toggleTool() {
        Task { @MainActor in
            setTool(currentTool == .pen ? .eraser : .pen)
        }
    }

    func sendPadAction(_ action: PadAction) {
        queue.async {
            // Pad actions were silently dropped when the app believed it was connected
            // but the server had not completed the encrypted handshake yet. Queue them
            // until preflight is done so the buttons work immediately after connecting.
            guard self.connection != nil else { return }
            if !self.isPreflightComplete {
                self.queuedPadActions.append(action)
                return
            }
            self.sendMessage(.pad(action))
        }
    }

    private func flushQueuedPadActions() {
        guard isPreflightComplete else { return }
        let actions = queuedPadActions
        queuedPadActions.removeAll()
        for action in actions {
            sendMessage(.pad(action))
        }
    }

    func cancelInputState() {
        queue.async {
            guard self.isPreflightComplete else { return }
            self.sendMessage(.cancel)
        }
    }

    func sendTouchFrame(_ touches: [TouchSample]) {
        guard !touches.isEmpty else { return }

        queue.async {
            guard self.connection != nil, self.isPreflightComplete else { return }
            self.sendMessage(.touchFrame(touches))
        }
    }

    private func restartTransports() {
        queue.async {
            self.connection?.cancel()
            self.connection = nil
            self.connectionTimeoutWorkItem?.cancel()
            self.connectionTimeoutWorkItem = nil
            self.isCancellingTimedOutConnection = false
            self.activeTransport = nil
            self.didPublishConnected = false
            self.isPreflightComplete = false
            self.isWiFiConnecting = false
            self.pendingWiFiEndpoint = nil
            self.usbPreferenceWorkItem?.cancel()
            self.usbPreferenceWorkItem = nil
            self.usbPreferenceDeadline = nil
            self.pendingWiFiServer = nil
            self.activeServer = nil
            self.queuedPadActions.removeAll()
            self.receiveBuffer.removeAll()
            // The listener does not need to be recreated when only the connection
            // changes. Cancelling and immediately rebinding the same port makes
            // NWListener fail with "address already in use" (shown as
            // "USB listener failed") until a retry a second later succeeds.
            let needsUSB = self.mode == .auto || self.mode == .usb
            if !needsUSB {
                self.usbListener?.cancel()
                self.usbListener = nil
            }
            self.wifiBrowser?.cancel()
            self.wifiBrowser = nil
            self.stopUDPDiscovery()

            self.publishState(self.mode == .wifi ? .searching : .waiting, transport: "None", detail: "")

            if self.mode == .auto {
                self.armUSBPreference()
            }

            if needsUSB && self.usbListener == nil {
                self.startUSBListener()
            }

            if self.mode == .auto || self.mode == .wifi {
                self.startWiFiBrowser()
                self.startUDPDiscovery()
            }
        }
    }

    private func startUSBListener() {
        do {
            let listener = try NWListener(using: Self.lowLatencyTCPParameters(), on: NWEndpoint.Port(rawValue: port)!)
            listener.newConnectionHandler = { [weak self] newConnection in
                self?.acceptUSB(newConnection)
            }
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }

                switch state {
                case .ready:
                    self.usbListenerFailureCount = 0
                    if self.connection == nil, self.activeTransport == nil {
                        let detail = self.mode == .usb
                            ? "USB ready (run iproxy \(self.port) \(self.port) on Mac)"
                            : "USB ready"
                        self.publishState(.waiting, transport: "None", detail: detail)
                    }
                    print("InkWand USB waiting on port \(self.port)")
                case let .failed(error):
                    print("InkWand USB listener failed: \(error); restarting")
                    self.usbListenerFailureCount += 1
                    if self.usbListenerFailureCount >= 2 {
                        self.publishState(.waiting, detail: "USB listener failed")
                    }
                    self.restartUSBListenerSoon()
                default:
                    break
                }
            }
            listener.start(queue: queue)
            usbListener = listener
        } catch {
            print("InkWand USB listener could not start: \(error)")
            publishState(.waiting, detail: "USB listener unavailable")
        }
    }

    private func startWiFiBrowser() {
        let descriptor = NWBrowser.Descriptor.bonjour(type: "_inkwand._tcp", domain: nil)
        let browser = NWBrowser(for: descriptor, using: Self.lowLatencyTCPParameters())

        browser.stateUpdateHandler = { [weak self] state in
            guard let self else { return }

            switch state {
            case .ready:
                self.publishState(self.connection == nil ? .searching : .connected, detail: "")
            case let .failed(error):
                print("InkWand Wi-Fi browser failed: \(error); restarting")
                self.publishState(.searching, transport: "None", detail: "Wi-Fi discovery failed")
                self.restartWiFiBrowserSoon()
            case let .waiting(error):
                print("InkWand Wi-Fi browser waiting: \(error)")
                self.publishState(.searching, detail: "Wi-Fi discovery waiting")
            default:
                break
            }
        }

        browser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self else { return }
            guard self.connection == nil, !self.isWiFiConnecting else { return }
            guard self.mode == .auto || self.mode == .wifi else { return }
            let indexedResults = results.compactMap { result -> (NWBrowser.Result, ServerAdvertisement)? in
                guard let advertisement = self.bonjourAdvertisement(for: result) else { return nil }
                return (result, advertisement)
            }
            indexedResults.forEach { _, advertisement in
                self.rememberDiscoveredServer(advertisement)
            }
            guard let selectedServerID = self.selectedServerID else { return }
            guard let match = indexedResults.first(where: { _, advertisement in
                advertisement.serverID == selectedServerID || self.trustStore.server(id: selectedServerID)?.name == advertisement.name
            }) else { return }
            let selectedAdvertisement = self.trustStore.server(id: selectedServerID).map { trusted in
                ServerAdvertisement(
                    serverID: trusted.peerID,
                    name: trusted.name,
                    port: match.1.port,
                    pairingAvailable: match.1.pairingAvailable
                )
            } ?? match.1
            if self.holdsWiFiForUSBPreference {
                self.pendingWiFiEndpoint = match.0.endpoint
                self.pendingWiFiServer = selectedAdvertisement
                return
            }
            self.connectWiFi(to: match.0.endpoint, server: selectedAdvertisement)
        }

        browser.start(queue: queue)
        wifiBrowser = browser
        publishState(.searching, detail: "")
    }

    private func startUDPDiscovery() {
        guard udpDiscoveryFD < 0 else { return }

        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else {
            publishState(.searching, detail: "UDP discovery unavailable")
            return
        }

        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var bindAddress = sockaddr_in()
        bindAddress.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        bindAddress.sin_family = sa_family_t(AF_INET)
        bindAddress.sin_port = 0
        bindAddress.sin_addr = in_addr(s_addr: INADDR_ANY)

        let bindResult = withUnsafePointer(to: &bindAddress) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                Darwin.bind(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }

        guard bindResult == 0 else {
            Darwin.close(fd)
            publishState(.searching, detail: "UDP discovery bind failed")
            return
        }

        udpDiscoveryFD = fd

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            self?.handleUDPDiscoveryRead()
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }
        source.resume()
        udpDiscoverySource = source

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 2.0)
        timer.setEventHandler { [weak self] in
            self?.sendUDPDiscoveryProbe()
        }
        timer.resume()
        udpDiscoveryTimer = timer
    }

    private func stopUDPDiscovery() {
        udpDiscoveryTimer?.cancel()
        udpDiscoveryTimer = nil
        udpDiscoverySource?.cancel()
        udpDiscoverySource = nil
        udpDiscoveryFD = -1
    }

    private func acceptUSB(_ newConnection: NWConnection) {
        guard mode == .auto || mode == .usb else {
            newConnection.cancel()
            return
        }

        guard connection == nil else {
            newConnection.cancel()
            return
        }

        usbPreferenceWorkItem?.cancel()
        usbPreferenceWorkItem = nil
        usbPreferenceDeadline = nil
        publishState(.connecting, transport: ActiveTransport.usb.rawValue, detail: "")
        accept(newConnection, transport: .usb)
    }

    /// USB is server-initiated, so the iPad never receives a discovery advertisement
    /// with the server's ID. Fall back to the persisted selection (or the only trusted
    /// computer) so the auth request can name the right server.
    private func resolvedUSBServer() -> ServerAdvertisement? {
        if let selectedServerID, let trusted = trustStore.server(id: selectedServerID) {
            return ServerAdvertisement(
                serverID: trusted.peerID,
                name: trusted.name,
                port: port,
                pairingAvailable: false
            )
        }

        let peers = trustStore.allServers()
        guard peers.count == 1, let only = peers.first else { return nil }
        return ServerAdvertisement(
            serverID: only.peerID,
            name: only.name,
            port: port,
            pairingAvailable: false
        )
    }

    /// Whether Wi-Fi auto-connects must still wait for USB. Auto mode only.
    private var holdsWiFiForUSBPreference: Bool {
        guard mode == .auto, let usbPreferenceDeadline else { return false }
        return Date() < usbPreferenceDeadline
    }

    /// Gives USB the first chance in Auto mode: opens the grace window and
    /// schedules one deferred Wi-Fi attempt at its end. Discovery during the
    /// window only stores the pending endpoint; if the USB tunnel connects
    /// inside the window it wins and the deferred attempt finds the connection
    /// taken. Without a cable, Wi-Fi proceeds once the window closes.
    private func armUSBPreference() {
        usbPreferenceDeadline = Date().addingTimeInterval(Self.usbPreferenceGraceSeconds)
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.usbPreferenceWorkItem = nil
            self.usbPreferenceDeadline = nil
            guard self.connection == nil, !self.isWiFiConnecting,
                  let endpoint = self.pendingWiFiEndpoint else { return }
            self.connectWiFi(to: endpoint, server: self.pendingWiFiServer)
        }
        usbPreferenceWorkItem = item
        queue.asyncAfter(deadline: .now() + Self.usbPreferenceGraceSeconds, execute: item)
    }

    private func connectWiFi(to endpoint: NWEndpoint, server: ServerAdvertisement? = nil) {
        guard connection == nil, !isWiFiConnecting else { return }

        isWiFiConnecting = true
        pendingWiFiEndpoint = endpoint
        pendingWiFiServer = server
        publishState(.connecting, transport: "Wi-Fi", detail: "Bonjour \(endpoint)")

        let newConnection = NWConnection(to: endpoint, using: Self.lowLatencyTCPParameters())
        accept(newConnection, transport: .wifi)
    }

    private func connectWiFi(host: String, port: UInt16, server: ServerAdvertisement? = nil) {
        guard connection == nil, !isWiFiConnecting else { return }
        guard mode == .auto || mode == .wifi else { return }

        connectWiFi(host: host, port: port, detail: "UDP \(host):\(port)", requireWiFiMode: true, server: server)
    }

    private func connectWiFi(host: String, port: UInt16, detail: String, requireWiFiMode: Bool, server: ServerAdvertisement? = nil) {
        guard connection == nil, !isWiFiConnecting else { return }
        guard !requireWiFiMode || mode == .auto || mode == .wifi else { return }
        guard let endpointPort = NWEndpoint.Port(rawValue: port) else { return }

        isWiFiConnecting = true
        pendingWiFiServer = server
        publishState(.connecting, transport: "Wi-Fi", detail: detail)

        let newConnection = NWConnection(host: NWEndpoint.Host(host), port: endpointPort, using: Self.lowLatencyTCPParameters())
        accept(newConnection, transport: .wifi)
    }

    private func bonjourAdvertisement(for result: NWBrowser.Result) -> ServerAdvertisement? {
        switch result.endpoint {
        case let .service(name, type, domain, _):
            guard type == "_inkwand._tcp" else { return nil }
            return ServerAdvertisement(
                serverID: "bonjour:\(name).\(type).\(domain)",
                name: name.isEmpty ? "InkWand Server" : name,
                port: port,
                pairingAvailable: true
            )
        default:
            return nil
        }
    }

    private func accept(_ newConnection: NWConnection, transport: ActiveTransport) {
        connection = newConnection
        activeTransport = transport
        didPublishConnected = false
        isPreflightComplete = false
        startConnectionTimeout(for: newConnection, transport: transport)

        newConnection.stateUpdateHandler = { [weak self, weak newConnection] state in
            guard let self, let newConnection else { return }

            switch state {
            case .setup:
                self.publishState(.connecting, transport: transport.rawValue, detail: "\(transport.rawValue) setup")
            case .preparing:
                self.publishState(.connecting, transport: transport.rawValue, detail: "\(transport.rawValue) preparing")
            case let .waiting(error):
                print("InkWand \(transport.rawValue) connection waiting: \(error)")
                self.publishState(.connecting, transport: transport.rawValue, detail: "\(transport.rawValue) waiting")
            case .ready:
                self.connectionTimeoutWorkItem?.cancel()
                self.connectionTimeoutWorkItem = nil
                self.isWiFiConnecting = false
                self.didPublishConnected = true
                // USB has no discovery step, so no advertisement arrives with the
                // server's ID. Resolve it from the persisted selection instead;
                // otherwise the auth request would carry the wrong server ID and
                // every message after it would be rejected as unauthenticated.
                self.activeServer = self.pendingWiFiServer
                    ?? (transport == .usb ? self.resolvedUSBServer() : nil)
                self.pendingWiFiServer = nil
                self.startReceiveLoop(on: newConnection)
                let sentAuthentication = self.sendAuthenticationIfNeeded()
                if sentAuthentication {
                    self.publishState(.authenticating, transport: transport.rawValue, detail: "Checking trusted computer")
                } else if self.activeServer != nil {
                    self.requestPairingWithActiveServer()
                } else if transport == .usb {
                    // No trusted computer yet: ask the connected server for approval.
                    self.activeServer = ServerAdvertisement(
                        serverID: "",
                        name: "InkWand Server",
                        port: self.port,
                        pairingAvailable: true
                    )
                    self.requestPairingWithActiveServer()
                } else {
                    self.isPreflightComplete = true
                    self.flushQueuedPadActions()
                    self.sendHello()
                    self.publishState(.connected, transport: transport.rawValue, detail: "")
                }
            case .cancelled:
                if self.isCancellingTimedOutConnection {
                    self.isCancellingTimedOutConnection = false
                } else {
                    self.invalidateConnection(newConnection)
                }
            case let .failed(error):
                self.connectionTimeoutWorkItem?.cancel()
                self.connectionTimeoutWorkItem = nil
                print("InkWand \(transport.rawValue) connection failed: \(error)")
                self.publishState(.searching, detail: "\(transport.rawValue) connection failed")
                self.invalidateConnection(newConnection)
            default:
                break
            }
        }

        newConnection.start(queue: queue)
    }

    private func startConnectionTimeout(for newConnection: NWConnection, transport: ActiveTransport) {
        connectionTimeoutWorkItem?.cancel()

        let item = DispatchWorkItem { [weak self, weak newConnection] in
            guard let self, let newConnection else { return }
            guard self.connection === newConnection else { return }

            print("InkWand \(transport.rawValue) connection timed out")
            self.connection = nil
            self.activeTransport = nil
            self.didPublishConnected = false
            self.isWiFiConnecting = false
            self.connectionTimeoutWorkItem = nil
            self.isCancellingTimedOutConnection = true
            newConnection.cancel()
            let detail = transport == .usb
                ? "USB TCP timeout (start server and run iproxy \(self.port) \(self.port))"
                : "\(transport.rawValue) TCP timeout"
            self.publishState(.searching, transport: "None", detail: detail)
        }

        connectionTimeoutWorkItem = item
        queue.asyncAfter(deadline: .now() + 5.0, execute: item)
    }

    private func invalidateConnection(_ staleConnection: NWConnection? = nil) {
        guard let current = connection else {
            isWiFiConnecting = false
            publishIdleState()
            clearDisplayState()
            return
        }

        if let staleConnection, current !== staleConnection {
            return
        }

        if deviceMode == .graphicsDisplay {
            // Best effort: ask server to stop streaming before tearing down.
            try? sendEncodedMessage(.displayControl(.stopControl), over: current)
        }

        connection = nil
        activeTransport = nil
        pendingAuthHandshake = nil
        pendingPairingHandshake = nil
        secureSession = nil
        queuedPadActions.removeAll()
        isPreflightComplete = false
        didPublishConnected = false
        isWiFiConnecting = false
        isCancellingTimedOutConnection = false
        connectionTimeoutWorkItem?.cancel()
        connectionTimeoutWorkItem = nil
        current.cancel()
        clearDisplayState()
        publishIdleState()
    }

    private func sendEncodedMessage(_ message: InkMessage, over connection: NWConnection) throws {
        let data = try JSONLineCodec.encode(message)
        let outgoing: Data
        if let secureSession, message.shouldEncryptOnWire {
            outgoing = try JSONLineCodec.encode(.encrypted(secureSession.encrypt(message)))
        } else {
            outgoing = data
        }
        connection.send(content: outgoing, completion: .contentProcessed { _ in })
    }

    private func publishIdleState() {
        switch mode {
        case .auto:
            let detail = usbListener != nil ? "Waiting for USB or Wi-Fi" : ""
            publishState(.searching, transport: "None", detail: detail)
        case .usb:
            let detail = "USB ready (run iproxy \(port) \(port) on Mac)"
            publishState(.waiting, transport: "None", detail: detail)
        case .wifi:
            publishState(.searching, transport: "None", detail: "")
        }
    }

    private func restartUSBListenerSoon() {
        usbListener?.cancel()
        usbListener = nil

        queue.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self, self.mode == .auto || self.mode == .usb else { return }
            self.startUSBListener()
        }
    }

    private func restartWiFiBrowserSoon() {
        wifiBrowser?.cancel()
        wifiBrowser = nil
        isWiFiConnecting = false

        queue.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self, self.mode == .auto || self.mode == .wifi else { return }
            self.startWiFiBrowser()
        }
    }

    private func sendUDPDiscoveryProbe() {
        guard udpDiscoveryFD >= 0, connection == nil, !isWiFiConnecting else { return }

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: INADDR_BROADCAST)

        let payload = Array("\(InkWandDiscoveryProtocol.request)\n".utf8)
        _ = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                Darwin.sendto(udpDiscoveryFD, payload, payload.count, 0, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }

    private func handleUDPDiscoveryRead() {
        guard udpDiscoveryFD >= 0, connection == nil, !isWiFiConnecting else { return }

        var buffer = [UInt8](repeating: 0, count: 512)
        var sender = sockaddr_in()
        var senderLength = socklen_t(MemoryLayout<sockaddr_in>.size)
        let count = withUnsafeMutablePointer(to: &sender) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                Darwin.recvfrom(udpDiscoveryFD, &buffer, buffer.count, 0, sockaddrPointer, &senderLength)
            }
        }

        guard count > 0 else { return }

        let response = String(decoding: buffer.prefix(Int(count)), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = response.split(separator: " ")
        let discoveredPort: UInt16
        let discoveredServer: ServerAdvertisement?
        if parts.count >= 2, parts[0] == Substring(InkWandDiscoveryProtocol.response),
           let payloadStart = response.firstIndex(of: "{"),
           let data = String(response[payloadStart...]).data(using: .utf8),
           let advertisement = try? JSONDecoder().decode(ServerAdvertisement.self, from: data) {
            discoveredPort = advertisement.port
            discoveredServer = advertisement
            rememberDiscoveredServer(advertisement)
        } else {
            return
        }

        var senderAddress = sender.sin_addr
        var ipBuffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &senderAddress, &ipBuffer, socklen_t(INET_ADDRSTRLEN)) != nil else {
            return
        }

        let ipBytes = ipBuffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        let host = String(decoding: ipBytes, as: UTF8.self)
        if let discoveredServer, let selectedServerID,
           !selectedServerID.hasPrefix("bonjour:"),
           selectedServerID != discoveredServer.serverID {
            return
        }
        if let discoveredServer, selectedServerID == nil, trustStore.server(id: discoveredServer.serverID) == nil {
            return
        }

        if holdsWiFiForUSBPreference, let endpointPort = NWEndpoint.Port(rawValue: discoveredPort) {
            pendingWiFiEndpoint = .hostPort(host: NWEndpoint.Host(host), port: endpointPort)
            pendingWiFiServer = discoveredServer
            return
        }
        connectWiFi(host: host, port: discoveredPort, server: discoveredServer)
    }

    private func rememberDiscoveredServer(_ server: ServerAdvertisement) {
        DispatchQueue.main.async {
            var servers = self.discoveredServers.filter { $0.serverID != server.serverID }
            servers.append(server)
            self.discoveredServers = servers.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }
    }

    @discardableResult
    private func sendAuthenticationIfNeeded() -> Bool {
        guard let activeServer, let trusted = trustStore.server(id: activeServer.serverID) else { return false }
        let handshake = try? SecureChannel.makeHandshake()
        pendingAuthHandshake = handshake
        let proof = handshake.flatMap {
            try? SecureChannel.authProof(
                token: trusted.trustToken,
                serverID: activeServer.serverID,
                clientID: trustStore.clientID,
                publicKey: $0.publicKeyString,
                nonce: $0.nonceString
            )
        }
        sendMessage(
            .authRequest(
                AuthRequest(
                    serverID: activeServer.serverID,
                    clientID: trustStore.clientID,
                    clientName: trustStore.clientName,
                    trustToken: proof == nil ? trusted.trustToken : "",
                    clientPublicKey: handshake?.publicKeyString,
                    clientNonce: handshake?.nonceString,
                    authProof: proof
                )
            )
        )
        return true
    }

    private func startReceiveLoop(on connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self, weak connection] data, _, isComplete, error in
            guard let self, let connection else { return }
            self.queue.async {
                if let data, !data.isEmpty {
                    self.receiveBuffer.append(data)
                    self.processReceiveBuffer()
                }
                if let error {
                    print("InkWand receive failed: \(error)")
                    self.invalidateConnection(connection)
                    return
                }
                if isComplete {
                    self.invalidateConnection(connection)
                    return
                }
                if self.connection === connection {
                    self.startReceiveLoop(on: connection)
                }
            }
        }
    }

    private func processReceiveBuffer() {
        while let newline = receiveBuffer.firstIndex(of: 0x0A) {
            let line = receiveBuffer.prefix(through: newline)
            receiveBuffer.removeSubrange(...newline)
            guard let message = try? JSONLineCodec.decodeLine(Data(line)) else { continue }
            if case let .encrypted(envelope) = message {
                guard let secureSession,
                      let decrypted = try? secureSession.decrypt(envelope) else {
                    publishState(.failed, detail: "Encrypted message could not be opened")
                    invalidateConnection()
                    return
                }
                handleServerMessage(decrypted)
            } else {
                handleServerMessage(message)
            }
        }
    }

    private func handleServerMessage(_ message: InkMessage) {
        switch message {
        case let .authResponse(response):
            if !response.accepted {
                publishState(.failed, detail: response.error ?? "Authentication rejected")
                invalidateConnection()
            } else {
                if let handshake = pendingAuthHandshake,
                   let serverPublicKey = response.serverPublicKey,
                   let serverNonce = response.serverNonce,
                   let activeServer,
                   let trusted = trustStore.server(id: activeServer.serverID) {
                    secureSession = try? SecureChannel.makeClientSession(
                        handshake: handshake,
                        serverPublicKey: serverPublicKey,
                        clientNonce: handshake.nonceString,
                        serverNonce: serverNonce,
                        token: trusted.trustToken,
                        context: "InkWand auth v1|\(activeServer.serverID)|\(trustStore.clientID)"
                    )
                }
                pendingAuthHandshake = nil
                isPreflightComplete = true
                flushQueuedPadActions()
                sendHello()
                publishState(.connected, detail: "")
            }

        case let .pairingResponse(response):
            guard response.accepted else {
                publishState(.failed, detail: response.error ?? "Pairing rejected")
                invalidateConnection()
                return
            }
            let token: String?
            if let encryptedTrustToken = response.encryptedTrustToken,
               let handshake = pendingPairingHandshake,
               let serverPublicKey = response.serverPublicKey,
               let serverNonce = response.serverNonce,
               let envelopeData = encryptedTrustToken.data(using: .utf8),
               let envelope = try? JSONDecoder().decode(EncryptedMessage.self, from: envelopeData),
               let session = try? SecureChannel.makeClientSession(
                    handshake: handshake,
                    serverPublicKey: serverPublicKey,
                    clientNonce: handshake.nonceString,
                    serverNonce: serverNonce,
                    token: nil,
                    context: "InkWand pairing v1|\(response.serverID)|\(trustStore.clientID)"
               ),
               let tokenData = try? session.decryptData(envelope),
               let decryptedToken = String(data: tokenData, encoding: .utf8) {
                secureSession = session
                token = decryptedToken
            } else {
                token = response.trustToken
            }
            pendingPairingHandshake = nil
            guard let token else {
                publishState(.failed, detail: "Pairing response was not encrypted correctly")
                invalidateConnection()
                return
            }
            trustStore.trust(serverID: response.serverID, name: response.serverName, token: token)
            refreshTrustedServers()
            persistSelectedServerWithoutRestart(response.serverID)
            isPreflightComplete = true
            flushQueuedPadActions()
            sendHello()
            publishState(.connected, detail: "")

        case let .displayFrame(frame):
            handleDisplayFrame(frame)

        case let .displayStatus(status):
            DispatchQueue.main.async {
                self.displayFeed.apply(status: status)
            }

        default:
            break
        }
    }

    private func persistSelectedServerWithoutRestart(_ serverID: String) {
        DispatchQueue.main.async {
            self.isPersistingSelectedServerWithoutRestart = true
            self.selectedServerID = serverID
            self.isPersistingSelectedServerWithoutRestart = false
        }
    }

    private func sendHello() {
        guard isPreflightComplete, connection != nil, canvasSize.width > 0, canvasSize.height > 0 else { return }
        sendMessage(
            .hello(
                TabletHello(
                    protocolVersion: inkWandProtocolVersion,
                    canvasWidth: Double(canvasSize.width),
                    canvasHeight: Double(canvasSize.height),
                    deviceName: deviceName,
                    mode: deviceMode
                )
            )
        )
        sendMessage(.tool(currentTool))
        if deviceMode == .graphicsDisplay {
            // Ask for the best the link can carry; the server clamps this to its
            // per-transport profile (USB runs 1920x1440 @ 60, Wi-Fi 1600x1200 @ 30).
            sendMessage(.displayControl(DisplayControl(
                action: .start,
                maxWidth: 1920,
                maxHeight: 1440,
                framesPerSecond: 60,
                quality: 0.6
            )))
        } else {
            // Best-effort stop in case a previous session left streaming active.
            sendMessage(.displayControl(.stopControl))
        }
    }

    private func sendMessage(_ message: InkMessage) {
        guard let connection else { return }

        do {
            let data = try JSONLineCodec.encode(message)
            let outgoing: Data
            if let secureSession, message.shouldEncryptOnWire {
                outgoing = try JSONLineCodec.encode(.encrypted(secureSession.encrypt(message)))
            } else {
                outgoing = data
            }
            connection.send(content: outgoing, completion: .contentProcessed { [weak self, weak connection] error in
                guard let self else { return }
                if let error {
                    print("InkWand send failed: \(error)")
                    if let connection {
                        self.queue.async {
                            self.invalidateConnection(connection)
                        }
                    }
                }
            })
        } catch {
            print("InkWand encode failed: \(error)")
        }
    }

    private static func lowLatencyTCPParameters() -> NWParameters {
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        return NWParameters(tls: nil, tcp: tcpOptions)
    }

    private func publishState(_ state: TabletConnectionState, transport: String? = nil, detail: String? = nil) {
        DispatchQueue.main.async {
            self.state = state
            if let transport {
                self.activeTransportLabel = transport
            }
            if let detail {
                self.detail = detail
            }
        }
    }

    private func handleDeviceModeChange(from oldMode: DeviceMode) {
        queue.async {
            guard self.isPreflightComplete, self.connection != nil else {
                if self.deviceMode == .graphicsTablet {
                    self.clearDisplayState()
                }
                return
            }
            switch self.deviceMode {
            case .graphicsDisplay:
                self.sendHello()
            case .graphicsTablet:
                // A repeated hello reports the switch; sendHello also stops the
                // stream for this mode, so the server can drop the streamer.
                self.sendHello()
                self.clearDisplayState()
            }
        }
    }

    private func clearDisplayState() {
        queue.async {
            self.pendingDisplayFrame = nil
            self.isDecodingDisplayFrame = false
            self.displayFrameCountInternal = 0
            self.displayFPSWindowStart = Date()
            self.displayFPSWindowFrames = 0
            self.displayFPSInternal = 0
        }
        DispatchQueue.main.async {
            self.displayFeed.clear()
        }
    }

    private func handleDisplayFrame(_ frame: DisplayFrame) {
        queue.async {
            guard self.deviceMode == .graphicsDisplay else { return }
            // Latest-frame-wins: keep only the newest pending frame while decoding.
            self.pendingDisplayFrame = frame
            guard !self.isDecodingDisplayFrame else { return }
            self.isDecodingDisplayFrame = true
            self.decodeNextDisplayFrame()
        }
    }

    private func decodeNextDisplayFrame() {
        queue.async { [self] in
            guard let frame = pendingDisplayFrame else {
                isDecodingDisplayFrame = false
                return
            }
            pendingDisplayFrame = nil
            let jpeg = frame.jpeg
            displayDecodeQueue.async { [weak self] in
                guard let self else { return }
                // Decode here, eagerly: `UIImage(data:)` defers the actual JPEG work
                // to the first draw, which put it on the main thread mid-frame.
                let image = Self.decodeDisplayFrame(jpeg)
                self.queue.async { [self] in
                    if let image {
                        displayFrameCountInternal &+= 1
                        displayFPSWindowFrames += 1
                        let now = Date()
                        let elapsed = now.timeIntervalSince(displayFPSWindowStart)
                        var fps = displayFPSInternal
                        if elapsed >= 1.0 {
                            fps = Double(displayFPSWindowFrames) / elapsed
                            displayFPSInternal = fps
                            displayFPSWindowStart = now
                            displayFPSWindowFrames = 0
                        }
                        let count = displayFrameCountInternal
                        DispatchQueue.main.async { [weak self] in
                            self?.displayFeed.present(image: image, frameCount: count, framesPerSecond: fps)
                        }
                    }
                    // Drop frame if decode failed; keep going.
                    decodeNextDisplayFrame()
                }
            }
        }
    }

    private static func decodeDisplayFrame(_ data: Data) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceShouldCacheImmediately: true]
        guard let image = CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: image)
    }
}
