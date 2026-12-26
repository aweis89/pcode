import Foundation
import Testing
@testable import Pcode

struct ComposerCompactionTests {
    typealias Compaction = ComposerCompaction

    @Test func placementFallsBackWhenThereIsNoDedicatedTitleBar() {
        #expect(ModelPlacement.aboveEditor.showsAboveEditor(hasTitleControls: true))
        #expect(ModelPlacement.aboveEditor.showsAboveEditor(hasTitleControls: false))
        #expect(ModelPlacement.titleBar.showsAboveEditor(hasTitleControls: false))
        #expect(!ModelPlacement.titleBar.showsAboveEditor(hasTitleControls: true))
        // Side is in exactly one place, and it follows the model.
        #expect(!ModelPlacement.aboveEditor.showsSideInTitleBar(hasTitleControls: true))
        #expect(ModelPlacement.titleBar.showsSideInTitleBar(hasTitleControls: true))
        #expect(!ModelPlacement.titleBar.showsSideInTitleBar(hasTitleControls: false))
    }

    @Test func compactLabelsKeepProvidersAndProfilesDistinct() {
        #expect(Compaction.providerLabel("openai-codex@work") == "Codex@work")
        #expect(Compaction.providerLabel("claude") == "Claude")
        #expect(Compaction.providerLabel("grok") == "Grok")
        #expect(Compaction.providerLabel("anthropic") == "Anthropic")
        #expect(Compaction.providerLabel("custom-provider") == "custom-provider")
        let levels = ["default", "low", "medium", "high", "xhigh", "persistent", "other"]
        #expect(levels.map(Compaction.effortName) == ["Default", "Low", "Medium", "High", "Extra high", "Persistent", "other"])
        #expect(levels.map(Compaction.effortBadge) == ["Default", "L", "M", "H", "XH", "∞", "other"])
    }

    @Test func defaultSendModeHasNoToolbarPill() {
        #expect(!ComposerToolbarLayout.showsSendModePill("steering"))
        #expect(ComposerToolbarLayout.showsSendModePill("steering (once)"))
        #expect(ComposerToolbarLayout.showsSendModePill("queue"))
        #expect(ComposerToolbarLayout.showsSendModePill("interrupt"))
    }
}
