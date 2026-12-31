import AppKit
import ApplicationServices

/// A macOS privacy permission the GUI Sandbox needs, and how the user grants it.
enum GUISandboxPermission: Hashable {
    /// Every app: needed to post mouse and key events.
    case accessibility
    /// One app: enough to read it, move its windows, press its buttons and fill in its
    /// fields. The same as `accessibility` before macOS 27.3.
    case app(bundleID: String, name: String)
    case screenRecording

    /// What the reply to the agent calls it.
    var code: String { self == .screenRecording ? "screen_recording" : "accessibility" }

    /// What apps and the API call it, whatever System Settings does.
    var name: String { self == .screenRecording ? "Screen Recording" : "Accessibility" }

    var isGranted: Bool {
        switch self {
        case .accessibility: Self.controlsEveryApp(prompt: false)
        case .app(let bundleID, _): Self.controls(bundleID, prompt: false)
        case .screenRecording: VirtualDisplayCapture.hasScreenRecording
        }
    }

    /// Since 27.3 the user can allow only chosen apps. macOS then drops the clicks and keys
    /// Pcode posts, even to those apps.
    var isLimitedToChosenApps: Bool { self != .screenRecording && !Self.controlsEveryApp(prompt: false) && AXIsProcessTrusted() }

    /// Whether a grant reaches the running app. Screen Recording's reads as missing until relaunch.
    var appliesWithoutRelaunch: Bool { self != .screenRecording }

    /// The list's title under System Settings > Privacy & Security. Accessibility's was
    /// renamed in macOS 27.0 and again in 27.3, where "Accessibility" is a different list.
    var paneTitle: String {
        switch self {
        case .screenRecording: return "Screen & System Audio Recording"
        case .accessibility, .app:
            if #available(macOS 27.3, *) { return "System & App Protection Override" }
            if #available(macOS 27.0, *) { return "Device Control and Data Access" }
            return "Accessibility"
        }
    }

    var steps: String { steps(limited: isLimitedToChosenApps) }

    /// What to do in that list.
    func steps(limited: Bool) -> String {
        if case .app(_, let app) = self, limited {
            return "Open Pcode's entry, add \(app) with + and set it to Always."
        }
        if limited {
            return "Pcode may control only chosen apps: it can press buttons and fill in fields, but not send keys, scroll or click anywhere else. To allow those, select it, click −, then add it again with + and choose Override System Protections."
        }
        // An entry can belong to a build signed differently, which macOS doesn't apply to this one.
        let replace = "it belongs to an older build: remove it with −, then add \(Bundle.main.bundlePath) with +."
        if case .app(_, let app) = self, #available(macOS 27.3, *) {
            return "Click +, choose Pcode under Recently Requested, then Choose Apps, add \(app) and set it to Always. Choose Override System Protections instead to also allow keys, scrolling and clicks anywhere, in every app. If Pcode is already listed, \(replace)"
        }
        if self == .accessibility, #available(macOS 27.3, *) {
            return "Click +, choose Pcode under Recently Requested, then Override System Protections (not Choose Apps). If Pcode is already listed, \(replace)"
        }
        if appliesWithoutRelaunch { return "Turn on Pcode in the list. If it's already on, \(replace)" }
        return "Turn on Pcode in the list, then quit and reopen Pcode. If it's on and you've already reopened Pcode, \(replace)"
    }

    /// `steps` for an app's row in Settings, above the Accessibility row with the full ones.
    func shortSteps(limited: Bool) -> String {
        guard case .app(_, let app) = self else { return "See Accessibility below." }
        if limited { return steps(limited: true) }
        return "Add Pcode with +, pick Choose Apps, add \(app) and set it to Always. Or allow every app: see Accessibility below."
    }

    /// Ask macOS, which lists Pcode as wanting it (27.3 shows no prompt of its own for
    /// Accessibility), and open the list.
    @MainActor func openSettings() {
        let anchor: String
        switch self {
        case .accessibility:
            _ = Self.controlsEveryApp(prompt: true)
            anchor = "Privacy_Accessibility"
        case .app(let bundleID, _):
            _ = Self.controls(bundleID, prompt: true)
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
        if #available(macOS 27.3, *) { return controls(kAXTrustedCheckTargetAllApplications as String, prompt: prompt) }
        return trusted([:], prompt: prompt)
    }

    private static func controls(_ target: String, prompt: Bool) -> Bool {
        if #available(macOS 27.3, *) {
            return trusted([kAXTrustedCheckOptionTargetBundleIdentifier as String: target], prompt: prompt)
        }
        return trusted([:], prompt: prompt)
    }

    private static func trusted(_ options: [String: Any], prompt: Bool) -> Bool {
        var options = options
        options[kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String] = prompt
        return AXIsProcessTrustedWithOptions(options as CFDictionary)
    }
}
