import AppKit
import Combine
import SwiftUI

/// Visual mode of the current draft text for subtle composer border and badge cues.
enum ComposerDraftMode: Equatable {
    case normal
    case shell
    /// The first word names a command (or alias) the catalog knows.
    case command
    /// A `/` word still being typed that some command name starts with.
    case partialCommand
    /// A finished `/` word no command answers to (`/wrong`, `/wrong args`).
    case unknownCommand

    var isCommand: Bool { self == .command || self == .partialCommand || self == .unknownCommand }

    /// Whether the strip above the editor carries a badge for it. A recognized command has
    /// none, so typing one never opens the strip.
    var showsBadge: Bool { self == .shell || self == .unknownCommand }

    static func classify(_ raw: String, catalog: CommandCatalog) -> Self {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .normal }
        if ComposerSession.isShellCommand(trimmed) { return .shell }
        guard trimmed.hasPrefix("/"), !ComposerSession.isPathPrompt(trimmed, catalog: catalog),
              let first = trimmed.split(maxSplits: 1, whereSeparator: \.isWhitespace).first.map(String.init)
        else { return .normal }
        if catalog.recognizes(first) { return .command }
        // Nothing typed after the word yet: it may still grow into a command name.
        let stillTyping = trimmed == first && !(raw.last?.isWhitespace ?? false)
        if stillTyping, catalog.hasCommand(startingWith: first) { return .partialCommand }
        return catalog.knowsSessionCommands ? .unknownCommand : .partialCommand
    }
}

/// Compact, fixed-width Vi mode badge (`INSERT` / `NORMAL` / `VISUAL` / `V-LINE`)
/// shown in the live composer when Vi keybindings are enabled.
struct ComposerViModeBadge: View {
    let mode: ViEngine.Mode
    let accent: NSColor
    let isDark: Bool
    var scale: CGFloat = 1

    private var foreground: Color {
        switch mode {
        case .insert: .secondary
        case .normal: Color(nsColor: accent)
        case .visual, .visualLine: .orange
        }
    }

    private var fill: Color {
        switch mode {
        case .insert: Color.primary.opacity(isDark ? 0.10 : 0.07)
        case .normal: Color(nsColor: accent).opacity(isDark ? 0.22 : 0.16)
        case .visual, .visualLine: Color.orange.opacity(isDark ? 0.22 : 0.16)
        }
    }

    var body: some View {
        Text(mode.badgeLabel)
            .font(.system(size: 9 * scale, weight: .bold, design: .monospaced))
            .lineLimit(1)
            .fixedSize()
            .foregroundStyle(foreground)
            .padding(.horizontal, 5.5)
            .padding(.vertical, 2.5)
            .background(Capsule(style: .continuous).fill(fill))
            .help(mode.accessibilityName)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(mode.accessibilityName)
            .accessibilityValue(mode.badgeLabel)
    }
}

/// The toolbar badge for a `/word` draft that names no command. A recognized command gets
/// none: its tinted word and the card's border already show it. Observes only the draft's
/// command word, so typing redraws the badge rather than the whole pane.
struct ComposerUnknownCommandBadge: View {
    @ObservedObject var draft: ComposerDraftCommand
    let catalog: CommandCatalog
    let isDark: Bool
    @Environment(\.pcodeStripDensity) private var density

    /// Compacts cleanly across strip densities so narrow splits never clip the badge.
    static func label(excluded: Bool, density: ComposerStripDensity) -> String? {
        switch density {
        case .full: excluded ? "Not available here" : "Unknown command"
        case .compact, .tight: excluded ? "Unavailable" : "Unknown"
        case .snug, .minimal: nil
        }
    }

    var body: some View {
        let word = draft.word ?? "/"
        let excluded = catalog.excludedCommands.contains(word)
        let title = Self.label(excluded: excluded, density: density)
        HStack(spacing: 3.5) {
            Image(systemName: "questionmark.circle")
                .font(.system(size: 9.5, weight: .semibold))
            if let title {
                Text(title)
                    .font(.system(size: ComposerToolbarLayout.labelSize, weight: .semibold))
                    .lineLimit(1)
            }
        }
        .foregroundStyle(Color.red.opacity(0.95))
        .padding(.horizontal, title == nil ? 5.5 : 7)
        .padding(.vertical, 3)
        .background(Capsule(style: .continuous).fill(Color.red.opacity(isDark ? 0.16 : 0.12)))
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityElement(children: .combine)
        .help(excluded
              ? "\(word) isn't available in this session."
              : "pcode has no \(word) command. Type / to see the ones it has.")
        .accessibilityLabel(excluded ? "\(word) not available here" : "Unknown command \(word)")
    }
}

/// The toolbar's context window usage: the token counts (`42k/200k`) with a thin fill
/// bar hanging under them, on a faint capsule that says it can be clicked
/// (`ContextUsageButton`). Without a known window size it reads the token count alone.
/// Its width matches `ComposerToolbarLayout.requiredWidth`'s context item.
struct ContextUsageIndicator: View {
    let raw: String
    let scale: CGFloat
    /// The closed-session tray draws its controls a touch fainter than the live ones.
    var dormant = false
    @Environment(\.pcodeStripDensity) private var density

