import AppKit
import SwiftUI

// Compact live previews for Settings › Appearance, Transcript and Editor, plus the
// scope note that says where a pane's values apply. Each preview is a fixed sample
// drawn with the session theme, so a change shows up before you open a session.

/// Where a settings pane's values are stored and who can override them.
enum SettingsScope: Equatable {
    /// This app's own defaults: every window and project, never the terminal `pcode`.
    case appOnly
    /// The user `preferences.json`, shared with terminal `pcode`; a project's
    /// `.pcode/preferences.json` may set its own value.
    case userWithProjectOverride
    /// The user `preferences.json` only; a repository can't change it (`USER_ONLY`).
    case userOnly

    var symbol: String {
        switch self {
        case .appOnly: "macwindow"
        case .userWithProjectOverride: "folder.badge.gearshape"
        case .userOnly: "person.crop.circle"
        }
    }

    var text: String {
        switch self {
        case .appOnly:
            "Pcode app setting for every window and project."
        case .userWithProjectOverride:
            "Your default for every project, shared with terminal pcode. "
                + "A project's .pcode/preferences.json can override it."
        case .userOnly:
            "Your default for every project. A repository's .pcode/preferences.json can't change it."
        }
    }
}

/// One footer line naming a pane's scope.
struct SettingsScopeNote: View {
    let scope: SettingsScope

    init(_ scope: SettingsScope) { self.scope = scope }

    var body: some View {
        Label {
            Text(scope.text)
        } icon: {
            Image(systemName: scope.symbol)
                .accessibilityHidden(true)
        }
        .settingsFooter()
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Scope: \(scope.text)")
    }
}

// MARK: - Surface

/// A small card painted like a session transcript: the Ghostty theme's background
/// and foreground, following theme changes live. Outside the app (tests) it falls
/// back to a dark canvas.
struct SettingsPreviewCard<Content: View>: View {
    let accessibilityLabel: String
    @ViewBuilder let content: (TranscriptTheme) -> Content

    var body: some View {
        Group {
            if let ghostty = (NSApp.delegate as? AppDelegate)?.ghostty {
                SettingsThemedPreview(ghostty: ghostty, content: content)
            } else {
                SettingsPreviewChrome(theme: Self.fallbackTheme, content: content)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityAddTraits(.isStaticText)
    }

    static var fallbackTheme: TranscriptTheme {
        TranscriptTheme.make(
            background: NSColor(srgbRed: 0.11, green: 0.11, blue: 0.12, alpha: 1),
            foreground: NSColor(srgbRed: 0.92, green: 0.92, blue: 0.92, alpha: 1))
    }
}

private struct SettingsThemedPreview<Content: View>: View {
    @ObservedObject var ghostty: Ghostty.App
    let content: (TranscriptTheme) -> Content

    var body: some View {
        SettingsPreviewChrome(
            theme: TranscriptTheme.make(
                background: NSColor(ghostty.config.backgroundColor),
                foreground: NSColor(ghostty.config.foregroundColor)),
            content: content)
    }
}

struct SettingsPreviewChrome<Content: View>: View {
    let theme: TranscriptTheme
    /// The window's sidebar colour, drawn as a sliver down the leading edge.
    var frame: Color?
    let content: (TranscriptTheme) -> Content

    private static var frameWidth: CGFloat { 10 }

    var body: some View {
        content(theme)
            .foregroundStyle(Color(nsColor: theme.foreground))
            .padding(10)
            .padding(.leading, frame == nil ? 0 : Self.frameWidth)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(alignment: .leading) {
                ZStack(alignment: .leading) {
                    Color(nsColor: theme.background)
                    if let frame { frame.frame(width: Self.frameWidth) }
                }
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1))
            .environment(\.colorScheme, theme.isDark ? .dark : .light)
            .padding(.vertical, 2)
    }
}

// MARK: - Appearance

/// Fixed sample text for the Appearance preview: syntax-coloured code and a diff.
enum AppearanceSample {
    struct Token: Equatable {
        let text: String
        let kind: SyntaxToken.Kind
    }

