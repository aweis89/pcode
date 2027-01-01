import AppKit
import Combine
import Foundation
import SwiftUI
import Testing
@testable import Pcode

/// The Files list folding by how much code the diff has to show, the diff's wrap toggle
/// keeping the reader's place, and one plan on screen at a time.
struct InspectorPlanAndWrapTests {
    typealias Files = InspectorFiles

    private func diff(_ path: String, lines texts: [String]) -> FileDiff {
        FileDiff(
            path: path,
            hunks: [
                DiffHunk(
                    id: "\(path)-h", header: "@@ -1,0 +1,\(texts.count) @@",
                    oldStart: 1, oldCount: 0, newStart: 1, newCount: texts.count,
                    lines: texts.enumerated().map {
                        DiffLine(id: "\(path)-\($0.offset)", kind: .added, newLineNumber: $0.offset + 1, text: $0.element)
                    })
            ])
    }

    // MARK: - File list width

    @Test func widestCodeColumnsCountsCharactersAndTabsUpToTheCap() {
        let diffs = [
            diff("a.py", lines: ["short", "\tindented"]),  // 4 + 8
            diff("b.py", lines: [String(repeating: "é", count: 30)]),  // characters, not bytes
        ]
        #expect(Files.widestCodeColumns(in: diffs) == 30)
        #expect(Files.widestCodeColumns(in: [diff("c.py", lines: [String(repeating: "x", count: 500)])]) == Files.diffReadableColumns)
        #expect(Files.widestCodeColumns(in: [diff("t.py", lines: ["\tx"])]) == 5)
        #expect(Files.widestCodeColumns(in: []) == 0)
    }

