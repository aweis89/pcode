import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Pcode

/// The dictation hold key's press logic and the dictation panel's target rows.
struct DictationHoldKeyTests {
    private static let rightOptionDown: UInt = NSEvent.ModifierFlags.option.rawValue | 0x40
    private static let released: UInt = 0x100

    // MARK: Hold key

    @Test func localClicksSpoilHoldWithoutReadingMouseKeyCode() throws {
        for type in [NSEvent.EventType.leftMouseDown, .rightMouseDown, .otherMouseDown] {
            var tracker = HoldKeyTracker(key: .option)
            let click = try #require(NSEvent.mouseEvent(
                with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            #expect(tracker.localInput(click, at: 0) == .none)
            _ = tracker.flagsChanged(keyCode: 61, rawFlags: Self.rightOptionDown, at: 1)
            #expect(tracker.localInput(click, at: 1.1) == .none)
            #expect(tracker.tick(at: 2) == .none)
        }
    }

    @Test func holdingAloneEngagesAndReleaseFinishes() {
        var tracker = HoldKeyTracker(key: .option)
        #expect(tracker.flagsChanged(keyCode: 61, rawFlags: Self.rightOptionDown, at: 0) == .arm)
        #expect(tracker.tick(at: 0.1) == .none)
        #expect(tracker.tick(at: 0.25) == .engage)
        // Typing while talking, after the chord grace, doesn't stop it.
        #expect(tracker.otherInput(at: 1) == .none)
        #expect(tracker.flagsChanged(keyCode: 61, rawFlags: Self.released, at: 2) == .release)
        #expect(tracker.pressedAt == nil)
    }

    @Test func quickTapDoesNothing() {
        var tracker = HoldKeyTracker(key: .option)
        #expect(tracker.flagsChanged(keyCode: 61, rawFlags: Self.rightOptionDown, at: 0) == .arm)
        #expect(tracker.flagsChanged(keyCode: 61, rawFlags: Self.released, at: 0.1) == .none)
        // A late timer for the old press finds nothing to engage.
        #expect(tracker.tick(at: 0.3) == .none)
    }

    @Test func chordsNeverEngage() {
        // ⌥E: a key typed while held.
        var typed = HoldKeyTracker(key: .option)
        _ = typed.flagsChanged(keyCode: 61, rawFlags: Self.rightOptionDown, at: 0)
        _ = typed.otherInput(at: 0.1)
        #expect(typed.tick(at: 1) == .none)
        #expect(typed.flagsChanged(keyCode: 61, rawFlags: Self.released, at: 1.1) == .none)

        // ⇧ already down when Right ⌥ goes down.
        var shifted = HoldKeyTracker(key: .option)
        let withShift = Self.rightOptionDown | NSEvent.ModifierFlags.shift.rawValue
        #expect(shifted.flagsChanged(keyCode: 61, rawFlags: withShift, at: 0) == .none)
        #expect(shifted.tick(at: 1) == .none)

        // Another modifier added while held.
        var added = HoldKeyTracker(key: .option)
        _ = added.flagsChanged(keyCode: 61, rawFlags: Self.rightOptionDown, at: 0)
        _ = added.flagsChanged(keyCode: 55, rawFlags: Self.rightOptionDown | 0x08, at: 0.1)
        #expect(added.tick(at: 1) == .none)
    }

    @Test func slowChordCancels() {
        // Right ⌘ held past the threshold, then C: a slow ⌘C, not dictation.
        var tracker = HoldKeyTracker(key: .rightCommand)
        _ = tracker.flagsChanged(keyCode: 54, rawFlags: NSEvent.ModifierFlags.command.rawValue | 0x10, at: 0)
        #expect(tracker.tick(at: 0.25) == .engage)
        #expect(tracker.otherInput(at: 0.4) == .cancel)
        // Letting go afterwards finishes nothing.
        #expect(tracker.flagsChanged(keyCode: 54, rawFlags: 0, at: 0.6) == .none)

        // Another modifier just after engaging cancels too.
        var shifted = HoldKeyTracker(key: .option)
        _ = shifted.flagsChanged(keyCode: 61, rawFlags: Self.rightOptionDown, at: 0)
        _ = shifted.tick(at: 0.25)
        #expect(shifted.flagsChanged(keyCode: 56, rawFlags: Self.rightOptionDown | 0x2, at: 0.3) == .cancel)
    }

