import AppKit
import SwiftUI

/// The composer's look (Settings > Editor > Composer). A style decides where the controls
/// sit and what is drawn behind the text; the controls themselves are the same in all.
enum ComposerStyle: String, CaseIterable, Identifiable {
    /// One card: controls, a divider, then the text.
    case classic
    /// A thin one-line box, with the controls loose on the transcript's background above it.
    case slim
    /// As thin as Slim but fully rounded, with the controls loose under it instead.
    case pill
    /// A raised card: the text on top, a toolbar along its bottom edge.
    case studio
    /// No card: the text on the page under a hairline, the controls below it.
    case line

    static let key = "PCodeComposerStyle"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .classic: "Classic"
        case .slim: "Slim"
        case .pill: "Pill"
        case .studio: "Studio"
        case .line: "Line"
        }
    }

    var detail: String {
        switch self {
        case .classic: "Controls and text share one card."
        case .slim: "A thin box, with the controls floating above it."
        case .pill: "A thin pill, with the controls tucked under it."
        case .studio: "A roomy raised card, with a toolbar under the text."
        case .line: "No card. Just your text under a fine rule."
        }
    }

    /// The controls sit under the text.
    var toolbarBelow: Bool { self == .pill || buttonsJoinToolbar }

    /// The attachment and send buttons share the controls' row, given the room.
    var buttonsJoinToolbar: Bool { self == .studio || self == .line }

    /// Whether the attachment and send buttons join the controls under the text. In a narrow
    /// card they sit beside the text, leaving the controls the whole row: a busy turn's
    /// need 340pt (`ComposerStripDensity.minimal`) and the buttons about 110 more.
    func buttonsInToolbar(cardWidth: CGFloat) -> Bool { buttonsJoinToolbar && cardWidth >= 460 }

    /// Whether the controls and the text are drawn on one surface.
    func isUnified(controlsAboveEditor: Bool) -> Bool {
        switch self {
        case .classic: controlsAboveEditor
        case .slim, .pill: false
        case .studio, .line: true
        }
    }

    /// Between the editor and controls that don't share its surface.
    var detachedSpacing: CGFloat { self == .pill ? 4 : 6 }

    var cornerRadius: CGFloat {
        switch self {
        case .classic: NativeSessionPaneContent.cornerRadius
        // Square enough that the row above has a straight edge under its ends.
        case .slim: 11
        case .pill: 18
        case .studio: 20
        case .line: 0
        }
    }

    /// A continuous curve leaves flat nicks at the ends of a full pill.
    var cornerStyle: RoundedCornerStyle { self == .pill ? .circular : .continuous }

    /// Space above and below the text.
    var verticalInset: CGFloat {
        switch self {
        case .classic: ComposerEditorView.verticalInset
        case .slim, .pill: 8
        case .studio: 14
        case .line: 11
        }
    }

    var minEditorHeight: CGFloat {
        switch self {
        case .classic: 44
        case .slim, .pill: 36
        case .studio: 48
        case .line: 42
        }
    }

    /// The editor's height holding one line of `font`.
    func oneLineHeight(font: NSFont) -> CGFloat {
        max(minEditorHeight, ceil(ComposerEditorView.lineHeight(of: font) + 2 * verticalInset))
    }

    /// Space under the composer, down to the pane's edge.
    var trayBottomPadding: CGFloat {
        switch self {
        case .classic, .slim: NativeSessionPaneContent.trayBottomPadding
        case .studio: 16
        // Bare controls can sit closer to the edge than an outline.
        case .pill, .line: 8
        }
    }

    /// Insets of the attachment and send buttons from the composer's sides.
    var buttonInsets: (leading: CGFloat, trailing: CGFloat) {
        switch self {
        case .classic: (9, 10)
        // The send button sits as far from the end as from the top and bottom.
        case .slim, .pill: (10, 6)
        case .studio: (10, 10)
        // Flush with the text, which lines up with the transcript's prose.
        case .line: (10, 14)
        }
    }

    /// Padding of the controls row, by whether it shares the text's surface and sits under it.
    func controlsPadding(unified: Bool, below: Bool) -> EdgeInsets {
        switch self {
        case .studio where unified: EdgeInsets(top: 0, leading: 0, bottom: 9, trailing: 0)
        case .line where unified: EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0)
        case .classic where unified: EdgeInsets(top: 5, leading: 8, bottom: 4, trailing: 8)
        // Stop ends where the send button under it does.
        case .slim: EdgeInsets(top: 2, leading: 6, bottom: 0, trailing: buttonInsets.trailing)
        // The button insets already line the row up with the pill's own buttons.
        case .pill where below: EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0)
        default: EdgeInsets(top: 2, leading: 4, bottom: 0, trailing: 4)
        }
    }

    /// Opacity of the resting outline, drawn in the foreground color.
    /// Light mode uses a stronger hairline for Classic so the unfocused card stays
    /// legible against a light canvas while keeping focused state clearly distinct.
    func borderOpacity(focused: Bool, isDark: Bool = true) -> Double {
        switch self {
        case .classic:
            if isDark { return focused ? 0.12 : 0.04 }
            return focused ? 0.24 : 0.13
        case .slim, .pill: focused ? 0.18 : 0.09
        case .studio: focused ? 0.15 : 0.08
        case .line: 0.16
        }
    }
}

