import AppKit

/// How much of the native composer's toolbar fits inline, widest first.
///
/// The toolbar is one row of pills that each keep their natural width, so a row wider
/// than the card used to overflow both edges and push Send/Stop out of sight (a narrow
/// split, a populated draft's badge, a long `lead → worker` model label). Each
/// tier trades detail for room, and Send/Stop never leaves the row:
///
/// - `wide`: everything with its label (`claude Opus 5.5`, `default`, `Full access`).
/// - `compact`: a long model label truncates; effort, access and Clear go icon-only.
/// - `narrow`: the model label may truncate (a paired label's worker first); send mode
///   and context move into the overflow menu.
/// - `minimal`: the model drops its provider and a paired label shows only its lead;
///   effort and access move into the overflow menu too (their cards anchor on it), and
///   draft badges hide (the card's border still shows the draft mode).
///
/// The provider stays until `minimal` because the same model is often offered by
/// several providers (`claude` and `anthropic` bill differently).
///
/// The send mode shows inline only when it isn't the default `steering`, which the
/// placeholder and Send button already convey while a turn runs.
enum ComposerToolbarTier: Int, Comparable, CaseIterable {
    case wide
    case compact
    case narrow
    case minimal

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// Which toolbar controls show inline, and how, for the width the composer card has.
/// Pure so the tiers can be tested at fixed widths without laying out SwiftUI.
struct ComposerToolbarLayout: Equatable {
    static let labelSize = Typography.secondarySize
    /// How a secondary control appears.
    enum Presentation: Equatable {
        /// Icon and label.
        case full
        /// Icon only; the label moves to its tooltip and accessibility label.
        case icon
        /// An item in the overflow menu.
        case menu
    }

    /// The draft badge between the session controls and the trailing group.
    enum Badge: Equatable {
        case none
        case shell
        /// An unknown or unavailable command, with the label it shows.
        case unknown(String)
    }

    /// What the toolbar would show with unlimited room.
    struct Content: Equatable {
        var model: ComposerModelPillDisplay?
        /// Unshortened model id for hybrid logo lookup (falls back to `model?.model`).
        var logoModel: String?
        var isFallback = false
        var showsModelChevron = true
        var effort: String?
        /// The Agents pill stays inline while workers run; it is absent when idle.
        var activeAgentCount = 0
        var badge: Badge = .none
        var context = ""
        /// `Full access` / `Sandbox`; nil in Conductor.
        var access: String?
        /// Conductor's Clear button.
        var showsClear = false
        var sendMode = "steering"
        /// The dictation microphone beside Send.
        var showsMic = false

        /// The default send mode needs no pill (`showsSendModePill`).
        var showsSendMode: Bool { ComposerToolbarLayout.showsSendModePill(sendMode) }
    }

    /// `label` is the mode as the pill would read (`queue (once)`): only a non-default
    /// mode earns room in the row.
    static func showsSendModePill(_ label: String) -> Bool {
        label != ComposerSession.sendModes[0]
    }

    let tier: ComposerToolbarTier
    let showsProvider: Bool
    let showsWorker: Bool
    let effort: Presentation
    let access: Presentation
    let clear: Presentation
    let contextInline: Bool
    let sendModeInline: Bool
    let badgeInline: Bool

    /// The provider's logo goes before its name does: decoration mustn't cost a narrow
    /// row its effort and access controls.
    var showsLogo: Bool { showsProvider && tier < .narrow }

    /// True when anything lives in the overflow menu.
    var showsOverflow: Bool {
        effort == .menu || access == .menu || clear == .menu || !contextInline || !sendModeInline
    }

    // MARK: Metrics

