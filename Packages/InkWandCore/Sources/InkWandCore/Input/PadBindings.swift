import Foundation

public struct KeyStroke: Codable, Equatable, Sendable {
    public var keyCodes: [Int32]
    public var hold: Bool

    public init(keyCodes: [Int32], hold: Bool = false) {
        self.keyCodes = keyCodes
        self.hold = hold
    }
}

// MARK: - Keyboard layouts

/// The keyboard layout the desktop server's virtual pad has to type through.
///
/// uinput sends evdev keycodes; the compositor translates them to symbols with the
/// *active* XKB layout. A pad binding therefore has to know which key positions
/// produce the characters Krita listens for on this machine.
public enum KeyboardLayout: String, Codable, Sendable, CaseIterable {
    /// US QWERTY, the layout every historical default was written for.
    case us
    /// German QWERTZ (pc105), where `z`/`y` swap and `[`/`]` need AltGr.
    case de

    /// Key positions that type the symbols the pad bindings are built from.
    ///
    /// There is deliberately no `e`: Krita toggles its eraser with `E`, but InkWand
    /// switches tools over the session protocol, and the pad must never type stray keys.
    public var characters: KeyboardLayoutCharacters {
        switch self {
        case .us:
            return KeyboardLayoutCharacters(
                z: [44], // KEY_Z
                bracketLeft: [26], // KEY_LEFTBRACE
                bracketRight: [27], // KEY_RIGHTBRACE
                i: [23], // KEY_I
                o: [24] // KEY_O
            )
        case .de:
            return KeyboardLayoutCharacters(
                z: [21], // KEY_Y position types `z` on QWERTZ
                bracketLeft: [100, 9], // AltGr (KEY_RIGHTALT) + KEY_8
                bracketRight: [100, 10], // AltGr (KEY_RIGHTALT) + KEY_9
                i: [23], // KEY_I
                o: [24] // KEY_O
            )
        }
    }
}

/// Per-layout evdev keycodes (including any modifier the layout needs) that type a symbol.
public struct KeyboardLayoutCharacters: Equatable, Sendable {
    public var z: [Int32]
    public var bracketLeft: [Int32]
    public var bracketRight: [Int32]
    public var i: [Int32]
    public var o: [Int32]

    public init(
        z: [Int32],
        bracketLeft: [Int32],
        bracketRight: [Int32],
        i: [Int32],
        o: [Int32]
    ) {
        self.z = z
        self.bracketLeft = bracketLeft
        self.bracketRight = bracketRight
        self.i = i
        self.o = o
    }
}

// MARK: - Layout detection

public extension KeyboardLayout {
    /// Resolves the layout from the environment and the system configuration.
    ///
    /// Order: `INKWAND_KEYBOARD_LAYOUT` → `XKB_DEFAULT_LAYOUT` → `localectl status`
    /// (`X11 Layout:`) → `setxkbmap -query` (`layout:`) → `.us`.
    ///
    /// Command output is injected so this stays testable without spawning processes.
    static func detect(
        environment: [String: String],
        localectlStatus: () -> String?,
        setxkbmapQuery: () -> String?
    ) -> KeyboardLayout {
        if let layout = parseIdentifier(environment["INKWAND_KEYBOARD_LAYOUT"]) {
            return layout
        }
        if let layout = parseIdentifier(environment["XKB_DEFAULT_LAYOUT"]) {
            return layout
        }
        if let layout = parseLocalectlStatus(localectlStatus()) {
            return layout
        }
        if let layout = parseSetxkbmapQuery(setxkbmapQuery()) {
            return layout
        }
        return .us
    }

    /// Resolves the layout of the current machine.
    static func detect() -> KeyboardLayout {
        detect(
            environment: ProcessInfo.processInfo.environment,
            localectlStatus: { runCommand("localectl", arguments: ["status"]) },
            setxkbmapQuery: { runCommand("setxkbmap", arguments: ["-query"]) }
        )
    }