/// What a style draws behind the composer. Also drawn, smaller, by the settings previews.
struct ComposerSurface: View {
    let style: ComposerStyle
    let theme: TranscriptTheme
    let background: NSColor
    let focused: Bool
    /// Replaces the outline to flag the draft (a shell command, an unknown command).
    var tint: Color?
    var scale: CGFloat = 1
    @Environment(\.colorSchemeContrast) private var contrast

    private var increasedContrast: Bool { contrast == .increased }
    private var ruleTakesAccent: Bool { tint == nil && focused && style == .line }

    private var border: Color {
        if let tint { return tint }
        // Line has no outline to strengthen, so its rule marks the keyboard.
        if ruleTakesAccent { return Color(nsColor: theme.accent) }
        return Color(nsColor: theme.foreground)
            .opacity(increasedContrast ? 0.5 : style.borderOpacity(focused: focused, isDark: theme.isDark))
    }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: style.cornerRadius * scale, style: style.cornerStyle)
    }

    private func lifted(dark: CGFloat, light: CGFloat) -> Color {
        let color = theme.isDark
            ? background.blended(withFraction: dark, of: .white)
            : background.blended(withFraction: light, of: theme.foreground)
        return Color(nsColor: color ?? theme.promptBackground)
    }

    var body: some View {
        switch style {
        case .classic:
            shape.fill(lifted(dark: 0.09, light: 0.05))
                .overlay(shape.strokeBorder(border, lineWidth: 1))
        case .slim, .pill:
            shape.fill(lifted(dark: 0.06, light: 0.03))
                .overlay(shape.strokeBorder(border, lineWidth: 1))
        case .studio:
            shape.fill(studioFill)
                .shadow(color: .black.opacity(theme.isDark ? 0.30 : 0.10), radius: 14 * scale, y: 5 * scale)
                .shadow(color: .black.opacity(theme.isDark ? 0.20 : 0.05), radius: 1.5 * scale, y: 1 * scale)
                .overlay(shape.strokeBorder(border, lineWidth: 1))
                .overlay {
                    // Light catching the top edge.
                    if theme.isDark {
                        shape.strokeBorder(
                            LinearGradient(
                                colors: [.white.opacity(0.14), .clear],
                                startPoint: .top, endPoint: .center),
                            lineWidth: 1)
                    }
                }
        case .line:
            Rectangle()
                .fill(LinearGradient(
                    colors: [border, border.opacity(ruleTakesAccent && !increasedContrast ? 0.25 : 1)],
                    startPoint: .leading, endPoint: .trailing))
                .frame(height: 1)
                .padding(.horizontal, 14 * scale)
                .frame(maxHeight: .infinity, alignment: .top)
        }
    }

    private var studioFill: LinearGradient {
        let colors = theme.isDark
            ? [lifted(dark: 0.115, light: 0), lifted(dark: 0.08, light: 0)]
            // On a light page the card is the brighter sheet, set apart by its shadow.
            : [Color(nsColor: background.blended(withFraction: 0.7, of: .white) ?? background)]
        return LinearGradient(colors: colors, startPoint: .top, endPoint: .bottom)
    }
}