    /// Horizontal padding inside the toolbar row (each side).
    static let horizontalPadding: CGFloat = 12
    static let spacing: CGFloat = 6
    static let spacerMinLength: CGFloat = 8
    /// Send/Stop and the overflow button, before scaling.
    static let buttonSide: CGFloat = 24
    /// The narrowest the model pill's name gets before the row gives up something else.
    static let modelNameMinWidth: CGFloat = 46
    /// The narrowest a paired label's worker gets (it truncates before the lead).
    static let workerMinWidth: CGFloat = 26
    /// In `compact` a long model label truncates to this rather than costing the row
    /// its send mode and context (`claude-opus-5-5 → gemini…`).
    static let compactModelCap: CGFloat = 150

    /// Composer controls follow the reading font up, never down, to a fifth larger, so
    /// a large font setting reads in the toolbar without crowding it at the default.
    static func controlScale(typographySize: Double) -> CGFloat {
        let ratio = CGFloat(typographySize / Typography.defaultSize)
        return min(1.2, max(1, ratio))
    }

    static func textWidth(
        _ text: String, size: CGFloat, weight: NSFont.Weight = .medium, monospacedDigits: Bool = false
    ) -> CGFloat {
        guard !text.isEmpty else { return 0 }
        let font = monospacedDigits
            ? NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
            : NSFont.systemFont(ofSize: size, weight: weight)
        return ceil((text as NSString).size(withAttributes: [.font: font]).width)
    }

    /// The model pill as `ComposerModelPillLabel` draws it (not scaled: its fonts
    /// are its own). `truncated` is its narrowest useful width.
    static func modelWidth(
        _ display: ComposerModelPillDisplay, showsProvider: Bool, showsWorker: Bool,
        isFallback: Bool, showsChevron: Bool, showsLogo: Bool = true, truncated: Bool = false,
        logoModel: String? = nil
    ) -> CGFloat {
        var parts: [CGFloat] = []
        if isFallback { parts.append(9) }
        if display.isTeam {
            parts.append(12)
        }
        if display.isAuto { parts.append(textWidth(ComposerModelPillDisplay.autoPrefix, size: labelSize)) }
        if showsProvider, let provider = display.provider {
            if showsLogo, ProviderLogo(provider: provider, model: logoModel ?? display.model) != nil {
                parts.append(ComposerModelPillLabel.logoSize)
            }
            parts.append(textWidth(ComposerCompaction.providerLabel(provider), size: labelSize))
            parts.append(1)
        }
        let name = textWidth(display.model, size: labelSize)
        parts.append(truncated ? min(name, modelNameMinWidth) : name)
        if showsWorker, let worker = display.worker {
            let workerWidth = textWidth(worker, size: labelSize, weight: .regular)
            parts.append(textWidth("→", size: 10, weight: .regular))
            parts.append(truncated ? min(workerWidth, workerMinWidth) : workerWidth)
        }
        if showsChevron { parts.append(8) }
        let gaps = CGFloat(max(0, parts.count - 1)) * 3.5
        return 16 + parts.reduce(0, +) + gaps
    }

    /// An icon-and-label pill: `padding` each side, a ~11pt glyph, 3.5pt gap, label.
    static func pillWidth(label: String?, padding: CGFloat, scale: CGFloat, weight: NSFont.Weight = .medium) -> CGFloat {
        let glyph: CGFloat = 11
        guard let label, !label.isEmpty else { return (2 * padding + glyph) * scale }
        return (2 * padding + glyph + 3.5) * scale + textWidth(label, size: labelSize * scale, weight: weight)
    }

