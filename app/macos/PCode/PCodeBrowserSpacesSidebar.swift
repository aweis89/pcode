import AppKit
import SwiftUI

/// A row in the pinned section: an open pinned tab, or one whose page is closed.
enum PCodeBrowserPinnedItem: Identifiable {
    case live(PCodeBrowserEntry)
    case dormant(PCodeBrowserDormantTab)

    var id: UUID {
        switch self {
        case .live(let entry): return entry.id
        case .dormant(let tab): return tab.id
        }
    }

    var order: Int {
        switch self {
        case .live(let entry): return entry.order
        case .dormant(let tab): return tab.order
        }
    }

    /// Interleaves open and closed pinned tabs by opening order.
    static func merge(_ live: [PCodeBrowserEntry], _ dormant: [PCodeBrowserDormantTab]) -> [PCodeBrowserPinnedItem] {
        (live.map(Self.live) + dormant.map(Self.dormant)).sorted { $0.order > $1.order }
    }
}

/// Pure presentation rules for sidebar tab rows: whether a tab's profile differs from the
/// active space's profile, and what secondary detail text to show under the title.
enum PCodeBrowserTabPresentation {
    /// A space with no explicit profile implies the built-in Default profile.
    static func expectedProfileID(spaceProfileID: UUID?) -> UUID {
        spaceProfileID ?? PCodeBrowserProfile.defaultID
    }

    /// True only when a tab belongs to a different profile than the space implies.
    static func isForeignProfile(_ profileID: UUID, spaceProfileID: UUID?) -> Bool {
        profileID != expectedProfileID(spaceProfileID: spaceProfileID)
    }