    struct DiffLine: Equatable {
        let inserted: Bool
        let tokens: [Token]
        var text: String { tokens.map(\.text).joined() }
    }

    static let proseLead = "Updated "
    static let inlineCode = "PCodeTypography"
    static let proseTail = " so scrollback and popups match."

    /// Two lines of Swift, pre-tokenised so the preview needs no highlighter round trip.
    static let code: [[Token]] = [
        [Token(text: "// Code blocks follow the code font", kind: .comment)],
        [
            Token(text: "let", kind: .keyword), Token(text: " font ", kind: .plain),
            Token(text: "=", kind: .operator), Token(text: " typography", kind: .variable),
            Token(text: ".", kind: .punctuation), Token(text: "codeNSFont", kind: .function),
            Token(text: "(", kind: .punctuation), Token(text: "scale: ", kind: .plain),
            Token(text: "0.92", kind: .number), Token(text: ")", kind: .punctuation),
        ],
    ]

    static let diff: [DiffLine] = [
        DiffLine(inserted: false, tokens: [
            Token(text: "label", kind: .variable), Token(text: ".", kind: .punctuation),
            Token(text: "font", kind: .property), Token(text: " = ", kind: .plain),
            Token(text: ".", kind: .punctuation), Token(text: "callout", kind: .property),
        ]),
        DiffLine(inserted: true, tokens: [
            Token(text: "label", kind: .variable), Token(text: ".", kind: .punctuation),
            Token(text: "font", kind: .property), Token(text: " = ", kind: .plain),
            Token(text: "typography", kind: .variable), Token(text: ".", kind: .punctuation),
            Token(text: "proseFont", kind: .function), Token(text: "(", kind: .punctuation),
            Token(text: "\"Avenir\"", kind: .string), Token(text: ")", kind: .punctuation),
        ]),
    ]

    static func text(_ tokens: [Token]) -> String { tokens.map(\.text).joined() }
}

/// Prose with inline code, a syntax-coloured code block and a two-line diff, in the
/// chosen fonts, size and weight and the active session theme.
struct AppearancePreview: View {
    @ObservedObject var typography: Typography

    var body: some View {
        SettingsPreviewCard(accessibilityLabel: accessibilitySummary) { theme in
            let palette = SyntaxPalette.make(background: theme.codeBackground, foreground: theme.foreground)
            VStack(alignment: .leading, spacing: 8) {
                (Text(AppearanceSample.proseLead)
                    + Text(AppearanceSample.inlineCode)
                    .font(typography.codeFont(scale: typography.inlineCodeScale))
                    .foregroundStyle(Color(nsColor: theme.inlineCodeForeground))
                    + Text(AppearanceSample.proseTail))
                    .font(typography.proseFont())
                    .foregroundStyle(Color(nsColor: theme.prose))
                    .lineLimit(2)

                VStack(alignment: .leading, spacing: 2) {
                    ForEach(AppearanceSample.code.indices, id: \.self) { index in
                        Self.line(AppearanceSample.code[index], palette: palette)
                    }
                }
                .font(typography.codeFont(scale: typography.codeBlockScale))
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color(nsColor: theme.codeBackground)))

                VStack(alignment: .leading, spacing: 0) {
                    ForEach(AppearanceSample.diff.indices, id: \.self) { index in
                        diffLine(AppearanceSample.diff[index], palette: palette)
                    }
                }
                .font(typography.codeFont(scale: typography.codeBlockScale))
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color(nsColor: theme.codeBackground)))
            }
        }
    }

    private var accessibilitySummary: String {
        let prose = typography.style == .mono ? "code font" : (typography.proseFamily ?? Typography.defaultProseFamily)
        return "Preview: prose in \(prose), a syntax-coloured code block and a diff, "
            + "at \(Int(typography.size.rounded())) points, \(typography.weight.label) weight"
    }

    static func line(_ tokens: [AppearanceSample.Token], palette: SyntaxPalette) -> Text {
        tokens.reduce(Text("")) { line, token in
            line + Text(token.text).foregroundStyle(Color(nsColor: palette.color(for: token.kind)))
        }
    }

    private func diffLine(_ line: AppearanceSample.DiffLine, palette: SyntaxPalette) -> some View {
        let marker = palette.color(for: line.inserted ? .inserted : .deleted)
        return HStack(spacing: 6) {
            Text(line.inserted ? "+" : "−")
                .foregroundStyle(Color(nsColor: marker))
                .frame(width: 10)
            Self.line(line.tokens, palette: palette)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 2)
        .background(Color(nsColor: marker).opacity(0.14))
    }
}