    /// Width the row needs with `layout`'s presentations; nil-safe for absent controls.
    static func requiredWidth(_ content: Content, layout: Self, scale: CGFloat) -> CGFloat {
        var items: [CGFloat] = []
        if let model = content.model {
            let full = modelWidth(
                model, showsProvider: layout.showsProvider, showsWorker: layout.showsWorker,
                isFallback: content.isFallback, showsChevron: content.showsModelChevron,
                showsLogo: layout.showsLogo, truncated: layout.tier >= .narrow,
                logoModel: content.logoModel)
            items.append((layout.tier == .compact ? min(full, compactModelCap) : full)
                + ComposerModelPillLabel.effortWidth(layout.effortLabel(content.effort)))
        }
        if let agents = SessionAgentsPillDisplay.make(activeCount: content.activeAgentCount) {
            // The wider of the two unscaled status glyphs, gap and horizontal insets.
            items.append(14 + 3.5 + 2 * 7 + textWidth(agents.label, size: labelSize, monospacedDigits: true))
        }
        if layout.badgeInline {
            switch content.badge {
            case .none: break
            case .shell: items.append(pillWidth(label: "Shell", padding: 7, scale: scale, weight: .semibold))
            case .unknown(let label): items.append(pillWidth(label: label, padding: 7, scale: scale, weight: .semibold))
            }
        }
        // The spacer between the leading and trailing groups.
        items.append(spacerMinLength)
        if !content.context.isEmpty, layout.contextInline {
            items.append(2 * ContextUsageIndicator.inset * scale + textWidth(content.context, size: labelSize * scale, monospacedDigits: true))
        }
        if let access = content.access, layout.access != .menu {
            items.append(pillWidth(label: layout.access == .full ? access : nil, padding: 8, scale: scale))
        }
        if content.showsClear, layout.clear != .menu {
            items.append(pillWidth(label: layout.clear == .full ? "Clear" : nil, padding: 8, scale: scale))
        }
        if layout.sendModeInline, content.showsSendMode {
            items.append(14 * scale + textWidth(content.sendMode, size: labelSize * scale))
        }
        if layout.showsOverflow { items.append(buttonSide * scale) }
        if content.showsMic { items.append(buttonSide * scale) }
        items.append(buttonSide * scale)  // Send/Stop
        return items.reduce(0, +) + CGFloat(items.count - 1) * spacing
    }

    static func preset(_ tier: ComposerToolbarTier) -> Self {
        switch tier {
        case .wide:
            return Self(tier: tier, showsProvider: true, showsWorker: true, effort: .full, access: .full,
                        clear: .full, contextInline: true, sendModeInline: true, badgeInline: true)
        case .compact:
            return Self(tier: tier, showsProvider: true, showsWorker: true, effort: .icon, access: .icon,
                        clear: .icon, contextInline: true, sendModeInline: true, badgeInline: true)
        case .narrow:
            return Self(tier: tier, showsProvider: true, showsWorker: true, effort: .icon, access: .icon,
                        clear: .icon, contextInline: false, sendModeInline: false, badgeInline: true)
        case .minimal:
            return Self(tier: tier, showsProvider: false, showsWorker: false, effort: .menu, access: .menu,
                        clear: .menu, contextInline: false, sendModeInline: false, badgeInline: false)
        }
    }

    /// How the model pill says `effort` in this tier; nil when it is in the overflow menu.
    /// A `narrow` row leaves out the default, which isn't worth a control's place.
    func effortLabel(_ effort: String?) -> String? {
        if tier == .narrow, effort?.lowercased() == "default" { return nil }
        switch self.effort {
        case .full: return effort.map(ComposerCompaction.effortName)
        case .icon: return effort.map(ComposerCompaction.effortBadge)
        case .menu: return nil
        }
    }

    /// The widest tier whose row fits `width` (the toolbar's full width, padding included).
    static func make(width: CGFloat, content: Content, scale: CGFloat = 1) -> Self {
        let available = width - 2 * horizontalPadding
        for tier in ComposerToolbarTier.allCases where tier != .minimal {
            let layout = preset(tier)
            if requiredWidth(content, layout: layout, scale: scale) <= available { return layout }
        }
        return preset(.minimal)
    }

    /// `display` as this tier shows it. The tooltip and accessibility label keep the full name.
    func modelDisplay(_ display: ComposerModelPillDisplay) -> ComposerModelPillDisplay {
        guard !showsProvider || !showsWorker else { return display }
        return ComposerModelPillDisplay(
            provider: showsProvider ? display.provider : nil,
            model: display.model,
            isTeam: display.isTeam,
            worker: showsWorker ? display.worker : nil,
            isAuto: display.isAuto)
    }
}
