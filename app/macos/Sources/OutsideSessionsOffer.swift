import SwiftUI

/// In an empty session of a project new to pcode: the newest sessions other coding tools
/// left here, each a click from being continued, and the way to all of them.
struct OutsideSessionsOffer: View {
    let sessions: [OutsideSession]
    let project: String
    let model: String
    let theme: TranscriptTheme
    /// Rows shown; a short window has room for fewer.
    var limit = Self.rowLimit
    let onOpen: (String) -> Void
    let onBrowse: () -> Void
    @Binding var progress: Progress

    static let rowLimit = 3

    /// The one session being copied, and what went wrong with the last. Held by the pane's
    /// view, so a resize that swaps layouts doesn't lose it.
    struct Progress: Equatable {
        var copying: String?
        var failure: String?
    }

    @ObservedObject private var typography = Typography.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static func title(_ sessions: [OutsideSession]) -> String {
        let labels = Set(sessions.map(\.label))
        return "Continue from " + (labels.count == 1 ? labels.first ?? "" : "another tool")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(Self.title(sessions))
                    .font(font(0.85, .medium))
                    .foregroundStyle(muted)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                Button("Browse all…", action: onBrowse)
                    .buttonStyle(.plain)
                    .font(font(0.85))
                    .foregroundStyle(Color.accentColor)
                    .backport.pointerStyle(.link)
                    .help("Every session in this project, Antigravity and Grok Build included")
            }
            VStack(spacing: 1) {
                ForEach(Array(sessions.prefix(limit).enumerated()), id: \.element.id) { index, session in
                    OutsideSessionRow(
                        session: session, isFirst: index == 0,
                        isCopying: progress.copying == session.ref,
                        theme: theme, onOpen: { open(session) })
                        .opacity(progress.copying == nil || progress.copying == session.ref ? 1 : 0.5)
                }
            }
            .padding(4)
            .background(shape.fill(ink.opacity(theme.isDark ? 0.045 : 0.03)))
            .overlay(shape.strokeBorder(ink.opacity(theme.isDark ? 0.1 : 0.08)))
            // Not `disabled`, which would dim the rows a second time.
            .allowsHitTesting(progress.copying == nil)
            if let failure = progress.failure {
                Text(failure)
                    .font(font(0.8))
                    .foregroundStyle(Color(nsColor: .systemRed))
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Continuing makes a copy in pcode. The original isn't changed.")
                    .font(font(0.8))
                    .foregroundStyle(muted)
            }
        }
        .animation(Motion.disclosure(reduceMotion: reduceMotion), value: progress)
    }

    private func open(_ session: OutsideSession) {
        guard progress.copying == nil else { return }
        progress = Progress(copying: session.ref)
        OutsideSessions.open(session, project: project, model: model) { result in
            switch result {
            case .success(let id):
                progress = Progress()
                onOpen(id)
            case .failure(let failure):
                progress = Progress(failure: failure.message)
            }
        }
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
        .backport.pointerStyle(.link)
        .onHover { hovering = $0 }
        .help(session.title)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(action) \(session.title), \(detail)")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { onOpen() }
    }

    @ViewBuilder private var trailing: some View {
        if isCopying {
            ProgressView().controlSize(.small)
                .accessibilityLabel("Copying")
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
