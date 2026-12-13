import Dispatch
import Foundation
#if os(Linux)
import Glibc
#elseif os(Windows)
import WinSDK
#else
import Darwin
#endif

struct CapturedFrame: Sendable {
    var jpeg: Data
    var width: Int
    var height: Int
}

enum DisplayCapture {
    /// A capture that has not finished by then is killed: the streamer would rather
    /// drop one frame than stall the session behind a hung compositor call.
    static let defaultTimeout: TimeInterval = 2.0

    static func grimCommand(capture: ScaledCapture, qualityPercent: Int) -> [String] {
        let q = min(100, max(1, qualityPercent))
        var command = ["grim", "-g", capture.region.grimGeometry()]
        if capture.width != capture.region.width || capture.height != capture.region.height {
            // grim scales with one factor; the aspect ratio is preserved by
            // DisplayScaling, so a small rounding difference in height is fine.
            let factor = Double(capture.width) / Double(capture.region.width)
            command += ["-s", String(format: "%.5f", factor)]
        }
        command += ["-t", "jpeg", "-q", String(q), "-"]
        return command
    }

    static func ffmpegCommand(capture: ScaledCapture, qualityPercent: Int) -> [String] {
        let q = min(31, max(2, 31 - (qualityPercent * 29 / 100))) // ffmpeg mjpeg qscale 2(best)-31(worst)
        return [
            "ffmpeg", "-hide_banner", "-loglevel", "error",
            "-f", "x11grab",
            "-video_size", "\(capture.region.width)x\(capture.region.height)",
            "-i", ":0.0+\(capture.region.x),\(capture.region.y)",
            "-frames:v", "1",
            "-vf", "scale=\(capture.width):\(capture.height)",
            "-c:v", "mjpeg",
            "-q:v", String(q),
            "-f", "image2pipe",
            "-",
        ]
    }

    /// Captures one JPEG frame of the region.
    ///
    /// grim is the only backend that works on Wayland (it uses the compositor's
    /// screencopy protocol). ffmpeg's x11grab sees an empty XWayland root and
    /// yields black frames, so it is used only when grim is missing.
    static func capture(
        capture: ScaledCapture,
        quality: Double,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        timeout: TimeInterval = defaultTimeout
    ) throws -> CapturedFrame {
        let qualityPercent = Int((min(1.0, max(0.0, quality)) * 100).rounded())
        if let grim = executablePath("grim", environment: environment) {
            let command = grimCommand(capture: capture, qualityPercent: qualityPercent)
            return try runCapture(scaled: capture, command: command, executable: grim, timeout: timeout)
        }
        if let ffmpeg = executablePath("ffmpeg", environment: environment) {
            let command = ffmpegCommand(capture: capture, qualityPercent: qualityPercent)
            return try runCapture(scaled: capture, command: command, executable: ffmpeg, timeout: timeout)
        }
        throw DisplayStreamerError.noCaptureBackend
    }

    private static func runCapture(
        scaled capture: ScaledCapture,
        command: [String],
        executable: String,
        timeout: TimeInterval
    ) throws -> CapturedFrame {
        // Drop the executable name from the argument list: it is passed separately.
        let data = try run(executable: executable, arguments: Array(command.dropFirst()), timeout: timeout)
        guard !data.isEmpty else { throw DisplayStreamerError.emptyCapture }
        return CapturedFrame(jpeg: data, width: capture.width, height: capture.height)
    }

    static func commandExists(_ name: String, environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        executablePath(name, environment: environment) != nil
    }

    // MARK: - Executable lookup

    /// Resolves a tool to an absolute path once. Spawning through an absolute path
    /// saves the extra `/usr/bin/env` fork on every frame.
    private final class ExecutableCache: @unchecked Sendable {
        private let lock = NSLock()
        private var cached: [String: String] = [:]
        private var missing: Set<String> = []

