import Foundation
import Dispatch
#if os(Linux)
import Glibc
#elseif os(Windows)
import WinSDK
#else
import Darwin
#endif
import InkWandCore

final class TabletClient: @unchecked Sendable {
    #if os(Windows)
    private typealias SocketHandle = SOCKET
    private static let invalidSocket: SocketHandle = INVALID_SOCKET
    #else
    private typealias SocketHandle = Int32
    private static let invalidSocket: SocketHandle = -1
    #endif

    /// Upper bound for a single newline-framed message sitting in the receive buffer.
    /// Without it a peer that never sends `\n` grows the buffer until the process is killed.
    static let maxPendingMessageBytes = 1 * 1024 * 1024

    private let host: String
    private let port: UInt16
    private let verbose: Bool
    private var fd: SocketHandle = TabletClient.invalidSocket
    private let sendLock = NSLock()
    var secureSession: SecureSession?

    #if os(Windows)
    private static let socketStartup: Bool = {
        var wsaData = WSAData()
        _ = WSAStartup(UInt16(0x0202), &wsaData)
        return true
    }()
    #endif

    init(host: String, port: UInt16, verbose: Bool) {
        self.host = host
        self.port = port
        self.verbose = verbose
    }

    #if os(Windows)
    init(acceptedSocket: SOCKET, verbose: Bool) {
        Self.ensureSocketStartup()
        self.host = "accepted"
        self.port = 0
        self.verbose = verbose
        self.fd = acceptedSocket
        Self.setLowLatency(fd)
    }
    #else
    init(acceptedFileDescriptor: Int32, verbose: Bool) {
        self.host = "accepted"
        self.port = 0
        self.verbose = verbose
        self.fd = acceptedFileDescriptor
        Self.setLowLatency(fd)
    }
    #endif

    deinit {
        close()
    }

    func connect() throws {
        Self.ensureSocketStartup()
        guard fd == Self.invalidSocket else {
            return
        }

        #if os(Linux)
        fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #elseif os(Windows)
        fd = WinSDK.socket(AF_INET, Int32(SOCK_STREAM), Int32(IPPROTO_TCP.rawValue))
        #else
        fd = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        guard fd != Self.invalidSocket else {
            throw ServerError.posix("socket", Self.lastSocketError())
        }
        Self.setLowLatency(fd)

        var address = sockaddr_in()
        #if os(Windows)
        address.sin_family = ADDRESS_FAMILY(AF_INET)
        address.sin_port = port.bigEndian
        #else
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        #endif

        guard Self.parseIPv4(host, into: &address.sin_addr) else {
            throw ServerError.invalidHost(host)
        }

        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                #if os(Windows)
                WinSDK.connect(fd, sockaddrPointer, Int32(MemoryLayout<sockaddr_in>.size))
                #elseif os(Linux)
                Glibc.connect(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
                #else
                Darwin.connect(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
                #endif
            }
        }

        #if os(Windows)
        guard result == 0 else {
            throw ServerError.posix("connect", Self.lastSocketError())
        }
        #else
        guard result == 0 else {
            throw ServerError.posix("connect", Self.lastSocketError())
        }
        #endif

        if verbose {
            print("connected to \(host):\(port)")
        }
    }

    func readMessages(_ handle: (InkMessage) throws -> Void) throws {
        var pending = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)

