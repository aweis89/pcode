import Foundation
import SwiftUI
import Testing
@testable import Ghostty

struct PCodeInspectorModelsTests {
    @Test func diffSelectionFormatsSingleAndMultiLineReferences() {
        let single = PCodeDiffSelection(path: "src/auth.swift", startLine: 42, endLine: 42)
        #expect(single.promptReference == "@src/auth.swift:L42")

        let reversed = PCodeDiffSelection(path: "src/auth.swift", startLine: 58, endLine: 42)
        #expect(reversed.startLine == 42)
        #expect(reversed.endLine == 58)
        #expect(reversed.promptReference == "@src/auth.swift:L42-L58")
    }

    @Test func fileDiffInfersLanguageAndFirstChangedLine() {
        let hunk = PCodeDiffHunk(
            id: "h1",
            header: "@@ -10,3 +10,4 @@",
            oldStart: 10,
            oldCount: 3,
            newStart: 10,
            newCount: 4,
            lines: [
                PCodeDiffLine(id: "l1", kind: .context, oldLineNumber: 10, newLineNumber: 10, text: "let a = 1"),
                PCodeDiffLine(id: "l2", kind: .added, oldLineNumber: nil, newLineNumber: 11, text: "let b = 2"),
            ]
        )
        let diff = PCodeFileDiff(path: "app/macos/PCode/Auth.swift", hunks: [hunk])
        #expect(diff.language == "swift")
        #expect(diff.basename == "Auth.swift")
        #expect(diff.parentDirectory == "app/macos/PCode")
        #expect(diff.firstChangedLine == 11)
    }

    @Test @MainActor func inspectorStateResponsiveAndNavigationHelpers() {
        #expect(PCodeInspectorState.shouldUseOverlay(containerWidth: 700))
        #expect(!PCodeInspectorState.shouldUseOverlay(containerWidth: 940))

        let key = PCodeInspectorState.openByDefaultKey
        let previous = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(previous, forKey: key) }
        UserDefaults.standard.removeObject(forKey: key)

        let state = PCodeInspectorState(windowWidth: 2000)
        #expect(state.isOpen)
        #expect(state.diffScope == .session)

        state.close()
        #expect(!state.isOpen)

        state.toggleCollapsed(filePath: "a.swift")
        #expect(state.collapsedFiles.contains("a.swift"))

        state.openChanges(filePath: "a.swift", scope: .branch)
        #expect(state.isOpen)
        #expect(state.activeTab == .files)
        #expect(state.fileListFilter == .changed)
        #expect(state.viewerMode == .diff)
        #expect(state.diffScope == .branch)
        #expect(state.focusedFilePath == "a.swift")
        #expect(!state.collapsedFiles.contains("a.swift"))

