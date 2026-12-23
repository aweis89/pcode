import AppKit
import Combine
import SwiftUI

/// The toolbar badge for a `/word` draft that names no command. A recognized command gets
/// none: its tinted word and the card's border already show it. Observes only the draft's
/// command word, so typing redraws the badge rather than the whole pane.
struct PCodeComposerUnknownCommandBadge: View {
    @ObservedObject var draft: PCodeComposerDraftCommand
    let catalog: PCodeCommandCatalog
    let isDark: Bool

    var body: some View {
        let word = draft.word ?? "/"
        let excluded = catalog.excludedCommands.contains(word)
        HStack(spacing: 3.5) {
            Image(systemName: "questionmark.circle")
                .font(.system(size: 9.5, weight: .semibold))
            Text(excluded ? "Not available here" : "Unknown command")
                .font(.system(size: 10.5, weight: .semibold))
                .lineLimit(1)
        }
        .foregroundStyle(Color.red.opacity(0.95))
        .padding(.horizontal, 7)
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
/// bar hanging under them. Without a known window size it reads the token count alone.
/// Its width matches `PCodeComposerToolbarLayout.requiredWidth`'s context item.
struct PCodeContextUsageIndicator: View {
    let raw: String
    let scale: CGFloat
    /// The closed-session tray draws its controls a touch fainter than the live ones.
    var dormant = false
    @Environment(\.pcodeStripDensity) private var density

    var body: some View {
        let ratio = PCodeSessionMetadataDisplay.contextFillRatio(raw)
        let tint: Color = {
            guard let ratio else { return .secondary }
            if ratio >= 0.90 { return .red }
            if ratio >= 0.75 { return .orange }
            return .secondary
        }()
        let label = density.showsLabels
            ? PCodeNativeSessionPaneContent.contextLabel(raw)
            : PCodeNativeSessionPaneContent.compactContextLabel(raw)
        let barHeight: CGFloat = 2.5 * scale
        // The bar hangs under the numbers, as wide as they are, rather than beside them.
        // It is an overlay so the text stays on the row's centre line with the pills.
        Text(label)
            .font(.system(size: 10.5 * scale, weight: .medium).monospacedDigit())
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
                    .offset(y: barHeight + 2 * scale)
                }
            }
            .opacity(dormant ? 0.85 : 1)
            .padding(.horizontal, 4 * scale)
            .contentShape(Rectangle())
            .help(PCodeNativeSessionPaneContent.contextUsageHelp(raw))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Context window usage")
            .accessibilityValue(PCodeNativeSessionPaneContent.contextUsageHelp(raw))
    }
}

/// Display components for the composer toolbar's model pill.
struct PCodeComposerModelPillDisplay: Equatable {
    let provider: String?
    let model: String
    let isTeam: Bool
    let worker: String?
}

/// Shared model pill label for both the live native composer and the dormant closed-session tray.
struct PCodeComposerModelPillLabel: View {
    let display: PCodeComposerModelPillDisplay
    let isFallback: Bool
    let showsChevron: Bool
    let isDark: Bool
    var aboveEditor = false
    var showsLogo = true
    /// The model's thinking effort, as the row has room to say it; nil for a model without one.
    var effort: String?

    static let logoSize: CGFloat = 13

    /// The line `effort` adds to the pill's tooltip, which spells out a badge.
    static func effortTooltip(_ effort: String?) -> String {
        effort.map { "\nReasoning effort: \(PCodeComposerCompaction.effortName($0)) (/effort)" } ?? ""
    }