    @Test func eitherOptionKeyWorksButNotBoth() {
        // Left ⌥ is key code 58 with device bit 0x20.
        let left = NSEvent.ModifierFlags.option.rawValue | 0x20
        var tracker = HoldKeyTracker(key: .option)
        #expect(tracker.flagsChanged(keyCode: 58, rawFlags: left, at: 0) == .arm)
        // The other one joining in before it engages is a chord.
        #expect(tracker.flagsChanged(keyCode: 61, rawFlags: left | 0x40, at: 0.1) == .none)
        #expect(tracker.tick(at: 1) == .none)
        #expect(tracker.flagsChanged(keyCode: 61, rawFlags: left, at: 1.1) == .none)
        #expect(tracker.flagsChanged(keyCode: 58, rawFlags: Self.released, at: 1.2) == .none)

        #expect(tracker.flagsChanged(keyCode: 58, rawFlags: left, at: 2) == .arm)
        #expect(tracker.tick(at: 2.3) == .engage)
        #expect(tracker.flagsChanged(keyCode: 58, rawFlags: Self.released, at: 3) == .release)

        // Events without side bits (some remapping tools) still count.
        #expect(tracker.flagsChanged(keyCode: 58, rawFlags: NSEvent.ModifierFlags.option.rawValue, at: 4) == .arm)
    }

    @Test func quickKeysKeySharesTapAndHold() {
        let control = NSEvent.ModifierFlags.control.rawValue | 0x1
        var tap = ModifierTap(trigger: .control)
        var hold = HoldKeyTracker(key: .quickKeys)
        // A tap opens Quick Keys and never talks.
        #expect(tap.flagsChanged(keyCode: 59, flags: .control, at: 0) == nil)
        #expect(hold.flagsChanged(keyCode: 59, rawFlags: control, at: 0) == .arm)
        #expect(tap.flagsChanged(keyCode: 59, flags: [], at: 0.2) != nil)
        #expect(hold.flagsChanged(keyCode: 59, rawFlags: 0, at: 0.2) == .none)
        // A hold talks and never opens Quick Keys.
        _ = tap.flagsChanged(keyCode: 59, flags: .control, at: 1)
        #expect(hold.flagsChanged(keyCode: 59, rawFlags: control, at: 1) == .arm)
        #expect(hold.tick(at: 1.3) == .none)  // longer than the other keys take
        #expect(hold.tick(at: 1.4) == .engage)
        #expect(tap.flagsChanged(keyCode: 59, flags: [], at: 3) == nil)
        #expect(hold.flagsChanged(keyCode: 59, rawFlags: 0, at: 3) == .release)
        // A slow ⌃C drops the recording.
        _ = hold.flagsChanged(keyCode: 59, rawFlags: control, at: 4)
        #expect(hold.tick(at: 4.4) == .engage)
        #expect(hold.otherInput(at: 5.2) == .cancel)
        #expect(hold.flagsChanged(keyCode: 59, rawFlags: 0, at: 5.3) == .none)
    }

    /// ⌃→ never reaches the app, only the time of the last key press does.
    @Test func keysMacOSTakesStillMakeAShortcut() {
        var hold = HoldKeyTracker(key: .quickKeys)
        _ = hold.flagsChanged(keyCode: 59, rawFlags: NSEvent.ModifierFlags.control.rawValue | 0x1, at: 1)
        #expect(!hold.isShortcut(keyDownAt: 1.2))
        _ = hold.tick(at: 1.4)
        #expect(!hold.isShortcut(keyDownAt: 0.5))  // typed before the hold
        #expect(hold.isShortcut(keyDownAt: 1.6))
        #expect(!hold.isShortcut(keyDownAt: 3))  // typing while talking
        #expect(hold.otherInput(at: 1.6) == .cancel)
        #expect(!hold.isShortcut(keyDownAt: 1.6))
    }

    @Test func quickKeysKeyFollowsTheTrigger() {
        var command = HoldKeyTracker(key: .quickKeys, trigger: .command)
        #expect(command.flagsChanged(keyCode: 59, rawFlags: NSEvent.ModifierFlags.control.rawValue | 0x1, at: 0) == .none)
        #expect(command.flagsChanged(keyCode: 55, rawFlags: NSEvent.ModifierFlags.command.rawValue | 0x8, at: 1) == .arm)
        #expect(DictationHoldKey.quickKeys.modifier(trigger: .off) == nil)
        #expect(!DictationHoldKey.quickKeys.worksEverywhere)
    }

    @Test @MainActor func quickKeysKeyOnlyTalksWhereNoOtherTextIsInUse() {
        let composer = ComposerTextView(frame: .zero)
        #expect(!DictationHoldKeyMonitor.canShareQuickKey(responder: composer, window: nil, workspace: nil))
        #expect(!DictationHoldKeyMonitor.canShareQuickKey(responder: NSTextView(), window: nil, workspace: nil))
    }

