import AppKit
import ApplicationServices

/// A macOS privacy permission the GUI Sandbox needs, and how the user grants it.
enum GUISandboxPermission: String {
    case accessibility
    case screenRecording = "screen_recording"

    /// What apps and the API call it, whatever System Settings does.
    var name: String {
        switch self {
        case .accessibility: "Accessibility"
        case .screenRecording: "Screen Recording"
        }
    }

    var isGranted: Bool {
        switch self {
        case .accessibility: Self.controlsEveryApp(prompt: false)
        case .screenRecording: VirtualDisplayCapture.hasScreenRecording
        }
    }

    /// Since 27.3 the user can allow only chosen apps. macOS then lets Pcode read those apps
    /// but drops the clicks and keys it posts, so the sandbox can't use it.
    var isLimitedToChosenApps: Bool { self == .accessibility && !isGranted && AXIsProcessTrusted() }

    /// Whether a grant reaches the running app. Screen Recording's reads as missing until relaunch.
    var appliesWithoutRelaunch: Bool { self == .accessibility }

    /// The list's title under System Settings > Privacy & Security. Accessibility's was
    /// renamed in macOS 27.0 and again in 27.3, where "Accessibility" is a different list.
    var paneTitle: String {
        switch self {
        case .screenRecording: return "Screen & System Audio Recording"
        case .accessibility:
            if #available(macOS 27.3, *) { return "System & App Protection Override" }
            if #available(macOS 27.0, *) { return "Device Control and Data Access" }
            return "Accessibility"
        }
    }

    var steps: String { steps(limited: isLimitedToChosenApps) }

    /// What to do in that list.
    func steps(limited: Bool) -> String {
        if limited {
            return "Pcode is allowed to control only chosen apps, which isn't enough to click and type. Select it, click −, then add it again with + and choose Override System Protections."
        }
        // An entry can belong to a build signed differently, which macOS doesn't apply to this one.
        let replace = "it belongs to an older build: remove it with −, then add \(Bundle.main.bundlePath) with +."
        if self == .accessibility, #available(macOS 27.3, *) {
            return "Click +, choose Pcode under Recently Requested, then Override System Protections (not Choose Apps). If Pcode is already listed, \(replace)"
        }
        if appliesWithoutRelaunch { return "Turn on Pcode in the list. If it's already on, \(replace)" }
        return "Turn on Pcode in the list, then quit and reopen Pcode. If it's on and you've already reopened Pcode, \(replace)"
    }

    /// Ask macOS, which lists Pcode as wanting it (27.3 shows no prompt of its own for
    /// Accessibility), and open the list.
    @MainActor func openSettings() {
        let anchor: String
        switch self {
        case .accessibility:
            _ = Self.controlsEveryApp(prompt: true)
            anchor = "Privacy_Accessibility"
        case .screenRecording:
            _ = CGRequestScreenCaptureAccess()
            anchor = "Privacy_ScreenCapture"
        }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }

    /// `AXIsProcessTrusted()` alone is also true when only chosen apps are allowed.
    private static func controlsEveryApp(prompt: Bool) -> Bool {
        var options: [String: Any] = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt]
        if #available(macOS 27.3, *) {
            options[kAXTrustedCheckOptionTargetBundleIdentifier as String] = kAXTrustedCheckTargetAllApplications
        }
        return AXIsProcessTrustedWithOptions(options as CFDictionary)
    }
}
