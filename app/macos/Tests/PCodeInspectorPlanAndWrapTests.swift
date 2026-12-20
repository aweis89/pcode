import AppKit
import Foundation
import Testing
@testable import Ghostty

/// The Files list folding by how much code the diff has to show, the diff's wrap toggle
/// keeping the reader's place, and one plan on screen at a time.
struct PCodeInspectorPlanAndWrapTests {
    typealias Files = PCodeInspectorFiles

    private func diff(_ path: String, lines texts: [String]) -> PCodeFileDiff {
        PCodeFileDiff(
            path: path,
            hunks: [
                PCodeDiffHunk(
                    id: "\(path)-h", header: "@@ -1,0 +1,\(texts.count) @@",
                    oldStart: 1, oldCount: 0, newStart: 1, newCount: texts.count,
                    lines: texts.enumerated().map {
                        PCodeDiffLine(id: "\(path)-\($0.offset)", kind: .added, newLineNumber: $0.offset + 1, text: $0.element)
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
        let key = PCodeDiffDocumentView.wrapShortcutLabel
        #expect(Files.wrapHelp(isOn: false).contains(key))
        #expect(Files.wrapHelp(isOn: true).contains(key))
        #expect(Files.wrapHelp(isOn: false) != Files.wrapHelp(isOn: true))

        #expect(Files.expandMenuTitle(isExpanded: false, shortcut: "⇧⌘F") == "Expand to Full Width (⇧⌘F)")
        #expect(Files.expandMenuTitle(isExpanded: true, shortcut: "⇧⌘F") == "Restore Split (⇧⌘F)")
        #expect(Files.expandMenuTitle(isExpanded: false, shortcut: nil) == "Expand to Full Width")
    }

    @Test func optionZTogglesWrapAndNothingElseDoes() {
        #expect(PCodeDiffDocumentView.isWrapToggle(characters: "z", modifiers: .option))
        #expect(PCodeDiffDocumentView.isWrapToggle(characters: "Z", modifiers: [.option, .capsLock]))
        #expect(!PCodeDiffDocumentView.isWrapToggle(characters: "z", modifiers: []))
        #expect(!PCodeDiffDocumentView.isWrapToggle(characters: "z", modifiers: [.option, .command]))
        #expect(!PCodeDiffDocumentView.isWrapToggle(characters: "z", modifiers: .command))
        #expect(!PCodeDiffDocumentView.isWrapToggle(characters: "x", modifiers: .option))
    }

    // MARK: - Wrap keeps the reader's place

    @Test @MainActor func wrappingKeepsTheRowAtTheTopOfTheViewport() throws {
        let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        let theme = PCodeDiffTheme.make(isDark: true, surfaceBackground: .black, foreground: .white, codeFont: font)
        let long = String(repeating: "word ", count: 40)
        let diffs = [diff("a.swift", lines: (0..<80).map { $0 % 3 == 0 ? long : "short \($0)" })]
        func snapshot(wrap: CGFloat?) -> PCodeDiffLayoutSnapshot {
            PCodeDiffLayoutSnapshot.build(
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
        #expect(PCodeDiffLayoutSnapshot.empty.rowAnchor(atY: 0) == nil)
        #expect(snapshot(wrap: nil).y(of: PCodeDiffLayoutSnapshot.RowAnchor(rowIndex: 0, fraction: 0, rowCount: 3)) == nil)

        // Through `apply`, not following: toggling wrap leaves the same row on top.
        let scrollView = PCodeDiffScrollView(theme: theme, syntaxStore: PCodeDiffSyntaxStore())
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

    // MARK: - One plan on screen

    @Test func inlinePlanIsVisibleOnlyOnItsOwnTabWithTheInspectorOpen() {
        let both: Set<PCodeInlinePlanSurface> = [.activity, .files]
        #expect(PCodePlanPlacement.visibleInlineSurface(inspectorOpen: true, activeTab: .activity, mounted: both) == .activity)
        #expect(PCodePlanPlacement.visibleInlineSurface(inspectorOpen: true, activeTab: .files, mounted: both) == .files)
        #expect(PCodePlanPlacement.visibleInlineSurface(inspectorOpen: true, activeTab: .browser, mounted: both) == nil)
        #expect(PCodePlanPlacement.visibleInlineSurface(inspectorOpen: false, activeTab: .activity, mounted: both) == nil)
        // Files after the first edit: no plan on that page.
        #expect(PCodePlanPlacement.visibleInlineSurface(inspectorOpen: true, activeTab: .files, mounted: [.activity]) == nil)
    }

    @Test func floatingCardStepsAsideForTheInlinePlan() {
        #expect(PCodePlanPlacement.showsFloatingCard(pinned: true, cardFits: true, hasPlan: true, inlineVisible: false))
        #expect(!PCodePlanPlacement.showsFloatingCard(pinned: true, cardFits: true, hasPlan: true, inlineVisible: true))
        #expect(!PCodePlanPlacement.showsFloatingCard(
            pinned: true, cardFits: true, hasPlan: true, inlineVisible: false, resultShowsPlan: true))
        #expect(!PCodePlanPlacement.showsFloatingCard(pinned: false, cardFits: true, hasPlan: true, inlineVisible: false))
        #expect(!PCodePlanPlacement.showsFloatingCard(pinned: true, cardFits: false, hasPlan: true, inlineVisible: false))
        #expect(!PCodePlanPlacement.showsFloatingCard(pinned: true, cardFits: true, hasPlan: false, inlineVisible: false))
    }

    @Test func planShortcutWorksOnTheInlinePlanAndFloatsOtherwise() {
        typealias P = PCodePlanPlacement
        // No inline plan: the usual card or popover.
        #expect(P.toggleAction(inline: nil, inlineExpanded: true, floatingShown: false) == .floating)
        // A popover still showing is hidden first, as before.
        #expect(P.toggleAction(inline: .activity, inlineExpanded: true, floatingShown: true) == .floating)
        // Activity: open a folded plan, fold an open one.
        #expect(P.toggleAction(inline: .activity, inlineExpanded: false, floatingShown: false) == .revealInline(.activity))
        #expect(P.toggleAction(inline: .activity, inlineExpanded: true, floatingShown: false) == .collapseInline)
        // Files page: bring it into view.
        #expect(P.toggleAction(inline: .files, inlineExpanded: true, floatingShown: false) == .revealInline(.files))
    }

    @Test @MainActor func inspectorStateTracksTheVisibleInlinePlan() {
        let state = PCodeInspectorState(windowWidth: 1800, openDefaults: UserDefaults(suiteName: "plan-\(UUID())")!)
        state.isOpen = true
        state.activeTab = .activity
        #expect(state.visibleInlinePlan == nil)

        state.setPlanSurface(.activity, mounted: true)
        #expect(state.visibleInlinePlan == .activity)
        state.activeTab = .files
        #expect(state.visibleInlinePlan == nil)
        state.setPlanSurface(.files, mounted: true)
        #expect(state.visibleInlinePlan == .files)
        state.close()
        #expect(state.visibleInlinePlan == nil)
        state.reveal()
        #expect(state.visibleInlinePlan == .files)
        // A new copy mounted first; an old copy disappearing must not resurrect the floating plan.
        state.setPlanSurface(.files, mounted: true)
        state.setPlanSurface(.files, mounted: false)
        #expect(state.visibleInlinePlan == .files)
        state.setPlanSurface(.files, mounted: false)
        #expect(state.visibleInlinePlan == nil)

        // Revealing opens a folded Activity plan and asks the view to point at it.
        state.isPlanExpanded = false
        let token = state.planRevealToken
        state.revealInlinePlan(.activity)
        #expect(state.isPlanExpanded)
        #expect(state.planRevealToken == token &+ 1)
        // The Files page has no fold; the fold stays as the reader left it.
        state.isPlanExpanded = false
        state.revealInlinePlan(.files)
        #expect(!state.isPlanExpanded)
        #expect(state.planRevealToken == token &+ 2)
    }
}