    /// Secondary text under an open tab's title. Omits the profile when the space implies it,
    /// and the site when the title already names it.
    static func detail(url: String, title: String, project: String?, foreignProfileName: String?) -> String {
        let host = URL(string: url)?.host.flatMap { $0.isEmpty ? nil : $0 }
        return [host.flatMap { site($0, title: title) }, project, foreignProfileName]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    /// Secondary text under a closed pinned tab's title.
    static func dormantDetail(url: String, title: String, foreignProfileName: String?) -> String {
        let host = URL(string: url)?.host.flatMap { $0.isEmpty ? nil : $0 }
        // No host (about:blank) falls back to the raw URL; a host the title names is dropped.
        let shown: String? = if let host { site(host, title: title) } else { url }
        return [shown, foreignProfileName]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    /// The host without `www.`, or nil when the title already says which site this is
    /// ("YouTube" on youtube.com, a bare-host title like "www.apple.com").
    /// Matches whole words only, and keeps any subdomain that could matter (myteam.slack.com).
    static func site(_ host: String, title: String) -> String? {
        let bare = strip(host.lowercased(), prefix: "www.")
        let words = Set(title.lowercased()
            .split { !($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }
            .map { strip(String($0).trimmingCharacters(in: CharacterSet(charactersIn: ".")), prefix: "www.") })
        if words.contains(bare) { return nil }
        // Only a bare domain (or a throwaway m./mobile. prefix) can be named by its label alone.
        let domain = ["m.", "mobile."].reduce(bare) { strip($0, prefix: $1) }
        let labels = domain.split(separator: ".").map(String.init)
        if labels.count == 2, labels[0].count >= 3, words.contains(labels[0]) { return nil }
        return bare
    }

    private static func strip(_ text: String, prefix: String) -> String {
        text.hasPrefix(prefix) ? String(text.dropFirst(prefix.count)) : text
    }

    /// Secondary text under an archived tab's title.
    static func archiveDetail(url: String, foreignProfileName: String?, age: String) -> String {
        [PCodeBrowserRegistry.siteFolder(url), foreignProfileName, age]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }
}

/// Cuts a small circular notch out of the bottom-trailing corner of a site icon so an
/// overlaid foreign-profile dot has a clean transparent halo against any row background.
private struct SiteIconDotCutout: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.addRect(rect)
        let cutout = CGRect(x: rect.maxX - 6, y: rect.maxY - 6, width: 8, height: 8)
        path.addEllipse(in: cutout)
        return path
    }
}

/// Gives dark, transparent-backed favicons a light rounded backing in dark mode so they stay
/// legible on the dark sidebar, the way Safari does. Other icons just take the frame.
private struct PCodeFaviconPlatter: ViewModifier {
    let isDark: Bool
    let size: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    @ViewBuilder
    func body(content: Content) -> some View {
        if isDark && colorScheme == .dark {
            content
                .frame(width: size - 4, height: size - 4)
                .frame(width: size, height: size)
                .background(Color.white.opacity(0.88), in: RoundedRectangle(cornerRadius: 3))
        } else {
            content.frame(width: size, height: size)
        }
    }
}

extension View {
    fileprivate func faviconPlatter(_ isDark: Bool, size: CGFloat) -> some View {
        modifier(PCodeFaviconPlatter(isDark: isDark, size: size))
    }
}

/// Site favicon for a sidebar tab row, falling back to a neutral site initial or globe.
/// When `foreignProfile` is non-nil (the tab's profile differs from the active space's),
/// a small coloured dot marks the exception in the bottom-trailing corner.
@MainActor
struct PCodeBrowserSiteIcon: View {
    let url: String
    var foreignProfile: PCodeBrowserProfile? = nil
    /// Closed archive entries reuse cached icons without sending network probes on popover open.
    var allowFetch: Bool = true
    @ObservedObject private var icons = PCodeBrowserFavicons.shared

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            iconContent
            if let foreignProfile {
                Circle()
                    .fill(PCodeBrowserProfileBadge.color(for: foreignProfile.id))
                    .frame(width: 6, height: 6)
                    .offset(x: 1, y: 1)
            }
        }
        .frame(width: 18, height: 18)
        .task(id: url) {
            if allowFetch { icons.loadIfNeeded(forURL: url) }
        }
    }

    @ViewBuilder
    private var iconContent: some View {
        let hasDot = foreignProfile != nil
        if let image = icons.cachedImage(forURL: url) {
            let icon = Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .faviconPlatter(icons.needsLightBacking(forURL: url), size: 16)
                .clipShape(RoundedRectangle(cornerRadius: 3))
            if hasDot {
                icon.clipShape(SiteIconDotCutout(), style: FillStyle(eoFill: true))
            } else {
                icon
            }
        } else if let letter = PCodeBrowserFavicons.fallbackLetter(for: url) {
            // Clip only the backing shape: an even-odd clipShape on Text drops glyphs on macOS.
            let tile = RoundedRectangle(cornerRadius: 4)
                .fill(Color.primary.opacity(0.08))
            ZStack {
                if hasDot {
                    tile.clipShape(SiteIconDotCutout(), style: FillStyle(eoFill: true))
                } else {
                    tile
                }
                Text(letter)
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .frame(width: 16, height: 16)
        } else {
            Image(systemName: "globe")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 16, height: 16)
        }
    }
}

/// A pinned tab whose page is closed, dimmed until clicked.
@MainActor
struct PCodeBrowserDormantRow: View {
    let tab: PCodeBrowserDormantTab
    let profile: PCodeBrowserProfile?
    var foreignProfile: PCodeBrowserProfile? = nil
    let open: () -> Void
    let unpin: () -> Void
    @State private var hovered = false

