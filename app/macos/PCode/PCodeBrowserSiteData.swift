import AppKit
import SwiftUI
import WebKit

/// "Clear Cookies & Site Data" for the page's site: everything WebKit keeps for it in the
/// tab's profile (cookies, local and session storage, IndexedDB, caches, service workers),
/// for un-sticking a broken sign-in loop or testing a logged-out flow.
///
/// WebKit groups a profile's data into one `WKWebsiteDataRecord` per site, named after the
/// site's registrable domain (`example.co.uk`), so clearing `mail.example.co.uk` clears the
/// whole `example.co.uk` record, as Safari's per-site removal does. The prompt names the
/// records it will clear, not the page's host.
enum PCodeBrowserSiteData {
    /// The host the page menu names, without a leading `www.`.
    static func displayHost(for host: String) -> String {
        let normalized = PCodeDomainSuffix.normalize(host)
        return normalized.hasPrefix("www.") ? String(normalized.dropFirst(4)) : normalized
    }

    /// Whether WebKit's record named `recordName` holds data for pages on `host`.
    /// Never a bare public or shared-hosting suffix, which no one site owns; IP addresses
    /// match only themselves.
    static func record(_ recordName: String, belongsTo host: String) -> Bool {
        let name = PCodeDomainSuffix.normalize(recordName)
        let host = PCodeDomainSuffix.normalize(host)
        guard !name.isEmpty, !host.isEmpty, !PCodeDomainSuffix.isRegistryPublicSuffix(name),
              !PCodeDomainSuffix.isSharedHostingSuffix(name)
        else { return false }
        if host == name { return true }
        return !isIPLiteral(host) && host.hasSuffix("." + name)
    }

    /// "example.com", "example.com and cdn.example.com", or the page's host when nothing's stored.
    static func describe(_ recordNames: [String], host: String) -> String {
        let names = Array(Set(recordNames.map(PCodeDomainSuffix.normalize))).sorted()
        guard let last = names.last else { return displayHost(for: host) }
        if names.count == 1 { return last }
        return names.dropLast().joined(separator: ", ") + " and " + last
    }

    private static func isIPLiteral(_ host: String) -> Bool {
        host.contains(":") || host.allSatisfy { $0.isASCII && ($0.isNumber || $0 == ".") }
    }
}

extension PCodeBrowserTab {
    /// The page's host when it's an ordinary web page whose site data can be cleared.
    var siteDataHost: String? {
        PCodeBrowserTab.unloadableURL(currentURLString)?.host.map(PCodeDomainSuffix.normalize)
    }

    /// The records this tab's profile keeps for `host`.
    func siteDataRecords(for host: String) async -> [WKWebsiteDataRecord] {
        await dataStore.dataRecords(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes())
            .filter { PCodeBrowserSiteData.record($0.displayName, belongsTo: host) }
    }

    /// Removes every kind of website data this tab's profile holds for the page's site, then
    /// reloads the page so it starts fresh (unless it moved on to another site meanwhile).
    /// Returns how many site records were removed.
    @discardableResult
    func clearSiteData(_ given: [WKWebsiteDataRecord]? = nil) async -> Int {
        guard !isClosed, let host = siteDataHost else { return 0 }
        let records: [WKWebsiteDataRecord]
        if let given { records = given } else { records = await siteDataRecords(for: host) }
        if !records.isEmpty {
            await dataStore.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), for: records)
        }
        // A restored or unloaded page loads fresh on its own; a closed tab stays closed.
        if !isClosed, siteDataHost == host, deferredURL == nil, let view = _webView {
            if view.isLoading { view.stopLoading() }
            pendingUserLoad = .reload
            view.reload()
        }
        return records.count
    }

    /// Asks first, naming exactly what goes: clearing signs the user out of the site
    /// everywhere in this profile.
    func confirmClearSiteData() {
        guard let host = siteDataHost else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let records = await self.siteDataRecords(for: host)
            guard !self.isClosed, self.siteDataHost == host else { return }
            let site = PCodeBrowserSiteData.describe(records.map(\.displayName), host: host)
            let profile = self.settings.profile(id: self.historyProfileID)?.name ?? "current"
            let alert = NSAlert()
            alert.messageText = "Clear cookies and site data for \(site)?"
            alert.informativeText = records.isEmpty
                ? "The \(profile) profile has nothing stored for \(site). The page will reload."
                : "This signs you out of \(site) and removes its saved storage and cache in the "
                    + "\(profile) profile. This page reloads; other open tabs on the site keep "
                    + "what's already loaded until they reload."
            alert.addButton(withTitle: "Clear")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            await self.clearSiteData(records)
        }
    }
}

/// Page-menu item for the current site; hidden for pages without one (blank, local, extension).
struct PCodeBrowserClearSiteDataItem: View {
    @ObservedObject var tab: PCodeBrowserTab

    var body: some View {
        if tab.siteDataHost != nil {
            Button {
                tab.confirmClearSiteData()
            } label: {
                Label("Clear Cookies & Site Data…", systemImage: "trash")
            }
        }
    }
}
