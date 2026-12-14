import AppKit
import SwiftUI
import WebKit

/// "Clear Cookies & Site Data" for the page's site: everything WebKit keeps for it in the
/// tab's profile (cookies, local and session storage, IndexedDB, caches, service workers),
/// for un-sticking a broken sign-in loop or testing a logged-out flow.
///
/// WebKit groups a profile's data into one `WKWebsiteDataRecord` per site, named after the
/// site's registrable domain (`example.co.uk`), so clearing `mail.example.co.uk` clears the
/// whole `example.co.uk` record, as Safari's per-site removal does.
enum PCodeBrowserSiteData {
    /// The host the page menu names, without a leading `www.`.
    static func displayHost(for host: String) -> String {
        let normalized = PCodeDomainSuffix.normalize(host)
        return normalized.hasPrefix("www.") ? String(normalized.dropFirst(4)) : normalized
    }

    /// Whether WebKit's record named `recordName` holds data for pages on `host`.
    /// Never a bare public suffix, which no one site owns.
    static func record(_ recordName: String, belongsTo host: String) -> Bool {
        let name = PCodeDomainSuffix.normalize(recordName)
        let host = PCodeDomainSuffix.normalize(host)
        guard !name.isEmpty, !host.isEmpty, !PCodeDomainSuffix.isRegistryPublicSuffix(name) else { return false }
        return host == name || host.hasSuffix("." + name)
    }
}

extension PCodeBrowserTab {
    /// The page's host when it's an ordinary web page whose site data can be cleared.
    var siteDataHost: String? {
        PCodeBrowserTab.unloadableURL(currentURLString)?.host.map(PCodeDomainSuffix.normalize)
    }

    /// Removes every kind of website data this tab's profile holds for the page's site, then
    /// reloads the page so it starts fresh. Returns how many site records were removed.
    @discardableResult
    func clearSiteData() async -> Int {
        guard !isClosed, let host = siteDataHost else { return 0 }
        let store = dataStore
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        let records = await store.dataRecords(ofTypes: types)
            .filter { PCodeBrowserSiteData.record($0.displayName, belongsTo: host) }
        if !records.isEmpty {
            await store.removeData(ofTypes: types, for: records)
        }
        // A restored or unloaded page loads fresh on its own; a closed tab stays closed.
        if !isClosed, deferredURL == nil, let view = _webView {
            if view.isLoading { view.stopLoading() }
            pendingUserLoad = .reload
            view.reload()
        }
        return records.count
    }

    /// Asks first: clearing signs the user out of the site everywhere in this profile.
    func confirmClearSiteData() {
        guard let host = siteDataHost else { return }
        let site = PCodeBrowserSiteData.displayHost(for: host)
        let alert = NSAlert()
        alert.messageText = "Clear cookies and site data for \(site)?"
        alert.informativeText = "This signs you out of \(site) and removes its saved storage and cache "
            + "in the \(settings.profile(id: historyProfileID)?.name ?? "current") profile. "
            + "This page reloads; other open tabs on the site keep what's already loaded until they reload."
        alert.addButton(withTitle: "Clear")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task { await clearSiteData() }
    }
}

/// Page-menu item for the current site; hidden for pages without one (blank, local, extension).
struct PCodeBrowserClearSiteDataItem: View {
    @ObservedObject var tab: PCodeBrowserTab

    var body: some View {
        if let host = tab.siteDataHost {
            Button {
                tab.confirmClearSiteData()
            } label: {
                Label("Clear Cookies & Site Data for \(PCodeBrowserSiteData.displayHost(for: host))…",
                      systemImage: "trash")
            }
        }
    }
}