    @Test func diffViewerWantsItsCodeWidthCappedAndLessOnceWrapped() {
        #expect(Files.minDiffViewerWidth(codeColumns: 0, charAdvance: 7, wrapsLines: false) == 0)
        #expect(Files.minDiffViewerWidth(codeColumns: 40, charAdvance: 7, wrapsLines: false) == Files.diffGutterAllowance + 280)
        // Past the readable cap a long line scrolls anyway; wrapped, a narrower column will do.
        #expect(
            Files.minDiffViewerWidth(codeColumns: 300, charAdvance: 7, wrapsLines: false)
                == Files.diffGutterAllowance + CGFloat(Files.diffReadableColumns) * 7)
        #expect(
            Files.minDiffViewerWidth(codeColumns: 300, charAdvance: 7, wrapsLines: true)
                == Files.diffGutterAllowance + CGFloat(Files.diffWrappedColumns) * 7)
    }

    /// The audit's case: a ~490pt inspector put a 168pt list beside a 320pt diff whose lines
    /// were cut off. Now the list folds into the existing dropdown first.
    @Test func listFoldsIntoTheDropdownWhenTheDiffWouldBeClipped() {
        let wants = Files.minDiffViewerWidth(codeColumns: 75, charAdvance: 6.6, wrapsLines: false)
        #expect(Files.collapsesList(tabWidth: 490, minViewerWidth: wants))
        #expect(!Files.showsListColumn(tabWidth: 490, showFileList: true, minViewerWidth: wants))
        #expect(!Files.showsListColumn(
            tabWidth: 490, showFileList: true, viewerMode: .diff, hasOpenFile: false,
            showFileListInSource: false, minViewerWidth: wants))
        // A wide inspector keeps the column.
        #expect(!Files.collapsesList(tabWidth: 900, minViewerWidth: wants))
        // Short lines fit beside the list at the same width.
        let short = Files.minDiffViewerWidth(codeColumns: 30, charAdvance: 6.6, wrapsLines: false)
        #expect(!Files.collapsesList(tabWidth: 490, minViewerWidth: short))
        // Without a diff to fit (Source, the session's start page) only the fixed threshold applies.
        #expect(!Files.collapsesList(tabWidth: 490))
        #expect(Files.collapsesList(tabWidth: Files.listCollapseWidth - 1))
    }

    // MARK: - Wrap and expand discoverability

    @Test func wrapAndExpandControlsNameTheirKeys() {
        let key = DiffDocumentView.wrapShortcutLabel
        #expect(Files.wrapHelp(isOn: false).contains(key))
        #expect(Files.wrapHelp(isOn: true).contains(key))
        #expect(Files.wrapHelp(isOn: false) != Files.wrapHelp(isOn: true))

        #expect(Files.expandMenuTitle(isExpanded: false, shortcut: "⇧⌘F") == "Expand to Full Width (⇧⌘F)")
        #expect(Files.expandMenuTitle(isExpanded: true, shortcut: "⇧⌘F") == "Restore Split (⇧⌘F)")
        #expect(Files.expandMenuTitle(isExpanded: false, shortcut: nil) == "Expand to Full Width")
    }

    @Test func optionZTogglesWrapAndNothingElseDoes() {
        #expect(DiffDocumentView.isWrapToggle(characters: "z", modifiers: .option))
        #expect(DiffDocumentView.isWrapToggle(characters: "Z", modifiers: [.option, .capsLock]))
        #expect(!DiffDocumentView.isWrapToggle(characters: "z", modifiers: []))
        #expect(!DiffDocumentView.isWrapToggle(characters: "z", modifiers: [.option, .command]))
        #expect(!DiffDocumentView.isWrapToggle(characters: "z", modifiers: .command))
        #expect(!DiffDocumentView.isWrapToggle(characters: "x", modifiers: .option))
    }

    // MARK: - Wrap keeps the reader's place

    @Test @MainActor func wrappingKeepsTheRowAtTheTopOfTheViewport() throws {
        let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        let theme = DiffTheme.make(isDark: true, surfaceBackground: .black, foreground: .white, codeFont: font)
        let long = String(repeating: "word ", count: 40)
        let diffs = [diff("a.swift", lines: (0..<80).map { $0 % 3 == 0 ? long : "short \($0)" })]
        func snapshot(wrap: CGFloat?) -> DiffLayoutSnapshot {
            DiffLayoutSnapshot.build(
                diffs: diffs, layout: .unified, collapsedFiles: [], expandedGaps: [:],
                focusedFilePath: nil, updatedUnseenFiles: [], copiedPath: nil,
                lineRowHeight: theme.lineRowHeight, charAdvance: theme.charAdvance, bottomPadding: 16,
                wrapCodeWidth: wrap, codeFont: font)
        }
        let plain = snapshot(wrap: nil)
        let wrapped = snapshot(wrap: 200)
        #expect(wrapped.totalHeight > plain.totalHeight)

        // Pure: the same row, the same share of it.
        let y: CGFloat = plain.yOffsets[40] + plain.heights[40] / 2
        let anchor = try #require(plain.rowAnchor(atY: y))
        #expect(anchor.rowIndex == 40)
        #expect(abs(anchor.fraction - 0.5) < 0.001)
        let wrappedY = try #require(wrapped.y(of: anchor))
        #expect(abs(wrappedY - (wrapped.yOffsets[40] + wrapped.heights[40] / 2)) < 0.001)
        // Different rows: no row anchor.
        #expect(DiffLayoutSnapshot.empty.rowAnchor(atY: 0) == nil)
        #expect(snapshot(wrap: nil).y(of: DiffLayoutSnapshot.RowAnchor(rowIndex: 0, fraction: 0, rowCount: 3)) == nil)

        // Through `apply`, not following: toggling wrap leaves the same row on top.
        let scrollView = DiffScrollView(theme: theme, syntaxStore: DiffSyntaxStore())
        scrollView.frame = CGRect(x: 0, y: 0, width: 400, height: 300)
        let window = NSWindow(contentRect: scrollView.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = scrollView
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.diffDocumentView
        doc.apply(snapshot: plain, layout: .unified, selection: nil, theme: theme, followBottom: false, allowSmoothGlide: false)
        scrollView.contentView.setBoundsOrigin(NSPoint(x: 0, y: plain.yOffsets[40]))
        doc.apply(snapshot: wrapped, layout: .unified, selection: nil, theme: theme, followBottom: false, allowSmoothGlide: true)
        #expect(abs(scrollView.contentView.bounds.origin.y - wrapped.yOffsets[40]) < 1)
        doc.apply(snapshot: plain, layout: .unified, selection: nil, theme: theme, followBottom: false, allowSmoothGlide: true)
        #expect(abs(scrollView.contentView.bounds.origin.y - plain.yOffsets[40]) < 1)
    }

    // MARK: - Edits elsewhere leave the reader's file alone

    @Test @MainActor func aNewerFileListedFirstLeavesTheFileBeingReadInPlace() throws {
        let theme = DiffTheme.make(
            isDark: true, surfaceBackground: .black, foreground: .white,
            codeFont: .monospacedSystemFont(ofSize: 11, weight: .regular))
        func snapshot(_ diffs: [FileDiff]) -> DiffLayoutSnapshot {
            DiffLayoutSnapshot.build(
                diffs: diffs, layout: .unified, collapsedFiles: [], expandedGaps: [:],
                focusedFilePath: nil, updatedUnseenFiles: [], copiedPath: nil,
                lineRowHeight: theme.lineRowHeight, charAdvance: theme.charAdvance, bottomPadding: 16)
        }
        let reading = diff("reading.swift", lines: (0..<80).map { "r\($0)" })
        let other = diff("other.swift", lines: (0..<80).map { "o\($0)" })
        let before = snapshot([reading, other])
        let after = snapshot([other, reading])

        let scrollView = DiffScrollView(theme: theme, syntaxStore: DiffSyntaxStore())
        scrollView.frame = CGRect(x: 0, y: 0, width: 400, height: 300)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.diffDocumentView
        func apply(_ snapshot: DiffLayoutSnapshot) {
            doc.apply(snapshot: snapshot, layout: .unified, selection: nil, theme: theme, followBottom: false, allowSmoothGlide: true)
        }
        for offset: CGFloat in [0, 100] {
            apply(before)
            scrollView.contentView.setBoundsOrigin(NSPoint(x: 0, y: offset))
            apply(after)
            let top = try #require(after.anchorYByPath["reading.swift"])
            #expect(top > 0)
            #expect(abs(scrollView.contentView.bounds.origin.y - (top + offset)) < 1)
        }

        // The user's own scrolling is reported; keeping their place just now wasn't.
        var scrolls = 0
        doc.onUserScrolled = { scrolls += 1 }
        apply(before)
        #expect(scrolls == 0)
        func liveScroll(to y: CGFloat) {
            scrollView.contentView.setBoundsOrigin(NSPoint(x: 0, y: y))
            NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scrollView)
        }
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scrollView)
        let y = scrollView.contentView.bounds.origin.y
        liveScroll(to: y)  // Sideways only.
        #expect(scrolls == 0)
        liveScroll(to: y + 40)
        #expect(scrolls == 1)
    }

    @MainActor private final class Shown: ObservableObject {
        @Published var diffs: [FileDiff]
        init(_ diffs: [FileDiff]) { self.diffs = diffs }
    }

    private struct HostedDiff: View {
        @ObservedObject var shown: Shown
        @ObservedObject var state: InspectorState
        var body: some View { DiffViewer(state: state, diffs: shown.diffs) }
    }

    /// The whole viewer: a file opened from a link stays on screen while the agent edits
    /// another, and turning Follow on goes to that edit.
    @Test @MainActor func anEditLandingElsewhereDoesNotReplaceTheFileOpenedFromALink() async throws {
        func file(_ path: String, at seconds: TimeInterval) -> FileDiff {
            FileDiff(
                path: path, hunks: diff(path, lines: (0..<80).map { "\(path) \($0)" }).hunks,
                lastModifiedAt: Date().addingTimeInterval(seconds))
        }
        let state = InspectorState()
        let reading = file("reading.swift", at: -20)
        let old = file("other.swift", at: -10)
        let shown = Shown([old, reading])
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 500, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: HostedDiff(shown: shown, state: state))
        defer { window.close() }
        window.contentView?.layoutSubtreeIfNeeded()
        func scrollView(in view: NSView?) -> DiffScrollView? {
            guard let view else { return nil }
            return view as? DiffScrollView ?? view.subviews.lazy.compactMap { scrollView(in: $0) }.first
        }
        /// The file at the top of the viewport, once `path` is there or time is up.
        func top(waitingFor path: String) async throws -> String? {
            var seen: String?
            for _ in 0..<100 {
                try await Task.sleep(for: .milliseconds(20))
                window.contentView?.layoutSubtreeIfNeeded()
                guard let view = scrollView(in: window.contentView) else { continue }
                seen = view.diffDocumentView.snapshot.contentAnchor(atY: view.contentView.bounds.origin.y + 1)?.path
                if seen == path { break }
            }
            return seen
        }

        #expect(try await top(waitingFor: "other.swift") == "other.swift")
        state.openChanges(filePath: "reading.swift")
        #expect(try await top(waitingFor: "reading.swift") == "reading.swift")
        try await Task.sleep(for: .milliseconds(600))  // The jump there is animated.

        shown.diffs = [file("new.swift", at: 2), file("other.swift", at: 1), reading]
        for _ in 0..<100 where state.unseenUpdatedFiles.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        #expect(state.unseenUpdatedFiles == ["new.swift", "other.swift"])
        try await Task.sleep(for: .milliseconds(600))
        #expect(state.focusedFilePath == "reading.swift")
        #expect(try await top(waitingFor: "reading.swift") == "reading.swift")

        state.followAgent = true
        #expect(try await top(waitingFor: "new.swift") == "new.swift")
        #expect(state.focusedFilePath == "new.swift")
        #expect(state.unseenUpdatedFiles.isEmpty)
    }

    @Test func aPausedDiffMarksOnlyFilesEditedSinceItWasShown() {
        let shown = Date(timeIntervalSince1970: 1_000)
        func file(_ path: String, at seconds: TimeInterval, streaming: Bool = false) -> FileDiff {
            FileDiff(path: path, hunks: [], lastModifiedAt: Date(timeIntervalSince1970: seconds), isStreaming: streaming)
        }
        // A list that loads late holds old files: nothing was edited.
        var paused = DiffUpdateTracker(since: shown)
        #expect(paused.touched(in: [file("a", at: 900), file("b", at: 950)], isFollowing: false).isEmpty)
        #expect(paused.touched(in: [file("a", at: 990), file("b", at: 950)], isFollowing: false).map(\.path) == ["a"])
        #expect(paused.touched(in: [file("a", at: 990), file("c", at: 1_001)], isFollowing: false).map(\.path) == ["c"])
        #expect(paused.touched(in: [file("a", at: 990, streaming: true)], isFollowing: false).map(\.path) == ["a"])
        // Following, that list opens on its newest file.
        var following = DiffUpdateTracker(since: shown)
        #expect(following.touched(in: [file("a", at: 900)], isFollowing: true).map(\.path) == ["a"])
    }

    @Test @MainActor func goingToAFileInTheDiffPausesFollow() {
        let state = InspectorState()
        state.openChanges()
        #expect(state.followAgent)  // Asked for the changes, not for one of them.
        state.openChanges(filePath: "a.swift")
        #expect(!state.followAgent)
        state.followAgent = true
        DiffNavigation.selectNextFile(in: [diff("a.swift", lines: ["a"]), diff("b.swift", lines: ["b"])], state: state)
        #expect(state.focusedFilePath == "b.swift")
        #expect(!state.followAgent)
    }

    // MARK: - One plan on screen

    @Test func inlinePlanIsVisibleOnlyOnItsOwnTabWithTheInspectorOpen() {
        let mounted: Set<InlinePlanSurface> = [.activity]
        #expect(PlanPlacement.visibleInlineSurface(inspectorOpen: true, activeTab: .activity, mounted: mounted) == .activity)
        #expect(PlanPlacement.visibleInlineSurface(inspectorOpen: true, activeTab: .files, mounted: mounted) == nil)
        #expect(PlanPlacement.visibleInlineSurface(inspectorOpen: true, activeTab: .gui, mounted: mounted) == nil)
        #expect(PlanPlacement.visibleInlineSurface(inspectorOpen: false, activeTab: .activity, mounted: mounted) == nil)
    }

    @Test func planDrawerStepsAsideForTheInlinePlanAndFind() {
        typealias P = PlanPlacement
        #expect(P.showsDrawer(open: true, hasPlan: true, inlineVisible: false, finding: false))
        #expect(!P.showsDrawer(open: false, hasPlan: true, inlineVisible: false, finding: false))
        #expect(!P.showsDrawer(open: true, hasPlan: false, inlineVisible: false, finding: false))
        #expect(!P.showsDrawer(open: true, hasPlan: true, inlineVisible: true, finding: false))
        #expect(!P.showsDrawer(open: true, hasPlan: true, inlineVisible: false, finding: true))
    }

    @Test func planShortcutWorksOnTheInlinePlanElseTheDrawer() {
        typealias P = PlanPlacement
        #expect(P.toggleAction(inline: nil, inlineExpanded: true) == .drawer)
        // Activity: open a folded plan, fold an open one.
        #expect(P.toggleAction(inline: .activity, inlineExpanded: false) == .revealInline(.activity))
        #expect(P.toggleAction(inline: .activity, inlineExpanded: true) == .collapseInline)
    }

    @Test @MainActor func completePlanFoldsOnlyWhenLeftAlone() {
        let state = InspectorState()
        state.updatePlanDisclosure(complete: true, interacting: true)
        #expect(state.isPlanExpanded)
        state.updatePlanDisclosure(complete: true, interacting: false)
        #expect(!state.isPlanExpanded)
        state.revealInlinePlan()
        state.updatePlanDisclosure(complete: true, interacting: false)
        #expect(state.isPlanExpanded)
        state.updatePlanDisclosure(complete: false, interacting: false)
        #expect(state.isPlanExpanded)
        state.isPlanExpanded = false
        state.isPlanExpanded = true
        state.updatePlanDisclosure(complete: true, interacting: false)
        #expect(state.isPlanExpanded)
    }

    @Test @MainActor func inspectorStateTracksTheVisibleInlinePlan() {
        let state = InspectorState()
        state.isOpen = true
        state.activeTab = .activity
        #expect(state.visibleInlinePlan == nil)

        state.setPlanSurface(.activity, mounted: true)
        #expect(state.visibleInlinePlan == .activity)
        state.activeTab = .files
        #expect(state.visibleInlinePlan == nil)
        state.activeTab = .activity
        state.close()
        #expect(state.visibleInlinePlan == nil)
        state.reveal()
        #expect(state.visibleInlinePlan == .activity)
        // A new copy mounted first; an old copy disappearing must not resurrect the floating plan.
        state.setPlanSurface(.activity, mounted: true)
        state.setPlanSurface(.activity, mounted: false)
        #expect(state.visibleInlinePlan == .activity)
        state.setPlanSurface(.activity, mounted: false)
        #expect(state.visibleInlinePlan == nil)

        // Revealing opens a folded Activity plan and asks the view to point at it.
        state.isPlanExpanded = false
        let token = state.planRevealToken
        state.revealInlinePlan()
        #expect(state.isPlanExpanded)
        #expect(state.planRevealToken == token &+ 1)
    }
}