    @Test func leftCommandIsIgnored() {
        var tracker = HoldKeyTracker(key: .rightCommand)
        let left = NSEvent.ModifierFlags.command.rawValue | 0x08
        #expect(tracker.flagsChanged(keyCode: 55, rawFlags: left, at: 0) == .none)
        #expect(tracker.tick(at: 1) == .none)
        #expect(tracker.flagsChanged(keyCode: 54, rawFlags: left | 0x10, at: 1) == .none)
        #expect(tracker.tick(at: 2) == .none)
    }

    @Test func rightCommandAndFunction() {
        var command = HoldKeyTracker(key: .rightCommand)
        #expect(command.flagsChanged(keyCode: 54, rawFlags: NSEvent.ModifierFlags.command.rawValue | 0x10, at: 0) == .arm)
        #expect(command.tick(at: 0.3) == .engage)

        var fn = HoldKeyTracker(key: .function)
        #expect(fn.flagsChanged(keyCode: 63, rawFlags: NSEvent.ModifierFlags.function.rawValue, at: 0) == .arm)
        #expect(fn.tick(at: 0.3) == .engage)
        #expect(fn.flagsChanged(keyCode: 63, rawFlags: 0, at: 1) == .release)

        var off = HoldKeyTracker(key: .off)
        #expect(off.flagsChanged(keyCode: 61, rawFlags: Self.rightOptionDown, at: 0) == .none)
    }

    @MainActor @Test func holdKeyPreferencePersists() {
        let defaults = UserDefaults(suiteName: "PCodeDictationHoldKeyTests-\(UUID().uuidString)")!
        let prefs = DictationHoldKeyPreferences(defaults: defaults)
        #expect(prefs.holdKey == .quickKeys)
        #expect(prefs.everywhere == false)
        // What an explicit Right Option choice was saved as.
        defaults.set("rightOption", forKey: DictationHoldKeyPreferences.Key.holdKey)
        #expect(DictationHoldKeyPreferences(defaults: defaults).holdKey == .option)
        prefs.holdKey = .function
        prefs.everywhere = true
        let reloaded = DictationHoldKeyPreferences(defaults: defaults)
        #expect(reloaded.holdKey == .function)
        #expect(reloaded.everywhere == true)
    }

    // MARK: Panel targets

    private typealias Model = DictationPanelModel

    private static let now = Date(timeIntervalSince1970: 1_000_000)
    private static let sessionA = Model.Session(id: UUID(), title: "Fix waveform")
    private static let sessionB = Model.Session(id: UUID(), title: "Hold key")

    private static func project(_ name: String, minutesAgo: Double, sessions: [Model.Session] = []) -> Model.Project {
        Model.Project(
            path: "/p/\(name)", name: name, lastActive: now.addingTimeInterval(-minutesAgo * 60), sessions: sessions)
    }

