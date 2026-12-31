import AppKit
import SwiftUI

/// Where a composer's parts go: the chosen style applied to one composer's room.
/// Every composer in the app (session, Conductor, Peek, `/btw`, sub-agent, browser
/// assistant, task prompt) is built from `ComposerFrame` and
/// `ComposerEditorRow`, so a style change reaches all of them.
struct ComposerPlacement: Equatable {
    let style: ComposerStyle
    /// Size of the controls, which follow a large reading font up a little.
    let scale: CGFloat
    /// The controls and the text are drawn on one surface; otherwise only the text has one.
    let unified: Bool
    /// The attachment and send buttons sit in the row under the text, not beside it.
    let buttonsInToolbar: Bool
    /// The controls go under the text; false with no text to go under.
    let toolbarBelow: Bool

    /// - Parameters:
    ///   - buttonsFit: the row under the text has room for the buttons too.
    ///   - controlsJoinEditor: false where Classic's row floats above the card.
    init(
        style: ComposerStyle, scale: CGFloat, buttonsFit: Bool,
        controlsJoinEditor: Bool = true, hasEditor: Bool = true
    ) {
        self.style = style
        self.scale = scale
        unified = hasEditor && style.isUnified(controlsAboveEditor: controlsJoinEditor)
        buttonsInToolbar = style.buttonsJoinToolbar && buttonsFit
        toolbarBelow = hasEditor && style.toolbarBelow
    }
}

/// A composer's controls row and editor, arranged and drawn in the chosen style.
struct ComposerFrame<Controls: View, Leading: View, Trailing: View, Editor: View>: View {
    let placement: ComposerPlacement
    let surface: ComposerSurface
    var showsControls = true
    /// False where the editor brings its own send button (a sub-agent's).
    var showsButtons = true
    var showsEditor = true
    /// Set while the user dictates into this composer: its bar takes over the controls row.
    var dictation: Dictation?
    var dictationAccent: NSColor = .pcodeAccent
    /// Stops the running turn. The bar offers it while it covers the row's own Stop.
    var onStop: (() -> Void)?
    /// For a snapshot, whose controls do nothing.
    var hidesControlsFromAccessibility = false
    var fillsHeight = false
    /// The sub-agents at work, over everything else.
    var agents: AgentsPanelView?
    @ViewBuilder let controls: Controls
    /// The buttons, for the styles that keep them in the controls row. The editor row
    /// (`ComposerEditorRow`) shows the same ones for the others.
    @ViewBuilder let leading: Leading
    @ViewBuilder let trailing: Trailing
    @ViewBuilder let editor: Editor

    /// Loose controls under the text keep their row while empty: it comes and goes as the
    /// user types a shell or unknown command, and would push the text up under the caret.
    private var reservesRow: Bool { placement.toolbarBelow && !placement.unified }

    var body: some View {
        let style = placement.style
        let unified = placement.unified
        let toolbarBelow = placement.toolbarBelow
        let toolbarButtons = toolbarBelow && placement.buttonsInToolbar && showsButtons
        // Dictation gets a row even where there is none, so its bar covers nothing.
        let showsRow = showsControls || toolbarButtons || reservesRow || dictation != nil
        VStack(spacing: 0) {
            agents
            ComposerStack(
                toolbarBelow: toolbarBelow, spacing: unified ? 0 : style.detachedSpacing, fillsHeight: fillsHeight
            ) {
                if showsRow {
                    HStack(spacing: 4) {
                        if toolbarButtons { leading }
                        if showsControls { controls } else { Spacer(minLength: 0) }
                        if toolbarButtons { trailing.fixedSize() }
                    }
                    // Hidden in place, so nothing shifts when dictation starts or ends.
                    .modifier(HiddenInPlace(hidden: dictation != nil))
                    // As tall as the buttons even when a snapshot leaves them out.
                    .frame(minHeight: toolbarButtons
                        ? ComposerToolbarLayout.buttonSide * placement.scale : ComposerStatus.stripHeight)
                    .overlay {
                        if let dictation {
                            DictationBar(
                                dictation: dictation, accent: dictationAccent, scale: placement.scale, onStop: onStop)
                        }
                    }
                    .padding(style.controlsPadding(unified: unified, below: toolbarBelow))
                    .padding(.leading, toolbarBelow ? style.buttonInsets.leading : 0)
                    .padding(.trailing, toolbarBelow ? style.buttonInsets.trailing : 0)
                    .overlay(alignment: .bottom) {
                        if unified, !toolbarBelow {
                            Rectangle().fill(Color(nsColor: surface.theme.foreground).opacity(0.09))
                                .frame(height: 1).padding(.horizontal, 14).allowsHitTesting(false)
                        }
                    }
                    .accessibilityHidden(hidesControlsFromAccessibility)
                    .zIndex(1)
                    .layoutValue(key: ComposerToolbarKey.self, value: true)
                }
                if showsEditor {
                    editor
                        .background { if !unified { surface.allowsHitTesting(false) } }
                        .zIndex(2)
                }
            }
        }
        .background { if unified { surface.allowsHitTesting(false) } }
    }
}