        state.toggleExpanded()
        #expect(state.isExpanded)
        state.close()
        #expect(!state.isOpen)
        #expect(!state.isExpanded)
    }

    @Test @MainActor func userCloseBecomesTheDefaultForNewInspectors() {
        let key = PCodeInspectorState.openByDefaultKey
        let previous = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(previous, forKey: key) }
        UserDefaults.standard.removeObject(forKey: key)

        // Code-driven opens and closes leave the default alone.
        let state = PCodeInspectorState(windowWidth: 2000)
        state.close()
        #expect(PCodeInspectorState(windowWidth: 2000).isOpen)

        state.openChanges()
        state.setOpenByUser(false)
        #expect(!state.isOpen)
        #expect(!PCodeInspectorState(windowWidth: 2000).isOpen)

        state.toggle()
        #expect(state.isOpen)
        #expect(PCodeInspectorState(windowWidth: 2000).isOpen)
    }

    /// A laptop-sized window starts with the inspector closed and a wide one with it open,
    /// and each size remembers its own choice.
    @Test @MainActor func inspectorOpensByDefaultOnlyInWideWindows() throws {
        let suite = "PCodeInspectorOpenByDefaultTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func state(_ width: CGFloat) -> PCodeInspectorState {
            PCodeInspectorState(windowWidth: width, openDefaults: defaults)
        }

        let threshold = PCodeInspectorState.openByDefaultMinWindowWidth
        #expect(!state(1512).isOpen)
        #expect(state(1728).isOpen)
        #expect(state(threshold).isOpen)
        #expect(!state(threshold - 1).isOpen)
        // Nothing to measure: open, as it was before sizes mattered.
        #expect(PCodeInspectorState.opensByDefault(windowWidth: nil, defaults: defaults))

        // Opening it on a laptop sticks there and leaves wide windows alone.
        state(1512).setOpenByUser(true)
        #expect(state(1470).isOpen)
        #expect(state(2560).isOpen)

        // Closing it in a wide window sticks there and leaves the laptop's choice alone.
        state(2560).setOpenByUser(false)
        #expect(!state(1920).isOpen)
        #expect(state(1512).isOpen)

        // A panel opened by hand before sizes mattered stays open on a laptop; one
        // closed back then says nothing new there.
        defaults.removeObject(forKey: PCodeInspectorState.openByDefaultCompactKey)
        defaults.set(true, forKey: PCodeInspectorState.openByDefaultKey)
        #expect(state(1512).isOpen)
        defaults.set(false, forKey: PCodeInspectorState.openByDefaultKey)
        #expect(!state(1512).isOpen)
    }

    /// Resizing across the threshold opens or closes the inspector by the same rule.
    @Test @MainActor func resizingAcrossTheThresholdAppliesThatSizesDefault() throws {
        let suite = "PCodeInspectorResizeTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let state = PCodeInspectorState(windowWidth: 1920, openDefaults: defaults)
        state.isExpanded = true
        #expect(state.isOpen)
        state.windowSizeClassChanged(windowWidth: 1512)
        #expect(!state.isOpen)
        #expect(!state.isExpanded)
        state.windowSizeClassChanged(windowWidth: 1920)
        #expect(state.isOpen)

        // A remembered choice for a size wins over the built-in default.
        defaults.set(true, forKey: PCodeInspectorState.openByDefaultCompactKey)
        state.windowSizeClassChanged(windowWidth: 1512)
        #expect(state.isOpen)
    }

    /// A new session lists the workspace tree until its first edit, then its edits; a list
    /// the user picked, or a file they opened to read, is left alone.
    @Test @MainActor func newSessionListFollowsTheFirstEditUnlessTheUserChose() {
        let state = PCodeInspectorState(windowWidth: 2000)
        #expect(state.fileListFilter == .changed)
        #expect(!state.fileListIsAutomatic)

        state.beginAutomaticFileList()
        #expect(state.fileListFilter == .all)
        #expect(state.fileListIsAutomatic)
        state.sessionEditsBegan(hasOpenFile: false)
        #expect(state.fileListFilter == .changed)
        #expect(state.diffScope == .session)
        #expect(!state.fileListIsAutomatic)

        // A file the agent's reads opened doesn't hold the list back; the diff is asked for.
        let followed = PCodeInspectorState(windowWidth: 2000)
        followed.beginAutomaticFileList()
        followed.sessionEditsBegan(hasOpenFile: true)
        #expect(followed.fileListFilter == .changed)

        // A file the user opened as source does.
        let reading = PCodeInspectorState(windowWidth: 2000)
        reading.beginAutomaticFileList()
        reading.viewerMode = .source
        reading.sessionEditsBegan(hasOpenFile: true)
        #expect(reading.fileListFilter == .all)
        #expect(!reading.fileListIsAutomatic)

        // Picking a list, even the one already shown, is a choice.
        let chosen = PCodeInspectorState(windowWidth: 2000)
        chosen.beginAutomaticFileList()
        chosen.fileListFilter = .all
        #expect(!chosen.fileListIsAutomatic)
        chosen.sessionEditsBegan(hasOpenFile: false)
        #expect(chosen.fileListFilter == .all)

        // A relaunched host's pane carries on where the old one was, either way.
        let waiting = PCodeInspectorState(windowWidth: 2000)
        waiting.beginAutomaticFileList()
        let relaunched = PCodeInspectorState(windowWidth: 2000)
        relaunched.adoptFileList(from: waiting)
        #expect(relaunched.fileListFilter == .all)
        #expect(relaunched.fileListIsAutomatic)
        relaunched.sessionEditsBegan(hasOpenFile: false)
        #expect(relaunched.fileListFilter == .changed)

        let relaunchedChosen = PCodeInspectorState(windowWidth: 2000)
        relaunchedChosen.adoptFileList(from: chosen)
        #expect(relaunchedChosen.fileListFilter == .all)
        #expect(!relaunchedChosen.fileListIsAutomatic)
    }

    @Test func changeKindMapsOperationStrings() {
        #expect(PCodeFileChangeKind(operation: "write").badge == "A")
        #expect(PCodeFileChangeKind(operation: "create").badge == "A")
        #expect(PCodeFileChangeKind(operation: "delete").badge == "D")
        #expect(PCodeFileChangeKind(operation: "rename").badge == "R")
        #expect(PCodeFileChangeKind(operation: "edit").badge == "M")
    }

    @Test @MainActor func overlayDrawerWidthClampsNarrowAndWideContainers() {
        // Very narrow container (< minSplitWidth 320): never overflows totalWidth.
        #expect(PCodeInspectorSplit<EmptyView>.overlayDrawerWidth(in: 240, fraction: 0.44) == 240)
        // Normal overlay container (700pt): respects minSplitWidth and 0.85 cap.
        #expect(PCodeInspectorSplit<EmptyView>.overlayDrawerWidth(in: 700, fraction: 0.25) == 320)
        #expect(PCodeInspectorSplit<EmptyView>.overlayDrawerWidth(in: 700, fraction: 0.95) == 700 * 0.85)
    }

    @Test @MainActor func diffWrapLinesPersistsAndDefaultsToOff() {
        let key = PCodeInspectorState.diffWrapLinesKey
        let previous = UserDefaults.standard.object(forKey: key)
        defer {
            if let previous {
                UserDefaults.standard.set(previous, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }

        UserDefaults.standard.removeObject(forKey: key)
        let fresh = PCodeInspectorState()
        #expect(!fresh.wrapDiffLines)

        fresh.wrapDiffLines = true
        #expect(UserDefaults.standard.bool(forKey: key))

        let reloaded = PCodeInspectorState()
        #expect(reloaded.wrapDiffLines)
    }

    /// Following the edit stream must keep the viewport on its content when a section above
    /// changes height (a streaming preview growing, then swapped for its finished diff), not
    /// stay a fixed distance from the bottom and push what's on screen downward.
    @Test @MainActor func diffContentAnchorTracksSectionsAboveChangingHeight() throws {
        func hunk(_ prefix: String, lines count: Int) -> PCodeDiffHunk {
            PCodeDiffHunk(
                id: "\(prefix)-h",
                header: "@@ -1,0 +1,\(count) @@",
                oldStart: 1, oldCount: 0, newStart: 1, newCount: count,
                lines: (0..<count).map {
                    PCodeDiffLine(id: "\(prefix)-\($0)", kind: .added, oldLineNumber: nil, newLineNumber: $0 + 1, text: "line \($0)")
                }
            )
        }
        func snapshot(_ diffs: [PCodeFileDiff]) -> PCodeDiffLayoutSnapshot {
            PCodeDiffLayoutSnapshot.build(
                diffs: diffs, layout: .unified, collapsedFiles: [], expandedGaps: [:],
                focusedFilePath: nil, updatedUnseenFiles: [], copiedPath: nil,
                lineRowHeight: 16, charAdvance: 7, bottomPadding: 16
            )
        }
        let preview = PCodeFileDiff(id: "stream-preview:c1", path: "a.swift", hunks: [hunk("p", lines: 3)], isStreaming: true, callIDs: ["c1"])
        let finished = PCodeFileDiff(id: "stream-edit:1:c1", path: "a.swift", hunks: [hunk("e", lines: 8)], callIDs: ["c1"])
        let below = PCodeFileDiff(id: "stream-edit:2:c2", path: "b.swift", hunks: [hunk("b", lines: 20)], callIDs: ["c2"])

        let before = snapshot([preview, below])
        let after = snapshot([finished, below])
        let belowTop = try #require(before.anchorYByID[below.id])
        let viewportTop = belowTop + 40

        let anchor = try #require(before.contentAnchor(atY: viewportTop))
        #expect(anchor.offset == 40)
        // The preview, once handed off to its call, and its finished edit are the same section.
        // Here the finished one is five rows taller.
        #expect(PCodeDiffLayoutSnapshot.anchorKey(for: preview) == PCodeDiffLayoutSnapshot.anchorKey(for: finished))
        #expect(before.contentAnchor(atY: 30)?.key == PCodeDiffLayoutSnapshot.anchorKey(for: preview))
        #expect(after.y(of: anchor) == viewportTop + 5 * 16)

        // An offset past a section that shrank is clamped to it, and a vanished section has no anchor.
        let deep = try #require(after.contentAnchor(atY: 100))
        let shrunkY = try #require(before.y(of: deep))
        #expect(shrunkY == belowTop)
        #expect(snapshot([below]).y(of: deep) == nil)

        // Through `apply`: following the bottom, the section above growing leaves the viewport
        // on the same content instead of pushing it down and gliding back over it.
        let theme = PCodeDiffTheme.make(isDark: true, surfaceBackground: .black, foreground: .white, codeFont: .monospacedSystemFont(ofSize: 11, weight: .regular))
        let scrollView = PCodeDiffScrollView(theme: theme, syntaxStore: PCodeDiffSyntaxStore())
        scrollView.frame = CGRect(x: 0, y: 0, width: 400, height: 300)
        let window = NSWindow(contentRect: scrollView.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = scrollView
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.diffDocumentView
        doc.apply(snapshot: before, layout: .unified, selection: nil, theme: theme, followBottom: true, allowSmoothGlide: false)
        let clipBefore = scrollView.contentView.bounds.origin.y
        #expect(clipBefore > belowTop)
        doc.apply(snapshot: after, layout: .unified, selection: nil, theme: theme, followBottom: true, allowSmoothGlide: true)
        let afterBelowTop = try #require(after.anchorYByID[below.id])
        #expect(scrollView.contentView.bounds.origin.y - afterBelowTop == clipBefore - belowTop)
    }

    @Test @MainActor func diffLayoutSnapshotWrapsLongLinesAndMatchesCTLineCache() {
        let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        let theme = PCodeDiffTheme.make(
            isDark: true,
            surfaceBackground: .black,
            foreground: .white,
            codeFont: font
        )
        let shortLine = "let x = 1"
        let longLine = "let veryLongIdentifier = someFunctionCall(firstArgument: 12345, secondArgument: \"hello world from pcode diff viewer\")"
        let hunk = PCodeDiffHunk(
            id: "h1",
            header: "@@ -1,2 +1,2 @@",
            oldStart: 1,
            oldCount: 2,
            newStart: 1,
            newCount: 2,
            lines: [
                PCodeDiffLine(id: "l1", kind: .deleted, oldLineNumber: 1, newLineNumber: nil, text: shortLine),
                PCodeDiffLine(id: "l2", kind: .added, oldLineNumber: nil, newLineNumber: 1, text: longLine),
            ]
        )
        let diff = PCodeFileDiff(path: "src/example.swift", hunks: [hunk])
        let wrapWidth: CGFloat = 180

        let unwrapped = PCodeDiffLayoutSnapshot.build(
            diffs: [diff],
            layout: .unified,
            collapsedFiles: [],
            expandedGaps: [:],
            focusedFilePath: nil,
            updatedUnseenFiles: [],
            copiedPath: nil,
            lineRowHeight: theme.lineRowHeight,
            charAdvance: theme.charAdvance,
            bottomPadding: 16
        )
        let wrapped = PCodeDiffLayoutSnapshot.build(
            diffs: [diff],
            layout: .unified,
            collapsedFiles: [],
            expandedGaps: [:],
            focusedFilePath: nil,
            updatedUnseenFiles: [],
            copiedPath: nil,
            lineRowHeight: theme.lineRowHeight,
            charAdvance: theme.charAdvance,
            bottomPadding: 16,
            wrapCodeWidth: wrapWidth,
            codeFont: font
        )

        #expect(unwrapped.wrapCodeWidth == nil)
        #expect(wrapped.wrapCodeWidth == wrapWidth)
        // Row indices: 0 = fileHeader, 1 = hunkHeader, 2 = shortLine, 3 = longLine, 4 = spacer
        #expect(unwrapped.heights[2] == theme.lineRowHeight)
        #expect(unwrapped.heights[3] == theme.lineRowHeight)
        #expect(wrapped.heights[2] == theme.lineRowHeight)
        #expect(wrapped.heights[3] > theme.lineRowHeight)
        #expect(wrapped.totalHeight > unwrapped.totalHeight)

        // Verify PCodeDiffCTLineCache produces the exact same visual segment count as layout.
        let cache = PCodeDiffCTLineCache()
        let entry = cache.ctLine(
            text: longLine,
            tokens: nil,
            lineKind: .added,
            hunkKeyHash: 1,
            lineIndex: 1,
            theme: theme,
            wrapWidth: wrapWidth
        )
        #expect(CGFloat(entry.ctLines.count) * theme.lineRowHeight == wrapped.heights[3])

        // Side-by-side pairs shortLine (left) with longLine (right): height matches the taller side.
        let wrappedSbs = PCodeDiffLayoutSnapshot.build(
            diffs: [diff],
            layout: .sideBySide,
            collapsedFiles: [],
            expandedGaps: [:],
            focusedFilePath: nil,
            updatedUnseenFiles: [],
            copiedPath: nil,
            lineRowHeight: theme.lineRowHeight,
            charAdvance: theme.charAdvance,
            bottomPadding: 16,
            wrapCodeWidth: wrapWidth,
            codeFont: font
        )
        #expect(wrappedSbs.heights[2] == wrapped.heights[3])

        // Verify horizontal scroll is disabled and offsets reset while wrapping is enabled.
        let scrollView = PCodeDiffScrollView(theme: theme, syntaxStore: PCodeDiffSyntaxStore())
        scrollView.frame = CGRect(x: 0, y: 0, width: 280, height: 300)
        scrollView.diffDocumentView.apply(
            snapshot: unwrapped,
            layout: .unified,
            selection: nil,
            theme: theme,
            followBottom: false,
            allowSmoothGlide: false
        )
        #expect(scrollView.diffDocumentView.canScrollHorizontally)
        scrollView.diffDocumentView.adjustHorizontalScroll(deltaX: -60, locationInView: NSPoint(x: 100, y: 50))
        #expect(scrollView.diffDocumentView.unifiedHorizontalOffset > 0)

        scrollView.diffDocumentView.apply(
            snapshot: wrapped,
            layout: .unified,
            selection: nil,
            theme: theme,
            followBottom: false,
            allowSmoothGlide: false
        )
        #expect(!scrollView.diffDocumentView.canScrollHorizontally)
        #expect(scrollView.diffDocumentView.unifiedHorizontalOffset == 0)

        // Verify parity across edge cases: tabs, unbroken tokens, Unicode, embedded CR, and syntax tokens.
        let edgeCases: [(String, [PCodeSyntaxToken]?)] = [
            ("\t\tlet tabbed = value", nil),
            (String(repeating: "a", count: 80), nil),
            ("let greeting = \"こんにちは世界 🚀✨ — wrapping unicode text cleanly\"", nil),
            ("first\rsecond", nil),
            ("let keyword = \"highlighted string value that wraps across lines\"", [
                PCodeSyntaxToken(content: "let", kind: .keyword),
                PCodeSyntaxToken(content: " keyword = ", kind: .plain),
                PCodeSyntaxToken(content: "\"highlighted string value that wraps across lines\"", kind: .string),
            ]),
        ]
        for (idx, (sample, tokens)) in edgeCases.enumerated() {
            let expectedLines = PCodeDiffLayoutSnapshot.wrappedLineCount(
                for: sample,
                wrapWidth: wrapWidth,
                codeFont: font,
                charAdvance: theme.charAdvance
            )
            let cached = cache.ctLine(
                text: sample,
                tokens: tokens,
                lineKind: .added,
                hunkKeyHash: 99,
                lineIndex: idx,
                theme: theme,
                wrapWidth: wrapWidth
            )
            #expect(cached.ctLines.count == expectedLines)
        }

        // Verify resizing wrap width updates row heights cleanly.
        let widerWidth: CGFloat = 600
        let wrappedWider = PCodeDiffLayoutSnapshot.build(
            diffs: [diff],
            layout: .unified,
            collapsedFiles: [],
            expandedGaps: [:],
            focusedFilePath: nil,
            updatedUnseenFiles: [],
            copiedPath: nil,
            lineRowHeight: theme.lineRowHeight,
            charAdvance: theme.charAdvance,
            bottomPadding: 16,
            wrapCodeWidth: widerWidth,
            codeFont: font
        )
        #expect(wrappedWider.heights[3] < wrapped.heights[3])
    }

    @Test func diffThemeGutterScalesDynamicallyWithMaxLineNumber() {
        let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        let small = PCodeDiffTheme.make(
            isDark: true,
            surfaceBackground: .black,
            foreground: .white,
            codeFont: font,
            maxLineNumber: 42
        )
        let medium = PCodeDiffTheme.make(
            isDark: true,
            surfaceBackground: .black,
            foreground: .white,
            codeFont: font,
            maxLineNumber: 999
        )
        let large = PCodeDiffTheme.make(
            isDark: true,
            surfaceBackground: .black,
            foreground: .white,
            codeFont: font,
            maxLineNumber: 12_345
        )

        // Single-column unified gutter = number column + marker column.
        #expect(small.unifiedGutterWidth == small.unifiedNumWidth + small.unifiedMarkerWidth)
        #expect(small.unifiedNumWidth < medium.unifiedNumWidth)
        #expect(medium.unifiedNumWidth < large.unifiedNumWidth)
        #expect(small.sideBySideNumWidth < large.sideBySideNumWidth)
        // Compact default: 3-digit unified gutter stays well below the old ~90pt dual-column gutter.
        #expect(medium.unifiedGutterWidth < 45)
    }

    @Test func diffThemeMaxLineNumberInspectsHunksAndExpandedGaps() {
        let hunk = PCodeDiffHunk(
            id: "h1",
            header: "@@ -10,5 +12,8 @@",
            oldStart: 10,
            oldCount: 5,
            newStart: 12,
            newCount: 8,
            lines: [
                PCodeDiffLine(id: "l1", kind: .context, oldLineNumber: 10, newLineNumber: 12, text: "a"),
                PCodeDiffLine(id: "l2", kind: .added, oldLineNumber: nil, newLineNumber: 19, text: "b"),
            ]
        )
        let diff = PCodeFileDiff(path: "src/foo.swift", hunks: [hunk])
        #expect(PCodeDiffTheme.maxLineNumber(in: [diff]) == 19)

        let gapKey = PCodeDiffExpandedGapKey(fileID: diff.id, gapID: "gap-1")
        let staleKey = PCodeDiffExpandedGapKey(fileID: "src/removed.swift", gapID: "gap-stale")
        let expanded = [
            gapKey: [
                PCodeDiffLine(id: "g1", kind: .context, oldLineNumber: 1200, newLineNumber: 1205, text: "x"),
            ],
            staleKey: [
                PCodeDiffLine(id: "g2", kind: .context, oldLineNumber: 99_999, newLineNumber: 99_999, text: "stale"),
            ],
        ]
        #expect(PCodeDiffTheme.maxLineNumber(in: [diff], expandedGaps: expanded) == 1205)

        // Pure-deletion hunk where oldLineNumber > newLineNumber still drives the gutter width.
        let deletedHunk = PCodeDiffHunk(
            id: "h-del",
            header: "@@ -1000,5 +0,0 @@",
            oldStart: 1000,
            oldCount: 5,
            newStart: 0,
            newCount: 0,
            lines: [
                PCodeDiffLine(id: "d1", kind: .deleted, oldLineNumber: 1004, newLineNumber: nil, text: "gone"),
            ]
        )
        let deletedDiff = PCodeFileDiff(path: "src/deleted.swift", kind: .deleted, hunks: [deletedHunk])
        #expect(PCodeDiffTheme.maxLineNumber(in: [deletedDiff]) == 1004)
    }

    // MARK: - Two tabs: migration and entry points

    @Test func oldTabNamesMapOntoFilesAndActivity() {
        typealias Migration = PCodeInspectorTabMigration
        #expect(PCodeInspectorTab.allCases == [.files, .activity, .browser, .gui])
        #expect(Migration.migrate(rawValue: "changes") == Migration(tab: .files, fileFilter: .changed, viewerMode: .diff))
        #expect(Migration.migrate(rawValue: "files") == Migration(tab: .files, fileFilter: .all, viewerMode: .source))
        #expect(Migration.migrate(rawValue: "agents") == Migration(tab: .activity, activityFilter: .agents))
        #expect(Migration.migrate(rawValue: "commands") == Migration(tab: .activity, activityFilter: .commands))
        // The tree is a popup now; its old tab and anything unknown land on the default tab untouched.
        #expect(Migration.migrate(rawValue: "tree") == Migration(tab: .files))
        #expect(Migration.migrate(rawValue: "nonsense") == Migration(tab: .files))
        #expect(Migration.migrate(rawValue: "activity") == Migration(tab: .activity))
        // Every current raw value survives a round trip.
        for tab in PCodeInspectorTab.allCases where tab != .files {
            #expect(Migration.migrate(rawValue: tab.rawValue).tab == tab)
        }
    }

    @Test @MainActor func everyOpenPathBumpsTheRevealToken() {
        // The `/btw` card hides an open inspector and closes when this token moves,
        // so a request to show an already-open inspector must still bump it.
        let state = PCodeInspectorState()
        let opens: [(PCodeInspectorState) -> Void] = [
            { $0.selectTab(.activity) }, { $0.openChanges() }, { $0.openSource() },
            { $0.openAgent() }, { $0.openCommand() }, { $0.openBrowser() }, { $0.toggleExpanded() },
        ]
        for open in opens {
            state.close()
            let before = state.revealToken
            open(state)
            #expect(state.isOpen)
            #expect(state.revealToken != before)
            let again = state.revealToken
            open(state)
            #expect(state.revealToken != again)
        }
    }

    @Test @MainActor func onlyASplitInspectorReservesTrailingWidth() {
        // Peek and the usage panel center or anchor on the session, clear of this column.
        typealias Split = PCodeInspectorSplit<EmptyView>
        let wide: CGFloat = 1600
        let state = PCodeInspectorState()
        state.close()
        #expect(Split.reservedSplitWidth(state: state, in: wide, suppressInspector: false) == 0)

        state.selectTab(.activity)
        let column = PCodeInspectorState.clampedWidth(in: wide, fraction: state.splitFraction)
        #expect(Split.reservedSplitWidth(state: state, in: wide, suppressInspector: false)
            == column + PCodeChromeStyle.panelChannelWidth)
        #expect(Split.reservedSplitWidth(state: state, in: wide, suppressInspector: true) == 0)

        let narrow = PCodeInspectorState.splitMinContainerWidth - 1
        #expect(Split.reservedSplitWidth(state: state, in: narrow, suppressInspector: false) == 0)

        state.toggleExpanded()
        #expect(state.isExpanded)
        #expect(Split.reservedSplitWidth(state: state, in: wide, suppressInspector: false) == 0)
        state.close()
    }

    @Test @MainActor func restoreTabAppliesTheMigratedFilters() {
        let state = PCodeInspectorState()
        state.restoreTab(rawValue: "files")
        #expect(state.activeTab == .files)
        #expect(state.fileListFilter == .all)
        #expect(state.viewerMode == .source)

        state.restoreTab(rawValue: "commands")
        #expect(state.activeTab == .activity)
        #expect(state.activityFilter == .commands)
        // Filters the name says nothing about are left as they were.
        #expect(state.fileListFilter == .all)

        state.restoreTab(rawValue: "tree")
        #expect(state.activeTab == .files)
        #expect(state.fileListFilter == .all)
        #expect(state.activityFilter == .commands)

        state.restoreTab(rawValue: "changes")
        #expect(state.fileListFilter == .changed)
        #expect(state.viewerMode == .diff)
    }

    @Test @MainActor func entryPointsLandOnTheRightTabAndFilter() {
        let state = PCodeInspectorState()
        state.close()

        // A transcript read_file card: the source editor, whatever the list was showing.
        state.fileListFilter = .all
        state.openSource()
        #expect(state.isOpen)
        #expect(state.activeTab == .files)
        #expect(state.viewerMode == .source)
        #expect(state.fileListFilter == .all)

        // The sidebar or an edit card: the changed files as a diff.
        state.openChanges(filePath: "a.swift")
        #expect(state.activeTab == .files)
        #expect(state.fileListFilter == .changed)
        #expect(state.viewerMode == .diff)
        #expect(state.focusedFilePath == "a.swift")

        // Clicking the already-focused file bumps fileScrollToken so the diff re-scrolls.
        let beforeScrollToken = state.fileScrollToken
        state.openChanges(filePath: "a.swift")
        #expect(state.fileScrollToken == beforeScrollToken + 1)

        // Opening a single-edit scope also uncollapses that call's diff ID.
        state.collapsedFiles.insert("call-42")
        state.openChanges(filePath: "a.swift", scope: .singleEdit(callID: "call-42"))
        #expect(!state.collapsedFiles.contains("call-42"))

        // A command card, while the list is filtered to agents: the filter gives way.
        state.activityFilter = .agents
        let beforeRevealToken = state.activityRevealToken
        state.openCommand(callID: "c1")
        #expect(state.activeTab == .activity)
        #expect(state.activityFilter == .all)
        #expect(state.focusedCommandID == "c1")
        #expect(state.activityRevealToken == beforeRevealToken + 1)

        // Repeat click on the same command still bumps activityRevealToken.
        state.openCommand(callID: "c1")
        #expect(state.activityRevealToken == beforeRevealToken + 2)

        state.activityFilter = .commands
        state.openAgent(callID: "a1")
        #expect(state.activityFilter == .all)
        #expect(state.focusedAgentID == "a1")
        #expect(state.activityRevealToken == beforeRevealToken + 3)

        // A filter that already shows the kind is kept.
        state.activityFilter = .agents
        state.openAgent(callID: "a2")
        #expect(state.activityFilter == .agents)
    }

    @Test @MainActor func overviewActivityListClearsPriorCommandAndAnswerTargets() {
        let state = PCodeInspectorState()
        state.openCommand(callID: "worker:command")
        state.close()
        state.activityFilter = .agents
        state.openAgent(callID: nil)
        #expect(state.activeTab == .activity)
        #expect(state.activityFilter == .agents)
        #expect(state.focusedCommandID == nil)

        state.openAgent(callID: "waiting", focusAnswer: true)
        #expect(state.focusedAgentID == "waiting")
        state.openAgent(callID: nil)
        #expect(state.focusedAgentID == nil)
        #expect(state.pendingAnswerAgentID == nil)
    }

    @Test func eventTargetsResolveRegistryIDsToInspectorCalls() {
        let commands: [PCodeInspectorCommandItem] = [
            .init(id: "old", command: "old", sequence: 1, jobID: "j1"),
            .init(id: "call", command: "new", sequence: 2, jobID: "j1"),
            .init(id: "nested", parentCallID: "worker", command: "child", sequence: 3, jobID: "j1"),
            .init(id: "job:j12", command: "watched"),
        ]
        #expect(PCodeTranscriptEventTarget.command("j1", in: commands) == nil)
        #expect(PCodeTranscriptEventTarget.command("j1", in: Array(commands.dropFirst())) == "call")
        #expect(PCodeTranscriptEventTarget.command("j12", in: commands) == "job:j12")
        #expect(PCodeTranscriptEventTarget.command("", in: commands) == nil)

        let agents: [PCodeInspectorAgentItem] = [
            .init(id: "delegate", workerID: "w1", role: "worker", status: .waiting, sequence: 2),
            .init(id: "prior", workerID: "w1", role: "worker", status: .completed, sequence: 1),
        ]
        #expect(PCodeTranscriptEventTarget.worker("w1", in: agents) == nil)
        #expect(PCodeTranscriptEventTarget.worker("w1", in: [agents[0]])?.id == "delegate")
        #expect(PCodeTranscriptEventTarget.worker("w2", in: agents) == nil)
    }

    @Test func scheduleEventMatchesOnlyAnUnambiguousSessionSchedule() {
        let schedules = [
            PCodeSchedule(id: "a", title: "A", prompt: "check", sessionID: "one"),
            PCodeSchedule(id: "b", title: "B", prompt: "review", sessionID: "one"),
            PCodeSchedule(id: "c", title: "C", prompt: "review", runs: ["two"]),
        ]
        #expect(PCodeTranscriptEventTarget.schedule("review", sessionID: "one", in: schedules)?.id == "b")
        #expect(PCodeTranscriptEventTarget.schedule("edited", sessionID: "one", in: schedules) == nil)
        #expect(PCodeTranscriptEventTarget.schedule("review", sessionID: "two", in: schedules)?.id == "c")
        #expect(PCodeTranscriptEventTarget.schedule("deleted", sessionID: "two", in: schedules) == nil)
        #expect(PCodeTranscriptEventTarget.schedule("review", sessionID: nil, in: schedules) == nil)
    }

    @Test @MainActor func answerFocusDoesNotFollowOtherInspectorActions() {
        let state = PCodeInspectorState(windowWidth: 2000)
        state.openAgent(callID: "a", focusAnswer: true)
        #expect(state.pendingAnswerAgentID == "a")
        state.openAgent(callID: "a")
        #expect(state.pendingAnswerAgentID == nil)
        state.openAgent(callID: "a", focusAnswer: true)
        state.openCommand(callID: "c")
        #expect(state.pendingAnswerAgentID == nil)
    }

    @Test @MainActor func leavingTheFilesTabDismissesItsOverlays() {
        let state = PCodeInspectorState()
        state.isQuickOpenPresented = true
        state.isFileListDropdownPresented = true
        state.activeTab = .activity
        #expect(!state.isQuickOpenPresented)
        #expect(!state.isFileListDropdownPresented)

        state.activeTab = .files
        state.isFileListDropdownPresented = true
        state.close()
        #expect(!state.isFileListDropdownPresented)
    }

    @Test func fileListCollapsesBelowTheThreshold() {
        typealias Files = PCodeInspectorFiles
        #expect(Files.collapsesList(tabWidth: 320))
        #expect(Files.collapsesList(tabWidth: Files.listCollapseWidth - 1))
        #expect(!Files.collapsesList(tabWidth: Files.listCollapseWidth))

        // Wide enough: the column shows unless the user hid it.
        #expect(Files.showsListColumn(tabWidth: 600, showFileList: true))
        #expect(!Files.showsListColumn(tabWidth: 600, showFileList: false))
        // Too narrow: never a column, whatever the preference.
        #expect(!Files.showsListColumn(tabWidth: 380, showFileList: true))

        // About a third of the tab, within bounds, and the viewer keeps the larger share.
        #expect(Files.listWidth(tabWidth: Files.listCollapseWidth) == Files.minListWidth)
        #expect(Files.listWidth(tabWidth: 600) == 204)
        #expect(Files.listWidth(tabWidth: 2000) == Files.maxListWidth)
        for width in stride(from: Files.listCollapseWidth, through: 1600, by: 40) {
            #expect(width - Files.listWidth(tabWidth: width) >= 270)
        }
    }

    @Test func viewerModeFallsBackToSourceWithoutADiff() {
        typealias Files = PCodeInspectorFiles
        // Changed: Diff is always there (it is every changed file).
        #expect(Files.isDiffAvailable(filter: .changed, selectedFileHasDiff: false))
        #expect(Files.effectiveViewerMode(requested: .diff, filter: .changed, selectedFileHasDiff: false) == .diff)
        // All: only for a file that has changes in the scope.
        #expect(!Files.isDiffAvailable(filter: .all, selectedFileHasDiff: false))
        #expect(Files.effectiveViewerMode(requested: .diff, filter: .all, selectedFileHasDiff: false) == .source)
        #expect(Files.effectiveViewerMode(requested: .diff, filter: .all, selectedFileHasDiff: true) == .diff)
        #expect(Files.effectiveViewerMode(requested: .source, filter: .all, selectedFileHasDiff: true) == .source)

        #expect(Files.isEditStream(scope: .session, sessionMode: .stream))
        #expect(!Files.isEditStream(scope: .session, sessionMode: .files))
        #expect(!Files.isEditStream(scope: .branch, sessionMode: .stream))

        // The list header's one-click segments.
        #expect(Files.listSegment(filter: .changed, scope: .session) == .session)
        #expect(Files.listSegment(filter: .changed, scope: .singleEdit(callID: "c")) == .session)
        #expect(Files.listSegment(filter: .changed, scope: .branch) == .branch)
        #expect(Files.listSegment(filter: .all, scope: .branch) == .all)
        #expect(!Files.isEditStream(scope: .singleEdit(callID: "c"), sessionMode: .stream))
    }

    @Test func branchViewStateResolutionCoversLoadingErrorsAndNoBaseBranch() {
        // Before the first load completes, stay in loading state (never flash empty/not-a-repo/no-base).
        let initial = PCodeBranchViewState.resolve(
            hasLoadedGit: false,
            isLoadingGit: false,
            hasGitRepo: false,
            baseBranchName: nil,
            gitError: nil,
            requestedUncommittedOnly: false
        )
        #expect(initial.isLoading)
        #expect(!initial.isNotAGitRepo)
        #expect(!initial.lacksBaseBranch)
        #expect(!initial.effectiveUncommittedOnly)

        // Git error must not masquerade as lacksBaseBranch or isNotAGitRepo.
        let errored = PCodeBranchViewState.resolve(
            hasLoadedGit: true,
            isLoadingGit: false,
            hasGitRepo: true,
            baseBranchName: nil,
            gitError: "git diff failed",
            requestedUncommittedOnly: false
        )
        #expect(!errored.isLoading)
        #expect(!errored.isNotAGitRepo)
        #expect(!errored.lacksBaseBranch)
        #expect(!errored.effectiveUncommittedOnly)
        #expect(errored.gitError == "git diff failed")

        // Non-git folder.
        let nonGit = PCodeBranchViewState.resolve(
            hasLoadedGit: true,
            isLoadingGit: false,
            hasGitRepo: false,
            baseBranchName: nil,
            gitError: nil,
            requestedUncommittedOnly: false
        )
        #expect(!nonGit.isLoading)
        #expect(nonGit.isNotAGitRepo)
        #expect(!nonGit.lacksBaseBranch)

        // Git repo with no detected base branch forces effectiveUncommittedOnly.
        let noBase = PCodeBranchViewState.resolve(
            hasLoadedGit: true,
            isLoadingGit: false,
            hasGitRepo: true,
            baseBranchName: nil,
            gitError: nil,
            requestedUncommittedOnly: false
        )
        #expect(!noBase.isLoading)
        #expect(!noBase.isNotAGitRepo)
        #expect(noBase.lacksBaseBranch)
        #expect(noBase.effectiveUncommittedOnly)

        // Normal feature branch honors requestedUncommittedOnly.
        let fullBranch = PCodeBranchViewState.resolve(
            hasLoadedGit: true,
            isLoadingGit: false,
            hasGitRepo: true,
            baseBranchName: "main",
            gitError: nil,
            requestedUncommittedOnly: false
        )
        #expect(!fullBranch.lacksBaseBranch)
        #expect(!fullBranch.effectiveUncommittedOnly)
        #expect(fullBranch.baseBranchName == "main")

        let uncommitted = PCodeBranchViewState.resolve(
            hasLoadedGit: true,
            isLoadingGit: false,
            hasGitRepo: true,
            baseBranchName: "main",
            gitError: nil,
            requestedUncommittedOnly: true
        )
        #expect(!uncommitted.lacksBaseBranch)
        #expect(uncommitted.effectiveUncommittedOnly)
    }

    @Test func sourceModeAutoHidesFileListWhenViewingAFile() {
        typealias Files = PCodeInspectorFiles
        // Diff mode honors the general showFileList preference.
        #expect(Files.showsListColumn(
            tabWidth: 640, showFileList: true, viewerMode: .diff, hasOpenFile: true, showFileListInSource: false
        ))
        #expect(!Files.showsListColumn(
            tabWidth: 640, showFileList: false, viewerMode: .diff, hasOpenFile: true, showFileListInSource: true
        ))

        // Source mode with an open file auto-hides the permanent list column by default,
        // and pops it back open when showFileListInSource is toggled on.
        #expect(!Files.showsListColumn(
            tabWidth: 640, showFileList: true, viewerMode: .source, hasOpenFile: true, showFileListInSource: false
        ))
        #expect(Files.showsListColumn(
            tabWidth: 640, showFileList: true, viewerMode: .source, hasOpenFile: true, showFileListInSource: true
        ))

        // Source mode with no file open yet still honors showFileList so the user can pick one.
        #expect(Files.showsListColumn(
            tabWidth: 640, showFileList: true, viewerMode: .source, hasOpenFile: false, showFileListInSource: false
        ))

        // Narrow widths always collapse the column regardless of mode or toggle.
        #expect(!Files.showsListColumn(
            tabWidth: 380, showFileList: true, viewerMode: .source, hasOpenFile: true, showFileListInSource: true
        ))
    }

    @Test func pathBreadcrumbSplitsWorkspaceAndDirectoriesCleanly() {
        typealias Files = PCodeInspectorFiles
        let nested = Files.pathBreadcrumb(
            forDisplayPath: "app/macos/PCode/PCodeSidebarGrouping.swift",
            workspaceName: "pcode"
        )
        #expect(nested == Files.PathBreadcrumb(
            directories: ["pcode", "app", "macos", "PCode"],
            filename: "PCodeSidebarGrouping.swift"
        ))

        let topLevel = Files.pathBreadcrumb(forDisplayPath: "README.md", workspaceName: "pcode")
        #expect(topLevel == Files.PathBreadcrumb(directories: ["pcode"], filename: "README.md"))

        let dotRelative = Files.pathBreadcrumb(forDisplayPath: "./src/main.py", workspaceName: "pcode")
        #expect(dotRelative == Files.PathBreadcrumb(directories: ["pcode", "src"], filename: "main.py"))

        let absolute = Files.pathBreadcrumb(forDisplayPath: "/tmp/scratch/foo.swift", workspaceName: "pcode")
        #expect(absolute == Files.PathBreadcrumb(directories: ["tmp", "scratch"], filename: "foo.swift"))

        let empty = Files.pathBreadcrumb(forDisplayPath: "", workspaceName: "pcode")
        #expect(empty == Files.PathBreadcrumb(directories: [], filename: ""))
    }

    @Test func openTabsStripHidesForSingleOpenFile() {
        #expect(!PCodeSourceViewer.showsOpenTabsStrip(openBufferCount: 0))
        #expect(!PCodeSourceViewer.showsOpenTabsStrip(openBufferCount: 1))
        #expect(PCodeSourceViewer.showsOpenTabsStrip(openBufferCount: 2))
    }

    @Test @MainActor func overlayBottomInsetClampsToTrayAndPreservesMinOverlayHeight() {
        typealias Split = PCodeInspectorSplit<EmptyView>
        #expect(Split.minOverlayHeight == 200)
        // Terminal panes (or zero/negative tray measurements) keep full overlay height.
        #expect(Split.overlayBottomInset(trayHeight: 0, containerHeight: 700) == 0)
        #expect(Split.overlayBottomInset(trayHeight: -20, containerHeight: 700) == 0)
        // Standard native composer tray + strip stays completely uncovered.
        #expect(Split.overlayBottomInset(trayHeight: 148, containerHeight: 700) == 148)
        // Tall tray + trust notice + open bottom shell still preserves at least `minOverlayHeight`.
        #expect(Split.overlayBottomInset(trayHeight: 420, containerHeight: 500) == 300)
        // Very short container never produces a negative inset.
        #expect(Split.overlayBottomInset(trayHeight: 148, containerHeight: 180) == 0)

        #expect(PCodeInspectorOverlayBottomInsetKey.defaultValue == 0)
        var reduced: CGFloat = 0
        PCodeInspectorOverlayBottomInsetKey.reduce(value: &reduced) { 132 }
        PCodeInspectorOverlayBottomInsetKey.reduce(value: &reduced) { 96 }
        #expect(reduced == 132)
    }
}
