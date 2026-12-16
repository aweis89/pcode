import AppKit
import Foundation
import WebKit

/// The user's answers about browser extensions, by profile and extension id (its folder or
/// ZIP name under the managed directory). WebKit forgets permission grants between launches,
/// so these are the only record: nothing is granted that the user hasn't approved here.
@MainActor
final class PCodeBrowserExtensionDecisions: ObservableObject {
    static let defaultsKey = "PCodeBrowserExtensionDecisions"

    struct Record: Codable, Equatable {
        /// The install prompt was answered (either way).
        var consented = false
        /// What that answer was. A refused extension stays installed but off.
        var allowed = false
        var enabled = true
        /// `PCodeBrowserExtensionHost.fingerprint` of the extension as the user saw it.
        var fingerprint: String?
        /// Only a verified catalog install can be replaced by a later catalog build.
        var catalogDigest: String?
        /// Permission raw value → granted (true) or denied (false). Runtime refusals aren't
        /// stored (they last the session), so a later request can ask again.
        var permissions: [String: Bool] = [:]
        /// Match pattern string → granted (true) or denied (false).
        var patterns: [String: Bool] = [:]
    }

    /// Profile id (uuidString) → extension id → record.
    @Published private(set) var records: [String: [String: Record]]
    private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.defaultsKey),
           let decoded = try? JSONDecoder().decode([String: [String: Record]].self, from: data) {
            records = decoded
        } else {
            records = [:]
        }
    }

    func record(_ extensionID: String, profileID: UUID) -> Record? {
        records[profileID.uuidString]?[extensionID]
    }

    func update(_ extensionID: String, profileID: UUID, _ change: (inout Record) -> Void) {
        var record = record(extensionID, profileID: profileID) ?? Record()
        change(&record)
        records[profileID.uuidString, default: [:]][extensionID] = record
        save()
    }

    func forget(_ extensionID: String, profileID: UUID) {
        records[profileID.uuidString]?[extensionID] = nil
        if records[profileID.uuidString]?.isEmpty == true { records[profileID.uuidString] = nil }
        save()
    }

    func forgetProfile(_ profileID: UUID) {
        guard records.removeValue(forKey: profileID.uuidString) != nil else { return }
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(records) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
    }
}

/// One question for the user: may this extension have these permissions?
struct PCodeBrowserExtensionPermissionRequest {
    enum Kind { case install, runtime }
    let kind: Kind
    let extensionName: String
    /// Human-readable lines, one per permission or site.
    let items: [String]
    /// The window to attach the sheet to; nil picks the key window.
    let window: NSWindow?
}

/// Answers a permission request: true grants everything asked, false grants nothing.
typealias PCodeBrowserExtensionPrompter = @MainActor (PCodeBrowserExtensionPermissionRequest) async -> Bool

@available(macOS 15.4, *)
enum PCodeBrowserExtensionPermissionText {
    /// What a permission lets the extension do, in plain words.
    static func describe(_ permission: WKWebExtension.Permission) -> String {
        switch permission {
        case .activeTab: return "Access the current page when you use the extension"
        case .alarms: return "Run scheduled tasks"
        case .clipboardWrite: return "Write to the clipboard"
        case .contextMenus, .menus: return "Add items to context menus"
        case .cookies: return "Read and change cookies"
        case .declarativeNetRequest: return "Block or change content on pages"
        case .declarativeNetRequestFeedback: return "See which content it blocked or changed"
        case .declarativeNetRequestWithHostAccess: return "Block or change content on sites it can access"
        case .nativeMessaging: return "Exchange messages with apps on this Mac"
        case .scripting: return "Run scripts on sites it can access"
        case .storage: return "Store data"
        case .tabs: return "See the address and title of your tabs"
        case .unlimitedStorage: return "Store an unlimited amount of data"
        case .webNavigation: return "See the pages you navigate to"
        case .webRequest: return "Observe network requests"
        default: return permission.rawValue
        }
    }

    /// Which sites a match pattern covers, in plain words.
    static func describe(_ pattern: WKWebExtension.MatchPattern) -> String {
        if pattern.matchesAllURLs || pattern.matchesAllHosts {
            return "Read and change all websites"
        }
        guard let host = pattern.host, !host.isEmpty else { return "Access \(pattern.string)" }
        if host.hasPrefix("*.") {
            return "Read and change \(host.dropFirst(2)) and its subdomains"
        }
        return "Read and change \(host)"
    }

    static func describe(permissions: Set<WKWebExtension.Permission>, patterns: Set<WKWebExtension.MatchPattern>) -> [String] {
        let sites = patterns.map(describe)
        let all = sites.contains("Read and change all websites") ? ["Read and change all websites"] : sites
        return Array(Set(all)).sorted() + Array(Set(permissions.map(describe))).sorted()
    }
}

enum PCodeBrowserExtensionPrompt {
    /// The default button refuses, so a stray Return never grants anything.
    @MainActor
    static func alert(for request: PCodeBrowserExtensionPermissionRequest) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        switch request.kind {
        case .install:
            alert.messageText = "Allow “\(request.extensionName)” to run?"
            alert.informativeText = request.items.isEmpty
                ? "The extension asks for no special permissions."
                : "The extension asks to:\n" + request.items.map { "• \($0)" }.joined(separator: "\n")
            alert.addButton(withTitle: "Don't Allow")
            alert.addButton(withTitle: "Allow")
        case .runtime:
            alert.messageText = "“\(request.extensionName)” wants more access"
            alert.informativeText = "It asks to:\n" + request.items.map { "• \($0)" }.joined(separator: "\n")
            alert.addButton(withTitle: "Don't Allow")
            alert.addButton(withTitle: "Allow")
        }
        return alert
    }

    @MainActor
    static func ask(_ request: PCodeBrowserExtensionPermissionRequest) async -> Bool {
        let alert = alert(for: request)
        let window = request.window ?? NSApp.keyWindow ?? NSApp.mainWindow
        guard let window, window.isVisible, window.attachedSheet == nil else {
            return alert.runModal() == .alertSecondButtonReturn
        }
        return await withCheckedContinuation { done in
            alert.beginSheetModal(for: window) { response in
                done.resume(returning: response == .alertSecondButtonReturn)
            }
        }
    }
}
