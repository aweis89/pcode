import AppKit
import Foundation
import Testing
@testable import Pcode

/// The closed-session tray picks the same toolbar tier the session wakes into.
struct ClosedSessionComposerTrayTests {
    typealias Layout = ComposerToolbarLayout

    private static let seed = SessionSeed(
        model: "antigravity:claude-opus-5-5", effort: "high", context: "21.1k/1m", sendMode: "interrupt")
    private static let worker = EffectiveWorker(spec: "google-cloud:gemini-3.1-pro-preview", source: .session)

    private static func content() -> Layout.Content {
        let display = NativeSessionPaneContent.modelPillDisplay(
            model: seed.model, team: nil, worker: worker)
        return ClosedSessionComposerTray.toolbarContent(
            seed: seed, modelDisplay: display,
            effortLabel: SessionMetadataDisplay.normalizedEffort(seed.effort))
    }

    @Test func contentMirrorsTheSeedWithoutAgents() {
        let content = Self.content()
        #expect(content.model?.worker != nil)
        #expect(content.effort == "high")
        #expect(content.access == "Full access")
        #expect(content.sendMode == "interrupt")
        #expect(content.context == NativeSessionPaneContent.contextLabel(Self.seed.context))
        #expect(content.badge == .none)
    }

    @Test func narrowTrayMovesControlsIntoOverflow() {
        let wide = Layout.make(width: NativeSessionPaneContent.minFullCardWidth, content: Self.content())
        #expect(wide.tier == .wide)
        #expect(!wide.showsOverflow)

        let narrow = Layout.make(width: 240, content: Self.content(), scale: 1.2)
        #expect(narrow.tier >= .narrow)
        #expect(narrow.showsOverflow)
        #expect(!narrow.sendModeInline)
    }
}
