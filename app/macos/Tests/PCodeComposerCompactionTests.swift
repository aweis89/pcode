import Foundation
import Testing
@testable import Ghostty

/// The composer folds to one line while a reply streams, and only the reader opens it.
struct PCodeComposerCompactionTests {
    typealias Compaction = PCodeComposerCompaction

    @Test func foldsOnlyWithNothingTypedAndNoToolbarCardOpen() {
        #expect(Compaction.isCompact(enabled: true, collapsed: true, interactive: true, hasDraft: false, toolbarCardOpen: false))
        // A draft, an open effort or access card, a snapshot, or the setting off: full card.
        #expect(!Compaction.isCompact(enabled: true, collapsed: true, interactive: true, hasDraft: true, toolbarCardOpen: false))
        #expect(!Compaction.isCompact(enabled: true, collapsed: true, interactive: true, hasDraft: false, toolbarCardOpen: true))
        #expect(!Compaction.isCompact(enabled: true, collapsed: true, interactive: false, hasDraft: false, toolbarCardOpen: false))
        #expect(!Compaction.isCompact(enabled: false, collapsed: true, interactive: true, hasDraft: false, toolbarCardOpen: false))
        #expect(!Compaction.isCompact(enabled: true, collapsed: false, interactive: true, hasDraft: false, toolbarCardOpen: false))
    }

    @Test func foldsWhenATurnStartsOrASteerIsSent() {
        #expect(Compaction.collapsesOnBusy(enabled: true, hasDraft: false))
        #expect(!Compaction.collapsesOnBusy(enabled: true, hasDraft: true))
        #expect(!Compaction.collapsesOnBusy(enabled: false, hasDraft: false))
        #expect(Compaction.collapsesOnSend(enabled: true, busy: true))
        #expect(!Compaction.collapsesOnSend(enabled: false, busy: true))
        // A command sent between turns leaves the card open.
        #expect(!Compaction.collapsesOnSend(enabled: true, busy: false))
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
