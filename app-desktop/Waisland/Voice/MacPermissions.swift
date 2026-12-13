import AppKit
import ApplicationServices   // AXIsProcessTrusted(WithOptions)
import CoreGraphics          // CGPreflightScreenCaptureAccess / CGRequestScreenCaptureAccess

/// macOS TCC permissions that wai's `computer` tool needs for real GUI control:
/// **Accessibility** to synthesize mouse/keyboard (CGEvent), and **Screen
/// Recording** to take screenshots. Granted to *this app* (WAI.app); the
/// spawned `wai-app-server` inherits the responsible-process grant.
enum MacPermissions {

    static var accessibilityTrusted: Bool { AXIsProcessTrusted() }
    static var screenRecordingGranted: Bool { CGPreflightScreenCaptureAccess() }

    /// Show the system Accessibility prompt (adds this app to the list, pending the
    /// user's toggle in System Settings).
    static func requestAccessibility() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    static func requestScreenRecording() {
        _ = CGRequestScreenCaptureAccess()
    }

    /// Request everything the `computer` tool needs. Safe to call repeatedly —
    /// only prompts for what's still missing. Call when entering Bypass mode.
    static func requestComputerControl() {
        if !screenRecordingGranted { requestScreenRecording() }
        if !accessibilityTrusted {
            requestAccessibility()
            openAccessibilitySettings()
        }
    }

    static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
}