// MARK: - Transcript

/// What the Transcript preview draws for the current layout settings.
enum TranscriptPreviewModel {
    struct Tool: Equatable {
        let name: String
        let title: String
        let detail: String
        var category: AutoExpand? { AutoExpand.category(name) }
    }

    enum Row: Equatable {
        case tool(Tool, nested: Bool)
        /// Folded tool calls; `children` is non-empty when the group shows its rows.
        case group(summary: String, children: [Row])
        case note(String, dimmed: Bool, nested: Bool)
        /// A stretch of work in one line ("2 tools").
        case collapsed(summary: String)
    }

    struct PreviewState: Equatable {
        let finishedRows: [Row]
        let runningRows: [Row]
        let usesSummaryCrossFade: Bool
        let spinnerStyle: ActivitySpinnerStyle
    }

    /// A short exchange: two calls, a note, two more calls.
    static let prompt = "Fix the flaky login test"
    static let reply = "The retry timer now resets between attempts, and the test passes."
    static let note = "The retry loop never resets its timer."
    static let workSummary = "2 tools"
    static let lastWorkSummary = "2 tools · 12s in total"
    static let activePhase = "Running tests"
    static let before = [
        Tool(name: "read", title: "Read", detail: "LoginTests.swift"),
        Tool(name: "search", title: "Searched", detail: "“retry” · 4 matches"),
    ]
    static let after = [
        Tool(name: "edit", title: "Edited", detail: "Login.swift  +3 −1"),
        Tool(name: "shell", title: "Ran", detail: "swift test · passed"),
    ]

    static func rows(groupTools: Bool, demoteNotes: Bool, autoExpand: Set<AutoExpand>) -> [Row] {
        guard groupTools else {
            return before.map { .tool($0, nested: false) }
                + [.note(note, dimmed: true, nested: false)]
                + after.map { .tool($0, nested: false) }
        }
        if demoteNotes {
            // The dimmed note folds into one group with the calls around it.
            return [group(before + after, note: note, autoExpand: autoExpand)]
        }
        return run(before, autoExpand: autoExpand)
            + [.note(note, dimmed: true, nested: false)]
            + run(after, autoExpand: autoExpand)
    }

    /// Full preview layout reflecting finished-turn folding, running-step section folding,
    /// summary cross-fade, and the chosen activity spinner style.
    static func state(
        groupTools: Bool,
        demoteNotes: Bool,
        autoExpand: Set<AutoExpand>,
        foldFinishedWork: Bool,
        foldSections: Bool,
        foldSummaryFade: Bool,
        spinnerStyle: ActivitySpinnerStyle
    ) -> PreviewState {
        let workRows = rows(groupTools: groupTools, demoteNotes: demoteNotes, autoExpand: autoExpand)
        let finishedRows: [Row] = foldFinishedWork
            ? [.collapsed(summary: workSummary), .note(note, dimmed: true, nested: false), .collapsed(summary: lastWorkSummary)]
            : workRows
        let runningRows: [Row]
        if foldFinishedWork {
            if foldSections && groupTools && !demoteNotes {
                runningRows = [.collapsed(summary: workSummary), .note(note, dimmed: true, nested: false)]
                    + run(after, autoExpand: autoExpand)
            } else {
                runningRows = workRows
            }
        } else {
            runningRows = []
        }
        return PreviewState(
            finishedRows: finishedRows,
            runningRows: runningRows,
            usesSummaryCrossFade: groupTools && foldSummaryFade,
            spinnerStyle: spinnerStyle)
    }

