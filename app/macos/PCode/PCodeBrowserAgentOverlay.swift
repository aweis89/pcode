import AppKit
import SwiftUI

/// Who holds a browser tab right now, as the inspector draws it around the page.
enum PCodeBrowserAgentControl: Equatable, Sendable {
    /// Nobody is acting for the user: no overlay.
    case none
    /// The agent is acting, or acted moments ago and is probably about to again.
    case driving
    /// The agent is paused or waiting for the user (sign-in handoff, user pause).
    case paused
}

/// One agent action as the overlay shows it: a caption and, for element actions, where on the
/// page it lands.
struct PCodeBrowserAgentMark: Equatable, Sendable {
    /// Bumped per action, so a repeated action on the same element flashes again.
    let serial: Int
    let kind: Kind
    let caption: String
    /// The target element in web-view points (top-left origin), or nil for page-level actions.
    let rect: CGRect?
    /// True until the action's call returns; the mark fades out a beat after that.
    var isActive: Bool

    enum Kind: Equatable, Sendable {
        case click
        case type
        case navigate
        case scroll
    }
}

/// Pure decisions behind the agent overlay, kept apart from WebKit and SwiftUI for tests.
enum PCodeBrowserAgentOverlay {
    /// How long the "driving" border stays up after the agent's last action. The browser can't
    /// see the agent's turn end, and the model often thinks for a few seconds between actions;
    /// without this the border would blink off and on around every single action.
    static let controlLinger: TimeInterval = 4
    /// How long an element ring and caption stay up after their action returns.
    static let markHold: TimeInterval = 1.1
    /// Longest element label quoted in a caption.
    static let maxLabelLength = 40

    /// The overlay state for a tab. A pause always wins: the user holds the page then.
    static func controlState(
        paused: Bool,
        acting: Bool,
        lastActionEnd: Date?,
        now: Date,
        linger: TimeInterval = controlLinger
    ) -> PCodeBrowserAgentControl {
        if paused { return .paused }
        if acting { return .driving }
        if let remaining = lingerRemaining(lastActionEnd: lastActionEnd, now: now, linger: linger), remaining > 0 {
            return .driving
        }
        return .none
    }

    /// Seconds until a lingering "driving" border should drop, or nil when none is lingering.
    static func lingerRemaining(lastActionEnd: Date?, now: Date, linger: TimeInterval = controlLinger) -> TimeInterval? {
        guard let lastActionEnd else { return nil }
        let remaining = linger - now.timeIntervalSince(lastActionEnd)
        return remaining > 0 ? remaining : nil
    }

    /// The caption for an element action, from the bridge's label and tag. The label comes from
    /// the bridge's `labelFor`, which never reads input values or sensitive fields; typed text
    /// is never part of a caption.
    static func elementCaption(kind: PCodeBrowserAgentMark.Kind, label: String, tag: String, role: String, submit: Bool = false) -> String {
        let name = quotedLabel(label) ?? noun(tag: tag, role: role)
        switch kind {
        case .click:
            return "Clicking \(name)"
        case .type:
            return submit ? "Typing into \(name) and submitting" : "Typing into \(name)"
        case .navigate, .scroll:
            return name
        }
    }

    static func navigateCaption(url: URL) -> String {
        if let host = url.host, !host.isEmpty {
            return "Opening \(host.hasPrefix("www.") ? String(host.dropFirst(4)) : host)"
        }
        return "Opening page"
    }

    static func scrollCaption(direction: String) -> String {
        switch direction.lowercased() {
        case "up": return "Scrolling up"
        case "top": return "Scrolling to top"
        case "bottom": return "Scrolling to bottom"
        default: return "Scrolling down"
        }
    }

    /// `'Sign in'` for a usable label: whitespace collapsed, long labels cut with an ellipsis.
    static func quotedLabel(_ raw: String) -> String? {
        let collapsed = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        let short = collapsed.count > maxLabelLength
            ? String(collapsed.prefix(maxLabelLength - 1)).trimmingCharacters(in: .whitespaces) + "…"
            : collapsed
        return "'\(short)'"
    }

    /// What to call an unlabelled element.
    static func noun(tag: String, role: String) -> String {
        switch role.lowercased() {
        case "button": return "button"
        case "link": return "link"
        case "textbox": return "text field"
        case "checkbox": return "checkbox"
        case "tab": return "tab"
        default: break
        }
        switch tag.lowercased() {
        case "a": return "link"
        case "button": return "button"
        case "input": return "field"
        case "textarea": return "text area"
        case "select": return "menu"
        default: return "element"
        }
    }