    var body: some View {
        let subtitle = PCodeBrowserTabPresentation.dormantDetail(
            url: tab.url, title: tab.title, foreignProfileName: foreignProfile?.name
        )
        HStack(spacing: 5) {
            Button(action: open) {
                HStack(spacing: 7) {
                    PCodeBrowserSiteIcon(url: tab.url, foreignProfile: foreignProfile).opacity(0.6)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(tab.title).font(.system(size: 12))
                        if !subtitle.isEmpty {
                            Text(subtitle).font(.system(size: 10))
                        }
                    }
                    .lineLimit(1)
                    .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .help([tab.title, tab.url, profile?.name, "Closed. Click to reopen."]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n"))
            // The Pinned heading already says it's pinned; the button only appears to unpin.
            if hovered {
                Button(action: unpin) { Image(systemName: "pin.slash") }
                    .foregroundStyle(.secondary)
                    .help("Unpin tab")
            }
        }
        .accessibilityAction(named: "Unpin") { unpin() }
        .font(.system(size: 10, weight: .medium))
        .buttonStyle(.plain)
        .padding(6)
        .background(Color.primary.opacity(hovered ? 0.06 : 0), in: RoundedRectangle(cornerRadius: 6))
        .onHover { hovered = $0 }
    }
}

/// Icon-only favourites above the tab list: the active space's own plus the shared ones.
@MainActor
struct PCodeBrowserFavoritesGrid: View {
    @ObservedObject var browser: PCodeWindowBrowser
    @ObservedObject var registry: PCodeBrowserRegistry
    let selectedID: UUID?
    @Binding var dropTarget: String?

    var body: some View {
        let open = Dictionary(registry.entries.compactMap { entry in entry.favoriteID.map { ($0, entry) } },
                              uniquingKeysWith: { first, _ in first })
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 38, maximum: 64), spacing: 6)], spacing: 6) {
            ForEach(registry.favorites(in: browser.activeSpaceID)) { favorite in
                let entry = open[favorite.id]
                PCodeBrowserFavoriteTile(
                    favorite: favorite, title: entry?.title ?? favorite.title, isOpen: entry != nil,
                    selected: entry != nil && entry?.id == selectedID, tab: entry?.tab
                ) { browser.openFavorite(favorite.id) }
                    .contextMenu { menu(favorite, entry: entry) }
                    .draggable(PCodeBrowserFavoriteDrag.payload(favorite.id))
                    .modifier(FavoriteDrop { items in drop(items, onto: favorite.id) })
            }
        }
        .padding(4)
        .modifier(TabDrop(key: "favorites:", dropTarget: $dropTarget, registry: registry) { ids in
            for id in ids { registry.addFavorite(from: id, in: browser.activeSpaceID) }
        } openLink: { url in
            let profileID = registry.profileID(in: browser.activeSpaceID) ?? PCodeBrowserProfile.defaultID
            registry.addFavorite(url: url, profileID: profileID, in: browser.activeSpaceID)
        })
    }

    /// A favourite dropped on a tile takes its slot. The tile also catches what the grid
    /// would have (sidebar tabs, page links), so those become favourites in that slot.
    private func drop(_ items: [String], onto target: UUID) -> Bool {
        if let id = items.lazy.compactMap(PCodeBrowserFavoriteDrag.id(from:)).first {
            registry.moveFavorite(id, onto: target)
            return true
        }
        let space = browser.activeSpaceID
        var added = PCodeBrowserTabDrag.ids(from: items, among: Set(registry.entries.map(\.id)))
            .compactMap { registry.addFavorite(from: $0, in: space) }
        if added.isEmpty {
            let profileID = registry.profileID(in: space) ?? PCodeBrowserProfile.defaultID
            added = items.compactMap(PCodeBrowserTabDrag.webLink)
                .compactMap { registry.addFavorite(url: $0, profileID: profileID, in: space) }
        }
        for favorite in added { registry.moveFavorite(favorite.id, onto: target) }
        return !added.isEmpty
    }

    @ViewBuilder
    private func menu(_ favorite: PCodeBrowserFavorite, entry: PCodeBrowserEntry?) -> some View {
        Button("Open") { browser.openFavorite(favorite.id) }
        if let entry {
            Button("Go Back to Saved Address") { registry.resetFavorite(favorite.id) }
                .disabled(PCodeBrowserRegistry.safeURL(entry.url) == favorite.url)
            Button("Close Tab") { browser.closeTabs([entry.id]) }
            Button("Unload Tab") { registry.unload([entry.id]) }
                .disabled(!registry.canUnload(entry))
            PCodeBrowserMuteMenuItem(tab: entry.tab)
        }
        Divider()
        Button("Rename…") {
            guard let name = PCodeBrowserNavigator.askText(
                title: "Rename Favourite", initial: favorite.title, placeholder: favorite.host,
                message: "Leave it empty to show the site's name.") else { return }
            registry.renameFavorite(favorite.id, to: name)
        }
        Button("Copy URL") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(favorite.url, forType: .string)
        }
        if registry.spaces.count > 1 {
            Toggle("Show in All Spaces", isOn: Binding(
                get: { favorite.isShared },
                set: { registry.setFavoriteShared(favorite.id, $0, in: browser.activeSpaceID) }))
        }
        Divider()
        Button("Remove from Favourites") { registry.removeFavorite(favorite.id) }
    }
}

