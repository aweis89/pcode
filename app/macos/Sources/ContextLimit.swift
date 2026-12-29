import SwiftUI

/// The session's context limit from `session_state["context_limit"]`: how much of the model's
/// window the conversation may fill before older messages are summarized.
struct ContextLimitState: Equatable {
    var limit: Int
    var minimum: Int
    /// The model's whole window.
    var maximum: Int
    /// The session has a limit of its own rather than the default.
    var own = false
    /// The settings behind the user's default, which the host takes back to undo a change.
    var savedDefault: [String: String] = [:]
    /// The project's settings decide for new sessions here, so a default can't be saved.
    var projectDefault = false
    /// What a new session on this model gets.
    var defaultLimit: Int

    static func decode(_ raw: Any?) -> ContextLimitState? {
        guard let dict = raw as? [String: Any],
              let limit = dict["limit"] as? Int,
              let minimum = dict["minimum"] as? Int,
              let maximum = dict["maximum"] as? Int, minimum < maximum
        else { return nil }
        return ContextLimitState(
            limit: limit, minimum: minimum, maximum: maximum,
            own: (dict["own"] as? Bool) ?? false,
            savedDefault: (dict["saved_default"] as? [String: String]) ?? [:],
            projectDefault: (dict["project_default"] as? Bool) ?? false,
            defaultLimit: (dict["default_limit"] as? Int) ?? limit)
    }

    static let step = 10_000

    /// The nearest round limit in range; the last stretch of the slider is the maximum itself.
    func snapped(_ tokens: Double) -> Int {
        if tokens >= Double(maximum - Self.step / 2) { return maximum }
        return clamped(Int((tokens / Double(Self.step)).rounded()) * Self.step)
    }

    func clamped(_ tokens: Int) -> Int { min(max(tokens, minimum), maximum) }

    /// One-click limits that leave room between them and the maximum.
    var presets: [Int] {
        [100_000, 200_000, 400_000].filter { $0 > minimum && Double($0) <= Double(maximum) * 0.8 } + [maximum]
    }

    /// A typed limit: `300k`, `1.5m`, `300,000`, `max`, or `300`, which can only mean thousands.
    func parse(_ text: String) -> Int? {
        let cleaned = text.lowercased().filter { !$0.isWhitespace && $0 != "," && $0 != "_" }
        if cleaned == "max" { return maximum }
        guard let tokens = SessionMetadataDisplay.parseCompactTokens(cleaned), tokens > 0 else { return nil }
        let scaled = cleaned.last?.isNumber == true && tokens < 10_000 ? tokens * 1_000 : tokens
        return clamped(Int(min(scaled, Double(maximum))))
    }

    /// As the pill writes it (`compact_tokens`): `400k`, `1.05m`.
    static func label(_ tokens: Int) -> String {
        let (value, digits, suffix) = tokens >= 1_000_000
            ? (Double(tokens) / 1_000_000, 2, "m") : (Double(tokens) / 1_000, 1, "k")
        let text = value.formatted(
            .number.precision(.fractionLength(0...digits)).grouping(.never).locale(Locale(identifier: "en_US_POSIX")))
        return text + suffix
    }
}

extension SessionMetadataDisplay {
    /// The tokens used, from the pill's text (`"~42k/200k"` is 42,000).
    static func contextTokensUsed(_ raw: String) -> Double? {
        raw.split(separator: "/", maxSplits: 1).first.flatMap { parseCompactTokens(String($0)) }
    }
}

/// The context usage as a button that opens the limit's card. It stays a plain reading
/// where nothing can be changed: a picture of a session, or a model of unknown window.
struct ContextUsageButton: View {
    @ObservedObject var session: ComposerSession
    let raw: String
    let scale: CGFloat
    let interactive: Bool
    @Binding var popoverShown: Bool

    var body: some View {
        if interactive, session.state.contextLimit != nil {
            Button { popoverShown.toggle() } label: { ContextUsageIndicator(raw: raw, scale: scale) }
                .modifier(ComposerControl())
                .help(NativeSessionPaneContent.contextUsageHelp(raw) + "\nClick to change the limit")
                .accessibilityLabel("Context window usage")
                .accessibilityValue(NativeSessionPaneContent.contextUsageHelp(raw))
                .accessibilityHint("Changes the context limit")
                .floatingCard(isPresented: $popoverShown, alignment: .trailing) {
                    ContextLimitPopover(session: session)
                }
        } else {
            ContextUsageIndicator(raw: raw, scale: scale)
        }
    }
}

/// Card anchored to the context pill: the limit as a slider, a number to type and a few
/// presets, for this session alone or for new ones too.
struct ContextLimitPopover: View {
    @ObservedObject var session: ComposerSession

    /// The slider's value while it moves, sent once it rests.
    @State private var draft: Int?
    @State private var pendingCommit: Task<Void, Never>?
    @State private var text = ""
    @State private var savesDefault = false
    /// The default before `savesDefault` replaced it, which turning it off puts back.
    @State private var replacedDefault: ContextLimitState?
    @FocusState private var fieldFocused: Bool
    @Environment(\.pcodeCardStyle) private var cardStyle

    var body: some View {
        if let state = session.state.contextLimit { content(state) }
    }