    /// The element's box in web-view points, from its CSS-pixel client rect, or nil when it is
    /// empty or wholly outside the view. `zoom` is the web view's page zoom.
    static func viewRect(cssX: Double, cssY: Double, width: Double, height: Double, zoom: Double, viewSize: CGSize) -> CGRect? {
        guard width > 0, height > 0, zoom > 0, cssX.isFinite, cssY.isFinite, width.isFinite, height.isFinite else {
            return nil
        }
        let rect = CGRect(x: cssX * zoom, y: cssY * zoom, width: width * zoom, height: height * zoom)
        let bounds = CGRect(origin: .zero, size: viewSize)
        guard viewSize.width > 0, viewSize.height > 0, rect.intersects(bounds) else { return nil }
        return rect
    }

    enum CaptionEdge: Equatable {
        case top
        case bottom
    }

    /// Where the caption sits: at the bottom of the page, unless the target is in the lower half,
    /// where the caption would cover it.
    static func captionEdge(for rect: CGRect?, viewHeight: CGFloat) -> CaptionEdge {
        guard let rect, viewHeight > 0 else { return .bottom }
        return rect.midY > viewHeight / 2 ? .top : .bottom
    }
}

/// Drawn over the page's web view while the agent holds it. Never takes clicks or keys, and
/// lives in AppKit/SwiftUI above the web view, so the page's DOM and scripts never see it.
struct PCodeBrowserAgentOverlayView: View {
    let control: PCodeBrowserAgentControl
    let mark: PCodeBrowserAgentMark?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                border
                if let mark, let rect = mark.rect {
                    ring(rect)
                        .id(mark.serial)
                        .transition(ringTransition)
                }
                if let mark {
                    caption(mark, in: proxy.size)
                        .id(mark.serial)
                        .transition(.opacity)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .animation(reduceMotion ? .easeInOut(duration: 0.15) : .easeOut(duration: 0.22), value: control)
        .animation(reduceMotion ? .easeInOut(duration: 0.15) : .spring(response: 0.28, dampingFraction: 0.8), value: mark)
    }

    @ViewBuilder
    private var border: some View {
        switch control {
        case .none:
            Color.clear
        case .paused:
            Rectangle()
                .strokeBorder(Color.orange.opacity(0.85), lineWidth: 2)
        case .driving:
            ZStack {
                // A faint tint and soft inner glow make the page read as "not yours right now"
                // without hurting legibility.
                Color.accentColor.opacity(colorScheme == .dark ? 0.06 : 0.04)
                Rectangle()
                    .strokeBorder(Color.accentColor.opacity(0.35), lineWidth: 10)
                    .blur(radius: 6)
                    .clipped()
                Rectangle()
                    .strokeBorder(Color.accentColor.opacity(0.9), lineWidth: 3)
            }
        }
    }

    private var ringTransition: AnyTransition {
        reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 1.18))
    }

    private func ring(_ rect: CGRect) -> some View {
        let padded = rect.insetBy(dx: -4, dy: -4)
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
        return shape
            .fill(Color.accentColor.opacity(0.14))
            .overlay(shape.strokeBorder(Color.accentColor, lineWidth: 2.5))
            // A thin contrasting halo keeps the ring visible on pages the accent color matches.
            .overlay(shape.inset(by: -1.5).stroke(haloColor.opacity(0.7), lineWidth: 1))
            .shadow(color: Color.accentColor.opacity(0.45), radius: 6)
            .frame(width: padded.width, height: padded.height)
            .position(x: padded.midX, y: padded.midY)
    }

    private var haloColor: Color { colorScheme == .dark ? .black : .white }

    private func caption(_ mark: PCodeBrowserAgentMark, in size: CGSize) -> some View {
        let edge = PCodeBrowserAgentOverlay.captionEdge(for: mark.rect, viewHeight: size.height)
        return VStack {
            if edge == .bottom { Spacer(minLength: 0) }
            HStack(spacing: 6) {
                Image(systemName: icon(for: mark.kind))
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                Text(mark.caption)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color(nsColor: .labelColor))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                Capsule(style: .continuous)
                    .fill(Color(nsColor: .windowBackgroundColor).opacity(0.94))
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(0.55), lineWidth: 1)
            )
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.5 : 0.18), radius: 6, y: 2)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            if edge == .top { Spacer(minLength: 0) }
        }
        .frame(maxWidth: .infinity)
    }

    private func icon(for kind: PCodeBrowserAgentMark.Kind) -> String {
        switch kind {
        case .click: return "cursorarrow.click"
        case .type: return "keyboard"
        case .navigate: return "globe"
        case .scroll: return "arrow.up.and.down"
        }
    }
}
