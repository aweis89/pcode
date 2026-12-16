import AppKit
import SwiftUI

/// The viewport presets as menu items, with a checkmark on the tab's current one. A custom
/// size the agent set shows as its own checked item.
struct PCodeBrowserViewportMenuItems: View {
    @ObservedObject var tab: PCodeBrowserTab

    var body: some View {
        ForEach(PCodeBrowserViewport.Preset.allCases, id: \.self) { preset in
            Toggle(isOn: Binding(
                get: { tab.viewport == preset.viewport },
                set: { _ in tab.viewport = preset.viewport }
            )) {
                Label(Self.title(preset), systemImage: preset.symbol)
            }
        }
        if let custom = tab.viewport, custom.preset == nil {
            Toggle(isOn: .constant(true)) {
                Label("Custom \(custom.sizeLabel)", systemImage: "rectangle.dashed")
            }
        }
    }

    private static func title(_ preset: PCodeBrowserViewport.Preset) -> String {
        guard let size = preset.viewport?.sizeLabel else { return preset.title }
        return "\(preset.title) (\(size))"
    }
}

/// The toolbar's viewport menu: a device glyph, plus the size while an override is active.
struct PCodeBrowserViewportMenu: View {
    @ObservedObject var tab: PCodeBrowserTab
    /// Use the main window title bar's metrics.
    var titleBarSized = false

    static let inactiveWidth: CGFloat = PCodeChromeStyle.titleBarIconWidth
    /// Glyph plus a "1180×4000"-sized label.
    static let activeWidth: CGFloat = PCodeChromeStyle.titleBarIconWidth + 64

    var body: some View {
        let viewport = tab.viewport
        let height = titleBarSized ? PCodeChromeStyle.titleBarControlHeight : 22
        Menu {
            PCodeBrowserViewportMenuItems(tab: tab)
        } label: {
            HStack(spacing: 3) {
                Image(systemName: viewport?.preset?.symbol ?? (viewport == nil ? "macbook.and.iphone" : "rectangle.dashed"))
                    // The two-device glyph is the widest in the bar; a point smaller keeps it in step.
                    .font(.system(size: titleBarSized ? 12 : 11.5, weight: titleBarSized ? .regular : .medium))
                if let viewport {
                    Text(viewport.sizeLabel)
                        .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                        .lineLimit(1)
                }
            }
            .foregroundStyle(viewport == nil ? Color.primary : Color.accentColor)
            .padding(.horizontal, viewport == nil ? 0 : 6)
            .frame(minWidth: titleBarSized ? Self.inactiveWidth : 24, minHeight: height, maxHeight: height)
            .contentShape(Rectangle())
        }
        .pcodeTitleBarLabelMenuStyle()
        .pcodeTitleBarMenuChrome(
            active: viewport != nil,
            cornerRadius: titleBarSized ? PCodeChromeStyle.titleBarCornerRadius : 5
        )
        .fixedSize()
        .help(viewport.map { "Viewport: \($0.label). Choose a device size or Responsive." }
            ?? "Device viewport: preview the page at mobile or tablet size")
        .accessibilityLabel(viewport.map { "Viewport \($0.label)" } ?? "Device viewport")
    }
}

/// Lays `content` (the page and its agent overlay) out at the tab's viewport override:
/// centered and letterboxed, scrolling when the pane is smaller. No override: fills the pane.
struct PCodeBrowserViewportFrame<Content: View>: View {
    @ObservedObject var tab: PCodeBrowserTab
    @ViewBuilder var content: () -> Content

    /// One view structure for both modes: switching between Responsive and a device size
    /// only changes frames, so SwiftUI never rebuilds the web view's container (which would
    /// pull the web view out of its window, or out of element fullscreen).
    var body: some View {
        let viewport = tab.viewport
        // Sized in points; page zoom scales CSS px, so grow with it to keep the CSS size.
        let size = viewport.map { PCodeBrowserTab.viewportFrameSize($0, pageZoom: tab.pageZoom) }
        GeometryReader { geometry in
            ScrollView([.horizontal, .vertical]) {
                VStack(spacing: viewport == nil ? 0 : 6) {
                    if let viewport { caption(viewport) }
                    content()
                        .frame(
                            width: size?.width ?? geometry.size.width,
                            height: size?.height ?? geometry.size.height
                        )
                        .clipped()
                        .overlay(
                            Rectangle()
                                .strokeBorder(Color.primary.opacity(viewport == nil ? 0 : 0.15), lineWidth: 1)
                                .allowsHitTesting(false)
                        )
                        .shadow(color: .black.opacity(viewport == nil ? 0 : 0.12), radius: 6, y: 2)
                }
                .padding(viewport == nil ? 0 : 10)
                .frame(minWidth: geometry.size.width, minHeight: geometry.size.height)
            }
            .scrollDisabled(viewport == nil)
            .scrollIndicators(viewport == nil ? .never : .automatic)
        }
        .background(viewport == nil ? Color.clear : Color(nsColor: .underPageBackgroundColor))
    }

    private func caption(_ viewport: PCodeBrowserViewport) -> some View {
        HStack(spacing: 6) {
            Image(systemName: viewport.preset?.symbol ?? "rectangle.dashed")
            Text(viewport.label).monospacedDigit()
            Button {
                tab.viewport = nil
            } label: {
                Image(systemName: "xmark.circle.fill")
            }
            .buttonStyle(.plain)
            .help("Back to Responsive (fill the pane)")
            .accessibilityLabel("Reset viewport")
        }
        .font(.system(size: 10.5, weight: .medium))
        .foregroundStyle(.secondary)
    }
}
