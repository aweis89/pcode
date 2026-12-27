import SwiftUI

/// In an empty session of a project new to pcode: the newest sessions other coding tools
/// left here, each a click from being continued, and the way to all of them.
struct OutsideSessionsOffer: View {
    let sessions: [OutsideSession]
    let theme: TranscriptTheme
    /// Rows shown; a short window has room for fewer.
    var limit = Self.rowLimit
    let onOpen: (OutsideSession) -> Void
    let onBrowse: () -> Void
    @ObservedObject private var copies = OutsideCopies.shared

    static let rowLimit = 3

    @ObservedObject private var typography = Typography.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static func title(_ sessions: [OutsideSession]) -> String {
        let labels = Set(sessions.map(\.label))
        return "Continue from " + (labels.count == 1 ? labels.first ?? "" : "another tool")
    }

    /// The newest that fit, and always one being copied, so its spinner is never cut.
    static func shown(_ sessions: [OutsideSession], limit: Int, copying: String?) -> [OutsideSession] {
        let newest = Array(sessions.prefix(limit))
        guard let active = sessions.first(where: { $0.ref == copying }), !newest.contains(active) else { return newest }
        return newest.dropLast() + [active]
    }

    var body: some View {
        let copying = sessions.first { copies.isCopying($0.ref) }?.ref
        let rows = Self.shown(sessions, limit: limit, copying: copying)
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(Self.title(rows))
                    .font(font(0.85, .medium))
                    .foregroundStyle(muted)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                Button("Browse all…", action: onBrowse)
                    .buttonStyle(.plain)
                    .font(font(0.85))
                    .foregroundStyle(Color.accentColor)
                    .focusable(false)
                    .backport.pointerStyle(.link)
                    .help("Every session in this project, Antigravity and Grok Build included")
            }
            VStack(spacing: 1) {
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, session in
                    OutsideSessionRow(
                        session: session, isFirst: index == 0,
                        isCopying: copying == session.ref,
                        theme: theme, onOpen: { onOpen(session) })
                        .opacity(copying == nil || copying == session.ref ? 1 : 0.5)
                }
            }
            .padding(4)
            .background(shape.fill(ink.opacity(theme.isDark ? 0.045 : 0.03)))
            .overlay(shape.strokeBorder(ink.opacity(theme.isDark ? 0.1 : 0.08)))
            // Not `disabled`, which would dim the rows a second time.
            .allowsHitTesting(copying == nil)
            Text("Continuing makes a copy in pcode. The original isn't changed.")
                .font(font(0.8))
                .foregroundStyle(muted)
        }
        .animation(Motion.disclosure(reduceMotion: reduceMotion), value: copying)
    }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 9, style: .continuous) }
    private var ink: Color { Color(nsColor: theme.foreground) }
    private var muted: Color { Color(nsColor: theme.secondaryForeground).opacity(theme.isDark ? 0.78 : 0.85) }

    private func font(_ scale: CGFloat, _ weight: NSFont.Weight = .regular) -> Font {
        Font(typography.snapshot.proseNSFont(scale: scale, weight: weight))
    }
}

/// One session: its tool's logo, its title over where and when, and what a click does.
private struct OutsideSessionRow: View {
    let session: OutsideSession
    /// The newest says "Continue" all the time, so the list reads as something to click.
    let isFirst: Bool
    let isCopying: Bool
    let theme: TranscriptTheme
    let onOpen: () -> Void

    @ObservedObject private var typography = Typography.shared
    @State private var hovering = false

    private var ink: Color { Color(nsColor: theme.foreground) }
    private var detail: String {
        [session.label, session.branch, session.age() ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
    }
    private var action: String { session.imported.isEmpty ? "Continue" : "Open" }

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 10) {
                if let logo = ProviderLogo(provider: session.tool) {
                    ProviderLogoView(logo: logo, size: 16)
                        .foregroundStyle(ink)
                        .frame(width: 18)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(session.title)
                        .font(Font(typography.snapshot.proseNSFont(scale: 0.9, weight: .medium)))
                        .foregroundStyle(ink.opacity(0.88))
                    Text(detail)
                        .font(Font(typography.snapshot.proseNSFont(scale: 0.78)))
                        .foregroundStyle(Color(nsColor: theme.secondaryForeground))
                }
                .lineLimit(1)
                .truncationMode(.tail)
                Spacer(minLength: 8)
                trailing
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(ink.opacity(hovering ? (theme.isDark ? 0.07 : 0.05) : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // As the Recent rows: a click must not pull the keyboard off the composer.
        .focusable(false)
        .backport.pointerStyle(.link)
        .onHover { hovering = $0 }
        .help(session.title)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(isCopying ? "Copying" : action) \(session.title), \(detail)")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { onOpen() }
    }

    @ViewBuilder private var trailing: some View {
        if isCopying {
            ProgressView().controlSize(.small)
        } else {
            Text(action)
                .font(Font(typography.snapshot.proseNSFont(scale: 0.8, weight: .medium)))
                .foregroundStyle(ink.opacity(0.85))
                .padding(.horizontal, 9)
                .padding(.vertical, 3)
                .background(Capsule().fill(ink.opacity(theme.isDark ? 0.12 : 0.07)))
                .fixedSize()
                // Laid out either way, so a hover moves nothing.
                .opacity(isFirst || hovering ? 1 : 0)
        }
    }
}