    /// Parses a layout identifier such as `de`, `de-DE`, `de_DE.UTF-8` or `de,us`.
    /// Unknown layouts return `nil` so callers can keep looking.
    static func parseIdentifier(_ raw: String?) -> KeyboardLayout? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let first = trimmed.split(separator: ",").first.map(String.init) ?? trimmed
        let token = first
            .lowercased()
            .split(whereSeparator: { $0 == "-" || $0 == "_" || $0 == "." || $0 == ":" })
            .first
            .map(String.init) ?? ""
        return KeyboardLayout(rawValue: token)
    }

    /// Parses `localectl status` output, reading its `X11 Layout:` line.
    static func parseLocalectlStatus(_ output: String?) -> KeyboardLayout? {
        parseOption(output, option: "x11 layout:")
    }

    /// Parses `setxkbmap -query` output, reading its `layout:` line.
    static func parseSetxkbmapQuery(_ output: String?) -> KeyboardLayout? {
        parseOption(output, option: "layout:")
    }

    private static func parseOption(_ output: String?, option: String) -> KeyboardLayout? {
        guard let output else { return nil }
        for line in output.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.lowercased().hasPrefix(option) else { continue }
            let value = trimmed.dropFirst(option.count)
            if let layout = parseIdentifier(String(value)) {
                return layout
            }
        }
        return nil
    }

    private static func runCommand(_ name: String, arguments: [String], timeout: TimeInterval = 2) -> String? {
        #if os(macOS) || os(Linux)
        let candidates = ["/usr/bin/\(name)", "/usr/local/bin/\(name)", "/bin/\(name)"]
        let executable: String
        let resolvedArguments: [String]
        if let found = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
            executable = found
            resolvedArguments = arguments
        } else if FileManager.default.isExecutableFile(atPath: "/usr/bin/env") {
            executable = "/usr/bin/env"
            resolvedArguments = [name] + arguments
        } else {
            return nil
        }
        return runProcess(executable, arguments: resolvedArguments, timeout: timeout)
        #else
        // Only the desktop server injects a virtual pad; the iPad never runs this.
        return nil
        #endif
    }

    private static func runProcess(_ executable: String, arguments: [String], timeout: TimeInterval) -> String? {
        #if os(macOS) || os(Linux)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return nil
        }

        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }

        guard !process.isRunning else {
            process.terminate()
            process.waitUntilExit()
            return nil
        }

        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        return String(data: data, encoding: .utf8)
        #else
        return nil
        #endif
    }
}

// MARK: - Bindings

public struct PadBindingMap: Codable, Equatable, Sendable {
    public var layout: KeyboardLayout
    public var bindings: [PadAction: KeyStroke]

    public init(layout: KeyboardLayout = .us, bindings: [PadAction: KeyStroke]) {
        self.layout = layout
        self.bindings = bindings
    }

    /// The complete default map for a layout.
    public init(layout: KeyboardLayout) {
        self.init(layout: layout, bindings: Self.default(for: layout).bindings)
    }

    public func binding(for action: PadAction) -> KeyStroke {
        bindings[action] ?? Self.default(for: layout).bindings[action]!
    }

    public func validating(allowedKeyCodes: ClosedRange<Int32>) throws -> PadBindingMap {
        for (_, stroke) in bindings {
            guard !stroke.keyCodes.isEmpty else {
                throw PadBindingError.emptyStroke
            }
            for keyCode in stroke.keyCodes where !allowedKeyCodes.contains(keyCode) {
                throw PadBindingError.unsupportedKeyCode(keyCode)
            }
        }
        return self
    }

    /// Historical default map (US), kept so existing call sites behave exactly as before.
    public static let `default` = PadBindingMap.default(for: .us)

