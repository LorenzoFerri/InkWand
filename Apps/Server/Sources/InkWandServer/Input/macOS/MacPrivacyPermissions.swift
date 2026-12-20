#if os(macOS)
import AppKit
import ApplicationServices
import Foundation
import IOKit.hidsystem

enum MacPrivacyPermissions {
    /// Screen Recording permission is required for the graphics-screen mode.
    /// The prompt only appears when the bundled app has NSScreenCaptureUsageDescription.
    static func requestScreenCaptureAccess(verbose: Bool) {
        let preflight = CGPreflightScreenCaptureAccess()
        if !preflight {
            _ = CGRequestScreenCaptureAccess()
        }
        ServerLog.info("macOS screen capture permission: \(preflight ? "granted" : "requested")")
        if verbose, !preflight {
            ServerLog.info("Grant Screen Recording to InkWandServer in System Settings > Privacy & Security > Screen Recording, then reopen the app.")
        }
    }

    /// Opens the exact System Settings pane where Screen Recording can be granted.
    /// ScreenCaptureKit can report TCC denial even when CoreGraphics preflight
    /// claims access, so the user often has to toggle it manually once.
    static func openScreenCaptureSettings() {
        openPrivacyPane("Privacy_ScreenCapture")
    }

    private static func openPrivacyPane(_ pane: String) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") else { return }
        DispatchQueue.main.async {
            NSWorkspace.shared.open(url)
        }
    }

    static func requestInputPermissions(verbose: Bool) {
        let accessibilityGranted = AXIsProcessTrusted()
        if !accessibilityGranted {
            let accessibilityOptions = [
                "AXTrustedCheckOptionPrompt": true
            ] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(accessibilityOptions)
        }

        let hidPostAccess = IOHIDCheckAccess(kIOHIDRequestTypePostEvent)
        let hidPostGranted: Bool
        if hidPostAccess == kIOHIDAccessTypeUnknown {
            hidPostGranted = IOHIDRequestAccess(kIOHIDRequestTypePostEvent)
        } else {
            hidPostGranted = hidPostAccess == kIOHIDAccessTypeGranted
        }

        let cgPostGranted = CGPreflightPostEventAccess() || CGRequestPostEventAccess()

        ServerLog.info("macOS input permissions: accessibility=\(accessibilityGranted) hidPost=\(hidPostGranted) cgPost=\(cgPostGranted)")

        if verbose || !accessibilityGranted || !hidPostGranted || !cgPostGranted {
            if !accessibilityGranted {
                ServerLog.info("macOS Accessibility is not granted. Grant InkWand in System Settings > Privacy & Security > Accessibility if pad shortcuts do not work.")
            }
            if !hidPostGranted {
                ServerLog.info("macOS input posting permission requested. Grant InkWandServer in System Settings > Privacy & Security if prompted, then reopen the app if input does not work.")
            }
            if !cgPostGranted {
                ServerLog.info("macOS CoreGraphics event posting is not granted. Grant InkWandServer in System Settings > Privacy & Security > Input Monitoring and Accessibility, then reopen the app.")
            }
            // Re-signing (or a rebuild with ad-hoc signing) changes the TCC
            // identity and silently drops these grants. Open the panes so the
            // user can toggle InkWandServer on again without hunting for them.
            if !accessibilityGranted { openPrivacyPane("Privacy_Accessibility") }
            if !hidPostGranted { openPrivacyPane("Privacy_ListenEvent") }
        }
    }
}
#endif
