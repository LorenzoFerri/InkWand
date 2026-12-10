import Foundation
import XCTest
@testable import InkWandCore

#if os(Linux) || os(macOS)
    final class KritaBridgeTests: XCTestCase {
        // MARK: - Plugin contract

        func testPayloadMatchesPluginContract() throws {
            for (action, expected) in [
                (PadAction.undo, #"{"action":"undo"}"#),
                (.redo, #"{"action":"redo"}"#),
                (.brushSmaller, #"{"action":"brushSmaller"}"#),
                (.brushLarger, #"{"action":"brushLarger"}"#),
                (.opacityLower, #"{"action":"opacityLower"}"#),
                (.opacityHigher, #"{"action":"opacityHigher"}"#),
            ] {
                let payload = try XCTUnwrap(KritaPadCommand.pad(action).payload)
                XCTAssertEqual(String(decoding: payload, as: UTF8.self), expected)
            }
        }

        func testPanStaysOnTheKeyPath() {
            XCTAssertNil(KritaPadCommand.pad(.panBegan).payload)
            XCTAssertNil(KritaPadCommand.pad(.panEnded).payload)
            XCTAssertFalse(KritaPadBridge(environment: ["INKWAND_KRITA_BRIDGE_PORT": "9"])!.send(.pad(.panBegan)))
        }

        func testToolPayloadMatchesPluginContract() throws {
            XCTAssertEqual(
                String(decoding: try XCTUnwrap(KritaPadCommand.tool(.pen).payload), as: UTF8.self),
                #"{"action":"tool","tool":"pen"}"#
            )
            XCTAssertEqual(
                String(decoding: try XCTUnwrap(KritaPadCommand.tool(.eraser).payload), as: UTF8.self),
                #"{"action":"tool","tool":"eraser"}"#
            )
        }

        // MARK: - Environment

        func testBridgeReadsPortFromEnvironment() {
            let bridge = KritaPadBridge(environment: ["INKWAND_KRITA_BRIDGE_PORT": "24917"])
            XCTAssertEqual(bridge?.portNumber, 24917)
        }

        func testBridgeFallsBackToDefaultPort() {
            XCTAssertEqual(KritaPadBridge(environment: [:])?.portNumber, KritaPadBridge.defaultPort)
        }

        func testBridgeIsNilWhenDisabledOrMisconfigured() {
            XCTAssertNil(KritaPadBridge(environment: ["INKWAND_KRITA_BRIDGE": "0"]))
            XCTAssertNil(KritaPadBridge(environment: ["INKWAND_KRITA_BRIDGE_PORT": "not-a-port"]))
            XCTAssertNil(KritaPadBridge(environment: ["INKWAND_KRITA_BRIDGE_PORT": "0"]))
        }

        // MARK: - Transport

        func testBridgeDeliversOneJSONLinePerAction() throws {
            let listener = try LoopbackListener()
            defer { listener.close() }

            let bridge = try XCTUnwrap(
                KritaPadBridge(environment: ["INKWAND_KRITA_BRIDGE_PORT": "\(listener.port)"])
            )

            XCTAssertTrue(bridge.send(.pad(.undo)))
            XCTAssertEqual(try listener.readLine(), #"{"action":"undo"}"#)

            XCTAssertTrue(bridge.send(.pad(.opacityHigher)))
            XCTAssertEqual(try listener.readLine(), #"{"action":"opacityHigher"}"#)

            XCTAssertTrue(bridge.send(.tool(.eraser)))
            XCTAssertEqual(try listener.readLine(), #"{"action":"tool","tool":"eraser"}"#)
        }

        func testBridgeReportsFailureWhenNothingListens() throws {
            let port = try LoopbackListener.reserveClosedPort()
            let bridge = try XCTUnwrap(
                KritaPadBridge(environment: ["INKWAND_KRITA_BRIDGE_PORT": "\(port)"], timeout: 0.1)
            )

            XCTAssertFalse(bridge.send(.pad(.undo)))
        }

        /// End-to-end check against a real Krita with the InkWand plugin enabled.
        /// Opt-in so the normal suite never depends on a running desktop app:
        /// `INKWAND_KRITA_LIVE_TEST=1 swift test --filter testLiveKritaPlugin`.
        func testLiveKritaPlugin() throws {
            try XCTSkipUnless(
                ProcessInfo.processInfo.environment["INKWAND_KRITA_LIVE_TEST"] == "1",
                "set INKWAND_KRITA_LIVE_TEST=1 with Krita and the InkWand plugin running"
            )

            let bridge = try XCTUnwrap(KritaPadBridge())
            for action in [PadAction.undo, .redo, .brushSmaller, .brushLarger, .opacityLower, .opacityHigher] {
                XCTAssertTrue(bridge.send(.pad(action)), "\(action) was not accepted by the plugin")
            }
            XCTAssertTrue(bridge.send(.tool(.eraser)), "eraser was not accepted by the plugin")
            XCTAssertTrue(bridge.send(.tool(.pen)), "pen was not accepted by the plugin")
        }
    }

    // MARK: - Test helpers

    private final class LoopbackListener {
        private(set) var port: UInt16 = 0
        private var descriptor: Int32 = -1

        init() throws {
            #if os(Linux)
                let descriptor = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
            #else
                let descriptor = socket(AF_INET, SOCK_STREAM, 0)
            #endif
            guard descriptor >= 0 else {
                throw ListenerError.socket(errno)
            }
            self.descriptor = descriptor

            var reuse: Int32 = 1
            _ = setsockopt(
                descriptor,
                SOL_SOCKET,
                SO_REUSEADDR,
                &reuse,
                socklen_t(MemoryLayout<Int32>.size)
            )

            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = 0
            address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

            let bound = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bound == 0 else {
                throw ListenerError.bind(errno)
            }
            guard listen(descriptor, 8) == 0 else {
                throw ListenerError.listen(errno)
            }

            var actual = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &actual) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getsockname(descriptor, $0, &length)
                }
            }
            port = UInt16(bigEndian: actual.sin_port)
        }

        func readLine() throws -> String {
            var client = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let accepted = withUnsafeMutablePointer(to: &client) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(descriptor, $0, &length)
                }
            }
            guard accepted >= 0 else {
                throw ListenerError.accept(errno)
            }
            defer {
                #if canImport(Glibc)
                    _ = Glibc.close(accepted)
                #else
                    _ = Darwin.close(accepted)
                #endif
            }
            var received = [UInt8]()
            var buffer = [UInt8](repeating: 0, count: 256)
            while !received.contains(0x0A) {
                let count = buffer.withUnsafeMutableBytes { bytes -> Int in
                    #if canImport(Glibc)
                        return Glibc.read(accepted, bytes.baseAddress, bytes.count)
                    #else
                        return Darwin.read(accepted, bytes.baseAddress, bytes.count)
                    #endif
                }
                guard count > 0 else { break }
                received.append(contentsOf: buffer.prefix(count))
            }
            return String(decoding: received, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        func close() {
            guard descriptor >= 0 else { return }
            #if canImport(Glibc)
                _ = Glibc.close(descriptor)
            #else
                _ = Darwin.close(descriptor)
            #endif
            descriptor = -1
        }

        /// Binds a port, learns which one the kernel handed out, then closes it again.
        static func reserveClosedPort() throws -> UInt16 {
            let listener = try LoopbackListener()
            let port = listener.port
            listener.close()
            return port
        }
    }

    private enum ListenerError: Error {
        case socket(Int32)
        case bind(Int32)
        case listen(Int32)
        case accept(Int32)
    }
#endif
