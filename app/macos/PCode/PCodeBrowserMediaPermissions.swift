import Combine
import SwiftUI
import WebKit

// Site permissions for pages in the Browser: camera and microphone (getUserMedia: Meet,
// Zoom, Loom), screen sharing (getDisplayMedia), geolocation and web notifications.
// WebKit (or the notification shim) asks `PCodeBrowserTab`; the decision rules live here so
// they can be tested without a real WKSecurityOrigin, and "Always Allow" grants persist per
// profile and origin beside the browser settings.

enum PCodeBrowserMediaDevice: String, Codable, CaseIterable, Comparable, Sendable {
    case camera
    case microphone
    case screen
    case location
    case notifications

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    var title: String {
        switch self {
        case .camera: return "Camera"
        case .microphone: return "Microphone"
        case .screen: return "Screen Sharing"
        case .location: return "Location"
        case .notifications: return "Notifications"
        }
    }
}

/// The devices one capture request wants.
struct PCodeBrowserMediaRequest: Equatable, Hashable, Sendable {
    let devices: Set<PCodeBrowserMediaDevice>

    init(devices: Set<PCodeBrowserMediaDevice>) {
        self.devices = devices
    }

    /// Nil for a capture type this build doesn't know (denied).
    init?(_ type: WKMediaCaptureType) {
        switch type {
        case .camera: devices = [.camera]
        case .microphone: devices = [.microphone]
        case .cameraAndMicrophone: devices = [.camera, .microphone]
        @unknown default: return nil
        }
    }

    static let screen = PCodeBrowserMediaRequest(devices: [.screen])
    static let location = PCodeBrowserMediaRequest(devices: [.location])
    static let notifications = PCodeBrowserMediaRequest(devices: [.notifications])

    /// "camera", "microphone" or "camera and microphone" (or "screen", "location", ...).
    var label: String { Self.label(for: devices) }

    var key: String { devices.sorted().map(\.rawValue).joined(separator: "+") }

    /// What the page wants, for the prompt: "<site> wants to <action>".
    var action: String {
        if devices == [.screen] { return "share your screen" }
        if devices == [.location] { return "know your location" }
        if devices == [.notifications] { return "show notifications" }
        return "use your \(label)"
    }

    static func label(for devices: Set<PCodeBrowserMediaDevice>) -> String {
        let av: String? = switch (devices.contains(.camera), devices.contains(.microphone)) {
        case (true, true): "camera and microphone"
        case (true, false): "camera"
        case (false, true): "microphone"
        case (false, false): nil
        }
        let others = devices.subtracting([.camera, .microphone]).sorted().map(\.rawValue)
        let parts = (av.map { [$0] } ?? []) + others
        return parts.isEmpty ? "nothing" : parts.joined(separator: " and ")
    }
}

/// What to do with a capture request before (or instead of) asking the user.
enum PCodeBrowserMediaDecision: Equatable, Sendable {
    case grant
    case deny(DenyReason)
    case prompt

    enum DenyReason: Equatable, Sendable {
        /// The tab is closed or the request type is unknown.
        case unavailable
        /// Not an http(s) origin, so nothing trustworthy to show or remember.
        case opaqueOrigin
        /// The agent is acting on this tab's page; a prompt would stall it and a grant
        /// would hand the agent the user's camera.
        case agentActing
        /// The user said Don't Allow on this page already.
        case deniedOnPage
    }

    static func decide(
        origin: String?,
        request: PCodeBrowserMediaRequest?,
        isClosed: Bool,
        agentActing: Bool,
        granted: Set<PCodeBrowserMediaDevice>,
        deniedOnPage: Bool
    ) -> PCodeBrowserMediaDecision {
        guard !isClosed, let request, !request.devices.isEmpty else { return .deny(.unavailable) }
        guard origin != nil else { return .deny(.opaqueOrigin) }
        if agentActing { return .deny(.agentActing) }
        if request.devices.isSubset(of: granted) { return .grant }
        if deniedOnPage { return .deny(.deniedOnPage) }
        return .prompt
    }
}

