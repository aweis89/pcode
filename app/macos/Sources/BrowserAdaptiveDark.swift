import AppKit
import Combine
import SwiftUI
import WebKit

// Safari 27.3's Adaptive Dark Mode: WebKit repaints light pages dark and leaves pages with their
// own dark mode alone. WebKit offers embedders no public API for it, only a private `WKPreferences`
// switch, so everything here hides itself where that switch doesn't exist.

/// The saved choice: on or off everywhere, minus the sites the user exempted.
struct BrowserAdaptiveDarkMode: Codable, Equatable {
    var enabled = false
    var excludedHosts: [String] = []
    /// The user has used or dismissed the labelled "Go dark" offer.
    var introduced = false

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        enabled = (try? container.decode(Bool.self, forKey: .enabled)) ?? false
        excludedHosts = (try? container.decode([String].self, forKey: .excludedHosts)) ?? []
        introduced = (try? container.decode(Bool.self, forKey: .introduced)) ?? false
    }

    /// The host a per-site choice for `url` is saved under. Unlike content blocking this
    /// includes localhost: a local page may well need its real colors.
    static func siteHost(for url: URL?) -> String? {
        guard let url else { return nil }
        let resolved = BrowserTrust.trustURL(for: url)
        guard ["http", "https"].contains(resolved.scheme?.lowercased()), let host = resolved.host else { return nil }
        let normalized = BrowserContentBlocking.normalizedSiteHost(host) ?? BrowserTrust.normalizedHost(host)
        return normalized.isEmpty ? nil : normalized
    }

    func excludes(host: String?) -> Bool {
        guard let host else { return false }
        return excludedHosts.contains { Self.host(host, matches: $0) }
    }

    mutating func setExcluded(_ excluded: Bool, host: String) {
        excludedHosts.removeAll { Self.host(host, matches: $0) }
        if excluded { excludedHosts.append(host) }
    }

    private static func host(_ host: String, matches entry: String) -> Bool {
        host == entry || BrowserContentBlocking.host(host, matches: entry)
    }
}

/// Keeps one web view's Adaptive Dark Mode in step with the settings, the page's site and the
/// surrounding appearance.
@MainActor
final class BrowserAdaptiveDark: ObservableObject {
    /// What the toolbar shows.
    struct PageState: Equatable {
        var host: String?
        var isDarkAppearance = false
        var isBright = false
    }

    @Published private(set) var page = PageState()
    /// Whether WebKit is adapting this web view's light pages right now.
    private(set) var isActive = false

    private weak var view: WKWebView?
    private var mode = BrowserAdaptiveDarkMode()
    private var captures = 0
    private var showsOriginalColors = false
    private var covering: Task<NSView?, Never>?
    private var uncovering: Task<Void, Never>?
    private var subscriptions: Set<AnyCancellable> = []

    private static let setter = NSSelectorFromString("_setAXCustomColorModeEnabled:")
    static let isSupported = WKPreferences.instancesRespond(to: setter)

    /// A page and the windows it opens share one `WKPreferences`, which would carry one site's
    /// choice over to the other. Call before building the opened web view.
    static func isolatePreferences(of configuration: WKWebViewConfiguration) {
        guard isSupported, let copy = configuration.preferences.copy() as? WKPreferences else { return }
        configuration.preferences = copy
    }

    func attach(to view: WKWebView, settings: BrowserSettingsStore) {
        detach()
        guard Self.isSupported else { return }
        self.view = view
        // A page opened from an adapted one starts with the opener's switch still on.
        Self.setEnabled(false, on: view.configuration.preferences)
        mode = settings.settings.adaptiveDarkMode
        settings.$settings.map(\.adaptiveDarkMode).removeDuplicates().dropFirst()
            .sink { [weak self] next in
                MainActor.assumeIsolated {
                    self?.mode = next
                    self?.sync()
                }
            }
            .store(in: &subscriptions)
        Publishers.MergeMany(
            view.publisher(for: \.url).map { _ in }.eraseToAnyPublisher(),
            view.publisher(for: \.effectiveAppearance).map { _ in }.eraseToAnyPublisher(),
            view.publisher(for: \.underPageBackgroundColor).map { _ in }.eraseToAnyPublisher()
        )
        .sink { [weak self] in MainActor.assumeIsolated { self?.sync() } }
        .store(in: &subscriptions)
    }

    func detach() {
        subscriptions.removeAll()
        view = nil
        isActive = false
        publishPage()
    }

    /// Runs `capture` with the page in its authored colors, so an agent's screenshot matches the
    /// styles it reads. A still of the adapted page covers the view meanwhile: a white flash in
    /// a dark room is the very thing this mode prevents. Overlapping captures share one still.
    func withOriginalColors<T>(_ capture: () async throws -> T) async rethrows -> T {
        guard let view, isActive || captures > 0 else { return try await capture() }
        captures += 1
        uncovering?.cancel()
        let covering = self.covering ?? Task { await Self.cover(view) }
        self.covering = covering
        _ = await covering.value
        showsOriginalColors = true
        sync()
        defer {
            captures -= 1
            if captures == 0 {
                showsOriginalColors = false
                sync()
                uncovering = Task { [weak self] in
                    // Let the adapted page repaint first.
                    try? await Task.sleep(for: .milliseconds(150))
                    guard !Task.isCancelled else { return }
                    self?.covering = nil
                    await covering.value?.removeFromSuperview()
                }
            }
        }
        return try await capture()
    }