    private func content(_ state: ContextLimitState) -> some View {
        let value = draft ?? state.limit
        return VStack(alignment: .leading, spacing: 10) {
            CardHeader(icon: "gauge.with.dots.needle.50percent", title: "Context Limit") {
                if !savesDefault, value != state.defaultLimit {
                    Button("Reset to \(ContextLimitState.label(state.defaultLimit))") {
                        discardDraft()
                        session.setContextLimit(nil)
                    }
                    .buttonStyle(.plain)
                    .cardFont(.detail, weight: .medium)
                    .foregroundStyle(Color.accentColor)
                    .help("Go back to the default for new sessions")
                }
            }

            HStack(alignment: .firstTextBaseline, spacing: 8) {
                TextField("Limit", text: $text)
                    .textFieldStyle(.plain)
                    .font(.system(size: 20, weight: .semibold).monospacedDigit())
                    .focused($fieldFocused)
                    .onSubmit { commitText(state) }
                    .frame(width: 84)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: FloatingCard.rowRadius, style: .continuous)
                            .fill(cardStyle?.palette.field ?? Color.primary.opacity(0.06)))
                    .accessibilityLabel("Context limit in tokens")
                Text("of \(ContextLimitState.label(state.maximum)) max")
                    .cardFont(.body)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }

            VStack(spacing: 6) {
                // Snapped here rather than with `step:`, which draws a tick mark per step.
                Slider(
                    value: Binding(
                        get: { Double(value) },
                        set: { slide(to: state.snapped($0)) }),
                    in: Double(state.minimum)...Double(state.maximum),
                    onEditingChanged: { editing in if !editing { commitDraft() } })
                    .controlSize(.small)
                    .labelsHidden()
                    .accessibilityLabel("Context limit")
                    .accessibilityValue("\(ContextLimitState.label(value)) tokens")
                HStack(spacing: 6) {
                    ForEach(state.presets, id: \.self) { preset in
                        presetButton(preset, state: state, selected: value == preset)
                    }
                }
            }

            Text(note(limit: value))
                .cardFont(.detail)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            CardDivider()

            VStack(alignment: .leading, spacing: 6) {
                Picker("Applies to", selection: Binding(
                    get: { savesDefault }, set: { setSavesDefault($0, state: state) })
                ) {
                    Text("This session").tag(false)
                    Text("New sessions too").tag(true)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)
                .disabled(state.projectDefault)
                Text("New sessions start at \(ContextLimitState.label(savesDefault ? value : state.defaultLimit))"
                    + (state.projectDefault ? ", set by this project." : "."))
                    .cardFont(.detail)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(width: 300)
        .disabled(session.connection != .attached)
        .onAppear { text = ContextLimitState.label(value) }
        .onChange(of: value) { _, value in text = ContextLimitState.label(value) }
        .onChange(of: fieldFocused) { _, focused in if !focused { commitText(state) } }
        .onDisappear {
            // A number typed without Return counts too, as every other control applies at once.
            commitText(session.state.contextLimit ?? state)
            commitDraft()
        }
    }

    private func presetButton(_ preset: Int, state: ContextLimitState, selected: Bool) -> some View {
        Button {
            discardDraft()
            apply(preset)
        } label: {
            Text(preset == state.maximum ? "Max" : ContextLimitState.label(preset))
                .cardFont(.detail, weight: .medium)
                .monospacedDigit()
                .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 3)
                .background(Capsule(style: .continuous).fill(
                    selected ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.06)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func note(limit: Int) -> String {
        let used = SessionMetadataDisplay.contextTokensUsed(session.state.context) ?? 0
        if used >= Double(limit) {
            return "This session already uses \(ContextLimitState.label(Int(used))), "
                + "so older messages are summarized before the next reply."
        }
        return "Older messages are summarized as the conversation nears this size."
    }

    private func slide(to tokens: Int) {
        draft = tokens
        // The keyboard moves the slider without ever ending an edit.
        pendingCommit?.cancel()
        pendingCommit = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(400))
            if !Task.isCancelled { commitDraft() }
        }
    }

    private func commitDraft() {
        let tokens = draft
        discardDraft()
        if let tokens { apply(tokens) }
    }

    private func discardDraft() {
        pendingCommit?.cancel()
        pendingCommit = nil
        draft = nil
    }

    private func commitText(_ state: ContextLimitState) {
        let current = draft ?? state.limit
        guard text != ContextLimitState.label(current) else { return }
        if let tokens = state.parse(text), tokens != current {
            discardDraft()
            apply(tokens)
        } else {
            text = ContextLimitState.label(current)
        }
    }

    private func apply(_ tokens: Int) {
        if session.state.contextLimit?.limit != tokens { session.setContextLimit(tokens) }
        if savesDefault { session.setContextLimitDefault(tokens) }
    }

    private func setSavesDefault(_ saves: Bool, state: ContextLimitState) {
        guard saves != savesDefault else { return }
        savesDefault = saves
        let limit = draft ?? state.limit
        if saves {
            replacedDefault = state
            // Its own from here, so putting the old default back leaves this session alone.
            session.setContextLimit(limit)
            session.setContextLimitDefault(limit)
        } else if let replacedDefault {
            session.restoreContextLimitDefault(replacedDefault)
            // It followed the default and still has the same limit: it follows it again.
            if !replacedDefault.own, limit == replacedDefault.limit { session.setContextLimit(nil) }
            self.replacedDefault = nil
        }
    }
}
