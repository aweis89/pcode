import SwiftUI

/// What CI says of the commit the session's work was pushed in, beside the buttons under its last
/// answer. Two small lines whatever it says, in the height those buttons have already, so the
/// answer stays where it is when this comes and goes.
struct CommitCILine: View {
    let ci: CommitCI
    @ScaledMetric(relativeTo: .footnote) private var glyphSize: CGFloat = 14

    var body: some View {
        Link(destination: ci.link) {
            HStack(spacing: 7) {
                glyph.frame(width: glyphSize)
                VStack(alignment: .leading, spacing: 1) {
                    Text(ci.title).font(.footnote.weight(.medium)).foregroundStyle(.primary)
                    detail.font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                }
                .lineLimit(1)
            }
            .padding(.leading, 4)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isLink)
        .accessibilityLabel("\(ci.title), \(ci.detail)")
        .accessibilityHint(ci.state == .failed ? "Opens the failed check on GitHub" : "Opens the checks on GitHub")
        .accessibilityIdentifier("ci")
    }

    private var detail: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            Text([ci.detail, ago(context.date)].compactMap { $0 }.joined(separator: " · "))
        }
    }

    private func ago(_ now: Date) -> String? {
        guard ci.running == 0, let finished = ci.finished else { return nil }
        if now.timeIntervalSince(finished) < 60 { return "just now" }
        let format = RelativeDateTimeFormatter()
        format.unitsStyle = .abbreviated
        return format.localizedString(for: finished, relativeTo: now)
    }

    @ViewBuilder private var glyph: some View {
        switch ci.state {
        case .running: RunningDot(size: glyphSize - 1)
        case .failed: Image(systemName: "xmark.circle.fill").font(.footnote).foregroundStyle(.red)
        case .passed: Image(systemName: "checkmark.circle.fill").font(.footnote).foregroundStyle(.green)
        case .cancelled: Image(systemName: "minus.circle").font(.footnote).foregroundStyle(.secondary)
        }
    }
}
