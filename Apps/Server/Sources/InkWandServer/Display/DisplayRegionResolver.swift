import Foundation
#if os(macOS)
import CoreGraphics
#elseif os(Windows)
import WinSDK
#endif

/// Chooses which part of the desktop is mirrored to the iPad.
///
/// The stream always covers a **whole monitor**, never just a window or the Krita
/// canvas. Stylus input is mapped to absolute screen coordinates on the computer, so
/// a full-monitor frame is the only region where the pen lands exactly under the
/// cursor, independent of the drawing app and its window layout.
enum DisplayRegionResolver {
    static func resolve(environment: [String: String] = ProcessInfo.processInfo.environment) -> DisplayRegion {
        if let region = resolveKritaMonitor(environment: environment) {
            return region
        }
        if let region = resolveFromFocusedMonitor(environment: environment) {
            return region
        }
        if let region = resolvePrimaryDisplay() {
            return region
        }
        return DisplayRegion(x: 0, y: 0, width: 1920, height: 1080)
    }

    /// The primary display on macOS/Windows, asked from the OS itself — the
    /// Hyprland paths above do not exist there. Linux reaches this only when
    /// `hyprctl` is missing, where the fixed fallback below applies instead.
    static func resolvePrimaryDisplay() -> DisplayRegion? {
        #if os(macOS)
        let bounds = CGDisplayBounds(CGMainDisplayID())
        let width = Int(bounds.width), height = Int(bounds.height)
        guard width > 0, height > 0 else { return nil }
        return DisplayRegion(x: Int(bounds.origin.x), y: Int(bounds.origin.y), width: width, height: height)
        #elseif os(Windows)
        let width = Int(GetSystemMetrics(SM_CXSCREEN))
        let height = Int(GetSystemMetrics(SM_CYSCREEN))
        guard width > 0, height > 0 else { return nil }
        return DisplayRegion(x: 0, y: 0, width: width, height: height)
        #else
        return nil
        #endif
    }

    /// The monitor that currently shows the Krita window, so a drawing session on a
    /// second screen is mirrored instead of the one that happens to have focus.
    static func resolveKritaMonitor(environment: [String: String] = ProcessInfo.processInfo.environment) -> DisplayRegion? {
        #if !os(Linux)
        return nil
        #else
        guard let clientsData = runJSON(command: ["hyprctl", "clients", "-j"], environment: environment),
              let clients = try? JSONSerialization.jsonObject(with: clientsData) as? [[String: Any]],
              let krita = clients.first(where: { client in
                  let cls = (client["class"] as? String ?? "").lowercased()
                  let title = (client["title"] as? String ?? "").lowercased()
                  return cls.contains("krita") || title.contains("krita")
              }),
              let monitorIndex = asInt(krita["monitor"]) else {
            return nil
        }
        return resolveMonitor(index: monitorIndex, environment: environment)
        #endif
    }

    static func resolveFromFocusedMonitor(environment: [String: String] = ProcessInfo.processInfo.environment) -> DisplayRegion? {
        #if !os(Linux)
        return nil
        #else
        guard let data = runJSON(command: ["hyprctl", "monitors", "-j"], environment: environment),
              let monitors = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return nil
        }
        let monitor = monitors.first(where: { ($0["focused"] as? Bool) == true }) ?? monitors.first
        return monitor.flatMap(region(fromMonitor:))
        #endif
    }

    static func resolveMonitor(index: Int, environment: [String: String] = ProcessInfo.processInfo.environment) -> DisplayRegion? {
        #if !os(Linux)
        return nil
        #else
        guard let data = runJSON(command: ["hyprctl", "monitors", "-j"], environment: environment),
              let monitors = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              monitors.indices.contains(index) else {
            return nil
        }
        return region(fromMonitor: monitors[index])
        #endif
    }

    private static func region(fromMonitor monitor: [String: Any]) -> DisplayRegion? {
        let x = asInt(monitor["x"]) ?? 0
        let y = asInt(monitor["y"]) ?? 0
        guard let w = asInt(monitor["width"]), let h = asInt(monitor["height"]), w > 0, h > 0 else {
            return nil
        }
        return DisplayRegion(x: x, y: y, width: w, height: h)
    }

    private static func asInt(_ value: Any?) -> Int? {
        if let i = value as? Int { return i }
        if let d = value as? Double { return Int(d) }
        if let n = value as? NSNumber { return n.intValue }
        return nil
    }

    private static func runJSON(command: [String], environment: [String: String]) -> Data? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = command
        process.environment = environment
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = Pipe()
        do {
            try process.run()
        } catch {
            return nil
        }
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return data
    }
}
