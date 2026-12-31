import SwiftUI

/// What the session runs with, under the title bar's info button (`SessionTitleControls`):
/// its model, access, thinking, MCP servers, skills and instruction files, each with the
/// way to change or open it.
struct SessionInfoCard: View {
    @ObservedObject var pane: SessionPane
    @ObservedObject var session: ComposerSession
    /// Leaves this card for another one, or for the file it opened.
    let onAccess: () -> Void
    let onMCP: () -> Void
    let onClose: () -> Void
    @AppStorage(SessionTitlePins.key) private var pins = SessionTitlePins.standard

    /// More than this and the card turns into a wall of chips.
    static let skillLimit = 12

    @ObservedObject private var transcriptPrefs: TranscriptPreferences = .shared

    private var mcp: MCPState { session.mcpState }
    private var thinkingDisplay: ThinkingDisplay {
        ThinkingDisplay(shown: pane.showsThinking, folds: transcriptPrefs.foldThoughts)
    }

    var body: some View {
        let context = pane.sessionContext
        VStack(alignment: .leading, spacing: 10) {
            CardHeader(icon: "info.circle", title: "This session", shortcut: ShortcutAction.sessionInfo.hint)
            CardDivider()
            VStack(alignment: .leading, spacing: 9) {
                if let model = Self.modelSummary(model: pane.modelName, effort: pane.modelEffort) {
                    SessionInfoRow(label: "Model") {
                        value(model)
                    } action: {
                        CardLink("Change", help: ShortcutAction.modelPicker.help("Change model or effort")) {
                            onClose()
                            session.openModelPicker()
                        }
                    }
                }
                SessionInfoRow(label: "Access", pin: pin(.access)) {
                    HStack(spacing: 5) {
                        value(session.sandboxState.label)
                        if session.sandboxState.locked {
                            Image(systemName: "lock.fill").cardFont(.caption).foregroundStyle(.secondary)
                                .help("Set by this remote profile")
                                .accessibilityLabel("Locked")
                        }
                    }
                } action: {
                    CardLink("Change", help: "Change session access (/sandbox)", action: onAccess)
                }
                SessionInfoRow(label: "Thinking", pin: pin(.thinking)) {
                    HStack(spacing: 6) {
                        value(thinkingDisplay.title)
                        if let hint = ShortcutAction.toggleThinking.hint {
                            Text(hint).cardFont(.monoCaption).foregroundStyle(.tertiary)
                                .accessibilityHidden(true)
                        }
                    }
                } action: {
                    Menu {
                        Picker("Thinking", selection: Binding(
                            get: { thinkingDisplay },
                            set: { if $0 != thinkingDisplay { session.setThinking($0) } })) {
                            ForEach(ThinkingDisplay.allCases, id: \.self) { Text($0.title).tag($0) }
                        }
                        .pickerStyle(.inline)
                        .labelsHidden()
                    } label: {
                        CardLinkLabel(title: "Change")
                    }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help(ShortcutAction.toggleThinking.help("Show, auto-collapse or hide thinking"))
                    .accessibilityLabel("Change how thinking shows")
                }
                if mcp.shouldShowIndicator {
                    SessionInfoRow(label: "MCP", pin: pin(.mcp)) {
                        VStack(alignment: .leading, spacing: 4) {
                            let enabled = mcp.enabledServers.map(\.name)
                            if enabled.isEmpty { value("None on") } else { CardChips(names: enabled) }
                            if let problem = Self.problem(in: mcp) {
                                Text(problem)
                                    .cardFont(.detail)
                                    .foregroundStyle(mcp.tone == .error ? Color.pcodeError : .pcodeAttention)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    } action: {
                        CardLink("Manage", help: mcp.tooltipText, action: onMCP)
                    }
                }
                if !context.skills.isEmpty {
                    SessionInfoRow(label: "Skills") {
                        CardChips(names: context.skills, limit: Self.skillLimit)
                    } action: {
                        EmptyView()
                    }
                }
            }
            .padding(.horizontal, 4)
            if !context.instructionFiles.isEmpty {
                CardDivider()
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(context.instructionFiles, id: \.self) { instructionFile($0) }
                }
            }
        }
        .padding(12)
        .frame(width: 374)
    }

    private func pin(_ pin: SessionTitlePin) -> CardPin {
        CardPin(name: pin.name, pinned: pins.contains(pin)) { pins.toggle(pin) }
    }

    private func value(_ text: String) -> some View {
        Text(text)
            .cardFont(.body)
            .lineLimit(2)
            .truncationMode(.middle)
            .fixedSize(horizontal: false, vertical: true)
            .help(text)
    }

    private func instructionFile(_ path: String) -> some View {
        SessionInfoFileRow(
            title: Self.displayPath(path, sessionDirectory: pane.filesStore.sessionDirectory),
            help: "Instructions in this session's prompt: \(path)"
        ) {
            onClose()
            pane.openFileInInspector(path: path)
        }
    }

    // MARK: Rules

    /// `opus · high`: the model with its effort, when it has one.
    static func modelSummary(model: String, effort: String) -> String? {
        guard !model.isEmpty else { return nil }
        return effort.isEmpty ? model : "\(model) · \(effort)"
    }

    /// What is wrong with the servers, or nil.
    static func problem(in mcp: MCPState) -> String? {
        if !mcp.configError.isEmpty { return "mcp.json has an error" }
        var parts: [String] = []
        let failed = mcp.errorServers.map(\.name)
        if !failed.isEmpty { parts.append("Failed: \(failed.joined(separator: ", "))") }
        let signIn = mcp.needsSignInServers.map(\.name)
        if !signIn.isEmpty { parts.append("Needs sign-in: \(signIn.joined(separator: ", "))") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// An instruction file's path as the session sees it: relative to its directory when
    /// inside, `~`-shortened otherwise.
    static func displayPath(_ path: String, sessionDirectory: String, home: String = NSHomeDirectory()) -> String {
        let root = sessionDirectory.hasSuffix("/") ? sessionDirectory : sessionDirectory + "/"
        if !sessionDirectory.isEmpty, path.hasPrefix(root) {
            return String(path.dropFirst(root.count))
        }
        let homeRoot = home.hasSuffix("/") ? home : home + "/"
        if path.hasPrefix(homeRoot) {
            return "~/" + path.dropFirst(homeRoot.count)
        }
        return path
    }
}

/// A label, its value, what changes it, and at the right edge the pin that puts it in the
/// title bar. Rows without one leave its place empty, so the actions stay in line.
private struct SessionInfoRow<Value: View, Action: View>: View {
    let label: String
    var pin: CardPin?
    @ViewBuilder let value: () -> Value
    @ViewBuilder let action: () -> Action

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Text(label)
                .cardFont(.body)
                .foregroundStyle(.secondary)
                .frame(width: 58, alignment: .leading)
            value()
                .frame(maxWidth: .infinity, alignment: .leading)
            action()
            Group {
                if let pin { pin } else { Color.clear.frame(height: 0) }
            }
            .frame(width: CardPin.width)
        }
        .accessibilityElement(children: .contain)
    }
}

/// Puts a row's button in the title bar, or takes it away.
private struct CardPin: View {
    static let width: CGFloat = 16

