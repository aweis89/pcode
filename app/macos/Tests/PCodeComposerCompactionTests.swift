import Foundation
import Testing
@testable import Pcode

struct PCodeComposerCompactionTests {
    typealias Compaction = PCodeComposerCompaction

    @Test func placementFallsBackWhenThereIsNoDedicatedTitleBar() {
        #expect(PCodeModelPlacement.aboveEditor.showsAboveEditor(hasTitleControls: true))
        #expect(PCodeModelPlacement.aboveEditor.showsAboveEditor(hasTitleControls: false))
        #expect(PCodeModelPlacement.titleBar.showsAboveEditor(hasTitleControls: false))
        #expect(!PCodeModelPlacement.titleBar.showsAboveEditor(hasTitleControls: true))
    }

    @Test func compactLabelsKeepProvidersAndProfilesDistinct() {
        #expect(Compaction.providerLabel("openai-codex@work") == "Codex@work")
        #expect(Compaction.providerLabel("claude") == "Claude")
        #expect(Compaction.providerLabel("grok") == "Grok")
        #expect(Compaction.providerLabel("anthropic") == "Anthropic")
        #expect(Compaction.providerLabel("custom-provider") == "custom-provider")
        let levels = ["default", "low", "medium", "high", "xhigh", "persistent", "other"]
        #expect(levels.map(Compaction.effortName) == ["Auto", "Low", "Medium", "High", "Extra high", "Persistent", "other"])
        #expect(levels.map(Compaction.effortBadge) == ["Auto", "L", "M", "H", "XH", "∞", "other"])
    }

    @Test func defaultSendModeHasNoToolbarPill() {
        #expect(!PCodeComposerToolbarLayout.showsSendModePill("steering"))
        #expect(PCodeComposerToolbarLayout.showsSendModePill("steering (once)"))
        #expect(PCodeComposerToolbarLayout.showsSendModePill("queue"))
        #expect(PCodeComposerToolbarLayout.showsSendModePill("interrupt"))
    }
}
