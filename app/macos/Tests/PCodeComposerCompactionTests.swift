import Foundation
import Testing
@testable import Ghostty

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
        #expect(Compaction.providerLabel("anthropic") == "Anthropic")
        #expect(Compaction.providerLabel("custom-provider") == "custom-provider")
        let levels = ["default", "low", "medium", "high", "xhigh", "persistent", "other"]
        #expect(levels.map(Compaction.effortName) == ["Auto", "Low", "Medium", "High", "Extra high", "Persistent", "other"])
        #expect(levels.map(Compaction.effortBadge) == ["Auto", "L", "M", "H", "XH", "∞", "other"])
    }

    @Test func placeholderSaysWhatEnterDoesWhileBusy() {
        #expect(Compaction.placeholder(busy: false, sendMode: "steering") == PCodeComposerEditorView.placeholder)
        #expect(Compaction.placeholder(busy: true, sendMode: "steering") == "Steer the reply…")
        #expect(Compaction.placeholder(busy: true, sendMode: "queue").hasPrefix("Queue"))
        #expect(Compaction.placeholder(busy: true, sendMode: "interrupt").hasPrefix("Interrupt"))
        #expect(Compaction.sendHelp(busy: false, sendMode: "queue") == "Send (Enter)")
        #expect(Compaction.sendHelp(busy: true, sendMode: "steering").hasPrefix("Steer"))
    }

    @Test func defaultSendModeHasNoToolbarPill() {
        #expect(!PCodeComposerToolbarLayout.showsSendModePill("steering"))
        #expect(PCodeComposerToolbarLayout.showsSendModePill("steering (once)"))
        #expect(PCodeComposerToolbarLayout.showsSendModePill("queue"))
        #expect(PCodeComposerToolbarLayout.showsSendModePill("interrupt"))
    }
}