    static let inset: CGFloat = 9

    var body: some View {
        let ratio = SessionMetadataDisplay.contextFillRatio(raw)
        let tint: Color = {
            guard let ratio else { return .secondary }
            if ratio >= 0.90 { return .red }
            if ratio >= 0.75 { return .orange }
            return .secondary
        }()
        let label = density.showsLabels
            ? NativeSessionPaneContent.contextLabel(raw)
            : NativeSessionPaneContent.compactContextLabel(raw)
        let barHeight: CGFloat = 2.5 * scale
        // The bar hangs under the numbers, as wide as they are, rather than beside them.
        // It is an overlay so the text stays on the row's centre line with the pills.
        Text(label)
            .font(.system(size: Typography.secondarySize * scale, weight: .medium).monospacedDigit())
            .foregroundStyle(tint)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .overlay(alignment: .bottom) {
                if let ratio {
                    GeometryReader { proxy in
                        let fillWidth: CGFloat = ratio > 0 ? max(2, proxy.size.width * ratio) : 0
                        ZStack(alignment: .leading) {
                            Capsule(style: .continuous)
                                .fill(Color.primary.opacity(0.12))
                            if fillWidth > 0 {
                                Capsule(style: .continuous)
                                    .fill(tint.opacity(0.9))
                                    .frame(width: fillWidth)
                            }
                        }
                    }
                    .frame(height: barHeight)
                    .offset(y: barHeight - 0.5 * scale)
                }
            }
            .opacity(dormant ? 0.85 : 1)
            .padding(.horizontal, Self.inset * scale)
            // Room for the bar inside the capsule, and as much above to keep the text centred.
            .padding(.vertical, 4 * scale)
            .background(Capsule(style: .continuous).fill(Color.primary.opacity(0.06)))
            .contentShape(Capsule())
            .help(NativeSessionPaneContent.contextUsageHelp(raw))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Context window usage")
            .accessibilityValue(NativeSessionPaneContent.contextUsageHelp(raw))
    }
}

/// Display components for the composer toolbar's model pill.
struct ComposerModelPillDisplay: Equatable {
    let provider: String?
    let model: String
    let isTeam: Bool
    let worker: String?
    /// Auto chose the model, which the pill says before its name.
    var isAuto = false

    static let autoPrefix = "Auto ·"
}

/// Shared model pill label for both the live native composer and the dormant closed-session tray.
struct ComposerModelPillLabel: View {
    let display: ComposerModelPillDisplay
    let isFallback: Bool
    let showsChevron: Bool
    let isDark: Bool
    var aboveEditor = false
    var showsLogo = true
    /// The model's thinking effort, as the row has room to say it; nil for a model without one.
    var effort: String?
    /// What the model is doing, which its logo moves to; nil while idle.
    var activity: ActivityState?
    /// The session retries, waits on the user or lost its host, which turns the logo amber.
    var needsAttention = false
    /// The provider whose logo stays once the row has no room for its name.
    var logoProvider: String?
    /// The unshortened model id for hybrid logo lookup (falls back to `display.model`).
    var logoModel: String?

    static let logoSize: CGFloat = 13

    /// The line `effort` adds to the pill's tooltip, which spells out a badge.
    static func effortTooltip(_ effort: String?) -> String {
        effort.map { "\nReasoning effort: \(ComposerCompaction.effortName($0)) (/effort)" } ?? ""
    }

    /// What `effort` adds to the pill above the editor, on top of a cap meant for the model's name.
    static func effortWidth(_ effort: String?) -> CGFloat {
        effort.map { 5 + ComposerToolbarLayout.textWidth("· \($0)", size: ComposerToolbarLayout.labelSize) } ?? 0
    }