    /// Builds Krita's default shortcuts for a keyboard layout.
    ///
    /// Krita maps undo to `Ctrl+Z`, redo to `Ctrl+Shift+Z`, brush size to `[`/`]`,
    /// opacity to `I`/`O`. The pad sends the key positions that type those symbols
    /// on `layout`, so e.g. undo on `de` is `Ctrl + KEY_Y` (the QWERTZ `z` key).
    public static func `default`(for layout: KeyboardLayout) -> PadBindingMap {
        let characters = layout.characters
        return PadBindingMap(layout: layout, bindings: [
            .undo: KeyStroke(keyCodes: [LinuxPadKey.leftControl] + characters.z),
            .redo: KeyStroke(keyCodes: [LinuxPadKey.leftControl, LinuxPadKey.leftShift] + characters.z),
            .brushSmaller: KeyStroke(keyCodes: characters.bracketLeft),
            .brushLarger: KeyStroke(keyCodes: characters.bracketRight),
            .opacityLower: KeyStroke(keyCodes: characters.i),
            .opacityHigher: KeyStroke(keyCodes: characters.o),
            .panBegan: KeyStroke(keyCodes: [LinuxPadKey.space], hold: true),
            .panEnded: KeyStroke(keyCodes: [LinuxPadKey.space], hold: true),
        ])
    }

    /// Adopts `layout`'s defaults while keeping any per-action override the user made.
    ///
    /// An override is a binding that differs from the defaults of the layout the map was
    /// written for; unknown actions fall back to the new layout's defaults.
    public func migrating(to layout: KeyboardLayout) -> PadBindingMap {
        guard self.layout != layout else { return self }
        let previousDefaults = Self.default(for: self.layout).bindings
        let nextDefaults = Self.default(for: layout).bindings
        var merged = nextDefaults
        for (action, stroke) in bindings where previousDefaults[action] != stroke {
            merged[action] = stroke
        }
        return PadBindingMap(layout: layout, bindings: merged)
    }

    private enum CodingKeys: String, CodingKey {
        case layout
        case bindings
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // Files written before layouts existed have no `layout`; they were US defaults.
        layout = try container.decodeIfPresent(KeyboardLayout.self, forKey: .layout) ?? .us
        bindings = try container.decode([PadAction: KeyStroke].self, forKey: .bindings)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(layout, forKey: .layout)
        // Encoded the same way the pre-layout store did, so old readers keep working.
        try container.encode(bindings, forKey: .bindings)
    }
}

private enum LinuxPadKey {
    static let leftControl: Int32 = 29
    static let leftShift: Int32 = 42
    static let space: Int32 = 57
}

public enum PadBindingError: Error, Equatable {
    case emptyStroke
    case unsupportedKeyCode(Int32)
}

public final class PadBindingStore: @unchecked Sendable {
    private let url: URL
    private let lock = NSLock()
    private var map: PadBindingMap

    /// - Parameter detectedLayout: layout resolved for this machine. Used for a fresh
    ///   store, for a stored map that predates layouts, and when the layout changed
    ///   since the file was written (defaults are rebuilt, explicit overrides survive).
    public init(url: URL, detectedLayout: KeyboardLayout = .us) throws {
        self.url = url
        let stored: PadBindingMap
        var hadReadableFile = false
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(PadBindingMap.self, from: data) {
            stored = decoded
            hadReadableFile = true
        } else {
            stored = PadBindingMap(layout: detectedLayout)
        }
        map = stored.migrating(to: detectedLayout)
        if !hadReadableFile || map != stored {
            // First run, a layout change, or an unreadable file: remember the map we
            // resolved so the layout survives restarts even before the first override.
            // Best effort — a read-only config directory must not stop the server.
            try? write(map)
        }
    }

    public func load() -> PadBindingMap {
        lock.withLock { map }
    }

    public func save(_ nextMap: PadBindingMap) throws {
        try lock.withLock {
            map = nextMap
            try write(nextMap)
        }
    }

    public func reset() throws {
        let layout = lock.withLock { map.layout }
        try save(PadBindingMap(layout: layout))
    }

    private func write(_ nextMap: PadBindingMap) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(nextMap).write(to: url, options: [.atomic])
    }
}

private extension NSLock {
    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}
