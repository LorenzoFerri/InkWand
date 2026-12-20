import Foundation

final class USBMuxTunnel {
    private let process: Process
    private let verbose: Bool

    private init(process: Process, verbose: Bool) {
        self.process = process
        self.verbose = verbose
    }

    var isRunning: Bool {
        process.isRunning
    }

    static func startBestEffort(localPort: UInt16, devicePort: UInt16, verbose: Bool) -> USBMuxTunnel? {
        #if os(Windows)
        let candidates: [(URL, [String])] = commandCandidates(
            names: ["iproxy.exe", "iproxy", "inetcat.exe", "inetcat"],
            localPort: localPort,
            devicePort: devicePort
        )
        #else
        let candidates: [(URL, [String])] = commandCandidates(
            names: ["iproxy", "inetcat"],
            localPort: localPort,
            devicePort: devicePort
        )
        #endif

        guard !candidates.isEmpty else {
            print("iproxy not found; using existing tunnel on 127.0.0.1:\(localPort) if available. Install libimobiledevice (macOS: brew install libimobiledevice).")
            return nil
        }

        for (index, candidate) in candidates.enumerated() {
            let process = Process()
            process.executableURL = candidate.0
            process.arguments = candidate.1
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice

            do {
                try process.run()
            } catch {
                if index == candidates.count - 1 {
                    print("Could not start USB tunnel: \(error). Using existing tunnel on 127.0.0.1:\(localPort) if available.")
                }
                continue
            }

            if verbose {
                let command = ([candidate.0.path] + candidate.1).joined(separator: " ")
                print("started usb tunnel: \(command)")
            }

            Thread.sleep(forTimeInterval: 0.4)

            if process.isRunning {
                return USBMuxTunnel(process: process, verbose: verbose)
            }

            let status = process.terminationStatus
            if index < candidates.count - 1 {
                if verbose {
                    print("usb tunnel candidate exited immediately with status \(status); trying alternate iproxy syntax")
                }
                continue
            }
            print("iproxy exited immediately with status \(status); using existing tunnel on 127.0.0.1:\(localPort) if available.")
        }

        return nil
    }

    private static func commandCandidates(names: [String], localPort: UInt16, devicePort: UInt16) -> [(URL, [String])] {
        var result: [(URL, [String])] = []
        for name in names {
            guard let path = commandPath(name) else { continue }
            let url = URL(fileURLWithPath: path)
            // libusbmuxd 2.x: iproxy LOCAL_PORT:DEVICE_PORT
            // libusbmuxd 1.x: iproxy LOCAL_PORT DEVICE_PORT
            // Some installs expose only one of these forms.
            let argVariants: [[String]]
            if name.contains("inetcat") {
                // inetcat syntax differs a lot across versions; keep as a plain last-resort attempt.
                argVariants = [["\(localPort)", "\(devicePort)"]]
            } else {
                argVariants = [
                    ["\(localPort):\(devicePort)"],
                    ["\(localPort)", "\(devicePort)"]
                ]
            }
            for args in argVariants {
                if !result.contains(where: { $0.0 == url && $0.1 == args }) {
                    result.append((url, args))
                }
            }
        }
        return result
    }

    func stop() {
        guard process.isRunning else { return }

        if verbose {
            print("stopping iproxy")
        }

        process.terminate()
        process.waitUntilExit()
    }

    #if !os(Windows)
    private static func commandExists(_ name: String) -> Bool {
        commandPath(name) != nil
    }
    #endif

    private static func commandPath(_ name: String) -> String? {
        #if os(Windows)
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "C:\\Windows\\System32\\where.exe")
        process.arguments = [name]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        #else
        // GUI apps on macOS have a minimal PATH; probe common install locations too.
        let commonCandidates = [
            "/opt/homebrew/bin/\(name)",
            "/usr/local/bin/\(name)",
            "/usr/bin/\(name)",
            "/bin/\(name)"
        ]
        for candidate in commonCandidates where FileManager.default.isExecutableFile(atPath: candidate) {
            return candidate
        }

        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["which", name]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        #endif

        do {
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            let path = String(decoding: data, as: UTF8.self)
                .split(whereSeparator: \.isNewline)
                .map(String.init)
                .first?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return (path?.isEmpty == false) ? path : nil
        } catch {
            return nil
        }
    }
}
