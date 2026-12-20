import AppKit
import Foundation
import Testing
@testable import Ghostty

/// The native composer toolbar's width tiers: Send/Stop and every control stay reachable
/// at narrow split widths, with large fonts and long paired model labels.
struct PCodeComposerToolbarLayoutTests {
    typealias Layout = PCodeComposerToolbarLayout

    /// The toolbar's width in a pane `paneWidth` wide, as the composer card sizes it.
    private static func toolbarWidth(paneWidth: CGFloat) -> CGFloat {
        min(paneWidth - 2 * PCodeNativeSessionPaneContent.horizontalPadding, PCodeNativeSessionPaneContent.maxCardWidth)
    }

    private static let single = PCodeNativeSessionPaneContent.modelPillDisplay(
        model: "claude:claude-opus-5-5", team: nil)!
    private static let paired = PCodeNativeSessionPaneContent.modelPillDisplay(
        model: "antigravity:claude-opus-5-5",
        team: PCodeModelTeamInfo(
            name: "review", lead: "antigravity:claude-opus-5-5", worker: "google-cloud:gemini-3.1-pro-preview"))!
    private static let workerPair = PCodeNativeSessionPaneContent.modelPillDisplay(
        model: "provider:long-lead-model", team: nil,
        worker: PCodeEffectiveWorker(spec: "provider:long-worker-model", source: .pairing(lead: "provider:long-lead-model")))!
    private static let longPaired = PCodeComposerModelPillDisplay(
        provider: nil, model: "antigravity-claude-opus-5-5-extended-thinking", isTeam: true,
        worker: "google-cloud-gemini-3.1-pro-preview-latest")

    private static func content(
        model: PCodeComposerModelPillDisplay?,
        badge: Layout.Badge = .none,
        sendMode: String = "steering",
        conductor: Bool = false
    ) -> Layout.Content {
        Layout.Content(
            model: model,
            effort: "default",
            activeAgentCount: conductor ? 0 : 2,
            badge: badge,
            context: "21.1k/1m",
            access: conductor ? nil : "Full access",
            showsClear: conductor,
            sendMode: sendMode)
    }

    private static let largeFont = Layout.controlScale(typographySize: PCodeTypography.maxSize)

    private static let paneWidths: [CGFloat] = [340, 400, 500, 600, 732, 900]