    static func accessibilitySummary(
        promptStyle: PromptStyle,
        state: PreviewState,
        demoteNotes: Bool,
        foldFinishedWork: Bool,
        foldSections: Bool
    ) -> String {
        let allRows = state.finishedRows + state.runningRows
        let groups = allRows.filter { row in
            if case .group = row { return true }
            return false
        }.count
        let layout = groups == 0 ? "tool calls shown one per row" : "tool calls folded into \(groups) group\(groups == 1 ? "" : "s")"
        var parts = [
            "Preview: \(promptStyle.title) prompt",
            layout,
            "spinner \(state.spinnerStyle.label)",
        ]
        if foldFinishedWork { parts.append("finished work folded") }
        if foldFinishedWork && foldSections && !demoteNotes && groups > 0 { parts.append("earlier steps folded") }
        if state.usesSummaryCrossFade { parts.append("summary cross-fade on") }
        if demoteNotes { parts.append("notes dimmed") }
        return parts.joined(separator: ", ")
    }

    /// A run of calls between notes: auto-expanded calls get their own rows after the
    /// group holding the rest, and a run with one call or fewer left to fold isn't grouped.
    private static func run(_ tools: [Tool], autoExpand: Set<AutoExpand>) -> [Row] {
        let lifted = tools.filter { $0.category.map(autoExpand.contains) ?? false }
        let folded = tools.filter { !lifted.contains($0) }
        guard folded.count > 1 else { return tools.map { .tool($0, nested: false) } }
        return [group(folded, note: nil, autoExpand: [])] + lifted.map { .tool($0, nested: false) }
    }

    private static func group(_ tools: [Tool], note: String?, autoExpand: Set<AutoExpand>) -> Row {
        let summary = tools.map(\.title).joined(separator: ", ") + " · \(tools.count) calls"
        let expanded = tools.contains { $0.category.map(autoExpand.contains) ?? false }
        guard expanded else { return .group(summary: summary, children: []) }
        var children = tools.map { Row.tool($0, nested: true) }
        if let note { children.insert(.note(note, dimmed: true, nested: true), at: before.count) }
        return .group(summary: summary, children: children)
    }
}

/// A prompt in the chosen style, then tool rows grouped, expanded, folded and dimmed as set,
/// followed by a live activity row in the chosen spinner style.
struct TranscriptPreview: View {
    @ObservedObject var prefs: TranscriptPreferences
    @ObservedObject var typography: Typography = .shared
    @AppStorage(ActivitySpinnerStyle.defaultsKey)
    private var spinnerStyleRaw = ActivitySpinnerStyle.defaultStyle.rawValue

    /// Smaller than real transcript text: the preview shows layout, not fonts.
    private let scale: CGFloat = 0.85

    private var spinnerStyle: ActivitySpinnerStyle {
        ActivitySpinnerStyle.resolve(spinnerStyleRaw)
    }