/// Favourite tiles drag as plain text so they stay out of the tab-drop paths.
enum PCodeBrowserFavoriteDrag {
    static let prefix = "pcode-favorite:"

    static func payload(_ id: UUID) -> String { prefix + id.uuidString }

    static func id(from item: String) -> UUID? {
        guard item.hasPrefix(prefix) else { return nil }
        return UUID(uuidString: String(item.dropFirst(prefix.count)))
    }
}

/// Lets a favourite tile take a drop, outlining it while targeted.
private struct FavoriteDrop: ViewModifier {
    let perform: ([String]) -> Bool
    @State private var targeted = false

    func body(content: Content) -> some View {
        content
            .overlay {
                if targeted {
                    RoundedRectangle(cornerRadius: 8).stroke(Color.accentColor, lineWidth: 2)
                        .allowsHitTesting(false)
                }
            }
            .dropDestination(for: String.self) { items, _ in perform(items) } isTargeted: { targeted = $0 }
    }
}

@MainActor
private struct PCodeBrowserFavoriteTile: View {
    let favorite: PCodeBrowserFavorite
    let title: String
    let isOpen: Bool
    let selected: Bool
    /// The favourite's open tab, for its audio indicator.
    var tab: PCodeBrowserTab? = nil
    let open: () -> Void
    @ObservedObject private var icons = PCodeBrowserFavicons.shared
    @State private var hovered = false

    var body: some View {
        tile.overlay(alignment: .topTrailing) {
            if let tab { PCodeBrowserAudioButton(tab: tab, size: 8).padding(2) }
        }
    }