/// The text, with the attachment and send buttons beside it unless the controls row has
/// them. The text stays in view while dictating, so the words can be seen landing in it.
struct ComposerEditorRow<Leading: View, Trailing: View, Editor: View>: View {
    /// How tall the text is: its own height, a measured one, or all there is.
    enum Height: Equatable {
        case natural
        case measured(CGFloat)
        case fill
    }

    let placement: ComposerPlacement
    let height: Height
    /// The user is dictating into this composer.
    var dictating = false
    /// A click beside the text.
    var onTap: () -> Void = {}
    @ViewBuilder let leading: Leading
    @ViewBuilder let trailing: Trailing
    @ViewBuilder let editor: Editor
    @ObservedObject private var typography = Typography.shared

    init(
        placement: ComposerPlacement, height: Height, dictating: Bool = false,
        onTap: @escaping () -> Void = {},
        @ViewBuilder leading: () -> Leading, @ViewBuilder trailing: () -> Trailing,
        @ViewBuilder editor: () -> Editor
    ) {
        self.placement = placement
        self.height = height
        self.dictating = dictating
        self.onTap = onTap
        self.leading = leading()
        self.trailing = trailing()
        self.editor = editor()
    }

    private var measuredHeight: CGFloat? {
        guard case .measured(let height) = height else { return nil }
        return max(placement.style.minEditorHeight, height)
    }

    var body: some View {
        let style = placement.style
        let showsButtons = !placement.buttonsInToolbar
        let hidden = HiddenInPlace(hidden: dictating)
        // Buttons stay on the last line as the text grows; Classic centers them.
        let centered = style == .classic && height != .fill
        let buttonHeight = centered ? nil : style.oneLineHeight(font: typography.snapshot.proseNSFont())
        HStack(alignment: centered ? .center : .bottom, spacing: 0) {
            if showsButtons {
                leading.padding(.leading, style.buttonInsets.leading).frame(height: buttonHeight).modifier(hidden)
            }
            editor
                .frame(maxWidth: .infinity)
                .frame(minHeight: style.minEditorHeight, maxHeight: height == .fill ? .infinity : nil)
                .frame(height: measuredHeight)
                .allowsHitTesting(!dictating)
            if showsButtons {
                trailing.fixedSize().padding(.trailing, style.buttonInsets.trailing).frame(height: buttonHeight)
                    .modifier(hidden)
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: style.cornerRadius, style: style.cornerStyle))
        .onTapGesture(perform: onTap)
    }
}

/// The editor's text where there is no text view: a snapshot, or a session not yet open.
struct ComposerStaticText: View {
    var text = ""
    let placeholder: String
    let style: ComposerStyle
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    @ObservedObject private var typography = Typography.shared

    var body: some View {
        content
            .font(Font(typography.snapshot.proseNSFont()))
            .foregroundStyle(surfaceColors.foreground.opacity(text.isEmpty ? 0.38 : 1))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(.horizontal, ComposerEditorView.horizontalInset + 5)
            .padding(.vertical, style.verticalInset)
    }