        while true {
            let readCount: Int
            #if os(Windows)
            readCount = buffer.withUnsafeMutableBytes { raw in
                Int(WinSDK.recv(fd, raw.baseAddress?.assumingMemoryBound(to: CChar.self), Int32(raw.count), 0))
            }
            #elseif os(Linux)
            readCount = Glibc.recv(fd, &buffer, buffer.count, 0)
            #else
            readCount = Darwin.recv(fd, &buffer, buffer.count, 0)
            #endif
            if readCount == 0 {
                throw ServerError.connectionClosed
            }
            guard readCount > 0 else {
                let code = Self.lastSocketError()
                if Self.isInterrupted(code) {
                    continue
                }
                throw ServerError.posix("recv", code)
            }

            pending.append(contentsOf: buffer.prefix(readCount))

            while let newline = pending.firstIndex(of: 0x0A) {
                let line = pending.prefix(through: newline)
                pending.removeSubrange(...newline)

                do {
                    let decoded = try JSONLineCodec.decodeLine(Data(line))
                    if case let .encrypted(envelope) = decoded {
                        guard let secureSession else {
                            throw SecureChannelError.authenticationFailed
                        }
                        try handle(try secureSession.decrypt(envelope))
                    } else {
                        try handle(decoded)
                    }
                } catch let error as DecodingError {
                    print("warning: malformed JSON message ignored: \(error)")
                }
            }

            // Only reject input that is still unterminated after draining every
            // complete frame, so a legitimate message of almost 1 MiB still parses.
            if pending.count > Self.maxPendingMessageBytes {
                close()
                throw ServerError.messageTooLarge(limit: Self.maxPendingMessageBytes)
            }
        }
    }

    func sendMessage(_ message: InkMessage) throws {
        try sendMessage(message, encrypted: true)
    }

    func sendMessage(_ message: InkMessage, encrypted: Bool) throws {
        try writeRaw(try encoded(message, encrypted: encrypted))
    }

    private func encoded(_ message: InkMessage, encrypted: Bool) throws -> Data {
        let outgoing: InkMessage
        if encrypted, let secureSession, message.shouldEncryptOnWire {
            outgoing = try .encrypted(secureSession.encrypt(message))
        } else {
            outgoing = message
        }
        return try JSONLineCodec.encode(outgoing)
    }

    // MARK: - Droppable display frames

    private let displayFrameLock = NSLock()
    private var pendingDisplayFrame: Data?
    private var displayFrameWriterActive = false
    private var displayFramesDropped: UInt64 = 0
    private var displayFramesWritten: UInt64 = 0

    /// Queues a video frame and returns immediately.
    ///
    /// Video is the only droppable traffic on this connection: only the newest frame
    /// matters. A dedicated writer drains one frame at a time, so a slow socket
    /// discards the older frame instead of making stylus input wait behind a backlog
    /// of video data.
    func enqueueDisplayFrame(_ message: InkMessage) {
        let data: Data
        do {
            data = try encoded(message, encrypted: true)
        } catch {
            return
        }
        displayFrameLock.lock()
        if pendingDisplayFrame != nil {
            displayFramesDropped &+= 1
        }
        pendingDisplayFrame = data
        let shouldStartWriter = !displayFrameWriterActive
        if shouldStartWriter {
            displayFrameWriterActive = true
        }
        displayFrameLock.unlock()
        guard shouldStartWriter else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.drainDisplayFrames()
        }
    }

    var droppedDisplayFrameCount: UInt64 {
        displayFrameLock.lock()
        defer { displayFrameLock.unlock() }
        return displayFramesDropped
    }

    /// Frames the writer actually got onto the wire. This, not the pacer's emit
    /// count, is the rate the iPad sees — over the USB tunnel it can be a quarter
    /// of the emit rate while the pacer happily reports 60.
    var writtenDisplayFrameCount: UInt64 {
        displayFrameLock.lock()
        defer { displayFrameLock.unlock() }
        return displayFramesWritten
    }

    private func drainDisplayFrames() {
        while true {
            displayFrameLock.lock()
            guard let data = pendingDisplayFrame else {
                displayFrameWriterActive = false
                displayFrameLock.unlock()
                return
            }
            pendingDisplayFrame = nil
            displayFrameLock.unlock()
            do {
                try writeRaw(data)
                displayFrameLock.lock()
                displayFramesWritten &+= 1
                displayFrameLock.unlock()
            } catch {
                // The socket is gone; the session teardown handles the rest.
                displayFrameLock.lock()
                pendingDisplayFrame = nil
                displayFrameWriterActive = false
                displayFrameLock.unlock()
                return
            }
        }
    }

    private func writeRaw(_ data: Data) throws {
        sendLock.lock()
        defer { sendLock.unlock() }
        try data.withUnsafeBytes { buffer in
            guard let baseAddress = buffer.baseAddress else { return }
            var sent = 0
            while sent < data.count {
                let remaining = data.count - sent
                let written: Int
                #if os(Windows)
                written = Int(WinSDK.send(fd, baseAddress.advanced(by: sent).assumingMemoryBound(to: CChar.self), Int32(remaining), 0))
                #elseif os(Linux)
                written = Glibc.send(fd, baseAddress.advanced(by: sent), remaining, 0)
                #else
                written = Darwin.send(fd, baseAddress.advanced(by: sent), remaining, 0)
                #endif
                guard written > 0 else {
                    let code = Self.lastSocketError()
                    if Self.isInterrupted(code) {
                        continue
                    }
                    throw ServerError.posix("send", code)
                }
                sent += written
            }
        }
    }

    func close() {
        displayFrameLock.lock()
        pendingDisplayFrame = nil
        displayFrameLock.unlock()
        guard fd != Self.invalidSocket else { return }
        #if os(Windows)
        _ = WinSDK.closesocket(fd)
        #elseif os(Linux)
        _ = Glibc.close(fd)
        #else
        _ = Darwin.close(fd)
        #endif
        fd = Self.invalidSocket
    }

    private static func setLowLatency(_ fd: SocketHandle) {
        var enabled: Int32 = 1
        #if os(Windows)
        _ = withUnsafePointer(to: &enabled) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: MemoryLayout<Int32>.size) { bytes in
                setsockopt(fd, Int32(IPPROTO_TCP.rawValue), Int32(TCP_NODELAY), bytes, Int32(MemoryLayout<Int32>.size))
            }
        }
        #else
        _ = setsockopt(fd, Int32(IPPROTO_TCP), TCP_NODELAY, &enabled, socklen_t(MemoryLayout<Int32>.size))
        #endif
    }

    private static func ensureSocketStartup() {
        #if os(Windows)
        _ = socketStartup
        #endif
    }

    private static func lastSocketError() -> Int32 {
        #if os(Windows)
        return Int32(WSAGetLastError())
        #else
        return errno
        #endif
    }

    private static func isInterrupted(_ code: Int32) -> Bool {
        #if os(Windows)
        return code == Int32(WSAEINTR)
        #else
        return code == EINTR
        #endif
    }

    private static func parseIPv4(_ host: String, into address: inout in_addr) -> Bool {
        #if os(Windows)
        return host.withCString(encodedAs: UTF16.self) { pointer in
            InetPtonW(Int32(AF_INET), pointer, &address) == 1
        }
        #else
        var tmp = address
        let ok = inet_pton(AF_INET, host, &tmp) == 1
        if ok { address = tmp }
        return ok
        #endif
    }
}