    let name: String
    let pinned: Bool
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.pcodeCardStyle) private var style

    var body: some View {
        Button(action: action) {
            Image(systemName: pinned ? "pin.fill" : "pin")
                .cardFont(.caption)
                .foregroundStyle(
                    pinned ? AnyShapeStyle(style?.palette.accent.color ?? .accentColor)
                        : AnyShapeStyle(hovering ? HierarchicalShapeStyle.primary : .tertiary))
                .frame(width: Self.width, height: 16)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous).fill(.primary.opacity(hovering ? 0.1 : 0)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(pinned ? "Unpin \(name) from the title bar" : "Pin \(name) to the title bar")
        .accessibilityLabel("Pin \(name) to the title bar")
        .accessibilityValue(pinned ? "Pinned" : "Not pinned")
    }
}

private struct SessionInfoFileRow: View {
    let title: String
    let help: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            CardRow(highlighted: hovering, horizontalPadding: 4, verticalPadding: 4) {
                Image(systemName: "text.alignleft").cardFont(.detail).opacity(0.6)
                    .accessibilityHidden(true)
                Text(title).cardFont(.body).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
            }
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel("Open \(title)")
    }
}

/// A plain text button in a card, in its accent.
private struct CardLink: View {
    let title: String
    let help: String
    let action: () -> Void

    init(_ title: String, help: String, action: @escaping () -> Void) {
        self.title = title
        self.help = help
        self.action = action
    }

    var body: some View {
        Button(action: action) { CardLinkLabel(title: title) }
            .buttonStyle(.plain)
            .help(help)
    }
}

private struct CardLinkLabel: View {
    let title: String
    @Environment(\.pcodeCardStyle) private var style

    var body: some View {
        Text(title)
            .cardFont(.body, weight: .medium)
            .foregroundStyle(style?.palette.accent.color ?? Color.accentColor)
    }
}

/// Names, wrapping onto as many lines as they need. Past `limit`, a last chip counts the
/// rest and names them in its tooltip.
private struct CardChips: View {
    let names: [String]
    var limit = Int.max

    var body: some View {
        ChipFlowLayout(spacing: 4) {
            ForEach(names.prefix(limit), id: \.self) { chip($0, help: $0) }
            if names.count > limit {
                chip("+\(names.count - limit)", help: names.dropFirst(limit).joined(separator: ", "))
            }
        }
        // The label beside it sits on the first line of chips, not above it.
        .padding(.top, -1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(names.joined(separator: ", "))
    }

    private func chip(_ text: String, help: String) -> some View {
        Text(text)
            .cardFont(.detail)
            .lineLimit(1)
            .padding(.horizontal, 6)
            .frame(height: 18)
            .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(.primary.opacity(0.08)))
            .help(help)
    }
}