    var body: some View {
        let state = TranscriptPreviewModel.state(
            groupTools: prefs.groupTools,
            demoteNotes: prefs.demoteNotes,
            autoExpand: prefs.autoExpand,
            foldFinishedWork: prefs.foldFinishedWork,
            foldSections: prefs.foldSections,
            foldSummaryFade: prefs.foldSummaryFade,
            spinnerStyle: spinnerStyle)
        let summary = TranscriptPreviewModel.accessibilitySummary(
            promptStyle: prefs.promptStyle,
            state: state,
            demoteNotes: prefs.demoteNotes,
            foldFinishedWork: prefs.foldFinishedWork,
            foldSections: prefs.foldSections)
        SettingsPreviewCard(accessibilityLabel: summary) { theme in
            VStack(alignment: .leading, spacing: 6) {
                prompt(theme)
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(state.finishedRows.indices, id: \.self) { index in
                        row(state.finishedRows[index], theme: theme, usesSummaryCrossFade: state.usesSummaryCrossFade)
                    }
                }
                Text(TranscriptPreviewModel.reply)
                    .font(typography.proseFont(scale: scale))
                    .lineLimit(1)
                    .truncationMode(.tail)

                Rectangle()
                    .fill(Color(nsColor: theme.foreground).opacity(0.10))
                    .frame(height: 1)
                    .padding(.vertical, 1)

                if !state.runningRows.isEmpty {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(state.runningRows.indices, id: \.self) { index in
                            row(state.runningRows[index], theme: theme, usesSummaryCrossFade: state.usesSummaryCrossFade)
                        }
                    }
                }

                HStack(spacing: 6) {
                    StripActivityIndicator(
                        phase: TranscriptPreviewModel.activePhase,
                        primary: .pcodeRunning,
                        secondary: .pcodeRunningTrail,
                        isLight: !theme.isDark,
                        phaseStabilized: true)
                    Text(TranscriptPreviewModel.activePhase)
                        .font(typography.proseFont(scale: scale))
                        .foregroundStyle(Color(nsColor: theme.secondaryForeground))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(state.spinnerStyle.label)
                        .font(typography.proseFont(scale: scale * 0.88))
                        .foregroundStyle(Color(nsColor: theme.secondaryForeground).opacity(0.75))
                        .lineLimit(1)
                }
            }
            .animation(.easeInOut(duration: 0.18), value: state)
            .animation(.easeInOut(duration: 0.18), value: prefs.promptStyle)
        }
    }

    @ViewBuilder
    private func prompt(_ theme: TranscriptTheme) -> some View {
        let text = Text(TranscriptPreviewModel.prompt)
            .font(typography.proseFont(scale: scale, weight: prefs.promptStyle == .bar ? .semibold : nil))
            .lineLimit(1)
        let fill = Color(nsColor: theme.promptFill(prefs.promptStyle))
        switch prefs.promptStyle {
        case .rightPill:
            HStack {
                Spacer(minLength: 40)
                text.padding(.horizontal, 10).padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(fill))
            }
        case .leftWash:
            HStack {
                text.padding(.horizontal, 10).padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(fill))
                Spacer(minLength: 40)
            }
        case .band:
            text.padding(.vertical, 5).padding(.horizontal, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(fill)
                .overlay(alignment: .top) { Rectangle().fill(Color.primary.opacity(0.1)).frame(height: 1) }
                .overlay(alignment: .bottom) { Rectangle().fill(Color.primary.opacity(0.1)).frame(height: 1) }
                .padding(.horizontal, -10)
        case .bar:
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 1.5).fill(Color(nsColor: theme.accent)).frame(width: 3)
                text
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func row(
        _ row: TranscriptPreviewModel.Row,
        theme: TranscriptTheme,
        usesSummaryCrossFade: Bool
    ) -> AnyView {
        let secondary = Color(nsColor: theme.secondaryForeground)
        switch row {
        case let .tool(tool, nested):
            return AnyView(
                HStack(spacing: 6) {
                    Text(tool.title).font(typography.proseFont(scale: scale, weight: .semibold))
                    Text(tool.detail).font(typography.codeFont(scale: scale * typography.inlineCodeScale))
                        .foregroundStyle(secondary)
                        .lineLimit(1)
                }
                .padding(.leading, nested ? 16 : 0))
        case let .note(text, dimmed, nested):
            return AnyView(
                Text(text)
                    .font(typography.proseFont(scale: scale * (dimmed ? 0.92 : 1)))
                    .italic(dimmed)
                    .opacity(dimmed ? 0.55 : 1)
                    .lineLimit(1)
                    .padding(.leading, nested ? 16 : 0))
        case let .collapsed(summary):
            return AnyView(
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(secondary)
                        .frame(width: 10)
                    Text(summary)
                        .font(typography.proseFont(scale: scale))
                        .foregroundStyle(secondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(Color(nsColor: theme.toolBackground))))
        case let .group(summary, children):
            return AnyView(
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Image(systemName: children.isEmpty ? "chevron.right" : "chevron.down")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(secondary)
                            .frame(width: 10)
                        Text(summary).font(typography.proseFont(scale: scale))
                            .foregroundStyle(secondary)
                            .lineLimit(1)
                            .contentTransition(usesSummaryCrossFade ? .opacity : .identity)
                        if usesSummaryCrossFade {
                            Spacer(minLength: 4)
                            Text("Cross-fade")
                                .font(typography.proseFont(scale: scale * 0.82))
                                .foregroundStyle(secondary.opacity(0.8))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(
                                    Capsule().fill(Color(nsColor: theme.foreground).opacity(0.08)))
                        }
                    }
                    ForEach(children.indices, id: \.self) { index in
                        self.row(children[index], theme: theme, usesSummaryCrossFade: usesSummaryCrossFade)
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(Color(nsColor: theme.toolBackground))))
        }
    }
}