// MARK: - Settings

/// The style chooser in Settings > Editor: a small drawing of each, in the app's theme.
struct ComposerStylePicker: View {
    @Binding var selection: ComposerStyle

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SettingLabel("Style", detail: "Open composers change right away. \(selection.detail)")
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 2), spacing: 12) {
                ForEach(ComposerStyle.allCases) { style in
                    ComposerStyleTile(style: style, isSelected: style == selection) { selection = style }
                }
            }
        }
    }
}

private struct ComposerStyleTile: View {
    let style: ComposerStyle
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                SettingsPreviewCard(accessibilityLabel: style.label) { theme in
                    ComposerStyleThumbnail(style: style, theme: theme)
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.accentColor, lineWidth: 2)
                        .opacity(isSelected ? 1 : 0))
                Text(style.label)
                    .font(.system(size: 11, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? .primary : .secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(style.detail)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(style.label) composer style")
        .accessibilityHint(style.detail)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(.default, action)
    }
}

private struct ComposerStyleThumbnail: View {
    let style: ComposerStyle
    let theme: TranscriptTheme

    private static let scale: CGFloat = 0.6
    private var foreground: Color { Color(nsColor: theme.foreground) }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            // The end of a reply, for the composer to sit under.
            bar(width: 128).padding(.leading, 8)
            bar(width: 84).padding(.leading, 8)
            Spacer(minLength: 0)
            composer
        }
        .frame(height: 88)
    }

    private var composer: some View {
        let unified = style.isUnified(controlsAboveEditor: true)
        return ComposerStack(toolbarBelow: style.toolbarBelow, spacing: unified ? 0 : 4) {
            HStack(spacing: 5) {
                if style.buttonsJoinToolbar { plus }
                controls
                if style.buttonsJoinToolbar { send }
            }
            .padding(.leading, 8)
            .padding(.trailing, style == .slim ? 4 : 8)
            .padding(.top, style == .classic ? 5 : 0)
            .padding(.bottom, style == .classic ? 4 : (style == .studio ? 6 : 0))
            .overlay(alignment: .bottom) {
                if style == .classic {
                    Rectangle().fill(foreground.opacity(0.09)).frame(height: 1).padding(.horizontal, 8)
                }
            }
            .layoutValue(key: ComposerToolbarKey.self, value: true)
            HStack(spacing: 5) {
                if !style.buttonsJoinToolbar { plus }
                Text("Message pcode…")
                    .font(.system(size: 9))
                    .foregroundStyle(foreground.opacity(0.45))
                    .lineLimit(1)
                Spacer(minLength: 0)
                if !style.buttonsJoinToolbar { send }
            }
            .padding(.leading, 8)
            .padding(.trailing, style == .slim || style == .pill ? 4 : 8)
            .frame(height: style.minEditorHeight * Self.scale)
            .background { if !unified { surface } }
        }
        .background { if unified { surface } }
    }

    private var surface: some View {
        ComposerSurface(
            style: style, theme: theme, background: theme.background, focused: true, scale: Self.scale)
    }

    private var controls: some View {
        HStack(spacing: 5) {
            bar(width: 34, opacity: 0.38)
            bar(width: 16)
            Spacer(minLength: 0)
            Circle().fill(foreground.opacity(0.22)).frame(width: 5, height: 5)
            Circle().fill(foreground.opacity(0.22)).frame(width: 5, height: 5)
        }
    }

    private var plus: some View {
        Image(systemName: "plus").font(.system(size: 8, weight: .medium)).foregroundStyle(foreground.opacity(0.5))
    }

    private var send: some View {
        Image(systemName: "arrow.up")
            .font(.system(size: 7, weight: .bold))
            .foregroundStyle(.pcodeOnAccent)
            .frame(width: 14, height: 14)
            .background(Circle().fill(Color(nsColor: theme.accent)))
    }

    private func bar(width: CGFloat, opacity: Double = 0.18) -> some View {
        Capsule().fill(foreground.opacity(opacity)).frame(width: width, height: 4)
    }
}