        func path(for name: String, environment: [String: String]) -> String? {
            lock.lock()
            defer { lock.unlock() }
            if let cachedPath = cached[name] { return cachedPath }
            if missing.contains(name) { return nil }

            let path = environment["PATH"] ?? "/usr/bin:/bin:/usr/local/bin"
            for dir in path.split(separator: ":") {
                let candidate = String(dir) + "/" + name
                if FileManager.default.isExecutableFile(atPath: candidate) {
                    cached[name] = candidate
                    return candidate
                }
            }
            missing.insert(name)
            return nil
        }

        func reset() {
            lock.lock()
            cached.removeAll()
            missing.removeAll()
            lock.unlock()
        }
    }

    private static let executableCache = ExecutableCache()

    static func executablePath(
        _ name: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        executableCache.path(for: name, environment: environment)
    }

    /// Forgets cached lookups. Used by tests and when the environment changes.
    static func resetExecutableCache() {
        executableCache.reset()
    }

    // MARK: - Process

    private static func run(executable: String, arguments: [String], timeout: TimeInterval) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr

        let exited = DispatchSemaphore(value: 0)
        // Installed before `run()` so an instant exit cannot be missed.
        process.terminationHandler = { _ in exited.signal() }

        try process.run()

        // Read both pipes concurrently: draining stdout to EOF first deadlocks as soon
        // as the child fills the 64 KB stderr pipe.
        let ioGroup = DispatchGroup()
        let ioQueue = DispatchQueue(label: "inkwand.display-capture.io", attributes: .concurrent)
        let buffers = PipeBuffers()

        ioGroup.enter()
        ioQueue.async {
            let data = stdout.fileHandleForReading.readDataToEndOfFile()
            buffers.setOutput(data)
            ioGroup.leave()
        }
        ioGroup.enter()
        ioQueue.async {
            let data = stderr.fileHandleForReading.readDataToEndOfFile()
            buffers.setError(data)
            ioGroup.leave()
        }

        if exited.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            if exited.wait(timeout: .now() + 0.5) == .timedOut, process.isRunning {
                #if os(Linux)
                _ = Glibc.kill(process.processIdentifier, Glibc.SIGKILL)
                #elseif os(Windows)
                // terminate() is the strongest signal available here.
                #else
                _ = Darwin.kill(process.processIdentifier, Darwin.SIGKILL)
                #endif
                _ = exited.wait(timeout: .now() + 0.5)
            }
            _ = ioGroup.wait(timeout: .now() + 0.5)
            throw DisplayStreamerError.captureTimedOut
        }

        _ = ioGroup.wait(timeout: .now() + 2.0)
        process.waitUntilExit()

        let data = buffers.output
        let errorData = buffers.error

        guard process.terminationStatus == 0 else {
            let detail = String(data: errorData, encoding: .utf8) ?? ""
            throw DisplayStreamerError.captureFailed(
                command: (executable as NSString).lastPathComponent,
                detail: detail.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        return data
    }
}

/// Holds the two pipe results so concurrent readers do not mutate captured vars.
private final class PipeBuffers: @unchecked Sendable {
    private let lock = NSLock()
    private var _output = Data()
    private var _error = Data()

    func setOutput(_ data: Data) {
        lock.lock()
        _output = data
        lock.unlock()
    }

    func setError(_ data: Data) {
        lock.lock()
        _error = data
        lock.unlock()
    }

    var output: Data {
        lock.lock()
        defer { lock.unlock() }
        return _output
    }

    var error: Data {
        lock.lock()
        defer { lock.unlock() }
        return _error
    }
}

enum DisplayStreamerError: Error, CustomStringConvertible {
    case noCaptureBackend
    case emptyCapture
    case captureFailed(command: String, detail: String)
    case captureTimedOut
    case invalidRegion

    var description: String {
        switch self {
        case .noCaptureBackend:
            return "kein Capture-Backend (grim/ffmpeg fehlt)"
        case .emptyCapture:
            return "Capture lieferte keine Daten"
        case let .captureFailed(command, detail):
            return detail.isEmpty ? "\(command) fehlgeschlagen" : "\(command): \(detail)"
        case .captureTimedOut:
            return "Capture-Timeout"
        case .invalidRegion:
            return "Keine gültige Aufnahme-Region"
        }
    }
}