    /// What `effort` adds to the pill above the editor, on top of a cap meant for the model's name.
    static func effortWidth(_ effort: String?) -> CGFloat {
        effort.map { 5 + PCodeComposerToolbarLayout.textWidth("· \($0)", size: 12) } ?? 0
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
            if let provider = display.provider {
                if showsLogo, let logo = PCodeProviderLogo(provider: provider) {
                    PCodeProviderLogoView(logo: logo, size: Self.logoSize)
                        .foregroundStyle(.secondary)
                }
                Text(PCodeComposerCompaction.providerLabel(provider))
                    .font(.system(size: aboveEditor ? 12 : 10.5, weight: .medium))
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
                .font(.system(size: aboveEditor ? 12 : 11, weight: aboveEditor ? .semibold : .medium))
                .foregroundStyle(aboveEditor ? Color.primary.opacity(0.82) : Color.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(1)
            // Before the worker: it is the lead's.
            if let effort {
                Text("· \(effort)")
                    .font(.system(size: aboveEditor ? 12 : 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
            }
            if let worker = display.worker {
                Text("→")
                    .font(.system(size: 10, weight: .regular))
                    .foregroundStyle(.secondary.opacity(0.55))
                Text(worker)
                    .font(.system(size: 10.5, weight: .regular))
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
struct PCodeComposerControl: ViewModifier {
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

/// Inline approval card above the composer, laid out like a macOS alert: the reason as
/// prose under the title, then the exact command (`code`) verbatim in monospace, then a
/// short note and an optional Settings link. Long text scrolls; short text is only as
/// tall as it is.
struct PCodeApprovalCard: View {
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    let approval: PCodePendingApproval
    let choose: (PCodePendingApproval.Choice) -> Void

    @State private var codeOverflows = false

    private var foreground: Color { surfaceColors.foreground }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.shield.fill")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.orange)
                .frame(width: 18)
                .padding(.top, 2)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 8) {
                header

                if !approval.message.isEmpty {
                    PCodeFittedScroll(maxHeight: 120) {
                        Text(verbatim: approval.message)
                            .font(.system(size: 12))
                            .foregroundStyle(foreground.opacity(0.78))
                    }
                }

                if !approval.code.isEmpty {
                    PCodeFittedScroll(maxHeight: 160, overflowing: $codeOverflows) {
                        Text(verbatim: approval.code)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(foreground.opacity(0.92))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.primary.opacity(0.06)))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
                    // Anything past the fold runs too: say so, so padding can't hide it.
                    if codeOverflows {
                        Label("Scroll to read the whole command before allowing it.", systemImage: "arrow.down.circle")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.orange)
                    }
                }

                footer
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(surfaceColors.background)
                .shadow(color: .black.opacity(0.18), radius: 10, x: 0, y: 3))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(approval.title)
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(approval.title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(foreground.opacity(0.95))
                    .fixedSize(horizontal: false, vertical: true)
                if let server = approval.mcpServer {
                    Text(verbatim: "From \(server)")
                        .font(.system(size: 11))
                        .foregroundStyle(foreground.opacity(0.6))
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .help(server)
                }
            }
            .layoutPriority(1)
            Spacer(minLength: 12)
            HStack(spacing: 8) {
                if approval.mcpServer != nil {
                    Button("Cancel") { choose(.cancel) }
                        .buttonStyle(.bordered)
                }
                Button(approval.denyLabel) { choose(.decline) }
                    .buttonStyle(.bordered)
                Button(approval.allowLabel) { choose(.accept) }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
            }
            .controlSize(.small)
            .fixedSize()
        }
    }

    @ViewBuilder private var footer: some View {
        if !approval.detail.isEmpty || approval.settingsEntry != nil {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                if !approval.detail.isEmpty {
                    Text(verbatim: approval.detail)
                        .font(.system(size: 11))
                        .foregroundStyle(foreground.opacity(0.6))
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                Spacer(minLength: 0)
                if let entry = approval.settingsEntry {
                    Button {
                        PCodeSettingsController.shared.show(tab: entry)
                    } label: {
                        Label("Change in Settings…", systemImage: "gearshape")
                            .font(.system(size: 11))
                    }
                    .buttonStyle(.link)
                    .help("Open the setting that controls this prompt")
                }
            }
        }
    }
}

/// Selectable, wrapping text that is only as tall as it needs to be, and scrolls once it
/// passes `maxHeight`. A bare `ScrollView` always grows to its cap, which left short
/// approval messages in a mostly empty box.
private struct PCodeFittedScroll<Content: View>: View {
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
struct PCodeSandboxPopover: View {
    @ObservedObject var session: PCodeComposerSession
    @State private var grantPath = ""
    @State private var grantScope: PCodeSandboxGrantScope = .session
    @State private var cachedSuggestions: [String] = []
    @Environment(\.pcodeCardStyle) private var cardStyle

    private var sandbox: PCodeSandboxState { session.sandboxState }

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
        if PCodePathCompleter.isPathQuery(cleaned) {
            query = cleaned
        } else {
            let base = session.state.workspace.isEmpty ? session.directory : session.state.workspace
            let prefix = base.hasSuffix("/") ? base : base + "/"
            query = prefix + cleaned
        }
        let matches = PCodePathCompleter.directorySuggestions(for: query, limit: 6)
        cachedSuggestions = matches.map {
            PCodePathCompleter.formatPath($0, preserveTilde: preserveTilde)
        }
    }

    private func grantBadge(
        for root: String,
        sessionGrants: Set<String>,
        projectGrants: Set<String>,
        globalGrants: Set<String>
    ) -> (label: String, color: Color)? {
        if sessionGrants.contains(root) { return ("session", .green) }
        if projectGrants.contains(root) { return ("project", .blue) }
        if globalGrants.contains(root) { return ("global", .purple) }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            PCodeCardHeader(
                icon: sandbox.locked
                    ? "lock.shield.fill"
                    : (sandbox.enabled ? "checkmark.shield.fill" : "shield.slash"),
                iconColor: sandbox.enabled ? .green : nil,
                title: sandbox.enabled ? "Sandbox Active" : "Full Access"
            ) {
                if let badge = backendBadge {
                    PCodeCardBadge(text: badge)
                }
            }

            Text(
                sandbox.enabled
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

            PCodeCardDivider()

            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center, spacing: 8) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Sandbox this session")
                            .cardFont(.body, weight: .medium)
                        if sandbox.locked {
                            Text("Locked on by remote profile")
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
                PCodeCardDivider()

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
                                    HStack(spacing: 4) {
                                        Text(displayPath(root))
                                            .cardFont(.mono)
                                            .foregroundStyle(.primary.opacity(0.85))
                                            .lineLimit(1)
                                            .truncationMode(.middle)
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
                            RoundedRectangle(cornerRadius: PCodeFloatingCard.rowRadius, style: .continuous)
                                .fill(cardStyle?.palette.field ?? Color.primary.opacity(0.06)))
                    }

                    Picker("", selection: $grantScope) {
                        ForEach(PCodeSandboxGrantScope.allCases) { scope in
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
                            RoundedRectangle(cornerRadius: PCodeFloatingCard.rowRadius, style: .continuous)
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
/// card). The composer's effort is a column of its model card (`PCodeModelPickerEffortColumn`).
struct PCodeEffortPopover: View {
    let activeEffort: String
    /// Only the main session can opt in to persistent reasoning, not a `/btw` target.
    var model: String = ""
    var reasoningDeadline: Date?
    /// The keys that step the effort, shown in the heading when it has them.
    var shortcut: String? = PCodeShortcutAction.effortHint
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
        guard PCodeSessionSeed.supportsPersistentEffort(model: model) else { return standardOptions }
        return standardOptions + [("persistent", "∞ Persistent", "Extended reasoning for this session only")]
    }

    private var normalizedActive: String {
        activeEffort.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            PCodeCardHeader(icon: "brain", title: "Thinking Effort", shortcut: shortcut)
            if let reasoningDeadline {
                Text("Reasoning deadline: \(reasoningDeadline.formatted(date: .abbreviated, time: .shortened))")
                    .cardFont(.detail)
                    .foregroundStyle(.secondary)
            }
            PCodeCardDivider()
            VStack(alignment: .leading, spacing: 1) {
                ForEach(Array(options.enumerated()), id: \.element.id) { index, option in
                    Button {
                        onSelect(option.id)
                    } label: {
                        PCodeCardRow(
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
            .animation(PCodeMotion.selectionGlide(reduceMotion: reduceMotion), value: focused)
        }
        .padding(PCodeFloatingCard.padding)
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
struct PCodeComposerAgentsButton: View {
    @ObservedObject var pane: PCodeSessionPane
    @ObservedObject var session: PCodeComposerSession
    @ObservedObject var agentsStore: PCodeInspectorAgentsStore
    let interactive: Bool
    let canSwitchAgents: Bool
    let accent: NSColor
    let isDark: Bool
    let workspace: PCodeWorkspace?

    var compact = false
    @Environment(\.pcodeStripDensity) private var density

    private func shortcuts(_ model: PCodeActiveAgents) -> some View {
        TimelineView(.periodic(from: .now, by: 5)) { context in
            HStack(spacing: 1) {
                ForEach(model.entries.dropFirst().prefix(3)) { entry in
                    let palette = entry.model.flatMap { PCodeAgentModelPresentation.parse($0)?.palette }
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
        let model = PCodeActiveAgents.build(
            agents: agentsStore.agents, currentTurnIndex: agentsStore.currentTurnIndex,
            mainBusy: session.composerStatus.busy, finishedExpanded: true)
        let activeCount = max(session.activeAgentCount, agentsStore.activeCount)
        let display = PCodeSessionAgentsPillDisplay.make(
            activeCount: activeCount, waitingCount: model.questionCount, interactive: clickable)
        if clickable && model.isVisible {
            if !compact, density.showsLabels, let display {
                HStack(spacing: 2) {
                    shortcuts(model)
                    Button { pane.showAgentOverview(in: workspace) } label: {
                        PCodeSessionAgentsPillLabel(display: display, accent: accent, isDark: isDark)
                    }
                    .modifier(PCodeComposerControl())
                    .help(display.tooltip).accessibilityLabel(display.accessibilityLabel)
                    PCodeAgentSwitcher(pane: pane, model: model, recipient: "").fixedSize()
                }.fixedSize()
            } else {
                PCodeAgentSwitcher(pane: pane, model: model).fixedSize()
            }
        } else if let display {
            let pill = PCodeSessionAgentsPillLabel(display: display, accent: accent, isDark: isDark)
            if clickable {
                Button { pane.showAgentOverview(in: workspace) } label: { pill }
                    .modifier(PCodeComposerControl())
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

/// Only the toolbar needs to reflow when a worker pairing changes or the agent count
/// grows. Use the same effective worker to measure and render the model pill.
struct PCodeComposerToolbarWorkers<Content: View>: View {
    @ObservedObject var pane: PCodeSessionPane
    @ObservedObject var session: PCodeComposerSession
    let model: String
    let team: PCodeModelTeamInfo?
    let content: (PCodeEffectiveWorker?, Int) -> Content
    @State private var storeCount = 0

    @ObservedObject private var routing = PCodeImplementationRouting.shared
    @State private var policy = PCodeSessionAgentPolicySnapshot.default

    private var activeSessionID: String? {
        if !session.state.sessionID.isEmpty { return session.state.sessionID }
        if let sid = pane.sessionID, !sid.isEmpty { return sid }
        return session.resumeSessionID
    }

    private var savedSessionDirectory: URL? {
        if session.connection == .attached && !session.state.saving { return nil }
        return PCodeSavedSessionDirectory.resolve(
            reportedDirectory: session.state.sessionDirectory,
            sessionID: activeSessionID
        )
    }

    private var worker: PCodeEffectiveWorker? {
        guard !session.isConductor else { return nil }
        let profileID = session.conductorProfileID
            ?? PCodeProfileStore.shared.profile(forProject: session.directory).id
        return PCodeSessionAgents.pillWorker(
            policy: policy, lead: model, team: team,
            spillRoute: PCodeSessionAgents.spillRoute(lead: model, profileID: profileID, routing: routing))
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
                NotificationCenter.default.publisher(for: PCodeAgentSettings.didChange)
                    .receive(on: RunLoop.main)
            ) { notification in
                if PCodeSessionAgents.didChangeAffects(notification: notification, sessionDirectory: savedSessionDirectory) {
                    refreshPolicy()
                }
            }
    }

    private func refreshPolicy() {
        guard !session.isConductor else { return }
        let next = PCodeSessionAgents.loadPolicy(sessionDirectory: savedSessionDirectory)
        if next != policy { policy = next }
    }
}

struct PCodeComposerModelPill: View {
    @ObservedObject var session: PCodeComposerSession
    let model: String
    let team: PCodeModelTeamInfo?
    let worker: PCodeEffectiveWorker?
    let display: PCodeComposerModelPillDisplay?
    let rateLimitFallbackFrom: String
    let servedModel: String
    let interactive: Bool
    let isDark: Bool
    let layout: PCodeComposerToolbarLayout
    var aboveEditor = false
    /// The session's effort, nil for a model without one, and how the pill has room to say it.
    var effort: String?
    var effortLabel: String?

    var body: some View {
        if let display {
            let label = PCodeComposerModelPillLabel(
                display: layout.modelDisplay(display),
                isFallback: !rateLimitFallbackFrom.isEmpty || !servedModel.isEmpty,
                showsChevron: interactive,
                isDark: isDark, aboveEditor: aboveEditor, showsLogo: layout.showsLogo,
                effort: effortLabel
            )
            .frame(maxWidth: layout.tier == .compact ? PCodeComposerToolbarLayout.compactModelCap : nil, alignment: .leading)
            let help = PCodeNativeSessionPaneContent.modelPillTooltip(
                model: model, team: team, rateLimitFallbackFrom: rateLimitFallbackFrom,
                interactive: interactive, worker: worker, servedModel: servedModel)
                + PCodeComposerModelPillLabel.effortTooltip(effort)
            let chosen = team.map { "\($0.lead) → \($0.worker)" }
                ?? worker.map { "\(model) → \($0.spec)" } ?? model
            let accessibility = servedModel.isEmpty ? chosen : "\(servedModel), answering instead of \(chosen)"
            let effortValue = effort.map { "\(PCodeComposerCompaction.effortName($0)) effort" } ?? ""
            Group {
                if interactive {
                    Button { session.openModelPicker() } label: { label }
                        .modifier(PCodeComposerControl())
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
                            PCodeNativePickerView(
                                picker: picker, title: "Model", icon: "cpu", shortcut: PCodeShortcutAction.modelPicker.hint,
                                placeholder: "Search, or provider:model-id", showsNote: false,
                                rowText: PCodeNativePickerView.modelText,
                                accessory: session.isConductor ? nil : AnyView(PCodeModelPickerTabs(picker: picker)),
                                footer: session.isConductor
                                    ? nil : AnyView(PCodeModelPickerWorkersRow(picker: picker, showsEffort: false)),
                                column: AnyView(PCodeModelPickerEffortColumn(picker: picker, session: session)))
                                .modelPickerEffortChords(picker, session: session)
                                .frame(width: 300 + PCodeModelPickerEffortColumn.width)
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