/// The user's answer to a camera/microphone prompt.
enum PCodeBrowserMediaChoice: Equatable, Sendable {
    case deny
    case allow
    case alwaysAllow

    var allows: Bool { self != .deny }
}

/// "Always Allow" camera/microphone grants, by profile and origin, saved to `UserDefaults`.
@MainActor
final class PCodeBrowserMediaPermissionStore: ObservableObject {
    static let defaultsKey = "PCodeBrowserMediaPermissions"

    /// Profile id (uuidString) → origin (`https://meet.google.com`) → granted devices.
    @Published private(set) var grants: [String: [String: Set<PCodeBrowserMediaDevice>]]

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.defaultsKey),
           let decoded = try? JSONDecoder().decode([String: [String: Set<PCodeBrowserMediaDevice>]].self, from: data)
        {
            grants = decoded
        } else {
            grants = [:]
        }
    }

    func granted(origin: String, profileID: UUID) -> Set<PCodeBrowserMediaDevice> {
        grants[profileID.uuidString]?[origin] ?? []
    }

    /// Origins with any grant in `profileID`, sorted.
    func origins(profileID: UUID) -> [String] {
        (grants[profileID.uuidString] ?? [:]).keys.sorted()
    }

    func grant(_ devices: Set<PCodeBrowserMediaDevice>, origin: String, profileID: UUID) {
        guard !devices.isEmpty else { return }
        change { $0[profileID.uuidString, default: [:]][origin, default: []].formUnion(devices) }
    }

    func revoke(origin: String, profileID: UUID) {
        change { grants in
            grants[profileID.uuidString]?[origin] = nil
            if grants[profileID.uuidString]?.isEmpty == true { grants[profileID.uuidString] = nil }
        }
    }

    func forgetProfile(_ profileID: UUID) {
        change { $0[profileID.uuidString] = nil }
    }

    private func change(_ body: (inout [String: [String: Set<PCodeBrowserMediaDevice>]]) -> Void) {
        var next = grants
        body(&next)
        guard next != grants else { return }
        grants = next
        if let data = try? JSONEncoder().encode(next) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
    }
}

/// Site permission items for the browser's page menu: shows the current site's remembered
/// grants and revokes them. Nothing shows when the site has none.
struct PCodeBrowserSitePermissionItems: View {
    @ObservedObject var tab: PCodeBrowserTab
    @ObservedObject var permissions: PCodeBrowserMediaPermissionStore

    init(tab: PCodeBrowserTab) {
        self.tab = tab
        permissions = tab.settings.mediaPermissions
    }

    var body: some View {
        if let origin = tab.mediaPermissionOrigin {
            let devices = permissions.granted(origin: origin, profileID: tab.historyProfileID)
            if !devices.isEmpty {
                Button {
                    tab.revokeMediaPermissions(origin: origin)
                } label: {
                    Label(
                        "Revoke \(Self.title(devices)) Access for \(Self.display(origin))",
                        systemImage: Self.symbol(devices)
                    )
                }
            }
        }
    }

    /// "Camera & Microphone", "Location", "Camera, Location & Notifications".
    static func title(_ devices: Set<PCodeBrowserMediaDevice>) -> String {
        let titles = devices.sorted { lhs, rhs in
            PCodeBrowserMediaDevice.allCases.firstIndex(of: lhs)! < PCodeBrowserMediaDevice.allCases.firstIndex(of: rhs)!
        }.map(\.title)
        guard let last = titles.last else { return "" }
        if titles.count == 1 { return last }
        return titles.dropLast().joined(separator: ", ") + " & " + last
    }

    static func symbol(_ devices: Set<PCodeBrowserMediaDevice>) -> String {
        if devices.contains(.camera) { return "video.slash" }
        if devices.contains(.microphone) { return "mic.slash" }
        if devices.contains(.location) { return "location.slash" }
        if devices.contains(.notifications) { return "bell.slash" }
        return "hand.raised.slash"
    }

    static func display(_ origin: String) -> String {
        origin.hasPrefix("https://") ? String(origin.dropFirst("https://".count)) : origin
    }
}