    private static func cover(_ view: WKWebView) async -> NSView? {
        guard view.window?.isVisible == true, let image = try? await view.takeSnapshot(configuration: nil)
        else { return nil }
        let cover = StillView(frame: view.bounds)
        cover.image = image
        cover.imageScaling = .scaleAxesIndependently
        cover.autoresizingMask = [.width, .height]
        view.addSubview(cover)
        return cover
    }

    private final class StillView: NSImageView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    private func sync() {
        guard let view else { return }
        let host = BrowserAdaptiveDarkMode.siteHost(for: view.url)
        // WebKit adapts pages in light appearance too, so following the appearance is up to us.
        let active = mode.enabled && view.effectiveAppearance.isDark && !mode.excludes(host: host)
            && !showsOriginalColors
        if active != isActive {
            isActive = active
            Self.setEnabled(active, on: view.configuration.preferences)
        }
        publishPage()
    }

    private static func setEnabled(_ enabled: Bool, on preferences: WKPreferences) {
        guard preferences.responds(to: setter), let imp = preferences.method(for: setter) else { return }
        typealias Setter = @convention(c) (AnyObject, Selector, ObjCBool) -> Void
        unsafeBitCast(imp, to: Setter.self)(preferences, setter, ObjCBool(enabled))
    }

    /// Published a turn later: a web view can be built, and so attached, during a view update.
    private func publishPage() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            var next = PageState()
            if let view = self.view {
                next.host = BrowserAdaptiveDarkMode.siteHost(for: view.url)
                next.isDarkAppearance = view.effectiveAppearance.isDark
                next.isBright = view.underPageBackgroundColor.usingColorSpace(.sRGB)?.isLightColor ?? false
            }
            if next != self.page { self.page = next }
        }
    }
}

// MARK: - Controls

/// The moon in the address field. One click turns Adaptive Dark Mode on; from then on it opens a
/// menu to exempt the site or turn it off. Until first used it introduces itself by name on
/// bright pages, where there is `roomForLabel`.
struct BrowserAdaptiveDarkButton: View {
    @ObservedObject var dark: BrowserAdaptiveDark
    @ObservedObject var settings: BrowserSettingsStore
    let roomForLabel: Bool

    private var mode: BrowserAdaptiveDarkMode { settings.settings.adaptiveDarkMode }

    var body: some View {
        if BrowserAdaptiveDark.isSupported, dark.page.isDarkAppearance, dark.page.host != nil {
            if mode.enabled {
                Menu {
                    BrowserAdaptiveDarkMenuItems(dark: dark, settings: settings)
                } label: {
                    let excluded = mode.excludes(host: dark.page.host)
                    icon(excluded ? "moon" : "moon.fill", tint: excluded ? nil : .accentColor)
                }
                .menuStyle(.button)
                .buttonStyle(AddressAccessoryButtonStyle())
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Adaptive Dark Mode")
                .accessibilityLabel("Adaptive Dark Mode")
            } else if roomForLabel, dark.page.isBright, !mode.introduced {
                offer
            } else {
                Button { settings.setAdaptiveDarkMode(true) } label: { icon("moon", tint: nil) }
                    .buttonStyle(AddressAccessoryButtonStyle())
                    .help("Show light websites in dark colors")
                    .accessibilityLabel("Turn on Adaptive Dark Mode")
            }
        }
    }

    private var offer: some View {
        HStack(spacing: 2) {
            Button { settings.setAdaptiveDarkMode(true) } label: {
                HStack(spacing: 4) {
                    Image(systemName: "moon.fill")
                    Text("Go dark")
                }
                .contentShape(Rectangle())
            }
            .help("Show light websites in dark colors")
            Button { settings.dismissAdaptiveDarkModeOffer() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .semibold))
                    .opacity(0.7)
                    .frame(width: 14, height: 18)
                    .contentShape(Rectangle())
            }
            .help("Hide this label")
            .accessibilityLabel("Hide Adaptive Dark Mode label")
        }
        .buttonStyle(.plain)
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(Color.accentColor)
        .padding(.leading, 7)
        .padding(.trailing, 3)
        .frame(height: 18)
        .background(Color.accentColor.opacity(0.16), in: Capsule())
        .fixedSize()
    }

    @ViewBuilder private func icon(_ symbol: String, tint: Color?) -> some View {
        let image = Image(systemName: symbol)
            .font(.system(size: 11.5, weight: .regular))
        Group {
            if let tint { image.foregroundStyle(tint) } else { image }
        }
        .frame(width: 20, height: 20)
        .contentShape(Rectangle())
    }
}

/// The same choices as a menu, for the moon and for the ⋯ menu that replaces it in narrow bars.
struct BrowserAdaptiveDarkMenuItems: View {
    @ObservedObject var dark: BrowserAdaptiveDark
    @ObservedObject var settings: BrowserSettingsStore

    var body: some View {
        if BrowserAdaptiveDark.isSupported {
            let mode = settings.settings.adaptiveDarkMode
            Toggle(isOn: Binding(get: { mode.enabled }, set: { settings.setAdaptiveDarkMode($0) })) {
                Label("Adaptive Dark Mode", systemImage: "moon")
            }
            if mode.enabled, let host = dark.page.host {
                Toggle("Adapt \(host)", isOn: Binding(
                    get: { !mode.excludes(host: host) },
                    set: { settings.setAdaptiveDarkModeExcluded(!$0, host: host) }
                ))
            }
        }
    }
}