    /// The placeholder drops its hints as the text view's does, so opening the session
    /// doesn't change it.
    @ViewBuilder private var content: some View {
        if text.isEmpty {
            ViewThatFits(in: .horizontal) {
                ForEach(ComposerTextView.placeholderForms(placeholder), id: \.self) {
                    Text(styled($0)).lineLimit(1)
                }
            }
        } else {
            Text(text)
        }
    }

    /// `ComposerTextView.styledPlaceholder` for SwiftUI, which ignores AppKit's font attribute.
    private func styled(_ form: String) -> AttributedString {
        var styled = AttributedString(form)
        let font = Font(ComposerTextView.shortcutFont(in: typography.snapshot.proseNSFont()))
        for range in ComposerTextView.shortcutRanges(in: form) {
            if let range = Range(range, in: styled) { styled[range].font = font }
        }
        return styled
    }
}

/// The round send (or stop) button's face: filled when it would do something.
struct ComposerSendGlyph: View {
    var symbol = "arrow.up"
    var symbolSize: CGFloat = 11.5
    let filled: Bool
    var accent: NSColor = .pcodeAccent
    var scale: CGFloat = 1

    var body: some View {
        let side = ComposerToolbarLayout.buttonSide * scale
        Image(systemName: symbol)
            .font(.system(size: symbolSize * scale, weight: .bold))
            .foregroundStyle(filled ? Color.pcodeOnAccent : Color.primary.opacity(0.36))
            .frame(width: side, height: side)
            .background(Circle().fill(filled ? Color(nsColor: accent) : Color.primary.opacity(0.08)))
            .contentShape(Circle())
    }
}

/// Marks the controls row for `ComposerStack`.
struct ComposerToolbarKey: LayoutValueKey {
    static let defaultValue = false
}

/// Stacks the controls row and the editor, with the row first or last. One layout for both,
/// so changing style keeps the editor and any open popover mounted.
struct ComposerStack: Layout {
    let toolbarBelow: Bool
    let spacing: CGFloat
    /// The editor takes the height left over, for a composer that fills its container.
    var fillsHeight = false

    /// Room over a toolbar with no editor above it (a finished worker's composer).
    static let loneToolbarInset: CGFloat = 8

    private func topInset(_ subviews: Subviews) -> CGFloat {
        toolbarBelow && !subviews.isEmpty && subviews.allSatisfy { $0[ComposerToolbarKey.self] }
            ? Self.loneToolbarInset : 0
    }

    private func gaps(_ subviews: Subviews) -> CGFloat {
        topInset(subviews) + spacing * CGFloat(max(0, subviews.count - 1))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.init(width: proposal.width, height: nil)) }
        let natural = gaps(subviews) + sizes.map(\.height).reduce(0, +)
        return CGSize(
            width: proposal.width ?? sizes.map(\.width).max() ?? 0,
            height: fillsHeight ? max(natural, proposal.height ?? 0) : natural)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY + topInset(subviews)
        let ordered = toolbarBelow
            ? subviews.filter { !$0[ComposerToolbarKey.self] } + subviews.filter { $0[ComposerToolbarKey.self] }
            : Array(subviews)
        let toolbarHeight = subviews.filter { $0[ComposerToolbarKey.self] }
            .map { $0.sizeThatFits(.init(width: bounds.width, height: nil)).height }.reduce(0, +)
        for view in ordered {
            var size = view.sizeThatFits(.init(width: bounds.width, height: nil))
            if fillsHeight, !view[ComposerToolbarKey.self] {
                size.height = max(0, bounds.height - gaps(subviews) - toolbarHeight)
            }
            view.place(
                at: CGPoint(x: bounds.midX, y: y), anchor: .top,
                proposal: .init(width: bounds.width, height: size.height))
            y += size.height + spacing
        }
    }
}

/// Hides a view without giving up its place.
struct HiddenInPlace: ViewModifier {
    let hidden: Bool

    func body(content: Content) -> some View {
        content
            .opacity(hidden ? 0 : 1)
            .allowsHitTesting(!hidden)
            .accessibilityHidden(hidden)
    }
}