    private var tile: some View {
        Button(action: open) {
            ZStack {
                if let image = icons.cachedImage(forURL: favorite.url) {
                    Image(nsImage: image).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
                        .faviconPlatter(icons.needsLightBacking(forURL: favorite.url), size: 18)
                        .clipShape(RoundedRectangle(cornerRadius: 3))
                } else {
                    Text(PCodeBrowserFavicons.fallbackLetter(for: favorite.url) ?? "?")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 20, height: 20)
                        .background(Circle().fill(PCodeBrowserProfileBadge.color(for: favorite.profileID)))
                }
            }
            .frame(maxWidth: .infinity, minHeight: 34)
            .background(background, in: RoundedRectangle(cornerRadius: 8))
            .overlay(alignment: .bottom) {
                if isOpen && !selected {
                    Capsule().fill(Color.secondary).frame(width: 10, height: 2).padding(.bottom, 3)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(title)\n\(favorite.url)")
        .onHover { hovered = $0 }
        .task(id: favorite.url) { icons.loadIfNeeded(forURL: favorite.url) }
    }

    private var background: Color {
        if selected { return Color.accentColor.opacity(0.22) }
        return Color.primary.opacity(hovered ? 0.1 : 0.05)
    }
}

/// Shared across all surfaces. Only the archive button belongs to Browser.
@MainActor
struct PCodeSpaceBar: View {
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var registry: PCodeBrowserRegistry
    @Binding var editor: PCodeSpaceDraft?
    let showsArchive: Bool
    @State private var dropTarget: String?
    @State private var showingArchive = false
    @State private var swipeStep: Int?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var previewSpace: PCodeSpace? {
        guard let swipeStep else { return nil }
        return registry.adjacentSpace(swipeStep, from: workspace.activeSpaceID)
    }

    var body: some View {
        let active = workspace.activeSpace
        let preview = previewSpace
        let shown = preview ?? active
        let previewing = preview != nil && preview?.id != active.id
        HStack(spacing: 6) {
            if showsArchive {
                Button { showingArchive.toggle() } label: {
                    Image(systemName: "archivebox").frame(width: 18, height: 18).contentShape(Rectangle())
                }
                .accessibilityLabel("Archived tabs")
                .help("Archived tabs")
                .popover(isPresented: $showingArchive, arrowEdge: .top) {
                    PCodeBrowserArchiveList(browser: workspace.browser, registry: registry) { showingArchive = false }
                }
            }
            Menu {
                ForEach(registry.spaces) { space in
                    let unread = workspace.spaceUnreadCount(space.id)
                    Button { workspace.switchSpace(space.id) } label: {
                        Label(space.name + (unread > 0 ? " (\(unread) unread)" : ""),
                              systemImage: space.id == active.id ? "checkmark" : "circle")
                    }
                }
                if registry.spaces.count > 1 {
                    Button("Previous Space") { workspace.switchToPreviousSpace() }
                }
                Divider()
                spaceMenu(active, chooseWindowTarget: true)
            } label: {
                Text(shown.name).lineLimit(1).truncationMode(.tail)
                    .foregroundStyle(previewing ? shown.tint : Color.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .menuStyle(.borderlessButton)
            .frame(minWidth: 58)
            .accessibilityLabel("Switch Space: \(active.name)")
            .help("Switch Space or manage projects")
            .contextMenu { spaceMenu(active) }
            Spacer(minLength: 0)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    ForEach(registry.spaces) { space in dot(space, active: space.id == shown.id) }
                }.fixedSize()
                dot(shown, active: true)
            }
            Button { editor = PCodeSpaceDraft() } label: {
                Image(systemName: "plus").frame(width: 18, height: 18).contentShape(Rectangle())
            }
            .accessibilityLabel("New Space")
            .help("New Space")
        }
        .buttonStyle(.plain)
        .font(.system(size: 11, weight: .medium))
        .frame(height: 24)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(shown.tint.opacity(previewing ? 0.14 : 0))
                .padding(.horizontal, -4))
        .background(PCodeSwipeMarker.browserSpace(workspace))
        .onReceive(workspace.activeSpaceSwipe.$amount.map(PCodeSwipeMarker.spaceStep).removeDuplicates()) {
            swipeStep = $0
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: shown.id)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: previewing)
    }