    @Test func rowsListConductorLastSessionThenRecentProjects() {
        let projects = [
            Self.project("old", minutesAgo: 600),
            Self.project("pcode", minutesAgo: 1, sessions: [Self.sessionA, Self.sessionB]),
            Self.project("dotfiles", minutesAgo: 30),
        ]
        let rows = Model.rows(
            projects: projects, lastSession: (Self.sessionA, "pcode", "/p/pcode"), expanded: nil)
        #expect(rows.map(\.target) == [
            .conductor(projectPath: nil),
            .session(Self.sessionA.id),
            .conductor(projectPath: "/p/pcode"),
            .conductor(projectPath: "/p/dotfiles"),
            .conductor(projectPath: "/p/old"),
        ])
        #expect(rows[1].projectPath == "/p/pcode")
        #expect(rows[2].expandable)
        #expect(!rows[3].expandable)
    }

    @Test func expandedProjectListsItsOtherSessions() {
        let projects = [Self.project("pcode", minutesAgo: 1, sessions: [Self.sessionA, Self.sessionB])]
        let rows = Model.rows(projects: projects, lastSession: (Self.sessionA, "pcode", "/p/pcode"), expanded: "/p/pcode")
        // The last session already has its own row.
        #expect(rows.map(\.target) == [
            .conductor(projectPath: nil), .session(Self.sessionA.id), .conductor(projectPath: "/p/pcode"),
            .session(Self.sessionB.id),
        ])
        #expect(rows[3].indented)
    }

    @Test func projectsAreCapped() {
        let projects = (0..<10).map { Self.project("p\($0)", minutesAgo: Double($0)) }
        let rows = Model.rows(projects: projects, lastSession: nil, expanded: nil)
        #expect(rows.count == 1 + Model.projectLimit)
        #expect(rows[1].detail == "p0")
    }

    @Test func rememberedTargetExpires() {
        let rows = Model.rows(projects: [Self.project("pcode", minutesAgo: 1)], lastSession: nil, expanded: nil)
        let target = Model.Target.conductor(projectPath: "/p/pcode")
        #expect(Model.initialTarget(remembered: target, sentAt: Self.now, now: Self.now.addingTimeInterval(60), rows: rows)
            == target)
        #expect(Model.initialTarget(
            remembered: target, sentAt: Self.now, now: Self.now.addingTimeInterval(Model.rememberFor + 1), rows: rows)
            == .conductor(projectPath: nil))
        // A target that's no longer listed falls back too.
        #expect(Model.initialTarget(
            remembered: .session(UUID()), sentAt: Self.now, now: Self.now.addingTimeInterval(1), rows: rows)
            == .conductor(projectPath: nil))
    }

    @Test func movingClampsAtTheEnds() {
        let rows = Model.rows(projects: [Self.project("pcode", minutesAgo: 1)], lastSession: nil, expanded: nil)
        let first = Model.Target.conductor(projectPath: nil)
        let second = Model.Target.conductor(projectPath: "/p/pcode")
        #expect(Model.move(first, by: -1, in: rows) == first)
        #expect(Model.move(first, by: 1, in: rows) == second)
        #expect(Model.move(second, by: 1, in: rows) == second)
    }

    @Test func panelLayoutCapsExpandedRowsAndClampsWithinScreen() {
        // Few rows size naturally without scrolling.
        let naturalThree = DictationPanelLayout.naturalListHeight(rowCount: 3)
        #expect(naturalThree == 3 * DictationPanelLayout.rowHeight + 2 * DictationPanelLayout.rowSpacing)
        #expect(DictationPanelLayout.listHeight(rowCount: 3) == naturalThree)
        #expect(!DictationPanelLayout.needsScroll(rowCount: 3))

        // Many rows (e.g. expanded project sessions) cap cleanly and enable scrolling.
        #expect(DictationPanelLayout.listHeight(rowCount: 20) == DictationPanelLayout.maxListHeight)
        #expect(DictationPanelLayout.needsScroll(rowCount: 20))

        // Short displays shrink the list cap so header, toast, and footer remain inside visibleFrame.
        let shortMaxList = DictationPanelLayout.maxListHeight(forScreenHeight: 500)
        #expect(shortMaxList >= DictationPanelLayout.minListHeight)
        #expect(shortMaxList < DictationPanelLayout.maxListHeight)

        let visible = NSRect(x: 0, y: 40, width: 1440, height: 860)
        let initial = DictationPanelLayout.initialFrame(
            size: CGSize(width: DictationPanelLayout.panelWidth, height: 300), in: visible)
        #expect(initial.height == 300)
        #expect(initial.minY >= visible.minY + DictationPanelLayout.screenMargin)
        #expect(initial.maxY <= visible.maxY - DictationPanelLayout.screenMargin)

        // Growing on expand/toast keeps the top edge pinned when room exists below.
        let grown = DictationPanelLayout.resizedFrame(from: initial, newHeight: 420, in: visible)
        #expect(grown.height == 420)
        #expect(abs(grown.maxY - initial.maxY) <= 1)
        #expect(grown.minY >= visible.minY + DictationPanelLayout.screenMargin)

        // Oversized heights clamp to screen bounds so toasts and footer never clip off-screen.
        let clamped = DictationPanelLayout.resizedFrame(from: initial, newHeight: 1200, in: visible)
        #expect(clamped.height <= DictationPanelLayout.maxPanelHeight(forScreenHeight: visible.height))
        #expect(clamped.minY >= visible.minY + DictationPanelLayout.screenMargin)
        #expect(clamped.maxY <= visible.maxY - DictationPanelLayout.screenMargin)
    }

    @Test @MainActor func panelViewGrowsForToastsWithoutClipping() {
        let panel = DictationPanel()
        let dictation = Dictation()
        let baseline = NSHostingController(rootView: DictationPanelView(panel: panel, dictation: dictation))
            .sizeThatFits(in: CGSize(width: DictationPanelLayout.panelWidth, height: 1000))
        panel.dictationToast("Couldn't send yet: it may be busy or starting. Your text is still here.", seconds: 10)
        #expect(panel.toast != nil)
        let withToast = NSHostingController(rootView: DictationPanelView(panel: panel, dictation: dictation))
            .sizeThatFits(in: CGSize(width: DictationPanelLayout.panelWidth, height: 1000))
        #expect(withToast.height > baseline.height)
        #expect(abs(withToast.width - DictationPanelLayout.panelWidth) <= 1)
    }
}
