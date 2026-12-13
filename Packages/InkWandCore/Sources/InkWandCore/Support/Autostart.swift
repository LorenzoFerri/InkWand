import Foundation

public struct AutostartEntry: Equatable, Sendable {
    public var name: String
    public var appImagePath: String

    public init(name: String = "InkWand", appImagePath: String) {
        self.name = name
        self.appImagePath = appImagePath
    }

    public var desktopFile: String {
        """
        [Desktop Entry]
        Type=Application
        Name=\(name)
        Exec=\(Self.escapeDesktopExec(appImagePath))
        X-GNOME-Autostart-enabled=true
        Terminal=false
        Categories=Utility;
        """
    }

    private static func escapeDesktopExec(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Label of the macOS LaunchAgent (`~/Library/LaunchAgents/<label>.plist`).
    public static let launchAgentLabel = "app.inkwand.InkWandServer"

    /// The LaunchAgent plist macOS reads at login (`RunAtLoad`). Generated on
    /// every platform so the content is testable anywhere; only written on macOS.
    public var launchAgentPlist: String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
        \t<key>Label</key>
        \t<string>\(Self.launchAgentLabel)</string>
        \t<key>ProgramArguments</key>
        \t<array>
        \t\t<string>\(Self.escapePlist(appImagePath))</string>
        \t</array>
        \t<key>RunAtLoad</key>
        \t<true/>
        </dict>
        </plist>
        """
    }

    static func escapePlist(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    static func unescapePlist(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&amp;", with: "&")
    }
}

public enum AutostartState: Equatable, Sendable {
    case disabled
    case enabled(path: String)
    case stale(path: String, expectedPath: String)
}

public final class AutostartManager: @unchecked Sendable {
    private let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public static func defaultFileURL(homeDirectory: URL = URL(fileURLWithPath: NSHomeDirectory())) -> URL {
        #if os(Windows)
        let appData = ProcessInfo.processInfo.environment["APPDATA"].map { URL(fileURLWithPath: $0) }
            ?? homeDirectory.appendingPathComponent("AppData").appendingPathComponent("Roaming", isDirectory: true)
        return appData
            .appendingPathComponent("Microsoft")
            .appendingPathComponent("Windows")
            .appendingPathComponent("Start Menu")
            .appendingPathComponent("Programs")
            .appendingPathComponent("Startup")
            .appendingPathComponent("InkWandServer.cmd")
        #elseif os(macOS)
        return homeDirectory
            .appendingPathComponent("Library")
            .appendingPathComponent("LaunchAgents", isDirectory: true)
            .appendingPathComponent("\(AutostartEntry.launchAgentLabel).plist")
        #else
        return homeDirectory
            .appendingPathComponent(".config")
            .appendingPathComponent("autostart")
            .appendingPathComponent("inkwand.desktop")
        #endif
    }

    public func state(expectedAppImagePath: String) -> AutostartState {
        guard let contents = try? String(contentsOf: fileURL, encoding: .utf8) else {
            return .disabled
        }
        #if os(Windows)
        let path = Self.extractWindowsCommandPath(from: contents)
        guard !path.isEmpty else { return .disabled }
        return path == expectedAppImagePath ? .enabled(path: path) : .stale(path: path, expectedPath: expectedAppImagePath)
        #elseif os(macOS)
        let path = Self.extractLaunchAgentPath(from: contents)
        guard !path.isEmpty else { return .disabled }
        return path == expectedAppImagePath ? .enabled(path: path) : .stale(path: path, expectedPath: expectedAppImagePath)
        #else
        guard let execLine = contents.split(separator: "\n").first(where: { $0.hasPrefix("Exec=") }) else {
            return .disabled
        }
        let path = String(execLine.dropFirst("Exec=".count)).trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
        return path == expectedAppImagePath ? .enabled(path: path) : .stale(path: path, expectedPath: expectedAppImagePath)
        #endif
    }

    public func enable(appImagePath: String, name: String = "InkWand") throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(Windows)
        let escaped = appImagePath.replacingOccurrences(of: "\"", with: "\"\"")
        let script = "@echo off\r\nstart \"\" \"" + escaped + "\"\r\n"
        try script.write(to: fileURL, atomically: true, encoding: .utf8)
        #elseif os(macOS)
        let entry = AutostartEntry(name: name, appImagePath: appImagePath)
        try entry.launchAgentPlist.write(to: fileURL, atomically: true, encoding: .utf8)
        #else
        let entry = AutostartEntry(name: name, appImagePath: appImagePath)
        try entry.desktopFile.write(to: fileURL, atomically: true, encoding: .utf8)
        #endif
    }

    public func disable() throws {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        try FileManager.default.removeItem(at: fileURL)
    }

    #if os(macOS)
    private static func extractLaunchAgentPath(from contents: String) -> String {
        // The binary path is the first <string> inside <key>ProgramArguments</key>.
        guard let keyRange = contents.range(of: "<key>ProgramArguments</key>") else { return "" }
        let rest = contents[keyRange.upperBound...]
        guard let open = rest.range(of: "<string>") else { return "" }
        let value = rest[open.upperBound...]
        guard let close = value.range(of: "</string>") else { return "" }
        return AutostartEntry.unescapePlist(String(value[..<close.lowerBound]))
    }
    #endif

    #if os(Windows)
    private static func extractWindowsCommandPath(from contents: String) -> String {
        // expected: start "" "C:\path\app.exe"
        guard let range = contents.range(of: "start \"\" \"") else { return "" }
        let rest = contents[range.upperBound...]
        if let end = rest.range(of: "\"") {
            return String(rest[..<end.lowerBound]).replacingOccurrences(of: "\"\"", with: "\"")
        }
        return ""
    }
    #endif
}