// MARK: - Editor

/// The keys the current editor settings give the composer, for the Editor preview.
enum EditorPreviewModel {
    struct Hint: Equatable {
        let keys: [String]
        let action: String
    }

    static func modeBadge(_ settings: ViSettings) -> String? {
        settings.enabled ? "NORMAL" : nil
    }

    static func hints(_ settings: ViSettings) -> [Hint] {
        guard settings.enabled else {
            return [
                Hint(keys: ["⌃A", "⌃E"], action: "line start, end"),
                Hint(keys: ["⌥B", "⌥F"], action: "word back, forward"),
                Hint(keys: ["⌃K"], action: "delete to end"),
            ]
        }
        var hints = [Hint(
            keys: ["Esc"] + (settings.escapeSequence.map { [$0] } ?? []),
            action: "normal mode")]
        if let leader = settings.leader {
            hints.append(Hint(keys: [leader == " " ? "Space" : leader, "key"], action: "/bind shortcut"))
        }
        hints.append(Hint(keys: ["j", "k"], action: settings.wrappedRows ? "by wrapped row" : "by line"))
        return hints
    }
}

/// A one-line composer in the current mode with the keys that apply, updated as the
/// controls change (before invalid text fields are saved, it shows the saved value).
struct EditorPreview: View {
    let settings: ViSettings

    var body: some View {
        let hints = EditorPreviewModel.hints(settings)
        SettingsPreviewCard(accessibilityLabel: accessibilitySummary(hints)) { theme in
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 0) {
                    if let badge = EditorPreviewModel.modeBadge(settings) {
                        Text(badge)
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color(nsColor: theme.accent).opacity(0.25)))
                            .padding(.trailing, 8)
                    }
                    Text("Fix the flaky login test")
                        .font(Typography.shared.proseFont(scale: 0.9))
                        .lineLimit(1)
                    // A block cursor in vi normal mode, a bar while typing.
                    Rectangle()
                        .fill(Color(nsColor: settings.enabled ? theme.foreground : theme.accent))
                        .opacity(settings.enabled ? 0.6 : 1)
                        .frame(width: settings.enabled ? 7 : 1.5, height: 14)
                        .padding(.leading, 1)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color(nsColor: theme.promptBackground)))

                HStack(spacing: 12) {
                    ForEach(hints.indices, id: \.self) { index in
                        hintView(hints[index], theme: theme)
                    }
                    Spacer(minLength: 0)
                }
            }
            .animation(.easeInOut(duration: 0.15), value: hints)
        }
    }

    private func accessibilitySummary(_ hints: [EditorPreviewModel.Hint]) -> String {
        let mode = settings.enabled ? "Vi, normal mode" : "Emacs"
        let keys = hints.map { "\($0.keys.joined(separator: " or ")): \($0.action)" }.joined(separator: "; ")
        return "Preview: \(mode). \(keys)"
    }

    private func hintView(_ hint: EditorPreviewModel.Hint, theme: TranscriptTheme) -> some View {
        HStack(spacing: 3) {
            ForEach(hint.keys.indices, id: \.self) { index in
                Text(hint.keys[index])
                    .font(.system(size: 10, weight: .medium, design: .rounded))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .strokeBorder(Color(nsColor: theme.secondaryForeground).opacity(0.6), lineWidth: 0.5))
            }
            Text(hint.action)
                .font(.system(size: 10))
                .foregroundStyle(Color(nsColor: theme.secondaryForeground))
                .lineLimit(1)
        }
        .fixedSize()
    }
}
