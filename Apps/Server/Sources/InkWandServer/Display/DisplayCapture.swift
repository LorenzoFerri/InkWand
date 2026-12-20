import Dispatch
import Foundation
#if os(Linux)
import Glibc
#elseif os(Windows)
import WinSDK
#else
import Darwin
import CoreGraphics
import ImageIO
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

    /// Windows screen capture via ffmpeg's `gdigrab` input device: grabs the
    /// region at an offset from the primary display's top-left corner and
    /// scales it in the same pass.
    static func gdigrabCommand(capture: ScaledCapture, qualityPercent: Int) -> [String] {
        let q = min(31, max(2, 31 - (qualityPercent * 29 / 100))) // ffmpeg mjpeg qscale 2(best)-31(worst)
        var command = [
            "ffmpeg", "-hide_banner", "-loglevel", "error",
            "-f", "gdigrab",
            "-framerate", "60",
            "-video_size", "\(capture.region.width)x\(capture.region.height)",
            "-offset_x", "\(capture.region.x)",
            "-offset_y", "\(capture.region.y)",
            "-i", "desktop",
            "-frames:v", "1",
        ]
        if capture.width != capture.region.width || capture.height != capture.region.height {
            command += ["-vf", "scale=\(capture.width):\(capture.height)"]
        }
        command += [
            "-c:v", "mjpeg",
            "-q:v", String(q),
            "-f", "image2pipe",
            "-",
        ]
        return command
    }

    /// macOS screen capture via ffmpeg's AVFoundation input (device index 1 is
    /// the first screen-capture device; index 0 is the camera on most Macs).
    /// Used only when the native `screencapture` tool is unavailable. The
    /// captured screen is cropped to the region, then scaled.
    static func avfoundationCommand(capture: ScaledCapture, qualityPercent: Int) -> [String] {
        let q = min(31, max(2, 31 - (qualityPercent * 29 / 100))) // ffmpeg mjpeg qscale 2(best)-31(worst)
        var filters = "crop=\(capture.region.width):\(capture.region.height):\(capture.region.x):\(capture.region.y)"
        if capture.width != capture.region.width || capture.height != capture.region.height {
            filters += ",scale=\(capture.width):\(capture.height)"
        }
        return [
            "ffmpeg", "-hide_banner", "-loglevel", "error",
            "-f", "avfoundation",
            "-framerate", "60",
            "-i", "1:none",
            "-frames:v", "1",
            "-vf", filters,
            "-c:v", "mjpeg",
            "-q:v", String(q),
            "-f", "image2pipe",
            "-",
        ]
    }

    /// macOS native capture: `screencapture` ships with every macOS, honours
    /// the Screen Recording permission, and writes a JPEG of exactly the
    /// region (`-R x,y,width,height`). It has no quality or scaling option, so
    /// a scaled/quality-tuned frame goes through `ffmpegTranscodeCommand`.
    static func screencaptureCommand(capture: ScaledCapture, outputPath: String) -> [String] {
        [
            "screencapture", "-x", "-t", "jpg",
            "-R", "\(capture.region.x),\(capture.region.y),\(capture.region.width),\(capture.region.height)",
            outputPath,
        ]
    }

    /// Windows fallback capture when ffmpeg is missing: a one-shot PowerShell
    /// script copies the region into a PNG file via GDI. Slower than gdigrab,
    /// but needs nothing beyond Windows itself.
    static func powerShellScreenshotCommand(capture: ScaledCapture, outputPath: String) -> [String] {
        let ns = "System.Drawing"
        let script = [
            "Add-Type -AssemblyName System.Windows.Forms",
            "Add-Type -AssemblyName \(ns)",
            "$b = New-Object \(ns).Bitmap(\(capture.region.width), \(capture.region.height))",
            "$g = [\(ns).Graphics]::FromImage($b)",
            "$g.CopyFromScreen(\(capture.region.x), \(capture.region.y), 0, 0, $b.Size)",
            "$b.Save('\(outputPath)', [\(ns).Imaging.ImageFormat]::Png)",
            "$g.Dispose()",
            "$b.Dispose()",
        ].joined(separator: "; ")
        return ["powershell", "-NoProfile", "-NonInteractive", "-Command", script]
    }

    /// Downscales and re-encodes a captured still (screencapture/PowerShell
    /// output file) to a JPEG on stdout at the profile's quality.
    static func ffmpegTranscodeCommand(inputPath: String, width: Int, height: Int, qualityPercent: Int) -> [String] {
        let q = min(31, max(2, 31 - (qualityPercent * 29 / 100))) // ffmpeg mjpeg qscale 2(best)-31(worst)
        return [
            "ffmpeg", "-hide_banner", "-loglevel", "error",
            "-i", inputPath,
            "-frames:v", "1",
            "-vf", "scale=\(width):\(height)",
            "-c:v", "mjpeg",
            "-q:v", String(q),
            "-f", "image2pipe",
            "-",
        ]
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

    /// Captures one JPEG frame of the region, per platform:
    ///
    /// - Linux/Wayland: `grim` (the compositor's screencopy protocol). ffmpeg's
    ///   x11grab sees an empty XWayland root and yields black frames, so it is
    ///   used only when grim is missing (X11 sessions).
    /// - macOS: the native `screencapture` tool (always present, Screen
    ///   Recording permission applies), transcoded by ffmpeg when a scaled
    ///   frame is wanted; ffmpeg's AVFoundation screen device as fallback.
    /// - Windows: ffmpeg's `gdigrab` device; a PowerShell/GDI one-shot as
    ///   fallback when ffmpeg is not installed.
    static func capture(
        capture: ScaledCapture,
        quality: Double,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        timeout: TimeInterval = defaultTimeout
    ) throws -> CapturedFrame {
        let qualityPercent = Int((min(1.0, max(0.0, quality)) * 100).rounded())
        #if os(macOS)
        // Native in-process capture first: no subprocess, no ffmpeg dependency, and
        // it produces an already scaled/quality-encoded JPEG for the iPad.
        do {
            return try coreGraphicsCapture(capture: capture, qualityPercent: qualityPercent)
        } catch {
            ServerLog.info("CoreGraphics capture failed: \(error) — trying screencapture fallback")
        }
        if let screencapture = executablePath("screencapture", environment: environment)
            ?? wellKnownExecutable("/usr/sbin/screencapture") {
            let temp = temporaryCapturePath(fileExtension: "jpg")
            let command = screencaptureCommand(capture: capture, outputPath: temp.path)
            return try captureToFile(
                scaled: capture, command: command, executable: screencapture,
                tempPath: temp, qualityPercent: qualityPercent,
                environment: environment, timeout: timeout
            )
        }
        if let ffmpeg = executablePath("ffmpeg", environment: environment) {
            let command = avfoundationCommand(capture: capture, qualityPercent: qualityPercent)
            return try runCapture(scaled: capture, command: command, executable: ffmpeg, timeout: timeout)
        }
        #elseif os(Windows)
        if let ffmpeg = executablePath("ffmpeg", environment: environment) {
            let command = gdigrabCommand(capture: capture, qualityPercent: qualityPercent)
            return try runCapture(scaled: capture, command: command, executable: ffmpeg, timeout: timeout)
        }
        if let powershell = executablePath("powershell", environment: environment) {
            let temp = temporaryCapturePath(fileExtension: "png")
            let command = powerShellScreenshotCommand(capture: capture, outputPath: temp.path)
            return try captureToFile(
                scaled: capture, command: command, executable: powershell,
                tempPath: temp, qualityPercent: qualityPercent,
                environment: environment, timeout: timeout
            )
        }
        #else
        if let grim = executablePath("grim", environment: environment) {
            let command = grimCommand(capture: capture, qualityPercent: qualityPercent)
            return try runCapture(scaled: capture, command: command, executable: grim, timeout: timeout)
        }
        if let ffmpeg = executablePath("ffmpeg", environment: environment) {
            let command = ffmpegCommand(capture: capture, qualityPercent: qualityPercent)
            return try runCapture(scaled: capture, command: command, executable: ffmpeg, timeout: timeout)
        }
        #endif
        throw DisplayStreamerError.noCaptureBackend
    }

    #if os(macOS)
    /// macOS in-process capture via CoreGraphics/ImageIO. `CGDisplayCreateImage`
    /// is obsoleted in the macOS 15 SDK, but still present at runtime, so it is
    /// resolved dynamically. This avoids both the subprocess (`screencapture`)
    /// and ScreenCaptureKit, which fail on this machine with exit 9 / -3812.
    private static func coreGraphicsCapture(capture: ScaledCapture, qualityPercent: Int) throws -> CapturedFrame {
        typealias CreateImage = @convention(c) (UInt32) -> Unmanaged<CGImage>?
        guard let handle = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_NOW),
              let symbol = dlsym(handle, "CGDisplayCreateImage") else {
            throw DisplayStreamerError.noCaptureBackend
        }
        let createImage = unsafeBitCast(symbol, to: CreateImage.self)
        guard let fullImage = createImage(CGMainDisplayID())?.takeRetainedValue() else {
            throw DisplayStreamerError.emptyCapture
        }

        let bounds = CGDisplayBounds(CGMainDisplayID())
        let pixelScaleX = CGFloat(fullImage.width) / max(CGFloat(bounds.width), 1)
        let pixelScaleY = CGFloat(fullImage.height) / max(CGFloat(bounds.height), 1)
        let localX = CGFloat(capture.region.x - Int(bounds.origin.x))
        let localYFromTop = CGFloat(capture.region.y - Int(bounds.origin.y))
        let cropRect = CGRect(
            x: localX * pixelScaleX,
            y: localYFromTop * pixelScaleY,
            width: CGFloat(capture.region.width) * pixelScaleX,
            height: CGFloat(capture.region.height) * pixelScaleY
        )
        // CGImage coordinates are bottom-left based; flip the top-left crop.
        let flippedRect = CGRect(
            x: cropRect.origin.x,
            y: CGFloat(fullImage.height) - cropRect.maxY,
            width: cropRect.width,
            height: cropRect.height
        )
        guard let cropped = fullImage.cropping(to: flippedRect) else {
            throw DisplayStreamerError.invalidRegion
        }

        let width = max(1, capture.width)
        let height = max(1, capture.height)
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
        ) else {
            throw DisplayStreamerError.emptyCapture
        }
        context.interpolationQuality = .medium
        context.draw(cropped, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let scaled = context.makeImage() else {
            throw DisplayStreamerError.emptyCapture
        }

        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data as CFMutableData, "public.jpeg" as CFString, 1, nil
        ) else {
            throw DisplayStreamerError.emptyCapture
        }
        let q = min(1.0, max(0.0, Double(qualityPercent) / 100.0))
        let properties: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: q]
        CGImageDestinationAddImage(destination, scaled, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination), data.length > 0 else {
            throw DisplayStreamerError.emptyCapture
        }
        return CapturedFrame(jpeg: data as Data, width: width, height: height)
    }
    #endif

    private static func temporaryCapturePath(fileExtension: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("inkwand-capture-\(UUID().uuidString)")
            .appendingPathExtension(fileExtension)
    }

    private static func wellKnownExecutable(_ path: String) -> String? {
        FileManager.default.isExecutableFile(atPath: path) ? path : nil
    }

    /// Runs a tool that writes the frame to a file instead of stdout
    /// (screencapture, PowerShell screenshot), then transcodes it with ffmpeg
    /// when the profile wants a scaled frame. Without ffmpeg the native-size
    /// still goes out as-is (dimensions stay honest) — the iPad stretches any
    /// decoded image into the tablet rectangle either way.
    private static func captureToFile(
        scaled capture: ScaledCapture,
        command: [String],
        executable: String,
        tempPath: URL,
        qualityPercent: Int,
        environment: [String: String],
        timeout: TimeInterval
    ) throws -> CapturedFrame {
        defer { try? FileManager.default.removeItem(at: tempPath) }
        _ = try run(executable: executable, arguments: Array(command.dropFirst()), timeout: timeout)
        guard let data = try? Data(contentsOf: tempPath), !data.isEmpty else {
            throw DisplayStreamerError.emptyCapture
        }
        let needsScale = capture.width != capture.region.width || capture.height != capture.region.height
        if needsScale, let ffmpeg = executablePath("ffmpeg", environment: environment) {
            let transcode = ffmpegTranscodeCommand(
                inputPath: tempPath.path, width: capture.width, height: capture.height,
                qualityPercent: qualityPercent
            )
            if let scaled = try? runCapture(
                scaled: capture, command: transcode, executable: ffmpeg, timeout: timeout
            ), !scaled.jpeg.isEmpty {
                return scaled
            }
        }
        return CapturedFrame(jpeg: data, width: capture.region.width, height: capture.region.height)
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
            return "kein Capture-Backend (CoreGraphics/grim/ffmpeg/screencapture fehlt)"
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