    var body: some View {
        HStack(spacing: aboveEditor ? 5 : 3.5) {
            if isFallback {
                Image(systemName: "arrow.turn.down.right")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(Color.orange.opacity(0.9))
            }
            if display.isTeam {
                Image(systemName: "person.2")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.secondary.opacity(0.75))
            }
            if display.isAuto {
                Text(ComposerModelPillDisplay.autoPrefix)
                    .font(.system(size: Typography.secondarySize, weight: .medium))
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
            if showsLogo,
               let provider = display.provider ?? logoProvider,
               let logo = ProviderLogo(provider: provider, model: logoModel ?? display.model)
            {
                LiveProviderLogo(
                    logo: logo, size: Self.logoSize, isDark: isDark, activity: activity,
                    needsAttention: needsAttention)
            }
            if let provider = display.provider {
                Text(ComposerCompaction.providerLabel(provider))
                    .font(.system(size: Typography.secondarySize, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(2)
                if aboveEditor {
                    Text("/").foregroundStyle(.tertiary).font(.system(size: 12))
                } else {
                    Divider().frame(height: 11)
                }
            }
            Text(display.model)
                .font(.system(size: Typography.secondarySize, weight: aboveEditor ? .semibold : .medium))
                .foregroundStyle(aboveEditor ? Color.primary.opacity(0.82) : Color.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(1)
            // Before the worker: it is the lead's.
            if let effort {
                Text("· \(effort)")
                    .font(.system(size: Typography.secondarySize, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
            }
            if let worker = display.worker {
                Text("→")
                    .font(.system(size: 10, weight: .regular))
                    .foregroundStyle(.secondary.opacity(0.55))
                Text(worker)
                    .font(.system(size: Typography.secondarySize, weight: .regular))
                    .foregroundStyle(.secondary.opacity(0.85))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            if showsChevron {
                Image(systemName: "chevron.down")
                    .font(.system(size: aboveEditor ? 9 : 8, weight: .semibold))
                    .foregroundStyle(.secondary.opacity(0.5))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background(
            Capsule(style: .continuous)
                .fill(
                    isFallback
                        ? Color.orange.opacity(isDark ? 0.10 : 0.08)
                        : Color.clear
                )
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(
                    isFallback
                        ? Color.orange.opacity(isDark ? 0.62 : 0.55)
                        : Color.clear,
                    lineWidth: isFallback ? 0.85 : 0
                )
        )
        .contentShape(Capsule())
    }
}

/// Keep native button focus and press feedback. Hover changes only the fill, without motion.
struct ComposerControl: ViewModifier {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .buttonStyle(.plain)
            .background(Capsule().fill(Color.primary.opacity(enabled && hovering ? 0.09 : 0)))
            .overlay {
                if contrast == .increased {
                    Capsule().strokeBorder(Color.secondary).allowsHitTesting(false)
                }
            }
            .onHover { hovering = $0 }
    }
}

/// Places leading content and trailing actions side-by-side when both fit comfortably,
/// or stacks the actions below the leading content in narrow splits so neither crowds nor clips.
struct AdaptiveActionRowLayout: Layout {
    var horizontalSpacing: CGFloat = 12
    var verticalSpacing: CGFloat = 8
    var minLeadingWidth: CGFloat = 160

    private func shouldStack(width: CGFloat, trailingIdealWidth: CGFloat) -> Bool {
        width < minLeadingWidth + horizontalSpacing + trailingIdealWidth
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard subviews.count == 2 else {
            return subviews.first?.sizeThatFits(proposal) ?? .zero
        }
        let leading = subviews[0]
        let trailing = subviews[1]
        guard let width = proposal.width, width.isFinite else {
            let l = leading.sizeThatFits(.unspecified)
            let t = trailing.sizeThatFits(.unspecified)
            return CGSize(width: l.width + horizontalSpacing + t.width, height: max(l.height, t.height))
        }
        let trailingIdeal = trailing.sizeThatFits(.unspecified)
        let trailingWidth = ceil(trailingIdeal.width)
        if shouldStack(width: width, trailingIdealWidth: trailingWidth) {
            let l = leading.sizeThatFits(.init(width: width, height: nil))
            let t = trailing.sizeThatFits(.init(width: width, height: nil))
            return CGSize(width: width, height: l.height + verticalSpacing + t.height)
        }
        let leadingWidth = max(0, width - horizontalSpacing - trailingWidth)
        let l = leading.sizeThatFits(.init(width: leadingWidth, height: nil))
        return CGSize(width: width, height: max(l.height, trailingIdeal.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 2 else {
            subviews.first?.place(at: bounds.origin, proposal: .init(bounds.size))
            return
        }
        let leading = subviews[0]
        let trailing = subviews[1]
        let trailingIdeal = trailing.sizeThatFits(.unspecified)
        let trailingWidth = ceil(trailingIdeal.width)
        if shouldStack(width: bounds.width, trailingIdealWidth: trailingWidth) {
            let l = leading.sizeThatFits(.init(width: bounds.width, height: nil))
            let t = trailing.sizeThatFits(.init(width: bounds.width, height: nil))
            leading.place(
                at: CGPoint(x: bounds.minX, y: bounds.minY),
                anchor: .topLeading,
                proposal: .init(width: bounds.width, height: l.height))
            trailing.place(
                at: CGPoint(x: bounds.minX, y: bounds.minY + l.height + verticalSpacing),
                anchor: .topLeading,
                proposal: .init(width: bounds.width, height: t.height))
            return
        }
        let leadingWidth = max(0, bounds.width - horizontalSpacing - trailingWidth)
        let l = leading.sizeThatFits(.init(width: leadingWidth, height: nil))
        leading.place(
            at: CGPoint(x: bounds.minX, y: bounds.minY),
            anchor: .topLeading,
            proposal: .init(width: leadingWidth, height: l.height))
        trailing.place(
            at: CGPoint(x: bounds.maxX, y: bounds.minY),
            anchor: .topTrailing,
            proposal: .init(width: trailingWidth, height: trailingIdeal.height))
    }
}

/// Inline approval card above the composer, laid out like a macOS alert: the reason as
/// prose under the title, then the exact command (`code`) verbatim in monospace, then a
/// short note and an optional Settings link. Long text scrolls; short text is only as
/// tall as it is.
struct ApprovalCard: View {
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    @Environment(\.colorScheme) private var colorScheme
    let approval: PendingApproval
    let choose: (PendingApproval.Choice) -> Void

    @State private var codeOverflows = false

    private var foreground: Color { surfaceColors.foreground }
    private var cardShape: RoundedRectangle { RoundedRectangle(cornerRadius: 16, style: .continuous) }
    private var codeShape: RoundedRectangle { RoundedRectangle(cornerRadius: 10, style: .continuous) }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Circle()
                .fill(Color.pcodeAttention)
                .frame(width: 7, height: 7)
                .padding(.top, 6)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 9) {
                header

                if !approval.message.isEmpty {
                    FittedScroll(maxHeight: 120) {
                        Text(verbatim: approval.message)
                            .font(.system(size: 12.5))
                            .lineSpacing(1.5)
                            .foregroundStyle(foreground.opacity(0.78))
                    }
                }

                if !approval.code.isEmpty {
                    FittedScroll(maxHeight: 160, overflowing: $codeOverflows) {
                        Text(verbatim: approval.code)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(foreground.opacity(0.92))
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 8)
                    .background(
                        codeShape.fill(Color.primary.opacity(colorScheme == .dark ? 0.05 : 0.035)))
                    .overlay(
                        codeShape.strokeBorder(Color.pcodeAttention.opacity(colorScheme == .dark ? 0.20 : 0.16), lineWidth: 1))
                    // Anything past the fold runs too: say so, so padding can't hide it.
                    if codeOverflows {
                        Label("Scroll to read the whole command before allowing it.", systemImage: "arrow.down.circle")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Color.pcodeAttention)
                    }
                }

                footer
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .background(
            cardShape
                .fill(surfaceColors.background)
                .overlay(cardShape.fill(Color.pcodeAttention.opacity(colorScheme == .dark ? 0.075 : 0.04)))
                .shadow(color: .black.opacity(colorScheme == .dark ? 0.28 : 0.08), radius: 12, x: 0, y: 3))
        .overlay(
            cardShape
                .strokeBorder(Color.pcodeAttention.opacity(colorScheme == .dark ? 0.28 : 0.20), lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(approval.title)
    }

    private var header: some View {
        AdaptiveActionRowLayout(horizontalSpacing: 12, verticalSpacing: 8, minLeadingWidth: 160) {
            VStack(alignment: .leading, spacing: 2) {
                Text(approval.title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(foreground.opacity(0.95))
                    .fixedSize(horizontal: false, vertical: true)
                if let server = approval.mcpServer {
                    Text(verbatim: "From \(server)")
                        .font(.system(size: 11.5))
                        .foregroundStyle(foreground.opacity(0.6))
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .help(server)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            ChipFlowLayout(spacing: 6) {
                if approval.mcpServer != nil {
                    NoticeActionButton(title: "Cancel") { choose(.cancel) }
                }
                NoticeActionButton(title: approval.denyLabel) { choose(.decline) }
                NoticeActionButton(title: approval.allowLabel, prominent: true, tint: .pcodeAttention) {
                    choose(.accept)
                }
            }
        }
    }

    @ViewBuilder private var footer: some View {
        if !approval.detail.isEmpty || approval.settingsEntry != nil {
            AdaptiveActionRowLayout(horizontalSpacing: 12, verticalSpacing: 4, minLeadingWidth: 140) {
                if !approval.detail.isEmpty {
                    Text(verbatim: approval.detail)
                        .font(.system(size: 11))
                        .foregroundStyle(foreground.opacity(0.6))
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if let entry = approval.settingsEntry {
                    Button {
                        SettingsController.shared.show(tab: entry)
                    } label: {
                        Label("Change in Settings…", systemImage: "gearshape")
                            .font(.system(size: 11))
                    }
                    .buttonStyle(.link)
                    .fixedSize()
                    .help("Open the setting that controls this prompt")
                }
            }
        }
    }
}

/// Selectable, wrapping text that is only as tall as it needs to be, and scrolls once it
/// passes `maxHeight`. A bare `ScrollView` always grows to its cap, which left short
/// approval messages in a mostly empty box.
struct FittedScroll<Content: View>: View {
    let maxHeight: CGFloat
    /// Set to whether the text is taller than `maxHeight`.
    var overflowing: Binding<Bool>? = nil
    @ViewBuilder let content: Content

    init(maxHeight: CGFloat, overflowing: Binding<Bool>? = nil, @ViewBuilder content: () -> Content) {
        self.maxHeight = maxHeight
        self.overflowing = overflowing
        self.content = content()
    }

    var body: some View {
        // An invisible copy sets the height (its own, capped), and the scroll view fills
        // exactly that. `ViewThatFits` misjudged this under ideal-size layout, clipping
        // one-line text and padding short text with empty space.
        laidOut
            .onGeometryChange(for: Bool.self) { $0.size.height > maxHeight + 0.5 } action: {
                overflowing?.wrappedValue = $0
            }
            .hidden()
            .accessibilityHidden(true)
            .frame(maxHeight: maxHeight, alignment: .top)
            .overlay(alignment: .top) {
                ScrollView { laidOut }
                    .scrollBounceBehavior(.basedOnSize)
                    .scrollIndicators(.visible)
            }
    }

    private var laidOut: some View {
        content
            .lineLimit(nil)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Popover anchored to the composer toolbar's sandbox pill.
struct SandboxPopover: View {
    @ObservedObject var session: ComposerSession
    @State private var grantPath = ""
    @State private var grantScope: SandboxGrantScope = .session
    @State private var cachedSuggestions: [String] = []
    @Environment(\.pcodeCardStyle) private var cardStyle

    private var sandbox: SandboxState { session.sandboxState }

    private var backendBadge: String? {
        guard sandbox.enabled else { return nil }
        if sandbox.locked { return "Locked" }
        if !sandbox.shellSandbox { return "Files only" }
        switch sandbox.backend {
        case "seatbelt": return "Seatbelt"
        case "bwrap": return "bwrap"
        case "": return nil
        default: return sandbox.backend
        }
    }

    private func displayPath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path == home { return "~" }
        if path.hasPrefix(home + "/") {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }

    private func refreshSuggestions(for raw: String) {
        let noNewlines = raw.replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
        guard let firstNonSpace = noNewlines.firstIndex(where: { !$0.isWhitespace }) else {
            cachedSuggestions = []
            return
        }
        // Preserve trailing spaces so directories with spaces complete accurately.
        let cleaned = String(noNewlines[firstNonSpace...])
        let preserveTilde = cleaned.hasPrefix("~")
        let query: String
        if PathCompleter.isPathQuery(cleaned) {
            query = cleaned
        } else {
            let base = session.state.workspace.isEmpty ? session.directory : session.state.workspace
            let prefix = base.hasSuffix("/") ? base : base + "/"
            query = prefix + cleaned
        }
        let matches = PathCompleter.directorySuggestions(for: query, limit: 6)
        cachedSuggestions = matches.map {
            PathCompleter.formatPath($0, preserveTilde: preserveTilde)
        }
    }

    /// Persistent grants in `sandbox.json` (`project` or `global`) can be revoked immediately:
    /// `pcode.sandbox` reloads `sandbox.json` on every tool call. Built-in roots, locked
    /// sandboxes (remote/read-only), and session-only in-memory grants are non-removable here.
    static func removableGrantScope(for root: String, in sandbox: SandboxState) -> SandboxGrantScope? {
        guard !sandbox.locked else { return nil }
        if sandbox.projectGrants.contains(root) { return .project }
        if sandbox.globalGrants.contains(root) { return .global }
        return nil
    }

    private func grantBadge(
        for root: String,
        sessionGrants: Set<String>,
        projectGrants: Set<String>,
        globalGrants: Set<String>
    ) -> (label: String, color: Color, help: String)? {
        if sessionGrants.contains(root) {
            return ("session", .green, "Granted for this session only (clears when the session restarts)")
        }
        if projectGrants.contains(root) { return ("project", .blue, "Saved for this project") }
        if globalGrants.contains(root) { return ("global", .purple, "Saved for every session") }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            CardHeader(
                icon: sandbox.locked
                    ? "lock.shield.fill"
                    : (sandbox.enabled ? "checkmark.shield.fill" : "shield.slash"),
                iconColor: sandbox.enabled ? .green : nil,
                title: sandbox.readOnly ? "Read-Only" : sandbox.enabled ? "Sandbox Active" : "Full Access"
            ) {
                if let badge = backendBadge {
                    CardBadge(text: badge)
                }
            }

            Text(
                sandbox.readOnly
                    ? "Comparing models: nothing in the project can be changed. Fork the session to build on its answer."
                    : sandbox.enabled
                    ? "Writes limited to workspace, caches & temp; credential files unreadable; network open."
                    : "File tools and shell commands run without filesystem restrictions."
            )
            .cardFont(.body)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            if !sandbox.configError.isEmpty {
                Text("Policy error: \(sandbox.configError)")
                    .cardFont(.body)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            CardDivider()

            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center, spacing: 8) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Sandbox this session")
                            .cardFont(.body, weight: .medium)
                        if sandbox.locked {
                            Text(sandbox.readOnly ? "Locked on while comparing models" : "Locked on by remote profile")
                                .cardFont(.detail)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 8)
                    Toggle("", isOn: Binding(
                        get: { sandbox.enabled },
                        set: { session.setSandboxEnabled($0) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(sandbox.locked)
                    .accessibilityLabel("Sandbox this session")
                }

                HStack(alignment: .center, spacing: 8) {
                    Text("Default for new sessions")
                        .cardFont(.body)
                    Spacer(minLength: 8)
                    Toggle("", isOn: Binding(
                        get: { sandbox.defaultEnabled },
                        set: { session.setSandboxDefault($0) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .accessibilityLabel("Default for new sessions")
                }
            }

            if sandbox.enabled {
                CardDivider()

                VStack(alignment: .leading, spacing: 8) {
                    Text("Writable roots")
                        .cardFont(.detail, weight: .semibold)
                        .foregroundStyle(.secondary)

                    if !sandbox.writable.isEmpty {
                        let sGrants = Set(sandbox.sessionGrants)
                        let pGrants = Set(sandbox.projectGrants)
                        let gGrants = Set(sandbox.globalGrants)
                        ScrollView {
                            VStack(alignment: .leading, spacing: 3) {
                                ForEach(sandbox.writable, id: \.self) { root in
                                    let removableScope = Self.removableGrantScope(for: root, in: sandbox)
                                    HStack(spacing: 4) {
                                        Text(displayPath(root))
                                            .cardFont(.mono)
                                            .foregroundStyle(.primary.opacity(0.85))
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                            .help(root)
                                        Spacer(minLength: 4)
                                        if let badge = grantBadge(
                                            for: root,
                                            sessionGrants: sGrants,
                                            projectGrants: pGrants,
                                            globalGrants: gGrants
                                        ) {
                                            Text(badge.label)
                                                .cardFont(.caption, weight: .medium)
                                                .foregroundStyle(badge.color)
                                                .padding(.horizontal, 4)
                                                .padding(.vertical, 1)
                                                .background(
                                                    Capsule(style: .continuous)
                                                        .fill(badge.color.opacity(0.14)))
                                                .help(badge.help)
                                        }
                                        if let removableScope {
                                            Button {
                                                session.revokeSandboxWrite(root, scope: removableScope)
                                            } label: {
                                                Image(systemName: "xmark")
                                                    .font(.system(size: 8.5, weight: .semibold))
                                                    .foregroundStyle(.secondary)
                                                    .frame(width: 16, height: 16)
                                                    .contentShape(Rectangle())
                                            }
                                            .buttonStyle(.plain)
                                            .help(sGrants.contains(root) ? "Remove persistent access" : "Remove access")
                                            .accessibilityLabel("Remove access for \(displayPath(root))")
                                        }
                                    }
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 96)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: FloatingCard.rowRadius, style: .continuous)
                                .fill(cardStyle?.palette.field ?? Color.primary.opacity(0.06)))
                    }

                    Picker("", selection: $grantScope) {
                        ForEach(SandboxGrantScope.allCases) { scope in
                            Text(scope.label).tag(scope)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .controlSize(.small)

                    HStack(spacing: 6) {
                        TextField("Allow path (~/… or /…)", text: $grantPath)
                            .textFieldStyle(.roundedBorder)
                            .cardFont(.body)
                            .onSubmit(submitGrant)
                            .onChange(of: grantPath) { newValue in
                                refreshSuggestions(for: newValue)
                            }
                        Button("Allow", action: submitGrant)
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(grantPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    if !cachedSuggestions.isEmpty {
                        VStack(alignment: .leading, spacing: 1) {
                            ForEach(cachedSuggestions, id: \.self) { suggestion in
                                Button {
                                    grantPath = suggestion.hasSuffix("/") ? suggestion : suggestion + "/"
                                } label: {
                                    HStack(spacing: 5) {
                                        Image(systemName: "folder")
                                            .cardFont(.caption)
                                            .foregroundStyle(.secondary)
                                        Text(suggestion)
                                            .cardFont(.mono)
                                            .foregroundStyle(.primary.opacity(0.9))
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        Spacer(minLength: 0)
                                    }
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 3)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(3)
                        .background(
                            RoundedRectangle(cornerRadius: FloatingCard.rowRadius, style: .continuous)
                                .fill(.primary.opacity(0.06)))
                    }
                }
            }
        }
        .padding(12)
        .frame(width: 320)
    }

    private func submitGrant() {
        let trimmed = grantPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        session.allowSandboxWrite(trimmed, scope: grantScope)
        grantPath = ""
    }
}

/// Popover anchored to a thinking effort pill of its own (the `/btw` side chat, a Task Board
/// card). The composer's effort is a column of its model card (`ModelPickerEffortColumn`).
struct EffortPopover: View {
    let activeEffort: String
    /// Only the main session can opt in to persistent reasoning, not a `/btw` target.
    var model: String = ""
    var reasoningDeadline: Date?
    /// The keys that step the effort, shown in the heading when it has them.
    var shortcut: String? = ShortcutAction.effortHint
    let onSelect: (String) -> Void

    @State private var focused: Int?
    @Namespace private var highlightNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let standardOptions: [(id: String, title: String, subtitle: String)] = [
        ("default", "Default", "Model's provider default"),
        ("low", "Low", "Fastest, minimal thinking"),
        ("medium", "Medium", "Balanced speed and depth"),
        ("high", "High", "Deeper reasoning"),
        ("xhigh", "XHigh", "Maximum reasoning effort"),
    ]

    var options: [(id: String, title: String, subtitle: String)] { Self.options(model: model) }

    static func options(model: String) -> [(id: String, title: String, subtitle: String)] {
        guard SessionSeed.supportsPersistentEffort(model: model) else { return standardOptions }
        return standardOptions + [("persistent", "∞ Persistent", "Extended reasoning for this session only")]
    }

    private var normalizedActive: String {
        activeEffort.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            CardHeader(icon: "brain", title: "Thinking Effort", shortcut: shortcut)
            if let reasoningDeadline {
                Text("Reasoning deadline: \(reasoningDeadline.formatted(date: .abbreviated, time: .shortened))")
                    .cardFont(.detail)
                    .foregroundStyle(.secondary)
            }
            CardDivider()
            VStack(alignment: .leading, spacing: 1) {
                ForEach(Array(options.enumerated()), id: \.element.id) { index, option in
                    Button {
                        onSelect(option.id)
                    } label: {
                        CardRow(
                            highlighted: focused == index,
                            current: normalizedActive == option.id,
                            showsCheck: true,
                            namespace: highlightNamespace
                        ) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(option.title)
                                    .cardFont(.body, weight: .medium)
                                Text(option.subtitle)
                                    .cardFont(.detail)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                        }
                    }
                    .buttonStyle(.plain)
                    .onHover { inside in
                        if inside { focused = index } else if focused == index { focused = nil }
                    }
                    .accessibilityLabel("\(option.title), \(option.subtitle)")
                    .accessibilityAddTraits(normalizedActive == option.id ? .isSelected : [])
                }
            }
            .animation(Motion.selectionGlide(reduceMotion: reduceMotion), value: focused)
        }
        .padding(FloatingCard.padding)
        .frame(width: 250)
        .cardMenuKeyboard(
            count: options.count,
            focused: $focused,
            start: options.firstIndex { $0.id == normalizedActive },
            onAccept: { onSelect(options[$0].id) })
    }
}

/// One control in the existing toolbar. Drop individual shortcuts before the menu
/// on narrow panes. Only this control observes worker activity while reading Main.
struct ComposerAgentsButton: View {
    @ObservedObject var pane: SessionPane
    @ObservedObject var session: ComposerSession
    @ObservedObject var agentsStore: InspectorAgentsStore
    let interactive: Bool
    let canSwitchAgents: Bool
    let accent: NSColor
    let isDark: Bool
    let workspace: Workspace?

    var compact = false
    @Environment(\.pcodeStripDensity) private var density

    private func shortcuts(_ model: ActiveAgents) -> some View {
        TimelineView(.periodic(from: .now, by: 5)) { context in
            HStack(spacing: 1) {
                ForEach(model.entries.dropFirst().prefix(3)) { entry in
                    let palette = entry.model.flatMap { AgentModelPresentation.parse($0)?.palette }
                    let color = palette?.tint(isDark: isDark) ?? Color(nsColor: accent)
                    Button { pane.showActiveAgent(entry.id) } label: {
                        Image(systemName: entry.symbol)
                            .font(.system(size: 14))
                            .foregroundStyle(entry.state == .waiting ? Color.orange : color)
                            .frame(width: 19, height: 20).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(entry.tooltip(now: context.date))
                    .accessibilityLabel(entry.tooltip(now: context.date))
                }
            }
        }
    }

    var body: some View {
        let clickable = interactive && canSwitchAgents
        let model = ActiveAgents.build(
            agents: agentsStore.agents, currentTurnIndex: agentsStore.currentTurnIndex,
            mainBusy: session.composerStatus.busy, finishedExpanded: true)
        let activeCount = max(session.activeAgentCount, agentsStore.activeCount)
        let display = SessionAgentsPillDisplay.make(
            activeCount: activeCount, waitingCount: model.questionCount, interactive: clickable)
        if clickable && model.isVisible {
            if !compact, density.showsLabels, let display {
                HStack(spacing: 2) {
                    shortcuts(model)
                    Button { pane.showAgentOverview(in: workspace) } label: {
                        SessionAgentsPillLabel(display: display, accent: accent, isDark: isDark)
                    }
                    .modifier(ComposerControl())
                    .help(display.tooltip).accessibilityLabel(display.accessibilityLabel)
                    AgentSwitcher(pane: pane, model: model, recipient: "").fixedSize()
                }.fixedSize()
            } else {
                AgentSwitcher(pane: pane, model: model).fixedSize()
            }
        } else if let display {
            let pill = SessionAgentsPillLabel(display: display, accent: accent, isDark: isDark)
            if clickable {
                Button { pane.showAgentOverview(in: workspace) } label: { pill }
                    .modifier(ComposerControl())
                    .help(display.tooltip)
                    .accessibilityLabel(display.accessibilityLabel)
            } else {
                pill
                    .help(display.tooltip)
                    .accessibilityLabel(display.accessibilityLabel)
            }
        }
    }
}

/// Only the toolbar needs to reflow when the workers change or the agent count
/// grows. Use the same effective worker to measure and render the model pill.
struct ComposerToolbarWorkers<Content: View>: View {
    @ObservedObject var pane: SessionPane
    @ObservedObject var session: ComposerSession
    let model: String
    let team: ModelTeamInfo?
    let content: (EffectiveWorker?, Int) -> Content
    @State private var storeCount = 0

    /// Redraws the pill when quota spill moves (`workerSpillRoute`).
    @ObservedObject private var routing = ImplementationRouting.shared

    private var activeSessionID: String? {
        if !session.state.sessionID.isEmpty { return session.state.sessionID }
        if let sid = pane.sessionID, !sid.isEmpty { return sid }
        return session.resumeSessionID
    }

    private var savedSessionDirectory: URL? {
        if session.connection == .attached && !session.state.saving { return nil }
        return SavedSessionDirectory.resolve(
            reportedDirectory: session.state.sessionDirectory,
            sessionID: activeSessionID
        )
    }

    private var worker: EffectiveWorker? {
        guard !session.isConductor else { return nil }
        return SessionAgents.pillWorker(
            policy: session.effectiveAgentsPolicy, lead: model, team: team,
            spillRoute: session.workerSpillRoute)
    }

    var body: some View {
        let count = session.isConductor ? 0 : max(session.activeAgentCount, storeCount)
        content(worker, count)
            .onReceive(pane.agentsStore.$agents.map { agents in
                agents.reduce(0) { $0 + ($1.isActive ? 1 : 0) }
            }.removeDuplicates()) { count in
                if count != storeCount { storeCount = count }
            }
            .onAppear { refreshPolicy() }
            .onChange(of: savedSessionDirectory) { _, _ in refreshPolicy() }
            .onChange(of: session.agentsPolicyRefreshToken) { _, _ in refreshPolicy() }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
                refreshPolicy()
            }
            .onReceive(
                NotificationCenter.default.publisher(for: AgentSettings.didChange)
                    .receive(on: RunLoop.main)
            ) { notification in
                if SessionAgents.didChangeAffects(notification: notification, sessionDirectory: savedSessionDirectory) {
                    refreshPolicy()
                }
            }
    }

    private func refreshPolicy() {
        guard !session.isConductor else { return }
        session.takeAgentsPolicy(SessionAgents.loadPolicy(sessionDirectory: savedSessionDirectory))
    }
}

struct ComposerModelPill: View {
    @ObservedObject var session: ComposerSession
    let model: String
    let team: ModelTeamInfo?
    let worker: EffectiveWorker?
    let display: ComposerModelPillDisplay?
    let rateLimitFallbackFrom: String
    let servedModel: String
    let auto: AutoPickInfo?
    let interactive: Bool
    let isDark: Bool
    let layout: ComposerToolbarLayout
    @ObservedObject var heading: LiveHeadingSight
    let showsLogo: Bool
    var aboveEditor = false
    /// The session's effort, nil for a model without one, and how the pill has room to say it.
    var effort: String?
    var effortLabel: String?

    var body: some View {
        if let display {
            let phase = session.composerStatus.phase
            let isRunning = session.isTurnRunning && !session.state.isOnlyMCPWork
            let activeModel = servedModel.isEmpty ? model : servedModel
            let label = ComposerModelPillLabel(
                display: layout.modelDisplay(display),
                isFallback: !rateLimitFallbackFrom.isEmpty || !servedModel.isEmpty,
                showsChevron: interactive,
                isDark: isDark, aboveEditor: aboveEditor, showsLogo: showsLogo,
                effort: effortLabel,
                activity: LiveProviderLogo.activity(
                    phase: phase, isRunning: isRunning, headingInView: heading.isInView),
                needsAttention: isRunning && ActivityState.isAttention(phase),
                logoProvider: display.provider,
                logoModel: SessionMetadataDisplay.splitModel(activeModel).name
            )
            .frame(maxWidth: layout.tier == .compact ? ComposerToolbarLayout.compactModelCap : nil, alignment: .leading)
            let help = NativeSessionPaneContent.modelPillTooltip(
                model: model, team: team, rateLimitFallbackFrom: rateLimitFallbackFrom,
                interactive: interactive, worker: worker, servedModel: servedModel, auto: auto)
                + ComposerModelPillLabel.effortTooltip(effort)
            let chosen = team.map { "\($0.lead) → \($0.worker)" }
                ?? worker.map { "\(model) → \($0.spec)" } ?? model
            let named = auto != nil && model != AutoPickInfo.spec ? "Auto, \(chosen)" : chosen
            let accessibility = servedModel.isEmpty ? named : "\(servedModel), answering instead of \(chosen)"
            let effortValue = effort.map { "\(ComposerCompaction.effortName($0)) effort" } ?? ""
            Group {
                if interactive {
                    Button { session.openModelPicker() } label: { label }
                        .modifier(ComposerControl())
                        .accessibilityLabel(accessibility)
                        .accessibilityValue(effortValue)
                        .help(help)
                        .onAppear { session.modelPillAnchors += 1 }
                        .onDisappear {
                            session.modelPillAnchors -= 1
                            // The popover went with its pill (another pane selected, the
                            // model unknown), which SwiftUI doesn't report through the
                            // binding: cancel, so the host isn't left waiting. Deferred,
                            // in case a replacement pill appears in the same update.
                            DispatchQueue.main.async {
                                if session.modelPillAnchors == 0 { session.dismissModelPopover() }
                            }
                        }
                        .pickerPopover(session.modelPopover, dismiss: { session.dismissModelPopover() }) { picker in
                            NativePickerView(
                                picker: picker, title: "Model", icon: "cpu", shortcut: ShortcutAction.modelPicker.hint,
                                placeholder: "Search, or provider:model-id", showsNote: false,
                                rowText: NativePickerView.modelText,
                                accessory: session.isConductor
                                    ? nil : AnyView(ModelPickerRoles(picker: picker, session: session)),
                                footer: session.isConductor
                                    ? nil : AnyView(ModelPickerDefaultsRow(picker: picker, session: session)),
                                column: AnyView(ModelPickerEffortColumn(picker: picker, session: session)))
                                .modelPickerEffortChords(picker, session: session)
                                .frame(width: 300 + ModelPickerEffortColumn.width)
                        }
                } else {
                    label
                        .accessibilityLabel(accessibility)
                        .accessibilityValue(effortValue)
                        .help(help)
                }
            }
        }
    }
}