    /// Whatever tier it picks, the row it lays out fits, so nothing (above all Send/Stop)
    /// is pushed past the card's edge; even the long paired label at 340pt with a large font.
    @Test(arguments: [CGFloat(1), CGFloat(1.2)])
    func everyTierFitsItsToolbar(scale: CGFloat) {
        for model in [Self.single, Self.paired, Self.workerPair, Self.longPaired] {
            for badge in [Layout.Badge.none, .shell, .command, .unknown("Unknown command")] {
                for pane in Self.paneWidths {
                    let width = Self.toolbarWidth(paneWidth: pane)
                    let content = Self.content(model: model, badge: badge)
                    let layout = Layout.make(width: width, content: content, scale: scale)
                    let required = Layout.requiredWidth(content, layout: layout, scale: scale)
                    #expect(
                        required <= width - 2 * Layout.horizontalPadding,
                        "\(model.model) \(badge) at \(pane)pt, scale \(scale): \(layout.tier) needs \(required)")
                }
            }
        }
    }

    @Test func reservesTheActualWorkerAndAgentCount() {
        var content = Self.content(model: Self.workerPair)
        let wide = Layout.preset(.wide, badge: .none)
        let paired = Layout.requiredWidth(content, layout: wide, scale: 1)
        #expect(content.model?.isTeam == false && content.model?.worker != nil)
        content.activeAgentCount = 12
        #expect(Layout.requiredWidth(content, layout: wide, scale: 1) > paired)
        content.activeAgentCount = 0
        #expect(Layout.requiredWidth(content, layout: wide, scale: 1) < paired - 60)
        #expect(Layout.preset(.minimal, badge: .none).modelDisplay(Self.workerPair).worker == nil)
    }

    @Test func narrowSplitWidthsPickCompactTiers() {
        let tiers = [340, 400, 500].map { pane in
            Layout.make(width: Self.toolbarWidth(paneWidth: pane), content: Self.content(model: Self.single)).tier
        }
        // With two workers the status pill takes the last of the room at 340pt.
        #expect(tiers == [.minimal, .narrow, .compact])
        var idle = Self.content(model: Self.single)
        idle.activeAgentCount = 0
        #expect(Layout.make(width: Self.toolbarWidth(paneWidth: 340), content: idle).tier == .narrow)
        let wide = Layout.make(width: Self.toolbarWidth(paneWidth: 900), content: Self.content(model: Self.single))
        #expect(wide.tier == .wide)
        #expect(wide.showsProvider && wide.effort == .full && wide.access == .full)
        #expect(wide.contextInline && wide.sendModeInline && !wide.showsOverflow)
    }

    @Test func narrowerNeverShowsMore() {
        for model in [Self.single, Self.paired, Self.longPaired] {
            for scale in [CGFloat(1), Self.largeFont] {
                var previous = PCodeComposerToolbarTier.wide
                for pane in Self.paneWidths.reversed() {
                    let tier = Layout.make(
                        width: Self.toolbarWidth(paneWidth: pane), content: Self.content(model: model), scale: scale).tier
                    #expect(tier >= previous, "\(model.model) at \(pane)pt went back to \(tier)")
                    previous = tier
                }
            }
        }
    }

    @Test func largeFontGivesUpLabelsSooner() {
        let pairs = Self.paneWidths.map { pane in
            let width = Self.toolbarWidth(paneWidth: pane)
            return (Layout.make(width: width, content: Self.content(model: Self.single), scale: 1).tier,
                    Layout.make(width: width, content: Self.content(model: Self.single), scale: Self.largeFont).tier)
        }
        #expect(pairs.allSatisfy { regular, large in large >= regular })
        #expect(pairs.contains { regular, large in large > regular })
        #expect(Self.largeFont == 1.2)
        #expect(Layout.controlScale(typographySize: PCodeTypography.minSize) == 1)
        #expect(Layout.controlScale(typographySize: PCodeTypography.defaultSize) == 1)
    }

    /// Hidden controls move to the overflow menu, never away: send mode and context at
    /// `narrow`, effort and access too at `minimal`.
    @Test func hiddenControlsMoveIntoTheOverflowMenu() {
        let narrow = Layout.preset(.narrow, badge: .none)
        #expect(narrow.showsOverflow && !narrow.sendModeInline && !narrow.contextInline)
        #expect(narrow.effort == .icon && narrow.access == .icon)

        let minimal = Layout.make(
            width: Self.toolbarWidth(paneWidth: 340), content: Self.content(model: Self.longPaired), scale: Self.largeFont)
        #expect(minimal.tier == .minimal)
        #expect(minimal.effort == .menu && minimal.access == .menu && minimal.clear == .menu)
        #expect(minimal.showsOverflow)

        let value = PCodeNativeSessionPaneContent.overflowAccessibilityValue(
            layout: minimal, sendMode: "queue (once)", context: "21.1k/1m", effort: "high", access: "Sandbox")
        #expect(value == "Thinking effort high, Sandbox, Send mode queue (once), Context 21.1k/1m")
        #expect(PCodeNativeSessionPaneContent.overflowAccessibilityValue(
            layout: Layout.preset(.wide, badge: .none), sendMode: "steering", context: "1k/1m",
            effort: "default", access: "Full access").isEmpty)
    }

    @Test func pairedLabelsKeepBothHalvesUntilMinimal() {
        let compact = Layout.preset(.compact, badge: .none)
        #expect(compact.modelDisplay(Self.paired)
            == PCodeComposerModelPillDisplay(provider: "antigravity", model: "Opus 5.5", isTeam: true, worker: Self.paired.worker))
        #expect(Layout.preset(.narrow, badge: .none).modelDisplay(Self.paired).worker == Self.paired.worker)
        #expect(Layout.preset(.minimal, badge: .none).modelDisplay(Self.paired).worker == nil)
        // The same model comes from several providers, so the provider stays until minimal.
        #expect(compact.modelDisplay(Self.single).provider == "claude")
        #expect(Layout.preset(.narrow, badge: .none).modelDisplay(Self.single).provider == "claude")
        #expect(Layout.preset(.minimal, badge: .none).modelDisplay(Self.single).provider == nil)
        #expect(Layout.preset(.wide, badge: .none).modelDisplay(Self.single) == Self.single)

        // A long paired label truncates in compact rather than costing send mode and context.
        let atSix = Layout.make(width: Self.toolbarWidth(paneWidth: 600), content: Self.content(model: Self.longPaired))
        #expect(atSix.tier == .compact)
        #expect(atSix.sendModeInline && atSix.contextInline)
    }

    @Test func draftBadgesYieldBeforeSend() {
        let width = Self.toolbarWidth(paneWidth: 400)
        let command = Layout.make(width: width, content: Self.content(model: Self.single, badge: .command))
        #expect(!command.badgeInline)
        let unknown = Layout.make(width: width, content: Self.content(model: Self.single, badge: .unknown("Not available here")))
        let plain = Layout.make(width: width, content: Self.content(model: Self.single))
        #expect(unknown.tier >= plain.tier)
    }

    @Test func conductorToolbarFitsItsDockedCard() {
        for pane in [340, 400, 500] as [CGFloat] {
            let width = Self.toolbarWidth(paneWidth: pane)
            let content = Self.content(model: Self.single, conductor: true)
            let layout = Layout.make(width: width, content: content, scale: Self.largeFont)
            #expect(Layout.requiredWidth(content, layout: layout, scale: Self.largeFont) <= width - 2 * Layout.horizontalPadding)
        }
    }

    // MARK: Destination and focus

    @Test func onlyPeekNamesItsDestination() {
        #expect(!PCodeComposerDestination.session.showsTag)
        let peek = PCodeComposerDestination.peek(title: "  Add CSV export ")
        #expect(peek.showsTag)
        #expect(peek.detail == "Add CSV export")
        #expect(peek.accessibilityLabel == "Message composer for Add CSV export in Peek")
        #expect(PCodeComposerDestination.peek(title: "").detail == nil)

        // The Conductor header already names it and its scope.
        let conductor = PCodeComposerDestination.conductor
        #expect(!conductor.showsTag)
        #expect(conductor.detail == nil)
        #expect(conductor.accessibilityLabel == "Conductor composer")
    }

    @Test func conductorStripShowsMCPOnlyForABrokenConfig() {
        let servers = PCodeMCPState(servers: [PCodeMCPServerState(name: "docs")])
        let broken = PCodeMCPState(configError: "mcp.json: bad JSON")
        let show = PCodeMCPState.stripShowsIndicator
        #expect(show(servers, false, false))
        #expect(!show(servers, true, false))
        #expect(!show(servers, false, true))
        #expect(show(broken, false, true))
        #expect(!show(PCodeMCPState(), false, false))
    }

    @Test(arguments: [false, true])
    func focusedComposerStandsOut(isDark: Bool) {
        let focused = PCodeComposerFocusCue.make(focused: true, interactive: true, isDark: isDark, increasedContrast: false)
        let idle = PCodeComposerFocusCue.make(focused: false, interactive: true, isDark: isDark, increasedContrast: false)
        let snapshot = PCodeComposerFocusCue.make(focused: false, interactive: false, isDark: isDark, increasedContrast: false)
        // A hairline either way: the accent and its strength mark focus, not a heavier ring.
        #expect(focused.borderOpacity > 2 * idle.borderOpacity && idle.borderOpacity > snapshot.borderOpacity)
        #expect(focused.borderWidth == 1 && idle.borderWidth == 1)

        let contrast = PCodeComposerFocusCue.make(focused: false, interactive: true, isDark: isDark, increasedContrast: true)
        #expect(contrast.borderOpacity >= 0.5)
    }
}
