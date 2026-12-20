import AppKit
import Foundation
import Testing
@testable import Ghostty

/// The closed-session tray picks the same toolbar tier the session wakes into.
struct PCodeClosedSessionComposerTrayTests {
    typealias Layout = PCodeComposerToolbarLayout

    private static let seed = PCodeSessionSeed(
        model: "antigravity:claude-opus-5-5", effort: "high", context: "21.1k/1m", sendMode: "interrupt")
    private static let worker = PCodeEffectiveWorker(spec: "google-cloud:gemini-3.1-pro-preview", source: .pairing(lead: "antigravity:claude-opus-5-5"))

    private static func content() -> Layout.Content {
        let display = PCodeNativeSessionPaneContent.modelPillDisplay(
            model: seed.model, team: nil, worker: worker)
        return PCodeClosedSessionComposerTray.toolbarContent(
            seed: seed, modelDisplay: display,
            effortLabel: PCodeSessionMetadataDisplay.normalizedEffort(seed.effort))
    }

    @Test func contentMirrorsTheSeedWithoutAgents() {
        let content = Self.content()
        #expect(content.model?.worker != nil)
        #expect(content.effort == "high")
        #expect(content.access == "Full access")
        #expect(content.sendMode == "interrupt")
        #expect(content.context == PCodeNativeSessionPaneContent.contextUsageText(Self.seed.context))
        #expect(content.contextHasRing == (PCodeSessionMetadataDisplay.contextFillRatio(Self.seed.context) != nil))
        #expect(content.badge == .none)
    }

    @Test func narrowTrayMovesControlsIntoOverflow() {
        let wide = Layout.make(width: PCodeNativeSessionPaneContent.maxCardWidth, content: Self.content())
        #expect(wide.tier == .wide)
        #expect(!wide.showsOverflow)

        let narrow = Layout.make(width: 240, content: Self.content(), scale: 1.2)
        #expect(narrow.tier >= .narrow)
        #expect(narrow.showsOverflow)
        #expect(!narrow.sendModeInline)
    }
}
