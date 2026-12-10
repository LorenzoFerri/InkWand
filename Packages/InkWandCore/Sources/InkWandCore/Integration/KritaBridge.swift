#if os(Linux) || os(macOS)
    import Foundation

    #if canImport(Glibc)
        import Glibc
    #elseif canImport(Darwin)
        import Darwin
    #endif

    /// A single action the desktop server hands to the InkWand Krita plugin.
    ///
    /// Pad buttons used to be typed as virtual key strokes, which only lands on the
    /// right Krita command when the keyboard layout, the XKB mapping and the user's
    /// shortcuts all agree. The plugin owns those commands directly, so the pad can
    /// ask for the command instead of imitating a keyboard.
    public enum KritaPadCommand: Equatable, Sendable {
        case pad(PadAction)
        case tool(PencilTool)

        /// The JSON line the plugin reads, or `nil` for actions the plugin does not own.
        ///
        /// Panning is a held key on the virtual keyboard; the plugin has no equivalent
        /// hold, so pan stays on the key path.
        public var payload: [UInt8]? {
            switch self {
            case let .pad(action):
                switch action {
                case .undo, .redo, .brushSmaller, .brushLarger, .opacityLower, .opacityHigher:
                    return Array(#"{"action":"\#(action.rawValue)"}"#.utf8)
                case .panBegan, .panEnded:
                    return nil
                }
            case let .tool(tool):
                return Array(#"{"action":"tool","tool":"\#(tool.rawValue)"}"#.utf8)
            }
        }
    }

    /// Forwards pad actions to the InkWand Krita plugin over a loopback socket.
    ///
    /// Every send opens a short-lived connection to `127.0.0.1:<port>`, writes one
    /// JSON line and closes it again. That keeps the server stateless: when Krita is
    /// closed the connect fails immediately and the caller falls back to key strokes.
    public final class KritaPadBridge: @unchecked Sendable {
        /// Must match `DEFAULT_PORT` in the Krita plugin (`pykrita/inkwand/bridge.py`).
        public static let defaultPort: UInt16 = 24819

        /// Host the plugin listens on. Loopback only: the bridge must never be reachable
        /// from the network.
        public static let host = "127.0.0.1"

        private let port: UInt16
        private let timeout: TimeInterval

        /// - Returns: `nil` when the bridge is switched off (`INKWAND_KRITA_BRIDGE=0`).
        public init?(
            environment: [String: String] = ProcessInfo.processInfo.environment,
            timeout: TimeInterval = 0.25
        ) {
            if environment["INKWAND_KRITA_BRIDGE"] == "0" {
                return nil
            }

            if let raw = environment["INKWAND_KRITA_BRIDGE_PORT"] {
                guard let parsed = UInt16(raw), parsed > 0 else {
                    return nil
                }
                port = parsed
            } else {
                port = Self.defaultPort
            }

            self.timeout = timeout
        }

        public var portNumber: UInt16 { port }

        /// Sends one command to the plugin.
        ///
        /// - Returns: `true` when the plugin accepted the command, `false` when it is
        ///   unreachable (Krita closed, plugin disabled) or the action has no plugin
        ///   equivalent. Callers must keep their own fallback for `false`.
        @discardableResult
        public func send(_ command: KritaPadCommand) -> Bool {
            guard let payload = command.payload else {
                return false
            }
            return sendLine(payload)
        }

        func sendLine(_ payload: [UInt8]) -> Bool {
            var bytes = payload
            bytes.append(0x0A)
            return Self.write(bytes, port: port, timeout: timeout)
        }

        private static func write(_ bytes: [UInt8], port: UInt16, timeout: TimeInterval) -> Bool {
            #if os(Linux)
                let descriptor = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
            #else
                let descriptor = socket(AF_INET, SOCK_STREAM, 0)
            #endif
            guard descriptor >= 0 else {
                return false
            }
            defer { _ = close(descriptor) }

            #if os(macOS)
                var noSignal: Int32 = 1
                _ = setsockopt(
                    descriptor,
                    SOL_SOCKET,
                    SO_NOSIGPIPE,
                    &noSignal,
                    socklen_t(MemoryLayout<Int32>.size)
                )
            #endif

            let flags = fcntl(descriptor, F_GETFL, 0)
            guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) >= 0 else {
                return false
            }

            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = port.bigEndian
            address.sin_addr = in_addr(s_addr: inet_addr(host))

            let connected = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }

            if connected != 0 {
                guard errno == EINPROGRESS else {
                    return false
                }
                guard waitForWrite(descriptor, timeout: timeout) else {
                    return false
                }
                var socketError: Int32 = 0
                var length = socklen_t(MemoryLayout<Int32>.size)
                guard getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &socketError, &length) == 0,
                      socketError == 0
                else {
                    return false
                }
            }

            return writeAll(bytes, to: descriptor, timeout: timeout)
        }

        private static func writeAll(_ bytes: [UInt8], to descriptor: Int32, timeout: TimeInterval) -> Bool {
            var written = 0
            while written < bytes.count {
                let result = bytes.withUnsafeBytes { buffer -> Int in
                    guard let base = buffer.baseAddress else {
                        return -1
                    }
                    return criticalSend(
                        descriptor,
                        base.advanced(by: written),
                        bytes.count - written
                    )
                }

                if result > 0 {
                    written += result
                    continue
                }

                if result < 0, errno == EAGAIN || errno == EWOULDBLOCK {
                    guard waitForWrite(descriptor, timeout: timeout) else {
                        return false
                    }
                    continue
                }

                return false
            }
            return true
        }

        private static func waitForWrite(_ descriptor: Int32, timeout: TimeInterval) -> Bool {
            var pollDescriptor = pollfd(
                fd: descriptor,
                events: Int16(POLLOUT),
                revents: 0
            )
            let milliseconds = Int32((timeout * 1000).rounded(.up))
            let ready = poll(&pollDescriptor, 1, milliseconds)
            guard ready > 0 else {
                return false
            }
            return pollDescriptor.revents & Int16(POLLOUT) != 0
        }
    }

    /// `send` that never raises `SIGPIPE`; a closed reader must not kill the server.
    private func criticalSend(_ descriptor: Int32, _ bytes: UnsafeRawPointer, _ count: Int) -> Int {
        #if os(Linux)
            return Glibc.send(descriptor, bytes, count, Int32(MSG_NOSIGNAL))
        #else
            return Darwin.send(descriptor, bytes, count, 0)
        #endif
    }
#endif