    private func dot(_ space: PCodeSpace, active: Bool) -> some View {
        let unread = workspace.spaceUnreadCount(space.id)
        return Button { workspace.switchSpace(space.id) } label: {
            Group {
                if let icon = space.icon, space.iconIsEmoji {
                    Text(icon).font(.system(size: active ? 13 : 11))
                } else if let icon = space.icon, !icon.isEmpty {
                    Image(systemName: icon).font(.system(size: active ? 12 : 10, weight: .semibold))
                        .foregroundStyle(active ? space.tint : Color.secondary)
                } else {
                    Circle().fill(active ? space.tint : Color.secondary.opacity(0.5))
                        .frame(width: active ? 8 : 6, height: active ? 8 : 6)
                }
            }
            .frame(width: 18, height: 18)
            .background(Circle().fill(space.tint.opacity(active ? 0.18 : 0)))
            .contentShape(Rectangle())
        }
        .overlay(alignment: .topTrailing) {
            if unread > 0 {
                Text(unread > 9 ? "9+" : String(unread))
                    .font(.system(size: 8, weight: .bold)).foregroundStyle(.white)
                    .padding(.horizontal, 2).frame(minWidth: 11, minHeight: 11)
                    .background(Color.red, in: Capsule()).offset(x: 4, y: -3)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .accessibilityLabel(space.name + (unread > 0 ? ", \(unread) unread" : ""))
        .accessibilityAddTraits(active ? .isSelected : [])
        .help(space.name + (active ? "" : "\nDrop tabs here to move them to this space"))
        .contextMenu { spaceMenu(space) }
        .modifier(TabDrop(key: "space:\(space.id.uuidString)", dropTarget: $dropTarget, registry: registry) { ids in
            registry.move(ids, toSpace: space.id)
        })
    }

    @ViewBuilder
    private func spaceMenu(_ space: PCodeSpace, chooseWindowTarget: Bool = false) -> some View {
        Button("Edit Space and Projects…") { editor = PCodeSpaceDraft(space: space) }
        if chooseWindowTarget && registry.spaces.count > 1 {
            Menu("Open in New Window") {
                ForEach(registry.spaces) { target in
                    Button(target.name) { workspace.openSpaceInNewWindow(target.id) }
                }
            }
        } else {
            Button("Open in New Window") { workspace.openSpaceInNewWindow(space.id) }
        }
        if registry.spaces.count > 1 {
            Divider()
            Button("Delete Space…") { delete(space) }
        }
    }

    private func delete(_ space: PCodeSpace) {
        let alert = NSAlert()
        alert.messageText = "Delete \u{201C}\(space.name)\u{201D}?"
        alert.informativeText = "Its tabs, pinned tabs and archived tabs move to the neighbouring space. Projects and sessions are not deleted."
        alert.addButton(withTitle: "Delete Space")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        workspace.deleteSpace(space.id)
    }
}

/// The active space's Archive: tabs closed by auto-archive or by hand, newest first.
@MainActor
struct PCodeBrowserArchiveList: View {
    @ObservedObject var browser: PCodeWindowBrowser
    @ObservedObject var registry: PCodeBrowserRegistry
    let dismiss: () -> Void
    @State private var query = ""

    var body: some View {
        let space = browser.activeSpaceID
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let items = registry.archive.filter {
            ($0.spaceID ?? space) == space && (search.isEmpty || $0.matches(search))
        }
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Archived").font(.headline)
                Spacer()
                Text(registry.state.spaces.count > 1 ? browser.activeSpace.name : "")
                    .font(.caption).foregroundStyle(.secondary)
            }
            TextField("Search archived tabs", text: $query).textFieldStyle(.roundedBorder)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(items) { item in row(item) }
                }
            }
            .frame(height: 260)
            .overlay {
                if items.isEmpty {
                    Text(search.isEmpty ? "Nothing archived yet" : "No matching tabs").foregroundStyle(.secondary)
                }
            }
            HStack {
                Text(PCodeBrowserSettingsStore.shared.autoArchive == .never
                    ? "Auto-archive is off."
                    : "Idle tabs archive \(PCodeBrowserSettingsStore.shared.autoArchive.label.lowercased()).")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Clear") { registry.removeArchived(items.map(\.id)) }
                    .disabled(items.isEmpty)
            }
            .controlSize(.small)
        }
        .padding(12)
        .frame(width: 320)
    }

    private func row(_ item: PCodeBrowserArchivedTab) -> some View {
        let profile = browser.globalStore.settings.profile(id: item.profileID)
        let foreignProfile: PCodeBrowserProfile? = PCodeBrowserTabPresentation.isForeignProfile(
            item.profileID, spaceProfileID: registry.profileID(in: browser.activeSpaceID)
        ) ? profile : nil
        return HStack(spacing: 6) {
            Button {
                dismiss()
                browser.restoreArchivedTab(item.id)
            } label: {
                HStack(spacing: 7) {
                    PCodeBrowserSiteIcon(url: item.url, foreignProfile: foreignProfile, allowFetch: false)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.displayTitle).font(.system(size: 12)).lineLimit(1)
                        Text(PCodeBrowserTabPresentation.archiveDetail(
                            url: item.url, foreignProfileName: foreignProfile?.name, age: Self.age(item.archivedAt)
                        ))
                            .font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .help([item.displayTitle, item.url, profile?.name, "Click to reopen."]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n"))
            Button { registry.removeArchived([item.id]) } label: { Image(systemName: "xmark") }
                .foregroundStyle(.secondary).help("Remove from Archive")
        }
        .buttonStyle(.plain)
        .padding(5)
    }

    private static func age(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}
