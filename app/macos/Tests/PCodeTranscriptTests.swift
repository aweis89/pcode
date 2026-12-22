import AppKit
import Combine
import Foundation
import Testing
@testable import Pcode

struct PCodeTranscriptTests {
    // MARK: - Typography Snapshot (AppKit NSFont)

    @Test func typographySnapshotResolvesWeightsAndMapsHeavyToExtraBold() {
        #expect(PCodeTypographySnapshot.jetBrainsPostScriptName(for: .regular, italic: false) == "JetBrainsMono-Regular")
        #expect(PCodeTypographySnapshot.jetBrainsPostScriptName(for: .medium, italic: false) == "JetBrainsMono-Medium")
        #expect(PCodeTypographySnapshot.jetBrainsPostScriptName(for: .semibold, italic: false) == "JetBrainsMono-SemiBold")
        #expect(PCodeTypographySnapshot.jetBrainsPostScriptName(for: .bold, italic: false) == "JetBrainsMono-Bold")
        #expect(PCodeTypographySnapshot.jetBrainsPostScriptName(for: .heavy, italic: false) == "JetBrainsMono-ExtraBold")
        #expect(PCodeTypographySnapshot.jetBrainsPostScriptName(for: .heavy, italic: true) == "JetBrainsMono-ExtraBoldItalic")
    }

    @Test func typographySnapshotLineHeightScalesCleanly() {
        let snap = PCodeTypographySnapshot(style: .sansAndMono, size: 14, weight: .medium, codeFamilyAvailable: false)
        #expect(snap.lineHeight() == 21)
        #expect(snap.proseNSFont().pointSize == 14)
        #expect(abs(snap.codeNSFont(scale: 0.92).pointSize - (14 * 0.92)) < 0.01)
    }

    // MARK: - Layout Engine (Virtualization, Pixel Rounding, Upward-Fling Anchoring)

    @Test func layoutEnginePrefixSumsAndBinarySearchVisibleRange() {
        var engine = PCodeTranscriptLayoutEngine(topPadding: 10, bottomPadding: 10, backingScale: 2)
        engine.reset(items: [
            (id: "a", estimatedHeight: 40.1, spacingAfter: 8), // rounds to 40.5
            (id: "b", estimatedHeight: 60.0, spacingAfter: 8),
            (id: "c", estimatedHeight: 80.0, spacingAfter: 8),
        ])

        #expect(engine.entries[0].yOffset == 10)
        #expect(engine.entries[0].height == 40.5)
        #expect(engine.entries[1].yOffset == 58.5)
        #expect(engine.entries[2].yOffset == 126.5)

        // Visible band hitting only item 1 ("b": 58.5...118.5)
        let r1 = engine.visibleRange(in: CGRect(x: 0, y: 60, width: 400, height: 50))
        #expect(r1 == 1..<2)

        // Visible band spanning items 0 and 1
        let r2 = engine.visibleRange(in: CGRect(x: 0, y: 20, width: 400, height: 60))
        #expect(r2 == 0..<2)
    }

    @Test func layoutEngineAnchorsScrollWhenItemAboveViewportResizes() {
        var engine = PCodeTranscriptLayoutEngine(topPadding: 0, bottomPadding: 0, backingScale: 2)
        engine.reset(items: [
            (id: "0", estimatedHeight: 50, spacingAfter: 10),
            (id: "1", estimatedHeight: 50, spacingAfter: 10),
            (id: "2", estimatedHeight: 50, spacingAfter: 10),
        ])

        // Viewport top is at y=120 (item 2). Item 0 (0...50) grows by +30pt.
        let result = engine.updateHeight(at: 0, measuredHeight: 80, viewportTop: 120, isPinnedToBottom: false)
        #expect(result.didGrow)
        #expect(result.scrollOriginDelta == 30)
        #expect(engine.entries[2].yOffset == 150)

        // When pinned to bottom, scrollOriginDelta is 0 (bottom pin takes over).
        let pinnedResult = engine.updateHeight(at: 0, measuredHeight: 100, viewportTop: 150, isPinnedToBottom: true)
        #expect(pinnedResult.scrollOriginDelta == 0)
    }

    @Test func layoutEngineTailRatchetPreventsStreamingShrinkBounce() {
        var engine = PCodeTranscriptLayoutEngine(topPadding: 0, bottomPadding: 0, backingScale: 2)
        let idx = engine.append(id: "tail", height: 90, spacingAfter: 8)
        engine.setTailRatchet(at: idx, active: true)

        // Attempting to shrink while streaming keeps height at 90.
        _ = engine.updateHeight(at: idx, measuredHeight: 72, viewportTop: 0, isPinnedToBottom: true)
        #expect(engine.entries[idx].height == 90)

        // Growing updates the ratchet to 110.
        _ = engine.updateHeight(at: idx, measuredHeight: 110, viewportTop: 0, isPinnedToBottom: true)
        #expect(engine.entries[idx].height == 110)

        // Releasing the ratchet allows final settled height.
        engine.setTailRatchet(at: idx, active: false)
        _ = engine.updateHeight(at: idx, measuredHeight: 84, viewportTop: 0, isPinnedToBottom: true)
        #expect(engine.entries[idx].height == 84)
    }

    @Test func layoutEngineHandlesLargeTranscriptScale() {
        var engine = PCodeTranscriptLayoutEngine(topPadding: 16, bottomPadding: 16, backingScale: 2)
        // Mirror the real 45 MB transcript scale (~9,000 items).
        let items = (0..<9_000).map { i in
            (id: "item-\(i)", estimatedHeight: CGFloat(28 + (i % 5) * 14), spacingAfter: CGFloat(6))
        }
        engine.reset(items: items)
        #expect(engine.entries.count == 9_000)

        let midY = engine.totalHeight * 0.5
        let visible = engine.visibleRange(in: CGRect(x: 0, y: midY, width: 800, height: 700))
        #expect(!visible.isEmpty)
        #expect(visible.count < 30)
    }

    // MARK: - Sticky-Bottom State Machine

    @Test func stickyBottomUnpinsOnUpwardScrollAndYieldsDuringLiveScroll() {
        var state = PCodeStickyBottomState()
        #expect(state.shouldProgrammaticallyPin)

        state.didStartLiveScroll()
        // Never programmatically write origin while a live scroll/momentum gesture is active.
        #expect(!state.shouldProgrammaticallyPin)

        state.didLiveScroll(distanceFromBottom: 40, movedUpward: true)
        #expect(state.mode == .userScrolledUp)

        state.didEndLiveScroll(distanceFromBottom: 40)
        #expect(state.mode == .userScrolledUp)
        #expect(!state.shouldProgrammaticallyPin)

        // Scrolling back within threshold re-pins on end.
        state.didStartLiveScroll()
        state.didEndLiveScroll(distanceFromBottom: 4)
        #expect(state.mode == .pinnedToBottom)
        #expect(state.shouldProgrammaticallyPin)
    }

    @Test func stickyBottomUnpinsOnSmallUpwardScrollAndOnlyRepinsMovingDown() {
        var state = PCodeStickyBottomState()

        // A short trackpad nudge inside the re-pin band still unpins and stays unpinned.
        state.didStartLiveScroll()
        state.didLiveScroll(distanceFromBottom: 4, movedUpward: true)
        #expect(state.mode == .userScrolledUp)
        state.didEndLiveScroll(distanceFromBottom: 4)
        #expect(state.mode == .userScrolledUp)

        // Scrolling back down into the band re-pins at gesture end.
        state.didStartLiveScroll()
        state.didLiveScroll(distanceFromBottom: 3, movedUpward: false)
        state.didEndLiveScroll(distanceFromBottom: 3)
        #expect(state.mode == .pinnedToBottom)

        // Same for small legacy wheel steps.
        state.didLegacyWheelScroll(distanceFromBottom: 3, movedUpward: true)
        #expect(state.mode == .userScrolledUp)
        state.didLegacyWheelScroll(distanceFromBottom: 6, movedUpward: true)
        #expect(state.mode == .userScrolledUp)
        state.didLegacyWheelScroll(distanceFromBottom: 0, movedUpward: false)
        #expect(state.mode == .pinnedToBottom)

        // Landing exactly on the bottom re-pins even when the move was upward (a clamp).
        state.unpinForUserAction()
        state.didLegacyWheelScroll(distanceFromBottom: 0, movedUpward: true)
        #expect(state.mode == .pinnedToBottom)
    }

    @Test @MainActor func userScrollUpIsNotPulledBackByStreaming() {
        for isLive in [true, false] {
            let theme = PCodeTranscriptTheme.make(background: .white, foreground: .black)
            let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
            scrollView.frame = CGRect(x: 0, y: 0, width: 640, height: 300)
            scrollView.layoutSubtreeIfNeeded()
            let doc = scrollView.transcriptDocumentView
            let clip = scrollView.contentView

            doc.beginStreamingTurn(prompt: "Stream a long answer")
            doc.beginStreamingMessage(id: "msg-1")
            for i in 0..<40 {
                doc.appendStreamingDelta("Paragraph \(i) with enough words to wrap a little.\n\n")
            }
            #expect(doc.stickyBottom.mode == .pinnedToBottom)

            // Scroll up a few points, as a slow trackpad drag or a smooth mouse wheel would.
            if isLive { doc.handleWillStartLiveScroll() }
            clip.scroll(to: CGPoint(x: 0, y: clip.bounds.origin.y - 4))
            doc.handleBoundsDidChange()
            if isLive { doc.handleDidEndLiveScroll() }
            #expect(doc.stickyBottom.mode == .userScrolledUp)

            let readingY = clip.bounds.origin.y
            for i in 0..<10 {
                doc.appendStreamingDelta("More streamed text \(i).\n\n")
            }
            #expect(abs(clip.bounds.origin.y - readingY) < 0.5)
            #expect(doc.stickyBottom.mode == .userScrolledUp)
        }
    }

    @Test @MainActor func overshootBounceBackDoesNotUnpin() {
        let theme = PCodeTranscriptTheme.make(background: .white, foreground: .black)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 640, height: 300)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        let clip = scrollView.contentView

        doc.beginStreamingTurn(prompt: "Stream a long answer")
        doc.beginStreamingMessage(id: "msg-1")
        for i in 0..<40 {
            doc.appendStreamingDelta("Paragraph \(i) with enough words to wrap a little.\n\n")
        }
        let bottomY = clip.bounds.origin.y

        // Flick past the bottom, then the elastic bounce moves the origin back up.
        doc.handleWillStartLiveScroll()
        clip.setBoundsOrigin(CGPoint(x: 0, y: bottomY + 30))
        doc.handleBoundsDidChange()
        clip.setBoundsOrigin(CGPoint(x: 0, y: bottomY + 10))
        doc.handleBoundsDidChange()
        #expect(doc.stickyBottom.mode == .pinnedToBottom)
        doc.handleDidEndLiveScroll()
        #expect(doc.stickyBottom.mode == .pinnedToBottom)
    }

    @Test func jumpToBottomShowsWhenScrolledAwayWithoutUnread() {
        var state = PCodeStickyBottomState()
        let viewport: CGFloat = 600
        let threshold = PCodeStickyBottomState.scrolledAwayThreshold(viewportHeight: viewport)
        #expect(threshold == 300)
        #expect(PCodeStickyBottomState.scrolledAwayThreshold(viewportHeight: 100) == 160)
        #expect(PCodeStickyBottomState.scrolledAwayThreshold(viewportHeight: 4000) == 480)

        // Pinned never shows it, however far the (gliding) origin is.
        #expect(!state.showsJumpToBottom(
            hasUnread: false, distanceFromBottom: 5000, viewportHeight: viewport, currentlyVisible: false))

        state.unpinForUserAction()
        #expect(!state.showsJumpToBottom(
            hasUnread: false, distanceFromBottom: 40, viewportHeight: viewport, currentlyVisible: false))
        #expect(state.showsJumpToBottom(
            hasUnread: false, distanceFromBottom: 301, viewportHeight: viewport, currentlyVisible: false))
        // Hysteresis: once shown, it stays until clearly back near the bottom.
        #expect(state.showsJumpToBottom(
            hasUnread: false, distanceFromBottom: 260, viewportHeight: viewport, currentlyVisible: true))
        #expect(!state.showsJumpToBottom(
            hasUnread: false, distanceFromBottom: 200, viewportHeight: viewport, currentlyVisible: true))
        // Unread content keeps the old rule: any unpinned distance shows it.
        #expect(state.showsJumpToBottom(
            hasUnread: true, distanceFromBottom: 20, viewportHeight: viewport, currentlyVisible: false))

        // A paused-away pane didn't scroll, so only unread content shows it.
        var paused = PCodeStickyBottomState()
        paused.didLeavePane()
        #expect(!paused.showsJumpToBottom(
            hasUnread: false, distanceFromBottom: 5000, viewportHeight: viewport, currentlyVisible: false))
        #expect(paused.showsJumpToBottom(
            hasUnread: true, distanceFromBottom: 50, viewportHeight: viewport, currentlyVisible: false))
    }

    @Test @MainActor func idleScrollToTopShowsJumpToBottomAndReturningHidesIt() {
        for isLive in [true, false] {
            let theme = PCodeTranscriptTheme.make(background: .white, foreground: .black)
            let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
            scrollView.frame = CGRect(x: 0, y: 0, width: 640, height: 300)
            scrollView.layoutSubtreeIfNeeded()
            let doc = scrollView.transcriptDocumentView
            let clip = scrollView.contentView
            let reducer = PCodeTranscriptEventReducer(documentView: doc)
            reducer.loadHistory(Self.sampleHistory(turns: 20))
            #expect(!doc.hasUnreadStreamingContent)
            #expect(!scrollView.isJumpToBottomVisible)
            let bottomY = clip.bounds.origin.y
            #expect(bottomY > 1000)

            // A small nudge up unpins but doesn't show the pill.
            if isLive { doc.handleWillStartLiveScroll() }
            clip.scroll(to: CGPoint(x: 0, y: bottomY - 20))
            doc.handleBoundsDidChange()
            #expect(doc.stickyBottom.mode == .userScrolledUp)
            #expect(!scrollView.isJumpToBottomVisible)

            // Scrolling to the top of an idle session shows it, mid-gesture included.
            clip.scroll(to: CGPoint(x: 0, y: 0))
            doc.handleBoundsDidChange()
            #expect(scrollView.isJumpToBottomVisible)
            if isLive { doc.handleDidEndLiveScroll() }
            #expect(scrollView.isJumpToBottomVisible)
            #expect(!doc.hasUnreadStreamingContent)

            // Scrolling back to the bottom hides it. Rows measured on the way changed the
            // document height, so aim at today's bottom rather than the one seen at load.
            if isLive { doc.handleWillStartLiveScroll() }
            let currentBottomY = PCodeStickyBottomState.bottomOriginY(
                documentHeight: doc.frame.height,
                clipHeight: clip.bounds.height,
                topInset: scrollView.contentInsets.top,
                bottomInset: scrollView.contentInsets.bottom)
            clip.scroll(to: CGPoint(x: 0, y: currentBottomY))
            doc.handleBoundsDidChange()
            if isLive { doc.handleDidEndLiveScroll() }
            #expect(doc.stickyBottom.mode == .pinnedToBottom)
            #expect(!scrollView.isJumpToBottomVisible)
        }
    }

    @Test @MainActor func jumpToBottomRefreshesWhenViewportGrowsWithoutScrolling() {
        let theme = PCodeTranscriptTheme.make(background: .white, foreground: .black)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 640, height: 300)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        let clip = scrollView.contentView
        let reducer = PCodeTranscriptEventReducer(documentView: doc)
        reducer.loadHistory(Self.sampleHistory(turns: 20))
        let bottomY = clip.bounds.origin.y

        // 260pt up from the bottom of a 300pt pane: past the 160pt threshold.
        clip.scroll(to: CGPoint(x: 0, y: bottomY - 260))
        doc.handleBoundsDidChange()
        #expect(doc.stickyBottom.mode == .userScrolledUp)
        #expect(scrollView.isJumpToBottomVisible)

        // A taller pane leaves the origin where it was but puts the reader 140pt from the
        // bottom, under the 210pt threshold's hysteresis floor: no scroll event, yet it hides.
        let originY = clip.bounds.origin.y
        scrollView.frame.size.height = 420
        scrollView.layoutSubtreeIfNeeded()
        #expect(abs(clip.bounds.origin.y - originY) < 0.5)
        #expect(!scrollView.isJumpToBottomVisible)
    }

    @Test func stickyBottomHandlesLegacyWheelAndUserActions() {
        var state = PCodeStickyBottomState()
        state.didLegacyWheelScroll(distanceFromBottom: 24, movedUpward: true)
        #expect(state.mode == .userScrolledUp)

        state.didLegacyWheelScroll(distanceFromBottom: 2, movedUpward: false)
        #expect(state.mode == .pinnedToBottom)

        state.unpinForUserAction()
        #expect(state.mode == .userScrolledUp)

        state.pinToBottom()
        #expect(state.mode == .pinnedToBottom)
    }

    @Test func stickyBottomOriginAccountsForContentInsets() {
        let bottomY = PCodeStickyBottomState.bottomOriginY(
            documentHeight: 2000,
            clipHeight: 600,
            topInset: 20,
            bottomInset: 40)
        #expect(bottomY == 1440)
        let dist = PCodeStickyBottomState.distanceFromBottom(
            clipOriginY: 1400,
            documentHeight: 2000,
            clipHeight: 600,
            topInset: 20,
            bottomInset: 40)
        #expect(dist == 40)
    }

    // MARK: - Model-Owned Cross-Item Selection

    @Test func crossItemSelectionExtractsNormalizedText() {
        let texts = ["First block text", "Second code block", "Third summary"]
        // Reversed drag (from item 2 offset 5 up to item 0 offset 6)
        let sel = PCodeTranscriptSelection(
            anchor: .init(itemIndex: 2, utf16Offset: 5),
            focus: .init(itemIndex: 0, utf16Offset: 6))

        #expect(sel.localRange(forItem: 0, utf16Length: texts[0].utf16.count) == NSRange(location: 6, length: 10))
        #expect(sel.localRange(forItem: 1, utf16Length: texts[1].utf16.count) == NSRange(location: 0, length: 17))
        #expect(sel.localRange(forItem: 2, utf16Length: texts[2].utf16.count) == NSRange(location: 0, length: 5))

        let extracted = sel.extractText(itemCount: texts.count) { texts[$0] }
        #expect(extracted == "block text\n\nSecond code block\n\nThird")
    }

    // MARK: - Bare TextKit 2 Block View

    @Test @MainActor func textKit2BlockMeasuresHeightAndFiltersLinks() {
        let view = PCodeTextKit2BlockView(frame: CGRect(x: 0, y: 0, width: 420, height: 100))
        let text = "Click https://example.com or file:///tmp/a.swift or file://evil.example/share or javascript:alert(1)"
        let nsText = text as NSString
        let httpsRange = nsText.range(of: "https://example.com")
        let fileRange = nsText.range(of: "file:///tmp/a.swift")
        let remoteFileRange = nsText.range(of: "file://evil.example/share")
        let jsRange = nsText.range(of: "javascript:alert(1)")
        let attr = NSMutableAttributedString(string: text)
        attr.addAttribute(.font, value: NSFont.systemFont(ofSize: 14), range: NSRange(location: 0, length: attr.length))
        attr.addAttribute(.link, value: URL(string: "https://example.com")!, range: httpsRange)
        attr.addAttribute(.link, value: URL(string: "file:///tmp/a.swift#L12")!, range: fileRange)
        attr.addAttribute(.link, value: URL(string: "file://evil.example/share")!, range: remoteFileRange)
        attr.addAttribute(.link, value: URL(string: "javascript:alert(1)")!, range: jsRange)

        let height = view.measureHeight(for: attr, width: 420)
        #expect(height > 14)
        view.frame.size.height = height

        // Offset at top-left should be 0 and have no link.
        #expect(view.utf16Offset(at: CGPoint(x: 1, y: 4)) == 0)
        #expect(view.linkURL(at: CGPoint(x: 1, y: 4)) == nil)

        // Clicking inside the https:// link returns it.
        if let httpsRect = view.boundingRect(forUTF16: httpsRange) {
            let mid = CGPoint(x: httpsRect.midX, y: httpsRect.midY)
            #expect(view.linkURL(at: mid) == URL(string: "https://example.com"))
        } else {
            Issue.record("Expected non-nil bounding rect for https link")
        }

        // Clicking inside the local file:// link returns it.
        if let fileRect = view.boundingRect(forUTF16: fileRange) {
            let mid = CGPoint(x: fileRect.midX, y: fileRect.midY)
            #expect(view.linkURL(at: mid) == URL(string: "file:///tmp/a.swift#L12"))
        } else {
            Issue.record("Expected non-nil bounding rect for file link")
        }

        // Remote file:// hosts and javascript: links are rejected.
        if let remoteRect = view.boundingRect(forUTF16: remoteFileRange) {
            let mid = CGPoint(x: remoteRect.midX, y: remoteRect.midY)
            #expect(view.linkURL(at: mid) == nil)
        } else {
            Issue.record("Expected non-nil bounding rect for remote file link")
        }
        if let jsRect = view.boundingRect(forUTF16: jsRange) {
            let mid = CGPoint(x: jsRect.midX, y: jsRect.midY)
            #expect(view.linkURL(at: mid) == nil)
        } else {
            Issue.record("Expected non-nil bounding rect for javascript link")
        }

        // Clicking past the end of the line (empty trailing margin) returns nil.
        #expect(view.linkURL(at: CGPoint(x: 415, y: 4)) == nil)
    }

    // MARK: - Markdown Parser & Attributed Prose Builder

    @Test func markdownSplitsProseCodeBlocksAndTables() {
        let md = """
        # Title

        Intro paragraph with `inline` code.

        ```swift
        let x = 42
        ```

        | Col A | Col B |
        | :--- | ---: |
        | one | 1 |
        | two | 2 |

        Closing paragraph.
        """

        let blocks = PCodeTranscriptMarkdown.parseBlocks(md)
        // Per-top-level-block splitting: heading, intro paragraph, code block, table, closing paragraph.
        #expect(blocks.count == 5)

        if case .prose(let p0, _, _, _) = blocks[0] {
            #expect(p0.contains("# Title"))
        } else {
            Issue.record("Expected heading prose block at index 0")
        }

        if case .prose(let p1, _, _, _) = blocks[1] {
            #expect(p1.contains("Intro paragraph"))
        } else {
            Issue.record("Expected intro prose block at index 1")
        }

        if case .codeBlock(let lang, let code, let fullCode, let chunkIdx, let total, _) = blocks[2] {
            #expect(lang == "swift")
            #expect(code == "let x = 42")
            #expect(fullCode == "let x = 42")
            #expect(chunkIdx == 0)
            #expect(total == 1)
        } else {
            Issue.record("Expected code block at index 2")
        }

        if case .table(let table) = blocks[3] {
            #expect(table.headers.map(\.plainText) == ["Col A", "Col B"])
            #expect(table.alignments == [.left, .right])
            #expect(table.rows.map { $0.map(\.plainText) } == [["one", "1"], ["two", "2"]])
        } else {
            Issue.record("Expected table block at index 3")
        }

        if case .prose(let p4, _, _, _) = blocks[4] {
            #expect(p4.contains("Closing paragraph."))
        } else {
            Issue.record("Expected prose block at index 4")
        }
    }

    @Test func markdownChunksLongCodeBlocksAt200LinesAndPreservesFullCopy() {
        let lines = (1...450).map { "line \($0)" }.joined(separator: "\n")
        let md = "```txt\n\(lines)\n```"
        let blocks = PCodeTranscriptMarkdown.parseBlocks(md)
        #expect(blocks.count == 3)
        if case .codeBlock(_, let chunk0, let full0, let idx0, let total0, _) = blocks[0] {
            #expect(idx0 == 0 && total0 == 3)
            #expect(chunk0.split(separator: "\n").count == 200)
            #expect(full0 == lines)
        } else {
            Issue.record("Expected chunked code block 0")
        }
        if case .codeBlock(_, _, let full2, let idx2, let total2, _) = blocks[2] {
            #expect(idx2 == 2 && total2 == 3)
            #expect(full2 == lines)
        } else {
            Issue.record("Expected chunked code block 2")
        }
    }

    @Test func markdownHandlesNestedCodeBlocksAndReferenceLinks() {
        let snap = PCodeTypographySnapshot(style: .sansAndMono, size: 14, weight: .medium, codeFamilyAvailable: false)
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let md = """
        - Item with nested code:

          ```swift
          let nested = true
          ```

        See [docs][ref1] for details.

        [ref1]: https://example.com/docs
        """
        let blocks = PCodeTranscriptMarkdown.parseBlocks(md)
        // The nested fence is split out of the list into its own indented code card.
        #expect(nestedSplitSummary(blocks) == [
            "prose(0,0):- Item with nested code:",
            "code(1,0) swift:let nested = true",
            "prose(0,0):See [docs][ref1] for details.",
        ])
        guard blocks.count == 3, case .prose(let paraMD, let paraRefs, _, _) = blocks[2] else {
            Issue.record("Expected list, code card, paragraph")
            return
        }
        let paraAttr = PCodeTranscriptMarkdown.attributedString(
            forProse: paraMD,
            referenceDefinitions: paraRefs,
            typography: snap,
            theme: theme)
        let str = paraAttr.string as NSString
        let docsRange = str.range(of: "docs")
        #expect(docsRange.location != NSNotFound)
        #expect(paraAttr.attribute(.link, at: docsRange.location, effectiveRange: nil) as? URL == URL(string: "https://example.com/docs"))
    }

    @Test func markdownSplitsNestedFenceOutOfOrderedListAndKeepsNumbering() {
        let md = """
        1. Install:
           ```bash
           brew install x
           ```
        2. Run it
        3. Done
        """
        let blocks = PCodeTranscriptMarkdown.parseBlocks(md)
        #expect(nestedSplitSummary(blocks) == [
            "prose(0,0):1. Install:",
            "code(1,0) bash:brew install x",
            "prose(0,0):2. Run it\n3. Done",
        ])
        guard blocks.count == 3, case .prose(let tail, let refs, let indent, _) = blocks[2] else { return }
        let attr = PCodeTranscriptMarkdown.attributedString(
            forProse: tail,
            referenceDefinitions: refs,
            indent: indent,
            typography: nestedSplitTypography,
            theme: nestedSplitTheme)
        #expect(attr.string.hasPrefix("2."))
        #expect(attr.string.contains("3."))
        if case .codeBlock(_, _, _, _, _, let codeIndent) = blocks[1] {
            #expect(codeIndent.leadingInset(typography: nestedSplitTypography) == PCodeMarkdownIndent.listMarkerWidth)
        }
    }

    @Test func markdownSplitsNestedFenceInNestedListAndContinuationAlignsWithCard() {
        let md = """
        - Outer
          - Inner:
            ```sh
            make
            ```
            Then more.
          - Sibling
        - Next
        """
        let blocks = PCodeTranscriptMarkdown.parseBlocks(md)
        #expect(nestedSplitSummary(blocks) == [
            "prose(0,0):- Outer",
            "prose(1,0):- Inner:",
            "code(2,0) sh:make",
            "prose(2,0):Then more.",
            "prose(1,0):- Sibling",
            "prose(0,0):- Next",
        ])
        guard blocks.count == 6,
              case .codeBlock(_, _, _, _, _, let codeIndent) = blocks[2],
              case .prose(let continuation, _, let proseIndent, _) = blocks[3]
        else { return }
        #expect(codeIndent.leadingInset(typography: nestedSplitTypography) == PCodeMarkdownIndent.listStep + PCodeMarkdownIndent.listMarkerWidth)
        // The continuation paragraph's text column is the code card's left edge.
        let attr = PCodeTranscriptMarkdown.attributedString(
            forProse: continuation,
            indent: proseIndent,
            typography: nestedSplitTypography,
            theme: nestedSplitTheme)
        let style = attr.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
        #expect(style?.headIndent == codeIndent.leadingInset(typography: nestedSplitTypography))
        #expect(style?.firstLineHeadIndent == codeIndent.leadingInset(typography: nestedSplitTypography))
    }

    @Test func markdownSplitOrderedListKeepsOneMarkerColumnAcrossSlicesAndCard() {
        let words = ["alpha", "bravo", "Install", "delta", "echo", "fox", "golf", "hotel", "india", "juliet", "kilo", "lima"]
        var lines: [String] = []
        for (i, word) in words.enumerated() {
            lines.append("\(i + 1). \(word)")
            if i == 2 {
                lines += ["   ```sh", "   x", "   ```"]
            }
        }
        // Default 14pt with a 12-item list (wider "12." column), and a 3-item list at 18pt
        // where even "3." plus the gap overflows the default 20pt column.
        let large = PCodeTypographySnapshot(style: .sansAndMono, size: 18, weight: .medium, codeFamilyAvailable: false)
        let cases: [(String, PCodeTypographySnapshot, [String])] = [
            (lines.joined(separator: "\n"), nestedSplitTypography, ["alpha", "Install", "delta", "lima"]),
            ("1. one\n2. two\n   ```sh\n   x\n   ```\n3. three", large, ["one", "two", "three"]),
        ]
        for (md, typography, needles) in cases {
            let blocks = PCodeTranscriptMarkdown.parseBlocks(md)
            guard let codeIndent = blocks.lazy.compactMap({ block -> PCodeMarkdownIndent? in
                if case .codeBlock(_, _, _, _, _, let indent) = block { return indent }
                return nil
            }).first else {
                Issue.record("Expected a code card")
                continue
            }
            let cardInset = codeIndent.leadingInset(typography: typography)
            var textIndents: [String: CGFloat] = [:]
            for case .prose(let markdown, let refs, let indent, _) in blocks {
                let attr = PCodeTranscriptMarkdown.attributedString(
                    forProse: markdown,
                    referenceDefinitions: refs,
                    indent: indent,
                    typography: typography,
                    theme: nestedSplitTheme)
                let str = attr.string as NSString
                for needle in needles where str.range(of: needle).location != NSNotFound {
                    let style = attr.attribute(.paragraphStyle, at: str.range(of: needle).location, effectiveRange: nil)
                        as? NSParagraphStyle
                    textIndents[needle] = style?.headIndent
                }
            }
            #expect(textIndents.count == needles.count)
            // Every slice's item text and the card share one content column.
            #expect(Set(textIndents.values).count == 1)
            #expect(textIndents.values.allSatisfy { $0 == cardInset })
            #expect(cardInset > PCodeMarkdownIndent.listMarkerWidth)
        }
    }

    @Test func markdownSettlerHoldsOpenNestedFenceOver200LinesUntilItCloses() {
        let body = (1...250).map { "line \($0)" }
        let md = "1. Big:\n   ```txt\n" + body.map { "   \($0)\n" }.joined() + "   ```\n2. after\n\n"
            + "> ```txt\n" + body.map { "> \($0)\n" }.joined() + "> ```\n\nDone."
        let finalBlocks = PCodeTranscriptMarkdown.parseBlocks(md)
        let settler = PCodeMarkdownSettler()
        var settled: [PCodeMarkdownBlock] = []
        var rewrites = 0
        // Line by line, each split mid-line, so partial lines are seen too.
        for line in md.split(separator: "\n", omittingEmptySubsequences: false).map({ $0 + "\n" }) {
            let mid = line.index(line.startIndex, offsetBy: line.count / 2)
            for piece in [String(line[..<mid]), String(line[mid...])] {
                settled += settler.append(piece)
                if Array(finalBlocks.prefix(settled.count)) != settled {
                    rewrites += 1
                }
            }
        }
        settled += settler.finish()
        #expect(rewrites == 0)
        let fullCode = body.joined(separator: "\n")
        let codeChunks = settled.compactMap { block -> (String, Int)? in
            if case .codeBlock(_, _, let full, _, let total, _) = block { return (full, total) }
            return nil
        }
        #expect(codeChunks.count == 4)
        #expect(codeChunks.allSatisfy { $0.0 == fullCode && $0.1 == 2 })
        #expect(PCodeTranscriptMarkdown.endsInOpenNestedFence("- x\n  ```sh\n  ls"))
        #expect(PCodeTranscriptMarkdown.endsInOpenNestedFence("> ```sh\n> ls"))
        #expect(!PCodeTranscriptMarkdown.endsInOpenNestedFence("- x\n  ```sh\n  ls\n  ```"))
        #expect(!PCodeTranscriptMarkdown.endsInOpenNestedFence("```sh\nls"))
    }

    @Test func markdownSplitterExpandsTabIndentation() {
        #expect(nestedSplitSummary(PCodeTranscriptMarkdown.parseBlocks(
            "1.\tInstall:\n\t```sh\n\tls\n\t```\n2.\tNext")) == [
            "prose(0,0):1.\tInstall:",
            "code(1,0) sh:ls",
            "prose(0,0):2.\tNext",
        ])
        #expect(nestedSplitSummary(PCodeTranscriptMarkdown.parseBlocks(
            "- a\n\t- b\n\t  ```sh\n\t  ls\n\t  ```\n\t  after")) == [
            "prose(0,0):- a",
            "prose(1,0):  - b",
            "code(2,0) sh:ls",
            "prose(2,0):after",
        ])
    }

    @Test func markdownSplitsNestedFenceInBlockquoteAndListInsideQuote() {
        let quote = """
        > Note:
        > ```js
        > a()
        > ```
        > after
        """
        let quoteBlocks = PCodeTranscriptMarkdown.parseBlocks(quote)
        #expect(nestedSplitSummary(quoteBlocks) == [
            "prose(0,1):Note:",
            "code(0,1) js:a()",
            "prose(0,1):after",
        ])
        if quoteBlocks.count == 3, case .prose(let after, _, let indent, _) = quoteBlocks[2] {
            let attr = PCodeTranscriptMarkdown.attributedString(
                forProse: after,
                indent: indent,
                typography: nestedSplitTypography,
                theme: nestedSplitTheme)
            #expect(attr.attribute(.pcodeBlockquoteDepth, at: 0, effectiveRange: nil) as? Int == 1)
        }

        let listInQuote = """
        > 1. First
        >    ```py
        >    p()
        >    ```
        > 2. Second
        """
        #expect(nestedSplitSummary(PCodeTranscriptMarkdown.parseBlocks(listInQuote)) == [
            "prose(0,1):1. First",
            "code(1,1) py:p()",
            "prose(0,1):2. Second",
        ])
    }

    @Test func markdownNestedFenceRightAfterMarkerKeepsMarkerAndIndentedCodeStaysInline() {
        let md = "1. ```sh\n   ls\n   ```\n2. b"
        #expect(nestedSplitSummary(PCodeTranscriptMarkdown.parseBlocks(md)) == [
            "prose(0,0):1.",
            "code(1,0) sh:ls",
            "prose(0,0):2. b",
        ])

        // Indented (non-fenced) code keeps the prose fallback, now on one block background.
        let indented = "- Item\n\n      indented code"
        let blocks = PCodeTranscriptMarkdown.parseBlocks(indented)
        #expect(blocks.count == 1)
        guard case .prose(let prose, let refs, let indent, _) = blocks.first else {
            Issue.record("Expected a single prose block")
            return
        }
        let attr = PCodeTranscriptMarkdown.attributedString(
            forProse: prose,
            referenceDefinitions: refs,
            indent: indent,
            typography: nestedSplitTypography,
            theme: nestedSplitTheme)
        let codeRange = (attr.string as NSString).range(of: "indented code")
        #expect(codeRange.location != NSNotFound)
        guard codeRange.location != NSNotFound else { return }
        #expect(attr.attribute(.pcodeCodeBlockFill, at: codeRange.location, effectiveRange: nil) != nil)
        #expect(attr.attribute(.backgroundColor, at: codeRange.location, effectiveRange: nil) == nil)
    }

    @Test func markdownSettlerStreamsSplitListBlocksWithoutRewritingSettledOnes() {
        let md = """
        Intro.

        1. Install:
           ```bash
           brew install x
           ```
           Then:
        2. Run
           ```sh
           x --go
           ```
        3. Done

        > ```js
        > a()
        > ```
        """
        let finalBlocks = PCodeTranscriptMarkdown.parseBlocks(md)
        let settler = PCodeMarkdownSettler()
        var settled: [PCodeMarkdownBlock] = []
        var rewrites = 0
        for ch in md {
            settled += settler.append(String(ch))
            // Every settled block must survive unchanged into the final parse.
            if Array(finalBlocks.prefix(settled.count)) != settled {
                rewrites += 1
            }
        }
        #expect(rewrites == 0)
        settled += settler.finish()
        #expect(settled == PCodeTranscriptMarkdown.parseBlocks(md))
        #expect(settled.filter { if case .codeBlock = $0 { return true } else { return false } }.count == 3)
    }

    @Test func markdownProseFiltersLinksRendersRawHTMLAndScalesHeadingInlineCode() {
        let snap = PCodeTypographySnapshot(style: .sansAndMono, size: 14, weight: .medium, codeFamilyAvailable: false)
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let md = """
        # Heading `codeInHeading`

        Visit [safe](https://example.com), [local](file:///repo/app.py#L10-L20), [localhost](file://localhost/repo/b.py#L3), [`submit()`](file:///repo/controller.py#L42), [remote](file://evil.example/share), [rel](file:relative.py), and [bad](javascript:alert(1)).

        > Quoted line

        <script>alert("x")</script>

        ---
        """
        let attr = PCodeTranscriptMarkdown.attributedString(forProse: md, typography: snap, theme: theme)
        let str = attr.string as NSString

        // Inline code inside H1 should scale larger than body size (14 * 1.42 * 0.92 ≈ 18.29pt).
        let codeRange = str.range(of: "codeInHeading")
        #expect(codeRange.location != NSNotFound)
        if let font = attr.attribute(.font, at: codeRange.location, effectiveRange: nil) as? NSFont {
            #expect(font.pointSize > 16)
        } else {
            Issue.record("Expected font on heading inline code")
        }
        #expect(attr.attribute(.pcodeInlineCodeFill, at: codeRange.location, effectiveRange: nil) != nil)

        // Safe https and local file links have .link; remote/relative file and javascript: links do not.
        let safeRange = str.range(of: "safe")
        let localRange = str.range(of: "local")
        let localhostRange = str.range(of: "localhost")
        let codeLinkRange = str.range(of: "submit()")
        let remoteRange = str.range(of: "remote")
        let relRange = str.range(of: "rel")
        let badRange = str.range(of: "bad")
        #expect(attr.attribute(.link, at: safeRange.location, effectiveRange: nil) as? URL == URL(string: "https://example.com"))
        #expect(attr.attribute(.link, at: localRange.location, effectiveRange: nil) as? URL == URL(string: "file:///repo/app.py#L10-L20"))
        #expect(attr.attribute(.link, at: localhostRange.location, effectiveRange: nil) as? URL == URL(string: "file://localhost/repo/b.py#L3"))
        #expect(attr.attribute(.link, at: codeLinkRange.location, effectiveRange: nil) as? URL == URL(string: "file:///repo/controller.py#L42"))
        // Links are marked by dedicated link colour alone; no permanent underline.
        #expect(attr.attribute(.underlineStyle, at: localRange.location, effectiveRange: nil) == nil)
        #expect(attr.attribute(.foregroundColor, at: localRange.location, effectiveRange: nil) as? NSColor == theme.linkColor)
        #expect(attr.attribute(.link, at: remoteRange.location, effectiveRange: nil) == nil)
        #expect(attr.attribute(.link, at: relRange.location, effectiveRange: nil) == nil)
        #expect(attr.attribute(.link, at: badRange.location, effectiveRange: nil) == nil)

        // Blockquote carries depth attribute.
        let quoteRange = str.range(of: "Quoted line")
        #expect(attr.attribute(.pcodeBlockquoteDepth, at: quoteRange.location, effectiveRange: nil) as? Int == 1)

        // Raw HTML is preserved as literal text.
        #expect(str.contains("<script>alert(\"x\")</script>"))
    }

    @Test func proseRhythmSpacesParagraphsAndBindsHeadingsToTheirSection() {
        let snap = PCodeTypographySnapshot(style: .sansAndMono, size: 14, weight: .medium, codeFamilyAvailable: false)
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let md = "Intro paragraph.\n\n## Section `code`\n\nBody text.\n\n##### Minor"
        let attr = PCodeTranscriptMarkdown.attributedString(forProse: md, typography: snap, theme: theme)
        let str = attr.string as NSString
        func style(_ needle: String) -> NSParagraphStyle? {
            attr.attribute(.paragraphStyle, at: str.range(of: needle).location, effectiveRange: nil) as? NSParagraphStyle
        }

        let body = style("Intro")
        #expect(body?.paragraphSpacing == 11)
        #expect(body?.lineBreakStrategy == [])
        #expect(body?.hyphenationFactor == 0)
        #expect(body?.minimumLineHeight == snap.lineHeight())

        let heading = style("Section")
        #expect(heading?.paragraphSpacingBefore == 20)
        #expect(heading?.paragraphSpacing == 6)
        // Tighter heading leading, still fixed (min == max) so inline code shares the baseline.
        #expect((heading?.minimumLineHeight ?? 0) < snap.lineHeight(scale: 1.26))
        #expect(heading?.minimumLineHeight == heading?.maximumLineHeight)

        // H5 is never smaller than body text.
        let minorFont = attr.attribute(.font, at: str.range(of: "Minor").location, effectiveRange: nil) as? NSFont
        #expect(minorFont?.pointSize == 14)
        #expect(style("Minor")?.paragraphSpacingBefore == 15)

    }

    @Test func withoutLigaturesKeepsCodeOperatorsLiteral() {
        // Bundled JetBrains Mono ligates `->` through `calt`; with it off, the glyphs match
        // the separate `-` and `>` glyphs.
        guard let font = NSFont(name: "JetBrainsMono-Regular", size: 13) else { return }
        func glyphs(_ text: String, _ font: NSFont) -> [CGGlyph] {
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font]))
            return (CTLineGetGlyphRuns(line) as? [CTRun] ?? []).flatMap { run in
                var out = [CGGlyph](repeating: 0, count: CTRunGetGlyphCount(run))
                CTRunGetGlyphs(run, CFRange(), &out)
                return out
            }
        }
        let plain = PCodeTypographySnapshot.withoutLigatures(font)
        let separate = glyphs("-", plain) + glyphs(">", plain)
        #expect(glyphs("->", plain) == separate)
        #expect(glyphs("->", font) != separate)
    }

    @Test func codeFontNeverLigatesOperatorsInBlocksAndDiffs() {
        // Diffs and code blocks use `codeNSFont`/`diffCodeNSFont` directly: `!=` must stay two glyphs.
        guard NSFont(name: "JetBrainsMono-Regular", size: 13) != nil else { return }
        let snap = PCodeTypographySnapshot(style: .sansAndMono, size: 14, weight: .regular, codeFamilyAvailable: true)
        func glyphs(_ text: String, _ font: NSFont) -> [CGGlyph] {
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font]))
            return (CTLineGetGlyphRuns(line) as? [CTRun] ?? []).flatMap { run in
                var out = [CGGlyph](repeating: 0, count: CTRunGetGlyphCount(run))
                CTRunGetGlyphs(run, CFRange(), &out)
                return out
            }
        }
        for font in [snap.codeNSFont(scale: snap.codeBlockScale), snap.diffCodeNSFont()] {
            #expect(glyphs("!=", font) == glyphs("!", font) + glyphs("=", font))
            #expect(glyphs("->", font) == glyphs("-", font) + glyphs(">", font))
        }
        // Cached, so rows asking on every layout get the same font back.
        #expect(snap.codeNSFont(scale: snap.codeBlockScale) === snap.codeNSFont(scale: snap.codeBlockScale))
    }

    @Test @MainActor func wrappedLineCountWrapsEachLineAndHalvesParagraphBreaks() {
        let count = PCodeTranscriptHeightEstimator.wrappedLineCount
        #expect(count("", 100, 40) == 1)
        #expect(count(String(repeating: "a", count: 100), 100, 40) == 1)
        #expect(count(String(repeating: "a", count: 101), 100, 40) == 2)
        // Short list items each take a line; a blank line adds about half of one.
        #expect(count("- one\n- two\n- three", 100, 40) == 3)
        #expect(count("first\n\nsecond", 100, 40) == 3)
        #expect(count(String(repeating: "line\n", count: 100), 100, 40) == 40)
        // A trailing newline adds nothing.
        #expect(count("x\n", 100, 40) == 1)
        #expect(count("first\n\nsecond\n", 100, 40) == 3)
        // Characters, not UTF-8 bytes: 100 Cyrillic letters fill one line, not two.
        #expect(count(String(repeating: "ж", count: 100), 100, 40) == 1)
        #expect(count(String(repeating: "ж", count: 101), 100, 40) == 2)
        // East Asian wide characters take two columns each.
        #expect(count(String(repeating: "漢", count: 50), 100, 40) == 1)
        #expect(count(String(repeating: "漢", count: 51), 100, 40) == 2)
        // One huge line stops at the cap.
        #expect(count(String(repeating: "a", count: 1_000_000), 100, 40) == 40)
    }

    /// Prose estimates used to assume 72 characters a line against a 114-character measure,
    /// so long sessions opened 3-10% too tall and the scroller drifted as rows measured.
    @Test @MainActor func proseHeightEstimateCentresOnTheMeasuredHeight() {
        let snap = PCodeTypography.shared.snapshot
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let doc = PCodeTranscriptDocumentView(typography: snap, theme: theme)
        doc.frame = CGRect(x: 0, y: 0, width: 1400, height: 600)
        let column = doc.columnMetrics(forAvailableWidth: doc.bounds.width)
        let sentence = "When the cache misses, the loader reads the file from disk, parses each record, "
            + "and stores the result so the next request returns quickly. "
        for repeats in [3, 8, 16] {
            let markdown = String(repeating: sentence, count: repeats).trimmingCharacters(in: .whitespaces)
            let attr = PCodeTranscriptMarkdown.attributedString(forProse: markdown, typography: snap, theme: theme)
            let view = PCodeTextKit2BlockView()
            let height = view.configure(
                attributedText: attr, width: column.proseWidth - PCodeProseRowView.textInsetX * 2)
            let measured = Int((height / snap.lineHeight()).rounded())
            let estimated = PCodeTranscriptHeightEstimator.wrappedLineCount(
                of: markdown, charsPerLine: doc.heightEstimator.charsPerLine(), cap: 40)
            #expect(abs(estimated - measured) <= max(1, measured / 7), "repeats \(repeats): \(estimated) vs \(measured)")
        }
        // A narrow pane fits fewer characters a line.
        let narrow = PCodeTranscriptDocumentView(typography: snap, theme: theme)
        narrow.frame = CGRect(x: 0, y: 0, width: 420, height: 600)
        #expect(narrow.heightEstimator.charsPerLine() < doc.heightEstimator.charsPerLine())
    }

    @Test func orderedListNumbersRightAlignAcrossDigitCounts() {
        let snap = PCodeTypographySnapshot(style: .sansAndMono, size: 14, weight: .medium, codeFamilyAvailable: false)
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let md = (1...10).map { "\($0). item \($0)" }.joined(separator: "\n")
        let attr = PCodeTranscriptMarkdown.attributedString(forProse: md, typography: snap, theme: theme)
        let str = attr.string as NSString
        func rightEdge(_ marker: String) -> (edge: CGFloat, tab: CGFloat)? {
            let range = str.range(of: marker + "\t")
            guard range.location != NSNotFound,
                  let style = attr.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle,
                  let font = attr.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont
            else { return nil }
            let width = (marker as NSString).size(withAttributes: [.font: font]).width
            return (style.firstLineHeadIndent + width, style.tabStops.first?.location ?? 0)
        }
        guard let nine = rightEdge("9."), let ten = rightEdge("10."), let one = rightEdge("1.") else {
            Issue.record("Expected ordered markers followed by a tab")
            return
        }
        #expect(abs(nine.edge - ten.edge) < 1)
        #expect(abs(one.edge - ten.edge) < 1)
        #expect(nine.tab == ten.tab)
        // Two-digit lists widen the marker column past the default.
        #expect(ten.tab > PCodeMarkdownIndent.listMarkerWidth)
        // Bullets keep the default marker column at the head indent.
        let bullets = PCodeTranscriptMarkdown.attributedString(forProse: "- a\n- b", typography: snap, theme: theme)
        let bulletStyle = bullets.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
        #expect(bulletStyle?.firstLineHeadIndent == 0)
        #expect(bulletStyle?.tabStops.first?.location == PCodeMarkdownIndent.listMarkerWidth)
    }

    @Test func nestedTableRendersAsTabAlignedGridWithHeaderRule() {
        let snap = PCodeTypographySnapshot(style: .sansAndMono, size: 14, weight: .medium, codeFamilyAvailable: false)
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let md = "- Results:\n\n  | Name | Count |\n  | --- | ---: |\n  | alpha | 10 |\n  | b | 2 |"
        let attr = PCodeTranscriptMarkdown.attributedString(forProse: md, typography: snap, theme: theme)
        let str = attr.string as NSString
        #expect(str.contains("Name\tCount"))
        #expect(str.contains("alpha\t10"))
        #expect(!str.contains("|"))
        let header = str.range(of: "Name")
        #expect(attr.attribute(.pcodeTableHeaderRule, at: header.location, effectiveRange: nil) != nil)
        #expect(attr.attribute(.pcodeTableHeaderRule, at: str.range(of: "alpha").location, effectiveRange: nil) == nil)
        let style = attr.attribute(.paragraphStyle, at: str.range(of: "alpha").location, effectiveRange: nil) as? NSParagraphStyle
        // The right-aligned column anchors on a right tab past the first column.
        #expect(style?.tabStops.count == 1)
        #expect(style?.tabStops.first?.alignment == .right)
        #expect((style?.tabStops.first?.location ?? 0) > (style?.headIndent ?? 0))
    }

    @Test func transcriptRowSpacingSeparatesParagraphsAndLiftsHeadings() {
        #expect(PCodeTranscriptMarkdown.topLevelHeadingLevel(.prose(markdown: "## Title")) == 2)
        #expect(PCodeTranscriptMarkdown.topLevelHeadingLevel(.prose(markdown: "Title\n===")) == 1)
        #expect(PCodeTranscriptMarkdown.topLevelHeadingLevel(.prose(markdown: "#hashtag")) == nil)
        #expect(PCodeTranscriptMarkdown.topLevelHeadingLevel(.prose(markdown: "Plain text")) == nil)
        // A setext underline inside a list item makes a heading in the item, not the block.
        #expect(PCodeTranscriptMarkdown.topLevelHeadingLevel(.prose(markdown: "- item\n  ---")) == nil)
        #expect(PCodeTranscriptMarkdown.topLevelHeadingLevel(.prose(markdown: "> quote\n> ===")) == nil)

        let turns = [
            PCodePeekTurn(
                id: 0, prompt: "q",
                blocks: [.markdown(id: 0, text: "One.\n\nTwo.\n\n## Section\n\nThree.")],
                status: .running, side: false),
        ]
        let items = PCodeTranscriptItem.flatten(turns: turns)
        let prose = items.filter { if case .prose = $0.payload { return true } else { return false } }
        #expect(prose.map(\.spacingAfter).prefix(3) == [12, 21, 6])
    }

    @Test func inlineCodePillHugsGlyphsInsideItsLine() {
        let font = NSFont.monospacedSystemFont(ofSize: 12.88, weight: .regular)
        let line = CGRect(x: 0, y: 40, width: 200, height: 20)
        let span = PCodeTextLayoutFragment.inlineCodePillSpan(font: font, baseline: 56, lineBounds: line)
        #expect(span.minY > line.minY)
        #expect(span.minY + span.height <= line.maxY)
        #expect(span.height < line.height - 2)
    }

    // MARK: - Syntax Highlighter

    @Test func syntaxHighlighterNormalizesLanguagesAndTokenizesSwift() async {
        #expect(PCodePrismSyntaxHighlighter.normalizeLanguage("py") == "python")
        #expect(PCodePrismSyntaxHighlighter.normalizeLanguage("TS") == "typescript")
        #expect(PCodePrismSyntaxHighlighter.normalizeLanguage("sh") == "bash")
        #expect(PCodePrismSyntaxHighlighter.normalizeLanguage(nil) == "plain")

        let code = "let count = 42 // answer"
        let tokens = await PCodePrismSyntaxHighlighter.shared.tokenize(code: code, language: "swift")
        let reconstructed = tokens.map(\.content).joined()
        #expect(reconstructed == code)
        #expect(tokens.contains { $0.kind == .keyword })
        #expect(tokens.contains { $0.kind == .comment })
        #expect(PCodePrismSyntaxHighlighter.shared.cachedTokens(code: code, language: "swift") == tokens)

        let pyTokens = await PCodePrismSyntaxHighlighter.shared.tokenize(code: "def greet(name):\n    return f'hi {name}'", language: "py")
        #expect(pyTokens.contains { $0.kind == .keyword })
    }

    @Test @MainActor func textKit2PastEndOfLineClickOnParagraphTwoDoesNotOverflow() {
        let view = PCodeTextKit2BlockView(frame: CGRect(x: 0, y: 0, width: 420, height: 120))
        let attr = NSAttributedString(
            string: "First paragraph\nSecond line 😀",
            attributes: [.font: NSFont.systemFont(ofSize: 14)])
        let h = view.measureHeight(for: attr, width: 420)
        view.frame.size.height = h

        // Clicking far past the right edge of paragraph 2 must clamp cleanly to end of line 2 (no Int.max overflow).
        let offset = view.utf16Offset(at: CGPoint(x: 410, y: h - 4))
        #expect(offset == (attr.string as NSString).length)

        // Clicking far past the right edge of paragraph 1 must clamp to end of paragraph 1 (15), not end of document.
        let p1Offset = view.utf16Offset(at: CGPoint(x: 410, y: 4))
        #expect(p1Offset == 15)
    }

    // MARK: - Rich Block Document View Mounting & Selection

    @Test @MainActor func tableClicksReachTheCellUnderThemInEveryRowAndColumn() throws {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 400)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        func cell(_ text: String) -> PCodeMarkdownTableCell { PCodeMarkdownTableCell(markdown: text, plainText: text) }
        let urls = (0..<3).map { r in (0..<3).map { c in "https://r\(r)c\(c).example.com" } }
        let table = PCodeMarkdownTable(
            headers: [cell("A"), cell("B"), cell("C")],
            alignments: [.left, .left, .left],
            rows: urls.map { $0.map(cell) })
        doc.setItems([PCodeTranscriptItem(id: "table", payload: .table(table), spacingAfter: 10)], pinToBottom: false)
        scrollView.layoutSubtreeIfNeeded()
        let frame = try #require(doc.subviews.compactMap { $0 as? PCodeTableBlockView }.first).frame

        var found: [String: CGPoint] = [:]
        for y in stride(from: frame.minY, to: frame.maxY, by: 2) {
            for x in stride(from: frame.minX, to: frame.maxX, by: 4) {
                let point = CGPoint(x: x, y: y)
                if let url = doc.linkURL(at: point)?.absoluteString, found[url] == nil { found[url] = point }
            }
        }
        #expect(Set(found.keys) == Set(urls.flatMap { $0 }))
        // A click on the middle cell's link selects from that cell, not the last row's or column's.
        let middle = try #require(found[urls[1][1]])
        let lines = table.plainText.components(separatedBy: "\n")
        // Past the header line and body row 0, then row 1's first cell and its tab.
        let middleStart = (lines[0] as NSString).length + 1 + (lines[1] as NSString).length + 1
            + (urls[1][0] as NSString).length + 1
        let offset = try #require(doc.selectionPosition(at: middle)?.utf16Offset)
        #expect(offset >= middleStart && offset <= middleStart + (urls[1][1] as NSString).length)
    }

    @Test func tableColumnsHugThenFillThenScroll() {
        // Three columns: a long sentence, a shorter one, a short label.
        let metrics = PCodeTableMetrics(
            cellWidths: [[40, 60, 40], [900, 300, 80], [500, 320, 70]],
            wordWidths: [70, 60, 50],
            readableWidth: 120)
        let gaps = PCodeTableMetrics.columnGap * 2
        #expect(metrics.contentWidths == [900, 320, 80])
        #expect(metrics.minimumWidths == [120, 120, 80])

        // Room for everything: columns keep their content width, with no stretching.
        #expect(metrics.columnWidths(fitting: 4000) == [900, 320, 80])
        // Nearly full: stretched to the row, so the table's edge isn't ragged.
        let stretched = metrics.columnWidths(fitting: 1500)
        #expect(stretched.reduce(0, +) + gaps == 1500)
        #expect(zip(stretched, metrics.contentWidths).allSatisfy { $0 >= $1 })

        // Wrapping: the row is filled exactly, nothing drops below its minimum, the short
        // label column keeps its content width, and the wordiest column gets the most room.
        #expect(metrics.fits(in: 560))
        let fitted = metrics.columnWidths(fitting: 560)
        #expect(fitted.reduce(0, +) + gaps == 560)
        #expect(zip(fitted, metrics.minimumWidths).allSatisfy { $0 >= $1 })
        #expect(fitted[0] > fitted[1] && fitted[1] > fitted[2])

        // Too narrow even for the minimums: they are kept and the table scrolls.
        #expect(!metrics.fits(in: 300))
        #expect(metrics.columnWidths(fitting: 300) == metrics.minimumWidths)

        // A long word may hold its column open, but only up to twice the readable width.
        let url = PCodeTableMetrics(cellWidths: [[800]], wordWidths: [800], readableWidth: 120)
        #expect(url.minimumWidths == [240])
    }

    @Test @MainActor func tablesKeepTheProseMeasureOrSnapToTheWideEdge() throws {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 2400, height: 900)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        let column = doc.columnMetrics(forAvailableWidth: doc.bounds.width)
        func cell(_ text: String) -> PCodeMarkdownTableCell { PCodeMarkdownTableCell(markdown: text, plainText: text) }
        func item(_ id: String, columns: Int, text: String) -> PCodeTranscriptItem {
            let table = PCodeMarkdownTable(
                headers: (0..<columns).map { cell("Column \($0)") },
                alignments: Array(repeating: .natural, count: columns),
                rows: [(0..<columns).map { _ in cell(text) }])
            return PCodeTranscriptItem(id: id, payload: .table(table), spacingAfter: 10)
        }
        let sentence = "The loader reads the file from disk and parses each record before it returns."
        doc.setItems([
            item("small", columns: 2, text: "ok"),
            item("wrapping", columns: 3, text: sentence),
            item("crowded", columns: 6, text: sentence),
            PCodeTranscriptItem(id: "prose", payload: .prose(markdown: "After.", referenceDefinitions: "", copyMarkdown: nil), spacingAfter: 10),
        ], pinToBottom: false)
        scrollView.layoutSubtreeIfNeeded()

        // Tables that fit the prose measure stay on it, wrapping their cells if need be;
        // one that cannot takes the whole wide measure, never a width in between.
        #expect(doc.rowSpan(at: 0).width == column.proseWidth)
        #expect(doc.rowSpan(at: 1).width == column.proseWidth)
        #expect(doc.rowSpan(at: 2).width == column.wideWidth)
        #expect(Set((0..<4).map { doc.rowSpan(at: $0).x }).count == 1)

        // A small table hugs its content; a wrapping one fills its row to the edge.
        let grids = doc.subviews.compactMap { $0 as? PCodeTableBlockView }
            .sorted { $0.frame.minY < $1.frame.minY }
            .map { $0.scrollView.documentView?.frame.width ?? 0 }
        try #require(grids.count == 3)
        #expect(grids[0] < column.proseWidth / 2)
        #expect(grids[1] == column.proseWidth)
        #expect(grids[2] >= column.wideWidth)
    }

    @Test func unalignedNumericTableColumnsAlignRight() {
        func cell(_ text: String) -> PCodeMarkdownTableCell { PCodeMarkdownTableCell(markdown: text, plainText: text) }
        let table = PCodeMarkdownTable(
            headers: ["Step", "Time", "Share", "Note", "Count", "Micro", "Bounds", "Sci"].map(cell),
            alignments: Array(repeating: .natural, count: 4) + [.left] + Array(repeating: .natural, count: 3),
            rows: [
                ["parse", "12.5 ms", "41%", "3 retries", "7", "150 μs", ">= 100", ".5"].map(cell),
                ["load", "~1,204 ms", "-2.5%", "", "12", "—", "<= 50 ms", "1e-5"].map(cell),
                ["sync", "—", "± 0.5%", "ok", "19", "4.2 MB/s", "2.5E+6", "-"].map(cell),
            ])
        // Numbers (with signs, comparators, scientific notation, known units and dash placeholders)
        // go right; words, mixed text and a column the Markdown aligned itself are left alone.
        #expect(PCodeTableBlockView.resolvedAlignments(table, colCount: 8) == [
            .left, .right, .right, .left, .left, .right, .right, .right,
        ])

        // Non-numeric strings that start with digits (semver, IPv4, lists, ordinals, short words)
        // and columns containing only placeholder dashes must stay left-aligned.
        let falsePositives = PCodeMarkdownTable(
            headers: ["Ver", "IP", "List", "Ord", "Status", "Dashes"].map(cell),
            alignments: Array(repeating: .natural, count: 6),
            rows: [
                ["1.2.3", "192.168.1.1", "1 2 3", "1st", "200 OK", "—"].map(cell),
                ["2.0.1", "10.0.0.1", "4 5 6", "2nd", "3 PRs", "-"].map(cell),
            ])
        #expect(PCodeTableBlockView.resolvedAlignments(falsePositives, colCount: 6) == Array(repeating: .left, count: 6))
    }

    @Test func tableMetricsHandlesRaggedRowsLargeTablesAndRenderedWordWidths() throws {
        // Ragged rows should not crash and still compute content widths safely.
        let ragged = PCodeTableMetrics(cellWidths: [[100], [50, 200]], wordWidths: [40, 40], readableWidth: 120)
        #expect(ragged.contentWidths == [100, 200])

        // Partial final step: column 0 is only ~5pt shy of unwrapping across 3 rows while
        // column 1 only reaches its widest cell in 1 row, so a <6pt step should finish unwrapping.
        let nearFit = PCodeTableMetrics(
            cellWidths: [[203, 60], [203, 60], [203, 60], [60, 140]],
            wordWidths: [60, 60],
            readableWidth: 100)
        let widths = nearFit.columnWidths(fitting: 360)
        #expect(widths.reduce(0, +) + PCodeTableMetrics.columnGap == 360)
        #expect(widths[0] == 203)

        // Large 10-column x 200-row table balances cleanly and preserves width invariants.
        let largeRows: [[CGFloat]] = (0..<200).map { (r: Int) -> [CGFloat] in
            (0..<10).map { (c: Int) -> CGFloat in
                let value = 120 + ((r * 17 + c * 53) % 420)
                return CGFloat(value)
            }
        }
        let large = PCodeTableMetrics(
            cellWidths: largeRows,
            wordWidths: Array(repeating: 60, count: 10),
            readableWidth: 90)
        let target: CGFloat = 1400
        let balanced = large.columnWidths(fitting: target)
        #expect(balanced.reduce(0, +) + PCodeTableMetrics.columnGap * 9 == target)
        #expect(zip(balanced, large.minimumWidths).allSatisfy { $0 >= $1 })

        // Rendered word width (not UTF-16 length) drives wordWidths, and space-free CJK prose
        // stays breakable so it does not inflate minimumWidths past readableWidth.
        let snap = PCodeTypographySnapshot(style: .sansAndMono, size: 14, weight: .medium, codeFamilyAvailable: false)
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let narrowVsWide = PCodeMarkdownTable(
            headers: [PCodeMarkdownTableCell(markdown: "Col", plainText: "Col")],
            alignments: [.natural],
            rows: [[PCodeMarkdownTableCell(markdown: "iiiiiiiiii `WWWWWWWW`", plainText: "iiiiiiiiii WWWWWWWW")]])
        let onlyWide = PCodeMarkdownTable(
            headers: [PCodeMarkdownTableCell(markdown: "Col", plainText: "Col")],
            alignments: [.natural],
            rows: [[PCodeMarkdownTableCell(markdown: "`WWWWWWWW`", plainText: "WWWWWWWW")]])
        let mMixed = try #require(PCodeTableBlockView.metrics(table: narrowVsWide, typography: snap, theme: theme))
        let mWide = try #require(PCodeTableBlockView.metrics(table: onlyWide, typography: snap, theme: theme))
        #expect(mMixed.wordWidths[0] >= mWide.wordWidths[0])

        let cjk = PCodeMarkdownTable(
            headers: [PCodeMarkdownTableCell(markdown: "説明", plainText: "説明")],
            alignments: [.natural],
            rows: [[PCodeMarkdownTableCell(
                markdown: "データベースの設定と接続プールをすべて確認してから実行してください",
                plainText: "データベースの設定と接続プールをすべて確認してから実行してください")]])
        let mCjk = try #require(PCodeTableBlockView.metrics(table: cjk, typography: snap, theme: theme))
        #expect(mCjk.minimumWidths[0] <= mCjk.readableWidth)
    }

    @Test @MainActor func tablePreferredWidthTracksItemDepthWithoutStaleCache() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 2400, height: 900)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        func cell(_ text: String) -> PCodeMarkdownTableCell { PCodeMarkdownTableCell(markdown: text, plainText: text) }
        // Three wrapping columns fit the unindented prose width, so depth 0 stays on prose.
        // At deeper nesting the remaining prose width shrinks below 3 * readableWidth + gaps,
        // so naturalWidth must re-evaluate against the new indent even with the same revision.
        let sentence = "The loader reads the file from disk and parses each record before it returns."
        let table = PCodeMarkdownTable(
            headers: (0..<3).map { cell("Col \($0)") },
            alignments: Array(repeating: .natural, count: 3),
            rows: [(0..<3).map { _ in cell(sentence) }])
        let rootItem = PCodeTranscriptItem(id: "depth-tbl", payload: .table(table), spacingAfter: 10)
        #expect(doc.naturalWidth(for: rootItem) == 0)
        let nestedItem = rootItem.withDepth(30)
        #expect(nestedItem.revision == rootItem.revision)
        #expect(doc.naturalWidth(for: nestedItem) > 0)
    }

    @Test @MainActor func tableCellsOpenLinksAndSelectPartOfTheirText() throws {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 400)
        let window = NSWindow(contentRect: scrollView.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = scrollView
        defer { window.contentView = nil }
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        let url = "https://example.com/projects/p/traces/6e8cd9552321891446b5a2c549a58f19?view=spans&span=59bbbde9f9972628f30e278846c0fe99"
        let table = PCodeMarkdownTable(
            headers: [],
            alignments: [.left, .left],
            rows: [[PCodeMarkdownTableCell(markdown: url, plainText: url),
                    PCodeMarkdownTableCell(markdown: "alpha beta", plainText: "alpha beta")]])
        doc.setItems([PCodeTranscriptItem(id: "table", payload: .table(table), spacingAfter: 10)], pinToBottom: false)
        scrollView.layoutSubtreeIfNeeded()
        let tableView = try #require(doc.subviews.compactMap { $0 as? PCodeTableBlockView }.first)
        let origin = tableView.frame.origin

        // The URL wraps inside its cell; both its first and its last row open the full link.
        let firstLine = CGPoint(x: origin.x + 16, y: origin.y + 12)
        #expect(doc.linkURL(at: firstLine)?.absoluteString == url)
        let cellBottom = CGPoint(x: origin.x + 16, y: tableView.frame.maxY - 12)
        #expect(doc.linkURL(at: cellBottom)?.absoluteString == url)

        // Find where "alpha" starts and ends in the second cell, then drag across just that word.
        let start = (url as NSString).length + 1
        let y = origin.y + 12
        let xs = stride(from: origin.x, to: tableView.frame.maxX, by: 1)
        let startX = try #require(xs.first { doc.selectionPosition(at: CGPoint(x: $0, y: y))?.utf16Offset == start })
        let endX = try #require(xs.first { doc.selectionPosition(at: CGPoint(x: $0, y: y))?.utf16Offset == start + 5 })
        func send(_ type: NSEvent.EventType, _ x: CGFloat) throws {
            let event = try #require(NSEvent.mouseEvent(
                with: type, location: doc.convert(CGPoint(x: x, y: y), to: nil), modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            switch type {
            case .leftMouseDown: doc.mouseDown(with: event)
            case .leftMouseDragged: doc.mouseDragged(with: event)
            default: doc.mouseUp(with: event)
            }
        }
        try send(.leftMouseDown, startX)
        try send(.leftMouseDragged, endX)
        try send(.leftMouseUp, endX)
        #expect(doc.selectedPlainText() == "alpha")
        // Drawing a partial selection inside a cell must not trip over the layout.
        let rep = try #require(tableView.bitmapImageRepForCachingDisplay(in: tableView.bounds))
        tableView.cacheDisplay(in: tableView.bounds, to: rep)
    }

    @Test @MainActor func copiedSubAgentReportCodeUsesRealNewlines() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 600)
        scrollView.layoutSubtreeIfNeeded()
        let call = PCodePeekToolCall(
            id: 1, name: "delegate_task", detail: "worker · fix", failed: false,
            elapsedSeconds: 3, command: "", output: "Run:\n\n```sh\nmake lint\nmake test\n```")
        let doc = scrollView.transcriptDocumentView
        doc.setItems([PCodeTranscriptItem(id: "call-1", payload: .tool(call, isExpanded: true), spacingAfter: 5)],
                     pinToBottom: false)

        doc.selectAll(nil)
        let copied = doc.selectedPlainText()
        #expect(copied.contains("make lint\nmake test"))
        #expect(!copied.contains("\u{2028}"))
    }

    @Test @MainActor func documentViewMountsRichBlocksAndExtractsSelection() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 600)
        scrollView.layoutSubtreeIfNeeded()

        let longCode = (1...205).map { "row_\($0)" }.joined(separator: "\n")
        let turns = [
            PCodePeekTurn(
                id: 0,
                prompt: "Show me a snippet and a table",
                blocks: [
                    .markdown(id: 0, text: """
                    Here is code:

                    ```swift
                    \(longCode)
                    ```

                    | Key | Val |
                    | --- | --- |
                    | **a** | 1 |
                    """),
                    .tool(PCodePeekToolCall(
                        id: 1,
                        name: "read_file",
                        detail: "app/macos/PCode/PCodePeek.swift",
                        failed: false,
                        elapsedSeconds: 0.2,
                        command: "")),
                ],
                status: .running,
                side: false),
        ]

        let items = PCodeTranscriptItem.flatten(turns: turns)
        // prompt + prose + 2 code chunks + table + tool + status = 7 items
        #expect(items.count == 7)
        scrollView.transcriptDocumentView.demoteNotes = false
        scrollView.transcriptDocumentView.setItems(items, pinToBottom: false)
        #expect(scrollView.transcriptDocumentView.layoutEngine.totalHeight > 120)

        scrollView.transcriptDocumentView.selectAll(nil)
        #expect(scrollView.transcriptDocumentView.selection != nil)
        let copied = scrollView.transcriptDocumentView.selectedPlainText()
        // Contiguous chunks of the same code block join with single newline, not blank line.
        #expect(copied.contains("row_200\nrow_201"))
        #expect(!copied.contains("row_200\n\nrow_201"))
        // Table copies plain text (no raw **markdown**).
        #expect(copied.contains("a\t1"))
        #expect(!copied.contains("**a**"))
        // Tool & status copy exact rendered labels (settled duration is right-aligned outside textView).
        #expect(copied.contains("read  app/macos/PCode/PCodePeek.swift"))
        #expect(copied.contains("In progress"))
    }

    // MARK: - Phase 2: Live Streaming Pipeline

    @Test func streamingDifferUsesOpenFenceFastPathAndHandlesChunking() {
        var differ = PCodeStreamingMessageDiffer()

        // 1. Initial prose
        let d1 = differ.update(markdown: "Intro paragraph.\n\n")
        #expect(!d1.usedOpenFenceFastPath)
        #expect(d1.newBlocks.count == 1)

        // 2. Enter an open swift code fence (first frame detects open fence via cmark-gfm)
        let d2 = differ.update(markdown: "Intro paragraph.\n\n```swift\nlet a = 1\n")
        #expect(!d2.usedOpenFenceFastPath)
        #expect(d2.commonPrefixCount == 1) // intro prose unchanged
        #expect(d2.newBlocks.count == 2)

        // 3. Subsequent appends inside the open fence take the append-only fast path
        let d3 = differ.update(markdown: "Intro paragraph.\n\n```swift\nlet a = 1\nlet b = 2\n")
        #expect(d3.usedOpenFenceFastPath)
        #expect(d3.commonPrefixCount == 1) // intro prose still unchanged
        if case .codeBlock(let lang, let code, _, let idx, let total, _) = d3.newBlocks[1] {
            #expect(lang == "swift")
            #expect(code == "let a = 1\nlet b = 2")
            #expect(idx == 0 && total == 1)
        } else {
            Issue.record("Expected codeBlock at index 1")
        }

        // 4. Streaming past 200 lines splits into 2 chunks on the fast path
        let manyLines = (1...205).map { "let line_\($0) = \($0)" }.joined(separator: "\n")
        let d4 = differ.update(markdown: "Intro paragraph.\n\n```swift\n\(manyLines)\n")
        #expect(d4.usedOpenFenceFastPath)
        #expect(d4.commonPrefixCount == 1)
        #expect(d4.newBlocks.count == 3) // prose + chunk0 + chunk1

        // 5. Closing the fence + adding trailing prose falls back cleanly to exact parse
        let d5 = differ.update(markdown: "Intro paragraph.\n\n```swift\n\(manyLines)\n```\n\nDone!")
        #expect(!d5.usedOpenFenceFastPath)
        #expect(d5.newBlocks.count == 4) // prose + chunk0 + chunk1 + trailing prose
        #expect(d5.commonPrefixCount == 3) // intro + both code chunks unchanged!
    }

    @Test @MainActor func textKit2SuffixOnlyUpdatePreservesPrefixAndMatchesFullText() {
        let view = PCodeTextKit2BlockView(frame: CGRect(x: 0, y: 0, width: 420, height: 100))
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 14)]
        let first = NSAttributedString(string: "Hello world", attributes: attrs)
        let second = NSAttributedString(string: "Hello world, streaming tokens!", attributes: attrs)

        #expect(PCodeTextKit2BlockView.commonAttributedPrefixLength(first, second) == 11)
        let h1 = view.configure(attributedText: first, width: 420)
        let h2 = view.configure(attributedText: second, width: 420)
        #expect(h1 > 10)
        #expect(h2 >= h1)
        #expect(view.textContentStorage.attributedString?.string == "Hello world, streaming tokens!")
    }

    @Test @MainActor func streamingPreservesSelectionAndJumpToBottomPill() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 320)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView

        doc.beginStreamingTurn(prompt: "Explain how streaming works")
        doc.beginStreamingMessage(id: "msg-1")
        doc.appendStreamingDelta("First settled paragraph with selectable words.\n\n")

        // Select "settled paragraph" inside item 1 (prose block 0)
        let proseIdx = 1
        let rendered = doc.plainTextForCopy(at: proseIdx) as NSString
        let targetRange = rendered.range(of: "settled paragraph")
        #expect(targetRange.location != NSNotFound)

        // Simulate user dragging a selection inside settled block 1 and scrolling up
        doc.setSelection(PCodeTranscriptSelection(
            anchor: .init(itemIndex: proseIdx, utf16Offset: targetRange.location),
            focus: .init(itemIndex: proseIdx, utf16Offset: NSMaxRange(targetRange))))
        #expect(doc.selectedPlainText() == "settled paragraph")

        // Unpin (as if user scrolled up) and stream a settled fenced code block that overflows
        // below the fold after the prose.
        doc.unpinFromBottom()
        #expect(!scrollView.isJumpToBottomVisible)

        let codeLines = (0..<16).map { "let x\($0) = \($0)" }.joined(separator: "\n")
        doc.appendStreamingDelta("```swift\n\(codeLines)\n```\n\n")
        #expect(doc.hasUnreadStreamingContent)
        #expect(scrollView.isJumpToBottomVisible)
        // Selection in the settled prose block survives live streaming completely intact!
        #expect(doc.selectedPlainText() == "settled paragraph")

        // Clicking Jump to bottom re-pins and hides the pill
        doc.scrollToBottomAndPin()
        #expect(doc.stickyBottom.mode == .pinnedToBottom)
        #expect(!doc.hasUnreadStreamingContent)
        #expect(!scrollView.isJumpToBottomVisible)

        doc.finishStreamingMessage()
        doc.finishStreamingTurn(status: .complete)
        #expect(doc.selectedPlainText() == "settled paragraph")
    }

    @Test @MainActor func streamingFourXReplayStressTest() {
        let theme = PCodeTranscriptTheme.make(background: .white, foreground: .black)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 760, height: 600)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView

        // Build a realistic tool-heavy multi-turn transcript (40 tool cards + prose + code + table)
        var turns: [PCodePeekTurn] = []
        for t in 0..<4 {
            var blocks: [PCodePeekBlock] = []
            for toolIdx in 0..<10 {
                blocks.append(.tool(PCodePeekToolCall(
                    id: t * 100 + toolIdx,
                    name: toolIdx % 2 == 0 ? "read_file" : "run_command",
                    detail: "app/macos/PCode/File\(toolIdx).swift",
                    failed: false,
                    elapsedSeconds: 0.15,
                    command: toolIdx % 2 == 0 ? "" : "make app-test")))
            }
            blocks.append(.markdown(id: t * 100 + 50, text: """
            ## Turn \(t + 1) Summary

            Completed **\(10)** tool calls with `inline_code` and a snippet:

            ```swift
            struct Turn\(t) {
                let count = 10
            }
            ```

            | Metric | Value |
            | --- | --- |
            | Tools | 10 |
            | Status | OK |
            """))
            turns.append(PCodePeekTurn(
                id: t,
                prompt: "Run verification pass \(t + 1)",
                blocks: blocks,
                status: .complete,
                side: false))
        }

        let replayer = PCodeTranscriptStreamReplayer(
            turns: turns,
            documentView: doc,
            speedMultiplier: 4.0)
        replayer.runAllSynchronously()

        // Default grouped mode folds each turn's 10 consecutive tools into 1 toolGroup row:
        // (1 prompt + 1 toolGroup + 2 prose + 1 codeBlock + 1 table + 1 answerActions) * 4 = 28 displayed items (64 raw).
        #expect(doc.rawItems.count == 64)
        #expect(doc.items.count == 28)
        #expect(doc.layoutEngine.entries.count == 28)
        #expect(doc.layoutEngine.totalHeight > 800)

        // Verify yOffsets are strictly increasing in grouped mode
        for i in 1..<doc.layoutEngine.entries.count {
            #expect(doc.layoutEngine.entries[i].yOffset > doc.layoutEngine.entries[i - 1].yOffset)
        }

        // Switching to flat layout restores all 64 items cleanly.
        doc.foldsFinishedWork = false
        doc.groupTools = false
        #expect(doc.items.count == 64)
        #expect(doc.layoutEngine.entries.count == 64)
        for i in 1..<doc.layoutEngine.entries.count {
            #expect(doc.layoutEngine.entries[i].yOffset > doc.layoutEngine.entries[i - 1].yOffset)
        }
    }

    @Test func markdownSettlerParsesOnlyTheOpenWindow() {
        let settler = PCodeMarkdownSettler()
        for i in 0..<512 {
            let paragraph = "Paragraph \(i): **done**.\n\n"
            #expect(settler.append(paragraph).count == 1)
        }
        // One pass per paragraph, not the whole growing answer (or a second blank-line parse).
        #expect(settler.streamingParseBytes == settler.fullMarkdown.utf8.count)
        #expect(settler.finish().isEmpty)
        #expect(settler.lastParsedBlocks.count == 512)

        settler.reset()
        for _ in 0..<4096 { _ = settler.append("👩‍💻e\u{301}") }
        #expect(settler.streamingParseBytes == 0)
        #expect(settler.append("\r").isEmpty)
        #expect(settler.append("\n\r").isEmpty)
        #expect(settler.append("\n").count == 1)
        #expect(!settler.hasUnsettledTail)

        settler.reset()
        var settled = settler.append("```swift\n")
        for _ in 0..<2048 { settled += settler.append("let x = 123456789\n") }
        #expect(settled.isEmpty)
        #expect(settler.streamingParseBytes < settler.fullMarkdown.utf8.count * 8)
        settled += settler.append("```\n\n")
        #expect(settled.count == 11)
        #expect(settler.finish().isEmpty)
        #expect(settled == settler.lastParsedBlocks)
    }

    @Test func markdownSettlerProbesClosingFenceAfterInternalBlanks() {
        for fence in ["```", "~~~~"] {
            let settler = PCodeMarkdownSettler()
            let code = fence + "text\n" + String(repeating: "x", count: 32768) + "\n"
            #expect(settler.append(code).isEmpty)
            #expect(settler.append("\n").isEmpty)
            // A bare CR before a split closing fence also starts a CommonMark line.
            #expect(settler.append("last line\r  " + fence.dropLast()).isEmpty)
            #expect(settler.append(String(fence.suffix(1)) + "\t\r").isEmpty)
            var settled = settler.append("\n")
            settled += settler.append("\n")
            #expect(settled.count == 1)
            settled += settler.append("First paragraph.\n\nSecond.\n\n")
            #expect(settled.count == 3)
            #expect(settler.finish().isEmpty)
            #expect(settled == settler.lastParsedBlocks)
        }
    }

    @Test func markdownSettlerRetainsContainerAndReferenceContextAcrossChunks() {
        let inputs = [
            "# 👩‍💻\r\nCafe\u{301}\u{2028}more\r\n\r\n9. Run\r\n   ```sh\r\n   ls\r\n   ```\r\n\r\n10. Next\r\n\r\nDone.\r\n",
            "Start\n> Quote\n> ```\n> echo\n> ```\n> End\n\n    indented\n\n    still code\n\nDone.\n",
            "[guide]: https://example.com/guide\n\nSee [this][guide].\n\n| [docs][guide] | A |\n|---|---|\n| x | y |\n\nDone.",
            "Intro\n\nA\n| Name | Value |\n|---|---|\n| a | b |\n\nAfter.\n",
        ]
        for source in inputs {
            let expected = PCodeTranscriptMarkdown.parseBlocks(source)
            let settler = PCodeMarkdownSettler()
            var settled: [PCodeMarkdownBlock] = []
            for scalar in source.unicodeScalars {
                let added = settler.append(String(scalar))
                if !added.isEmpty {
                    settled += added
                    #expect(settled == Array(expected.prefix(settled.count)))
                }
            }
            settled += settler.finish()
            #expect(settled == expected)
            #expect(settler.fullMarkdown.utf8.elementsEqual(source.utf8))
        }
    }

    @Test func markdownSettlerHoldsUnsettledBoldUntilBlankLineOrFinish() {
        let settler = PCodeMarkdownSettler()
        // Partial unclosed bold must NOT emit raw `**bold`
        #expect(settler.append("Hello **bold").isEmpty)
        #expect(settler.hasUnsettledTail)

        // Closing the bold still holds the paragraph until a blank line or finish
        #expect(settler.append(" text** here.").isEmpty)

        // Blank line settles the paragraph with final bold Markdown intact
        let settled = settler.append("\n\n")
        #expect(settled.count == 1)
        if case .prose(let md, _, _, _) = settled[0] {
            #expect(md == "Hello **bold text** here.")
        } else {
            Issue.record("Expected settled prose block")
        }

        // Trailing paragraph settles on finish()
        #expect(settler.append("Final line").isEmpty)
        let tail = settler.finish()
        #expect(tail.count == 1)
    }

    @Test func revealQueueGatesOnVisibilityAndNeverDecelerates() {
        var queue = PCodeRevealQueue()
        queue.enqueue(itemID: "p1", style: .inkSweep, targetExtent: 400)
        queue.enqueue(itemID: "p2", style: .inkSweep, targetExtent: 400)

        // Off-screen item is held at 0 until visible
        let blocked = queue.step(dt: 1.0 / 60.0, speedMultiplier: 1.0, isVisible: { _ in false })
        #expect(blocked.isEmpty)
        #expect(queue.entries.first?.progress == 0)

        // Once visible, advances smoothly with monotonic speed
        let u1 = queue.step(dt: 1.0 / 60.0, speedMultiplier: 1.0, isVisible: { _ in true })
        #expect(!u1.isEmpty)
        let speed1 = queue.entries.first?.speed ?? 0
        #expect(speed1 > 0)

        let _ = queue.step(dt: 1.0 / 60.0, speedMultiplier: 1.0, isVisible: { _ in true })
        if let speed2 = queue.entries.first?.speed {
            #expect(speed2 >= speed1)
        }
    }

    @Test func revealQueueHoldsHeadAtProgressCap() {
        var queue = PCodeRevealQueue()
        queue.enqueue(itemID: "tall", style: .curtain, targetExtent: 1000)

        // A whole second of stepping still stops at the cap, and then reports no progress.
        for _ in 0..<60 {
            _ = queue.step(dt: 1.0 / 60.0, isVisible: { _ in true }, maxProgress: { _ in 120 })
        }
        #expect(abs((queue.entries.first?.progress ?? 0) - 120) < 0.02)
        #expect(queue.step(dt: 1.0 / 60.0, isVisible: { _ in true }, maxProgress: { _ in 120 }).isEmpty)

        // Raising the cap lets it move again; a cap past the end (or none) lets it finish.
        let moved = queue.step(dt: 1.0 / 60.0, isVisible: { _ in true }, maxProgress: { _ in 125 })
        #expect(moved.first?.curtainProgress != nil)
        #expect(abs((queue.entries.first?.progress ?? 0) - 125) < 0.02)
        for _ in 0..<600 where !queue.isEmpty {
            _ = queue.step(dt: 1.0 / 60.0, isVisible: { _ in true }, maxProgress: { _ in 5000 })
        }
        #expect(queue.isEmpty)

        // Ink sweep: a cap inside the trailing feather margin still holds the entry open.
        queue.enqueue(itemID: "prose", style: .inkSweep, targetExtent: 400, featherMargin: 48)
        for _ in 0..<60 {
            _ = queue.step(dt: 1.0 / 60.0, isVisible: { _ in true }, maxProgress: { _ in 420 })
        }
        #expect(abs((queue.entries.first?.progress ?? 0) - 420) < 0.02)
        let done = queue.step(dt: 1.0 / 60.0, isVisible: { _ in true })
        #expect(done.first?.frontier == nil)
        #expect(queue.isEmpty)
    }

    @Test func layoutEngineInsertAndRemoveKeepYOffsetsConsistent() {
        var engine = PCodeTranscriptLayoutEngine(topPadding: 10, bottomPadding: 10, backingScale: 2)
        engine.append(id: "a", height: 40, spacingAfter: 8)
        engine.append(id: "c", height: 60, spacingAfter: 8)
        engine.insert(at: 1, id: "b", height: 50, spacingAfter: 10)
        #expect(engine.entries.map(\.id) == ["a", "b", "c"])
        #expect(engine.entries[0].yOffset == 10)
        #expect(engine.entries[1].yOffset == 58)
        #expect(engine.entries[2].yOffset == 118)

        engine.remove(at: 1)
        #expect(engine.entries.map(\.id) == ["a", "c"])
        #expect(engine.entries[1].yOffset == 58)
    }

    @Test func smoothScrollGlideConvergesCriticallyDampedWithoutOvershoot() {
        var glide = PCodeSmoothScrollGlide(minSpeed: 110.0, maxSpeed: 900.0, catchUpSeconds: 0.55, maxOffset: 2400.0)
        glide.addOffset(60.0)
        #expect(glide.isActive)
        #expect(glide.remainingOffset == 60.0)

        // Absorbing a shrink reduces remainingOffset without pulling viewport backward
        glide.absorbShrink(15.0)
        #expect(glide.remainingOffset == 45.0)

        var prev = glide.remainingOffset
        var ticks = 0
        while glide.isActive && ticks < 240 {
            let next = glide.step(dt: 1.0 / 120.0)
            #expect(next >= 0) // never overshoots past bottom
            #expect(next <= prev + 0.001) // monotonically approaches 0
            prev = next
            ticks += 1
        }
        #expect(!glide.isActive)
        #expect(glide.remainingOffset == 0)
        #expect(ticks > 5 && ticks < 240)
    }

    @Test @MainActor func textKit2KeepsTextStorageAttachedAndRespectsSurrogateBoundaries() {
        let view = PCodeTextKit2BlockView(frame: CGRect(x: 0, y: 0, width: 420, height: 100))
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 14)]
        let first = NSAttributedString(string: "Hi 😀", attributes: attrs)
        let second = NSAttributedString(string: "Hi 😁", attributes: attrs)

        // Shared high surrogate (0xD83D) must back up to offset 3 ("Hi "), not 4 (mid-surrogate).
        #expect(PCodeTextKit2BlockView.commonAttributedPrefixLength(first, second) == 3)

        _ = view.configure(attributedText: first, width: 420)
        #expect(view.textContentStorage.textStorage != nil)
        _ = view.configure(attributedText: second, width: 420)
        #expect(view.textContentStorage.textStorage != nil)
        #expect(view.textContentStorage.attributedString?.string == "Hi 😁")
    }

    @Test @MainActor func jumpToBottomPillWidthStaysStableAcrossRepeatedLayouts() {
        let theme = PCodeTranscriptTheme.make(background: .white, foreground: .black)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 400)
        scrollView.layoutSubtreeIfNeeded()
        let w1 = scrollView.jumpToBottomButton.frame.width
        scrollView.needsLayout = true
        scrollView.layoutSubtreeIfNeeded()
        scrollView.needsLayout = true
        scrollView.layoutSubtreeIfNeeded()
        #expect(abs(scrollView.jumpToBottomButton.frame.width - w1) < 0.5)
    }

    @Test func streamingDifferGuardsNestedAndIndentedFencesAndKeepsChunkZeroStable() {
        var differ = PCodeStreamingMessageDiffer()

        // Nested fence inside a list item followed by a new unclosed fence must not corrupt body.
        let nested = "- ~~~\n  nested\n  ~~~\n\n```\nhello\n"
        let d1 = differ.update(markdown: nested)
        if case .codeBlock(_, let code, _, _, _, _) = d1.newBlocks.last {
            #expect(code == "hello")
        } else {
            Issue.record("Expected trailing codeBlock")
        }

        // Indented opening fence stays on exact cmark-gfm path (no indentation jump).
        var indentedDiffer = PCodeStreamingMessageDiffer()
        _ = indentedDiffer.update(markdown: "  ```swift\n  let x = 1\n")
        let dInd = indentedDiffer.update(markdown: "  ```swift\n  let x = 1\n  let y = 2\n")
        #expect(!dInd.usedOpenFenceFastPath)

        // Settled chunk 0 stays in commonPrefixCount when chunk 1 grows past 200 lines.
        var chunkDiffer = PCodeStreamingMessageDiffer()
        let lines202 = (1...202).map { "line_\($0)" }.joined(separator: "\n")
        _ = chunkDiffer.update(markdown: "```swift\n\(lines202)\n")
        let dGrow = chunkDiffer.update(markdown: "```swift\n\(lines202)\nline_203\n")
        #expect(dGrow.usedOpenFenceFastPath)
        #expect(dGrow.newBlocks.count == 2)
        #expect(dGrow.commonPrefixCount == 1) // chunk 0 untouched while chunk 1 grows!
    }

    @Test func layoutEngineRatchetReleaseMarksUnmeasured() {
        var engine = PCodeTranscriptLayoutEngine(topPadding: 0, bottomPadding: 0, backingScale: 2)
        let idx = engine.append(id: "tail", height: 100, spacingAfter: 8, measured: true)
        engine.setTailRatchet(at: idx, active: true)
        #expect(engine.entries[idx].isMeasured)
        engine.setTailRatchet(at: idx, active: false)
        #expect(!engine.entries[idx].isMeasured)
        #expect(engine.entries[idx].minHeight == 0)
    }

    // MARK: - Phase 3: Dual-Format Event Decoder, Reducer & Rich Cards

    @Test func hostEventDecoderHandlesBothJournalAndLiveSocketFormats() {
        // Flat journal record (`transcript.jsonl`)
        let journalEvent = PCodeHostEventDecoder.decodeJournalRecord([
            "kind": "EditCompleted",
            "call_id": "c4",
            "path": "src/app.py",
            "operation": "edit",
            "patch": "@@ -1 +1 @@\n-old\n+new",
            "added": 1,
            "removed": 1,
        ])
        #expect(journalEvent == .editCompleted(
            callID: "c4",
            parentCallID: "",
            path: "src/app.py",
            operation: "edit",
            patch: "@@ -1 +1 @@\n-old\n+new",
            added: 1,
            removed: 1,
            truncated: false))

        // Nested RPC socket notification (`{"$event": {"kind": ..., "fields": ...}}`)
        let rpcEvent = PCodeHostEventDecoder.decodeRPCCall(
            method: "turn_event",
            args: [[
                "$event": [
                    "kind": "EditPreview",
                    "fields": [
                        "call_id": "c4",
                        "path": "src/app.py",
                        "text": "+new",
                        "kind": "edit",
                    ],
                ],
            ]],
            kwargs: [:])
        #expect(rpcEvent == .editPreview(callID: "c4", path: "src/app.py", text: "+new", kind: "edit"))

        // ChildText decodes live sub-agent text; plan snapshots and terminal-only redraw are ignored cleanly
        #expect(PCodeHostEventDecoder.decodeRPCCall(method: "redraw", args: [], kwargs: [:]) == nil)
        #expect(
            PCodeHostEventDecoder.decodeRuntimeEvent(kind: "ChildText", fields: ["call_id": "c1", "text": "hi"])
                == .childText(callID: "c1", text: "hi", thinking: false, start: false))
        let planFields: [String: Any] = ["items": [["content": "Step", "status": "pending"]]]
        #expect(PCodeHostEventDecoder.decodeRuntimeEvent(kind: "PlanUpdated", fields: planFields) == nil)
        #expect(PCodeHostEventDecoder.decodeRuntimeEvent(kind: "PlanPreview", fields: planFields) == nil)
    }

    @Test func runWarningDecodesAsAWarningLiveAndFromTheJournal() {
        let text = "The provider's content filter cut this reply off."
        #expect(PCodeHostEventDecoder.decodeJournalRecord(["kind": "RunWarning", "text": text]) == .warning(text))
        let live = PCodeHostEventDecoder.decodeRPCCall(
            method: "turn_event",
            args: [["$event": ["kind": "RunWarning", "fields": ["text": text]]]],
            kwargs: [:])
        #expect(live == .warning(text))
        #expect(PCodeHostEventDecoder.decodeJournalRecord(["kind": "RunWarning", "text": ""]) == nil)
    }

    @Test func thinkingAccessibilityTitleFormatsDuration() {
        func title(_ streaming: Bool, _ seconds: Double?) -> String {
            PCodeThinkingCardView.accessibilityTitle(for: PCodeThinkingPayload(text: "x", isStreaming: streaming, elapsedSeconds: seconds))
        }
        #expect(title(true, nil) == "Thinking")
        #expect(title(false, nil) == "Thought")
        #expect(title(false, 0.2) == "Thought for 1s")
        #expect(title(false, 12.4) == "Thought for 12s")
        #expect(title(false, 120) == "Thought for 2m")
        #expect(title(false, 125) == "Thought for 2m 5s")
        #expect(PCodeHostEventDecoder.decodeRuntimeEvent(
            kind: "Thinking", fields: ["text": "t", "elapsed_seconds": 4.5]) == .thinking(text: "t", elapsedSeconds: 4.5))
        #expect(PCodeHostEventDecoder.decodeRuntimeEvent(
            kind: "Thinking", fields: ["text": "t"]) == .thinking(text: "t", elapsedSeconds: nil))
    }

    /// The composer's thinking toggle mirrors the transcript through this callback.
    @Test @MainActor func showThinkingReportsOnlyRealChanges() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let doc = PCodeTranscriptScrollView(typography: .shared, theme: theme).transcriptDocumentView
        doc.showThinking = true
        var reported: [Bool] = []
        doc.onShowThinkingChange = { reported.append($0) }
        doc.showThinking = true
        doc.showThinking = false
        doc.setShowThinking(true, animate: false)
        #expect(reported == [false, true])
    }

    @Test @MainActor func thinkingShowsInFullOrHidesWithShowThinking() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 760, height: 600)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.showThinking = true
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        func thinkingRows() -> [(index: Int, payload: PCodeThinkingPayload)] {
            doc.items.enumerated().compactMap { index, item in
                if case .thinking(let payload) = item.payload { return (index, payload) }
                return nil
            }
        }

        reducer.apply(.turnStarted(prompt: "Go", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.thinkingDelta("Weighing **options**"), reveal: false)
        #expect(thinkingRows().first?.payload.isStreaming == true)
        // The whole thought is selectable text, not a collapsed summary.
        if let row = thinkingRows().first {
            #expect(doc.plainTextForCopy(at: row.index).contains("Weighing"))
        }
        // Answer text without a `Thinking` marker still settles the block.
        reducer.apply(.textDelta("Done."), reveal: false)
        #expect(thinkingRows().first?.payload.isStreaming == false)
        if let row = thinkingRows().first {
            // Settled thinking renders its Markdown.
            #expect(doc.plainTextForCopy(at: row.index) == "Weighing options")
        }

        // The host's `/show-thinking off` hides every row; new thinking stays hidden...
        reducer.apply(.thinkingMode("off"), reveal: false)
        #expect(thinkingRows().isEmpty)
        reducer.apply(.message(markdown: "Done."), reveal: false)
        reducer.apply(.thinkingDelta("More"), reveal: false)
        reducer.apply(.thinking(text: "More thoughts", elapsedSeconds: 2), reveal: false)
        #expect(thinkingRows().isEmpty)
        #expect(doc.items.contains { $0.kind == .prose })
        // ...and any other mode brings them all back.
        reducer.apply(.thinkingMode("scrollback"), reveal: false)
        #expect(thinkingRows().count == 2)
        reducer.apply(.thinkingMode("off"), reveal: false)
        reducer.apply(.thinkingMode("activity-panel"), reveal: false)
        #expect(thinkingRows().count == 2)
        #expect(PCodeHostEventDecoder.decodeRPCCall(method: "thinking_mode", args: ["off"], kwargs: [:]) == .thinkingMode("off"))
        #expect(PCodeHostSocketClient.decodeWelcome(["show_thinking": "off"]).showThinking == "off")
        #expect(PCodeHostSocketClient.decodeWelcome([:]).showThinking == nil)
    }

    /// A background worker re-announces its `delegate_task` (and streams nested calls) while
    /// the parent model is mid-thought or mid-answer; neither may cut the stream, or the app
    /// showed a stub ("I'm w") above a second card with the whole thought.
    @Test @MainActor func backgroundWorkerEventsDoNotSplitStreamingThinkingOrText() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 760, height: 600)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.showThinking = true
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        func workerProgress(_ child: String) {
            reducer.apply(.toolStarted(callID: "w1", parentCallID: "", name: "delegate_task", detail: "worker · busy", command: "", purpose: ""), reveal: false)
            reducer.apply(.toolStarted(callID: child, parentCallID: "w1", name: "shell", detail: "ls", command: "ls", purpose: ""), reveal: false)
            reducer.apply(.toolSummary(callID: child, parentCallID: "w1", name: "shell", detail: "ls", command: "ls", failed: false, elapsedSeconds: 0.1, error: "", result: "", isBackgroundJob: false), reveal: false)
        }

        reducer.apply(.turnStarted(prompt: "Go", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.toolStarted(callID: "w1", parentCallID: "", name: "delegate_task", detail: "worker", command: "", purpose: ""), reveal: false)
        reducer.apply(.thinkingDelta("I'm w"), reveal: false)
        workerProgress("w1:s1")
        reducer.apply(.thinkingDelta("ondering."), reveal: false)
        reducer.apply(.thinking(text: "I'm wondering.", elapsedSeconds: 1), reveal: false)
        let thoughts = doc.items.compactMap { item -> String? in
            if case .thinking(let payload) = item.payload { return payload.text }
            return nil
        }
        #expect(thoughts == ["I'm wondering."])

        reducer.apply(.textDelta("Waiting on "), reveal: false)
        // A fresh nested row lands inside the worker's window, not under the text.
        workerProgress("w1:s2")
        reducer.apply(.textDelta("the "), reveal: false)
        // The worker finishing settles its existing row in place.
        reducer.apply(.toolSummary(callID: "w1", parentCallID: "", name: "delegate_task", detail: "worker", command: "", failed: false, elapsedSeconds: 3, error: "", result: "done", isBackgroundJob: false), reveal: false)
        reducer.apply(.textDelta("others now."), reveal: false)
        reducer.apply(.message(markdown: "Waiting on the others now."), reveal: false)
        let prose = doc.items.filter { $0.kind == .prose }
        #expect(prose.count == 1)
        if let index = doc.items.firstIndex(where: { $0.kind == .prose }) {
            #expect(doc.plainTextForCopy(at: index) == "Waiting on the others now.")
        }
        let rawIDs = doc.rawItems.map(\.id)
        let worker = rawIDs.firstIndex(of: "call-w1") ?? -1
        #expect(rawIDs.firstIndex(of: "call-w1:s1") == worker + 1)
        #expect(rawIDs.firstIndex(of: "call-w1:s2") == worker + 2)
        #expect(doc.rawItems.last?.kind == .prose)

        // A genuinely new top-level call still ends the thought and the paragraph.
        reducer.apply(.thinkingDelta("Next"), reveal: false)
        reducer.apply(.toolStarted(callID: "t2", parentCallID: "", name: "read_file", detail: "a.py", command: "", purpose: ""), reveal: false)
        let settled = doc.items.compactMap { item -> PCodeThinkingPayload? in
            if case .thinking(let payload) = item.payload { return payload }
            return nil
        }
        #expect(settled.last?.text == "Next" && settled.last?.isStreaming == false)
        reducer.apply(.textDelta("Before. "), reveal: false)
        reducer.apply(.toolStarted(callID: "t3", parentCallID: "", name: "read_file", detail: "b.py", command: "", purpose: ""), reveal: false)
        reducer.apply(.textDelta("After."), reveal: false)
        reducer.apply(.message(markdown: "After."), reveal: false)
        #expect(doc.rawItems.filter { $0.kind == .prose }.count == 3)
        // Notes are full-size prose unless the reader opts into dimming them.
        doc.demoteNotes = false
        #expect(doc.items.filter { $0.kind == .prose }.count == 3)
        #expect(doc.items.filter { $0.kind == .narration }.isEmpty)
        doc.demoteNotes = true
        #expect(doc.items.filter { $0.kind == .prose }.count == 1)
        #expect(doc.items.filter { $0.kind == .narration }.count == 2)
    }

    @Test @MainActor func eventReducerHandlesUpsertsParentNestingDiffsAndThinking() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 760, height: 600)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.showThinking = true
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        reducer.apply(.turnStarted(prompt: "Refactor parser", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.thinkingDelta("Checking files…"), reveal: false)
        reducer.apply(.thinking(text: "Checked files and found 2 bugs.", elapsedSeconds: 3.2), reveal: false)
        // Thinking upserts in place (still 1 thinking item)
        #expect(doc.items.filter { $0.kind == .thinking }.count == 1)

        // Child tool arrives BEFORE parent (orphan buffering), then parent arrives
        reducer.apply(.toolStarted(callID: "child-1", parentCallID: "parent-1", name: "read_file", detail: "a.py", command: "", purpose: ""), reveal: false)
        reducer.apply(.toolStarted(callID: "parent-1", parentCallID: "", name: "delegate", detail: "worker", command: "", purpose: ""), reveal: false)
        // Nesting is a raw-item property; grouped display folds the child into a window.
        let parentIdx = doc.indexOfItem(id: "call-parent-1")
        let rawParentIdx = doc.indexOfRawItem(id: "call-parent-1")
        let rawChildIdx = doc.indexOfRawItem(id: "call-child-1")
        #expect(parentIdx != nil && rawParentIdx != nil && rawChildIdx != nil)
        #expect(rawChildIdx == (rawParentIdx ?? -1) + 1)
        #expect(doc.rawItems[rawChildIdx!].depth == 1)

        // CommandOutput caps tail lines and upserts onto existing tool call
        let totalLines = PCodeTranscriptEventReducer.maxCommandOutputLines + 20
        let hugeOutput = (1...totalLines).map { "out_\($0)" }.joined(separator: "\n")
        reducer.apply(.commandOutput(callID: "parent-1", command: "make test", output: hugeOutput), reveal: false)
        if case .tool(let updatedCall, _) = doc.items[parentIdx!].payload {
            #expect(updatedCall.output.contains("out_\(totalLines)"))
            #expect(updatedCall.output.contains("earlier lines omitted"))
        } else {
            Issue.record("Expected updated tool call")
        }

        // ToolStarted + EditPreview + EditCompleted + ToolSummary coalesce into ONE collapsible diff row under `call-e1`
        reducer.apply(.toolStarted(callID: "e1", parentCallID: "", name: "edit_file", detail: "a.py", command: "", purpose: ""), reveal: false)
        reducer.apply(.editPreview(callID: "e1", path: "a.py", text: "+x = 1", kind: "edit"), reveal: false)
        reducer.apply(.editCompleted(callID: "e1", parentCallID: "", path: "a.py", operation: "edited", patch: "@@ -1 +1 @@\n-x = 0\n+x = 1", added: 1, removed: 1, truncated: false), reveal: false)
        reducer.apply(.toolSummary(callID: "e1", parentCallID: "", name: "edit_file", detail: "a.py", command: "", failed: false, elapsedSeconds: 0.04, error: "", result: "Edited a.py.", isBackgroundJob: false), reveal: false)
        #expect(doc.items.filter { $0.kind == .diff }.count == 1)
        #expect(doc.indexOfItem(id: "call-e1") != nil)
        if let idx = doc.indexOfItem(id: "call-e1"),
           case .diff(let diffPayload, let isExpanded) = doc.items[idx].payload
        {
            #expect(!isExpanded)
            #expect(diffPayload.toolName == "edit_file")
            #expect(diffPayload.added == 1 && diffPayload.removed == 1)
            #expect(diffPayload.patch.contains("+x = 1"))
            doc.toggleExpansionForAccessibility(id: "call-e1")
            #expect(doc.isItemExpanded(id: "call-e1"))
            #expect(doc.plainTextForCopy(at: idx).contains("+x = 1"))
        } else {
            Issue.record("Expected coalesced collapsible diff row for call-e1")
        }

        // Streamed TextDelta followed by closing Message must NOT duplicate the assistant prose!
        let beforeMsgCount = doc.items.filter { $0.kind == .prose }.count
        reducer.apply(.textDelta("Hello streamed "), reveal: false)
        reducer.apply(.textDelta("world."), reveal: false)
        reducer.apply(.message(markdown: "Hello streamed world."), reveal: false)
        #expect(doc.items.filter { $0.kind == .prose }.count == beforeMsgCount + 1)
    }

    @Test func markdownSettlerPreservesLooseListItemsAcrossBlankLines() {
        let settler = PCodeMarkdownSettler()
        // A loose list followed by `\n\n` must NOT prematurely settle before item 2 arrives.
        #expect(settler.append("- item 1\n\n").isEmpty)
        #expect(settler.append("- item 2\n").isEmpty)
        let settled = settler.finish()
        #expect(settled.count == 1)
        if case .prose(let md, _, _, _) = settled[0] {
            #expect(md.contains("item 1"))
            #expect(md.contains("item 2"))
        } else {
            Issue.record("Expected complete loose list prose block")
        }
    }

    @Test func markdownSettlerStreamsTablesWithoutTruncatingOnLeadingPipeDeltas() {
        // Exact token-split pattern observed in Claude transcripts (`|---|---|\n|` and `|\n| `):
        // cmark-gfm closes a table when a trailing line is a bare `|` or `| `, so settling on
        // incomplete lines used to commit a header-only table and drop every body row.
        let deltas = [
            "## Why the label path beats `caldev local` here\n\n",
            "| Dimension | `caldev local` | Label + `caldev preview` |\n|---",
            "|---|---|\n|",
            " Outlives the agent's workspace | No | Yes |\n",
            "| Matches CI | No | Yes |\n| ",
            "Uses RBAC | No | Yes |\n|",
            " Easy cleanup | Manual | Automatic |\n\n",
            "After the table.\n",
        ]
        let full = deltas.joined()
        let finalBlocks = PCodeTranscriptMarkdown.parseBlocks(full)

        let settler = PCodeMarkdownSettler()
        var settled: [PCodeMarkdownBlock] = []
        for delta in deltas {
            settled += settler.append(delta)
            #expect(Array(finalBlocks.prefix(settled.count)) == settled)
        }
        settled += settler.finish()
        #expect(settled == finalBlocks)
        #expect(!settler.hasUnsettledTail)
        let tables = settled.compactMap { block -> PCodeMarkdownTable? in
            if case .table(let table) = block { return table }
            return nil
        }
        #expect(tables.count == 1)
        #expect(tables.first?.headers.count == 3)
        #expect(tables.first?.rows.count == 4)

        // Character-by-character streaming across tables, CRLF, mid-line `***`, and indented code
        // must never prematurely emit a block that changes once later tokens arrive.
        let tricky = """
        Intro paragraph.

        | Item | Status |
        | --- | --- |
        | First row | Done |
        | Second row | Pending |

        Paragraph before
        ***bold continuation***

            indented line 1

            indented line 2

        <!-- multi-line html block

        continues across blank line -->

        Closing paragraph.
        """
        let trickyFinal = PCodeTranscriptMarkdown.parseBlocks(tricky)
        let charSettler = PCodeMarkdownSettler()
        var charSettled: [PCodeMarkdownBlock] = []
        var rewrites = 0
        for ch in tricky {
            charSettled += charSettler.append(String(ch))
            if Array(trickyFinal.prefix(charSettled.count)) != charSettled {
                rewrites += 1
            }
        }
        charSettled += charSettler.finish()
        #expect(rewrites == 0)
        #expect(charSettled == trickyFinal)

        // CRLF split right after `\r\n|` must behave identically.
        let crlfDeltas = [
            "| A | B |\r\n| --- | --- |\r\n|",
            " 1 | 2 |\r\n|",
            " 3 | 4 |\r\n",
        ]
        let crlfSettler = PCodeMarkdownSettler()
        var crlfSettled: [PCodeMarkdownBlock] = []
        for d in crlfDeltas {
            crlfSettled += crlfSettler.append(d)
        }
        crlfSettled += crlfSettler.finish()
        #expect(crlfSettled == PCodeTranscriptMarkdown.parseBlocks(crlfDeltas.joined()))
    }

    @Test @MainActor func streamingTranscriptPreservesTableRowsAcrossPipeSplitsAndReconcilesRefDefs() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 600)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        let deltas = [
            "## Summary\n\n| Dimension | Local | Preview |\n|---",
            "|---|---|\n|",
            " Outlives workspace | No | Yes |\n|",
            " Matches CI | No | Yes |\n| ",
            "Cleanup | Manual | Auto |\n\nDone.",
        ]
        reducer.apply(.turnStarted(prompt: "Compare", isSide: false, runID: "r1"), reveal: false)
        for delta in deltas {
            reducer.apply(.textDelta(delta), reveal: false)
        }
        reducer.apply(.message(markdown: deltas.joined()), reveal: false)
        reducer.apply(.turnEnded(status: .complete), reveal: false)

        let tableItems = doc.items.compactMap { item -> PCodeMarkdownTable? in
            if case .table(let table) = item.payload { return table }
            return nil
        }
        #expect(tableItems.count == 1)
        #expect(tableItems.first?.rows.count == 3)

        doc.selectAll(nil)
        let copied = doc.selectedPlainText()
        #expect(copied.contains("Outlives workspace"))
        #expect(copied.contains("Matches CI"))
        #expect(copied.contains("Cleanup"))

        // Defense-in-depth reconciliation: a paragraph settled before its trailing link reference
        // definition arrives must be reconciled with the resolved reference definition on finish.
        let refDoc = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        refDoc.frame = CGRect(x: 0, y: 0, width: 720, height: 400)
        refDoc.layoutSubtreeIfNeeded()
        let d = refDoc.transcriptDocumentView
        d.beginStreamingMessage(id: "ref-msg")
        d.appendStreamingDelta("See [the guide][docs].\n\n", reveal: false)
        d.appendStreamingDelta("[docs]: https://example.com/guide\n", reveal: false)
        d.finishStreamingMessage(reveal: false)

        guard let proseItem = d.items.first,
              case .prose(_, let refDefs, _, _, _, _) = proseItem.payload
        else {
            Issue.record("Expected reconciled prose item")
            return
        }
        #expect(refDefs.contains("https://example.com/guide"))
    }

    // MARK: - Prompt Height, Tool Card Line Count / Bottom Collapse & Phase 5 (Find + Accessibility)

    @Test @MainActor func promptHeightStaysTightAfterReuseAndTrailingNewlines() {
        let textView = PCodeTextKit2BlockView()
        let snap = PCodeTypography.shared.snapshot
        let para = NSMutableParagraphStyle()
        para.minimumLineHeight = snap.lineHeight()
        para.maximumLineHeight = snap.lineHeight()

        // First configure with a tall 10-line prompt (simulating pooled reuse).
        let tall = NSAttributedString(
            string: (1...10).map { "Line \($0)" }.joined(separator: "\n"),
            attributes: [.font: snap.proseNSFont(), .paragraphStyle: para])
        let tallH = textView.configure(attributedText: tall, width: 500)

        // Then reconfigure at the SAME width with a 2-line prompt ("You\nHi").
        let short = NSAttributedString(
            string: "You\nHi",
            attributes: [.font: snap.proseNSFont(), .paragraphStyle: para])
        let shortH = textView.configure(attributedText: short, width: 500)

        #expect(shortH < tallH * 0.4)
        #expect(shortH <= snap.lineHeight() * 2.5)
    }

    @Test @MainActor func delegateCardNamesSubAgentAndRendersReportMarkdown() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let snap = PCodeTypography.shared.snapshot
        let call = PCodePeekToolCall(
            id: 1,
            name: "delegate_task",
            detail: "worker · auditing the cache",
            failed: false,
            elapsedSeconds: 12,
            command: "",
            output: "## Findings\n\n- **cache** is `stale`")

        let compact = PCodeToolCardView.attributedText(for: call, isExpanded: false, typography: snap, theme: theme)
        #expect(compact.string == "auditing the cache")
        #expect(!compact.string.contains("delegate_task"))

        let expanded = PCodeToolCardView.attributedText(for: call, isExpanded: true, typography: snap, theme: theme)
        #expect(expanded.string.contains("Findings"))
        #expect(expanded.string.contains("cache is stale"))
        #expect(!expanded.string.contains("##"))
        #expect(!expanded.string.contains("**"))
        #expect(!expanded.string.contains("`"))
    }

    @Test @MainActor func liveOutputConnectorIsOneUnbrokenStroke() throws {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let snap = PCodeTypography.shared.snapshot
        let call = PCodePeekToolCall(
            id: 1, name: "shell", detail: "", failed: false, elapsedSeconds: nil,
            command: "make test", output: "one\ntwo\nthree\nfour", isRunning: true,
            startedAt: Date().addingTimeInterval(-(PCodePeekToolCall.liveOutputDelaySeconds + 0.5)))
        let text = PCodeToolCardView.attributedText(for: call, isExpanded: false, typography: snap, theme: theme)
        let string = text.string as NSString
        let first = string.range(of: "│")
        let elbow = string.range(of: "╰")
        try #require(first.location != NSNotFound && elbow.location != NSNotFound)
        // The glyphs stay for copy but are drawn by the layout fragment, not the font.
        #expect((text.attribute(.foregroundColor, at: first.location, effectiveRange: nil) as? NSColor)?.alphaComponent == 0)
        #expect(text.attribute(.pcodeTreeConnector, at: elbow.location, effectiveRange: nil) is NSColor)

        let view = PCodeTextKit2BlockView()
        let height = view.configure(attributedText: text, width: 600)
        view.frame = CGRect(x: 0, y: 0, width: 600, height: ceil(height))
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        let scale = CGFloat(rep.pixelsWide) / view.bounds.width
        let top = try #require(view.boundingRect(forUTF16: first))
        let bottom = try #require(view.boundingRect(forUTF16: elbow))
        func inked(_ x: CGFloat, _ y: CGFloat) -> Bool {
            let px = Int(x * scale)
            return (px - 1...px + 1).contains { (rep.colorAt(x: $0, y: Int(y * scale))?.alphaComponent ?? 0) > 0.05 }
        }
        // Down through every row and across each boundary between them into the elbow's row.
        let x = top.midX
        let gaps = stride(from: top.minY + 0.5, to: bottom.minY + 2, by: 0.5).filter { !inked(x, $0) }
        #expect(gaps.isEmpty, "connector breaks at y \(gaps)")
        // The elbow turns right toward the output text.
        let turn = stride(from: bottom.minY, to: bottom.maxY, by: 0.5).filter { inked(bottom.maxX - 1, $0) }
        #expect(!turn.isEmpty)
    }

    @Test @MainActor func jobWaitCardNamesTheShellCommandAndStreamsItsOutput() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let snap = PCodeTypography.shared.snapshot
        let call = PCodePeekToolCall(
            id: 1,
            name: "wait_for_job",
            detail: "j3",
            failed: false,
            elapsedSeconds: nil,
            command: "make e2e",
            output: "checks: 1/12\nchecks: 2/12",
            isRunning: true,
            startedAt: Date().addingTimeInterval(-(PCodePeekToolCall.liveOutputDelaySeconds + 0.5)),
            purpose: "watching CI")

        let compact = PCodeToolCardView.attributedText(for: call, isExpanded: false, typography: snap, theme: theme)
        // Collapsed, the row says what it is doing; the job id and line count trail it.
        #expect(compact.string.hasPrefix("$ watching CI\n"))
        #expect(!compact.string.contains("async"))
        #expect(!compact.string.contains("j3"))
        #expect(PCodeToolCardView.trailingMetaText(for: call, isExpanded: false) == "j3 · 2 lines")
        // The newest lines stream on rows of their own under a dim connector, with no label.
        #expect(compact.string.hasSuffix("\n│\tchecks: 1/12\n╰\tchecks: 2/12"))
        #expect(!compact.string.contains("live"))
        #expect(!compact.string.contains("wait_for_job"))
        #expect(call.canExpand)

        let expanded = PCodeToolCardView.attributedText(for: call, isExpanded: true, typography: snap, theme: theme)
        #expect(expanded.string.hasPrefix("shell\nwatching CI · make e2e\n"))
        #expect(PCodeToolCardView.trailingMetaText(for: call, isExpanded: true) == "j3")
        #expect(expanded.string.contains("checks: 2/12"))

        // The btw drawer redraws a running card when its output grows.
        let more = PCodePeekToolCall(
            id: 1, name: "wait_for_job", detail: "j3", failed: false, elapsedSeconds: nil,
            command: "make e2e", output: call.output + "\nchecks: 3/12", isRunning: true,
            startedAt: call.startedAt, purpose: "watching CI")
        #expect(PCodeTranscriptItemSync.signature(PCodeTranscriptItem(id: "w", payload: .tool(call, isExpanded: false)))
            != PCodeTranscriptItemSync.signature(PCodeTranscriptItem(id: "w", payload: .tool(more, isExpanded: false))))

        // Host reducer preserves purpose from ToolStarted through CommandOutput and ToolSummary.
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 640, height: 480)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.minimumLiveCardSeconds = 0
        let reducer = PCodeTranscriptEventReducer(documentView: doc)
        reducer.apply(.toolStarted(
            callID: "w1", parentCallID: "", name: "wait_for_job",
            detail: "j4", command: "pytest", purpose: "run suite"), reveal: true)
        reducer.apply(.commandOutput(callID: "w1", command: "pytest", output: "1 passed"), reveal: true)
        if let idx = doc.indexOfItem(id: "call-w1"), case .tool(let streaming, _) = doc.items[idx].payload {
            #expect(streaming.purpose == "run suite")
            #expect(streaming.summaryText == "run suite · pytest")
            #expect(streaming.collapsedSummaryText == "run suite")
            #expect(streaming.jobID == "j4")
        } else {
            Issue.record("Expected streaming wait_for_job item")
        }
        reducer.apply(.toolSummary(
            callID: "w1", parentCallID: "", name: "wait_for_job",
            detail: "j4 · exit 2", command: "", failed: true, elapsedSeconds: 3.0,
            error: "", result: "1 failed", isBackgroundJob: false, exitCode: 2), reveal: true)
        if let idx = doc.indexOfItem(id: "call-w1"), case .tool(let settled, _) = doc.items[idx].payload {
            #expect(!settled.isRunning)
            #expect(settled.purpose == "run suite")
            #expect(settled.command == "pytest")
            #expect(settled.summaryText == "run suite · pytest")
            #expect(settled.collapsedSummaryText == "run suite → exit 2")
        } else {
            Issue.record("Expected settled wait_for_job item")
        }

        // Multi-line or very long error details stay single-line and bounded when collapsed.
        let multilineErr = PCodePeekToolCall(
            id: 3, name: "wait_for_job",
            detail: "j5 → Failed · " + String(repeating: "x", count: 100) + "\nsecond line",
            failed: true, elapsedSeconds: 1.0, command: "make test")
        #expect(!multilineErr.collapsedShellSubject.contains("\n"))
        #expect(multilineErr.collapsedShellSubject.hasPrefix("make test → Failed · xxx"))
        #expect(multilineErr.collapsedShellSubject.hasSuffix("…"))

        // A job the runtime could not name still exposes its job id in the trailing column.
        let unknown = PCodePeekToolCall(
            id: 2, name: "wait_for_job", detail: "j9", failed: false, elapsedSeconds: nil, command: "")
        #expect(unknown.summaryText == "j9")
        #expect(unknown.jobID == "j9")
    }

    @Test @MainActor func collapsedShellSubjectAndSurfacesHandleEdgeCases() {
        // 1. "still running · preview capped" drops the redundant running/cap status.
        let capped = PCodePeekToolCall(
            id: 1, name: "shell",
            detail: "compile app · make app → j7 · still running · preview capped",
            failed: false, elapsedSeconds: nil, command: "make app",
            isRunning: true, isBackgroundJob: true, purpose: "compile app")
        #expect(capped.collapsedShellSubject == "compile app")
        #expect(capped.jobID == "j7")

        // 2. A command containing " → " with a purpose is not mis-split as an outcome.
        let arrowCmd = PCodePeekToolCall(
            id: 2, name: "shell",
            detail: "echo 'a → b'",
            failed: false, elapsedSeconds: 0.4, command: "echo 'a → b'",
            purpose: "print arrow")
        #expect(arrowCmd.collapsedShellSubject == "print arrow")

        let arrowCmdWithOutcome = PCodePeekToolCall(
            id: 3, name: "shell",
            detail: "print arrow · echo 'a → b' → exit 1",
            failed: false, elapsedSeconds: 0.4, command: "echo 'a → b'",
            exitCode: 1, purpose: "print arrow")
        #expect(arrowCmdWithOutcome.collapsedShellSubject == "print arrow → exit 1")

        // 3. A failed row whose detail was replaced with a bare error keeps both purpose and reason.
        let bareError = PCodePeekToolCall(
            id: 4, name: "shell",
            detail: "Permission denied",
            failed: true, elapsedSeconds: 0.1, command: "sudo rm -rf /tmp/x",
            purpose: "clean temp")
        #expect(bareError.collapsedShellSubject == "clean temp → Permission denied")

        // 4. Settled line count excludes the `[jN · exit ...]` status marker envelope.
        let silentExit = PCodePeekToolCall(
            id: 5, name: "shell",
            detail: "build → j8 · exit 0",
            failed: false, elapsedSeconds: 2.0, command: "make build",
            output: "[j8 · exit 0 · 2.0s]",
            isBackgroundJob: true, exitCode: 0, purpose: "build")
        #expect(PCodeToolCardView.expandableLineCount(for: silentExit) == 0)
        #expect(PCodeToolCardView.trailingMetaText(for: silentExit, isExpanded: false) == "j8")

        let twoLinesWithMarker = PCodePeekToolCall(
            id: 6, name: "shell",
            detail: "build → j8 · exit 0",
            failed: false, elapsedSeconds: 2.0, command: "make build",
            output: "line 1\nline 2\n[j8 · exit 0 · 2.0s]\nEarlier output was dropped; the full log is at /tmp/j8.log",
            isBackgroundJob: true, exitCode: 0, purpose: "build")
        #expect(PCodeToolCardView.expandableLineCount(for: twoLinesWithMarker) == 2)
        #expect(PCodeToolCardView.trailingMetaText(for: twoLinesWithMarker, isExpanded: false) == "j8 · 2 lines")

        // 5. Secondary renderers (plainText, nestedTicker, entryLine) share `collapsedSummaryText`.
        let item = PCodeTranscriptItem(id: "c1", payload: .tool(capped, isExpanded: false))
        #expect(item.plainText == "$ compile app")
        #expect(PCodeToolGrouper.nestedTicker(for: item) == "Compile app")
        let entry = PCodeToolGroupEntry(id: "c1", content: .tool(capped), depth: 1)
        let line = PCodeToolGroupCardView.entryLine(entry)
        #expect(line.name == "$")
        #expect(line.detail == "compile app")
    }

    @Test @MainActor func toolCardShowsCompactLineCountAndBottomCollapseWhenExpanded() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let snap = PCodeTypography.shared.snapshot
        let output = (1...25).map { "output line \($0)" }.joined(separator: "\n")
        let call = PCodePeekToolCall(
            id: 1,
            name: "run_command",
            detail: "make test",
            failed: false,
            elapsedSeconds: 1.4,
            command: "make test",
            output: output)

        #expect(PCodeToolCardView.expandableLineCount(for: call) == 25)

        let compactAttr = PCodeToolCardView.attributedText(for: call, isExpanded: false, typography: snap, theme: theme)
        // The count rides in the trailing label, never in the row's text.
        #expect(!compactAttr.string.contains("25 lines"))
        #expect(PCodeToolCardView.trailingMetaText(for: call, isExpanded: false) == "25 lines")
        #expect(PCodeToolCardView.trailingMetaText(for: call, isExpanded: true) == nil)

        let expandedAttr = PCodeToolCardView.attributedText(for: call, isExpanded: true, typography: snap, theme: theme)
        #expect(!expandedAttr.string.contains("· 25 lines"))
        #expect(expandedAttr.string.contains("output line 25"))

        let card = PCodeToolCardView()
        let compactH = card.configure(
            call: call,
            isExpanded: false,
            attributedText: compactAttr,
            width: 520,
            theme: theme,
            selectedRange: nil,
            onToggle: {})
        let expandedH = card.configure(
            call: call,
            isExpanded: true,
            attributedText: expandedAttr,
            width: 520,
            theme: theme,
            selectedRange: nil,
            onToggle: {})
        #expect(expandedH > compactH + 100)
    }

    @Test @MainActor func textFinderClientAndSearchIndexRoundTrip() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 640, height: 480)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView

        let items = [
            PCodeTranscriptItem(id: "p1", payload: .prompt(label: "You", text: "Find the needle", isSide: false), spacingAfter: 10),
            PCodeTranscriptItem(id: "m1", payload: .prose(markdown: "Here is the **needle** in prose.", referenceDefinitions: "", copyMarkdown: nil), spacingAfter: 10),
        ]
        doc.setItems(items, pinToBottom: false)

        let totalLen = doc.stringLength()
        #expect(totalLen > 20)

        var outRange = NSRange(location: 0, length: 0)
        var boundary: ObjCBool = false
        let firstChunk = doc.string(at: 0, effectiveRange: &outRange, endsWithSearchBoundary: &boundary)
        #expect(firstChunk.contains("Find the needle"))
        #expect(boundary.boolValue)

        // Select "needle" inside item 1 via NSTextFinderClient.selectedRanges
        let index = doc.currentSearchIndex()
        let item1Start = index.entries[1].utf16Location
        let item1Text = doc.plainTextForCopy(at: 1) as NSString
        let localRange = item1Text.range(of: "needle")
        #expect(localRange.location != NSNotFound)
        let flatMatch = NSRange(location: item1Start + localRange.location, length: localRange.length)
        doc.selectedRanges = [NSValue(range: flatMatch)]
        #expect(doc.selectedPlainText() == "needle")
        #expect(doc.firstSelectedRange == flatMatch)

        // scrollRangeToVisible unpins sticky-bottom
        doc.scrollToBottomAndPin()
        #expect(doc.stickyBottom.mode == .pinnedToBottom)
        doc.scrollRangeToVisible(flatMatch)
        #expect(doc.stickyBottom.mode == .userScrolledUp)
    }

    @Test @MainActor func accessibilityProxiesExposeVisibleRowsAndToggleTool() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 640, height: 480)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView

        let call = PCodePeekToolCall(
            id: 7,
            name: "run_command",
            detail: "ls -la",
            failed: false,
            elapsedSeconds: 0.2,
            command: "ls -la",
            output: "a\nb\nc")
        doc.setItems([
            PCodeTranscriptItem(id: "p1", payload: .prompt(label: "", text: "List files", isSide: false), spacingAfter: 10),
            PCodeTranscriptItem(id: "t1", payload: .tool(call, isExpanded: false), spacingAfter: 8),
        ], pinToBottom: false)

        #expect(doc.accessibilityRole() == .list)
        let children = (doc.accessibilityChildren() as? [PCodeTranscriptAccessibilityRowElement]) ?? []
        #expect(children.count == 2)
        // Unlabeled main prompts render only their text but still announce "You".
        #expect(children[0].accessibilityLabel() == "You")
        #expect(doc.plainTextForCopy(at: 0) == "List files")
        #expect(children[1].isExpandable)
        #expect(!doc.isItemExpanded(id: "t1"))

        // Pressing the expandable tool proxy toggles its expanded state.
        #expect(children[1].accessibilityPerformPress())
        #expect(doc.isItemExpanded(id: "t1"))
        #expect(!children[0].isAccessibilitySelectorAllowed(#selector(NSAccessibilityElement.accessibilityPerformPress)))
        #expect(children[1].isAccessibilitySelectorAllowed(#selector(NSAccessibilityElement.accessibilityPerformPress)))
    }

    @Test @MainActor func transcriptExposesAccessibilitySelectedTextAndRange() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 640, height: 480)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView

        doc.setItems([
            PCodeTranscriptItem(id: "p1", payload: .prompt(label: "", text: "Hello world", isSide: false), spacingAfter: 10),
            PCodeTranscriptItem(id: "m1", payload: .prose(markdown: "Second block", referenceDefinitions: "", copyMarkdown: nil), spacingAfter: 10),
        ], pinToBottom: false)

        // Empty selection returns "" (not nil) so AX clients know selection is supported.
        #expect(doc.accessibilitySelectedText() == "")
        #expect(doc.accessibilitySelectedTextRange() == NSRange(location: 0, length: 0))

        // Single-item selection.
        doc.setSelection(PCodeTranscriptSelection(
            anchor: .init(itemIndex: 0, utf16Offset: 6),
            focus: .init(itemIndex: 0, utf16Offset: 11)))
        #expect(doc.accessibilitySelectedText() == "world")
        #expect(doc.accessibilitySelectedTextRange() == NSRange(location: 0, length: 5))

        // Cross-item selection.
        doc.setSelection(PCodeTranscriptSelection(
            anchor: .init(itemIndex: 0, utf16Offset: 6),
            focus: .init(itemIndex: 1, utf16Offset: 6)))
        // The range length always matches the selected text's UTF-16 length.
        #expect(doc.accessibilitySelectedText() == "world\n\nSecond")
        #expect(doc.accessibilitySelectedTextRange() == NSRange(location: 0, length: 13))

        // A collapsed selection (what mouseDown sets) reads as empty.
        doc.setSelection(PCodeTranscriptSelection(
            anchor: .init(itemIndex: 0, utf16Offset: 3),
            focus: .init(itemIndex: 0, utf16Offset: 3)))
        #expect(doc.accessibilitySelectedText() == "")
        #expect(doc.accessibilitySelectedTextRange() == NSRange(location: 0, length: 0))

        // Cleared selection resets back to empty string and zero range.
        doc.setSelection(nil)
        #expect(doc.accessibilitySelectedText() == "")
        #expect(doc.accessibilitySelectedTextRange() == NSRange(location: 0, length: 0))
    }

    @Test @MainActor func selectableProseViewExposesAccessibilitySelectedText() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 240),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false)
        let view = PCodeSelectableProseView(frame: NSRect(x: 0, y: 0, width: 480, height: 240))
        window.contentView = view
        defer { window.contentView = nil }

        let attr = NSAttributedString(
            string: "Alpha beta gamma",
            attributes: [.font: NSFont.systemFont(ofSize: 14)])
        view.update(attributedText: attr, isDark: true, onOpenURL: nil)
        view.layoutSubtreeIfNeeded()

        #expect(view.accessibilitySelectedText() == "")
        #expect(view.accessibilitySelectedTextRange() == NSRange(location: 0, length: 0))

        view.selectAll(nil)
        #expect(view.accessibilitySelectedText() == "Alpha beta gamma")
        #expect(view.accessibilitySelectedTextRange() == NSRange(location: 0, length: 16))

        // Double-click selects a single word.
        let clickPoint = view.convert(NSPoint(x: 10, y: 8), to: nil)
        let doubleClick = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: clickPoint,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 2,
            pressure: 1))
        view.mouseDown(with: doubleClick)
        #expect(view.accessibilitySelectedText() == "Alpha")
        #expect(view.accessibilitySelectedTextRange() == NSRange(location: 0, length: 5))

        // Resigning first responder clears selection and AX selected text.
        _ = window.makeFirstResponder(nil)
        #expect(view.accessibilitySelectedText() == "")
        #expect(view.accessibilitySelectedTextRange() == NSRange(location: 0, length: 0))

        // Markdown hard breaks (U+2028) come out as newlines.
        view.update(
            attributedText: NSAttributedString(string: "one\u{2028}two", attributes: [.font: NSFont.systemFont(ofSize: 14)]),
            isDark: true,
            onOpenURL: nil)
        view.selectAll(nil)
        #expect(view.accessibilitySelectedText() == "one\ntwo")
        #expect(view.accessibilitySelectedTextRange() == NSRange(location: 0, length: 7))
    }

    @Test @MainActor func shortTranscriptWithBottomContentInsetDoesNotScrollTopOffscreen() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 640, height: 800)
        scrollView.bottomContentInset = 140
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView

        doc.setItems([
            PCodeTranscriptItem(id: "p1", payload: .prompt(label: "You", text: "Hello", isSide: false), spacingAfter: 10),
        ], pinToBottom: true)
        scrollView.layoutSubtreeIfNeeded()

        #expect(scrollView.contentView.bounds.origin.y <= 0.5)

        // Trailing newline in command output must not overcount lines by 1.
        let call = PCodePeekToolCall(id: 1, name: "run", detail: "cmd", failed: false, elapsedSeconds: nil, command: "cmd", output: "a\nb\nc\n")
        #expect(PCodeToolCardView.expandableLineCount(for: call) == 3)

        // contentView(at:effectiveCharacterRange:) covers separator offsets.
        doc.setItems([
            PCodeTranscriptItem(id: "a", payload: .prompt(label: "You", text: "Hi", isSide: false), spacingAfter: 10),
            PCodeTranscriptItem(id: "b", payload: .prose(markdown: "Bye", referenceDefinitions: "", copyMarkdown: nil), spacingAfter: 10),
        ], pinToBottom: false)
        let sepIdx = doc.currentSearchIndex().entries[0].utf16End
        var outRange = NSRange(location: 0, length: 0)
        _ = doc.contentView(at: sepIdx, effectiveCharacterRange: &outRange)
        #expect(NSLocationInRange(sepIdx, outRange))
    }

    @Test @MainActor func runningCommandStreamsLiveOutputAndSettlesCleanly() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let snap = PCodeTypography.shared.snapshot
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 640, height: 480)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        // Instant settles here are about folding, not the minimum time on screen.
        doc.minimumLiveCardSeconds = 0
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        reducer.apply(.turnStarted(prompt: "Run tests", isSide: false, runID: "r1"), reveal: true)
        reducer.apply(.toolStarted(
            callID: "c1",
            parentCallID: "",
            name: "shell",
            detail: "pytest tests/test_ui_surface.py",
            command: "pytest tests/test_ui_surface.py",
            purpose: "Run unit tests"), reveal: true)

        // Immediately visible as running and expandable before any output arrives.
        let idx = doc.indexOfItem(id: "call-c1")
        #expect(idx != nil)
        if let idx, case .tool(let runningCall, let expanded) = doc.items[idx].payload {
            #expect(runningCall.isRunning)
            #expect(runningCall.canExpand)
            #expect(!expanded)
            let compact = PCodeToolCardView.attributedText(for: runningCall, isExpanded: false, typography: snap, theme: theme)
            #expect(compact.string.hasPrefix("$ "))
            #expect(!compact.string.contains("· running"))
            let waiting = PCodeToolCardView.attributedText(for: runningCall, isExpanded: true, typography: snap, theme: theme)
            #expect(waiting.string.contains("Waiting for output"))
        } else {
            Issue.record("Expected running tool item for call-c1")
        }

        // Expand while running and stream live CommandOutput chunks.
        let children = (doc.accessibilityChildren() as? [PCodeTranscriptAccessibilityRowElement]) ?? []
        let toolProxy = children.first { $0.itemID == "call-c1" }
        #expect(toolProxy != nil)
        #expect(toolProxy?.accessibilityLabel()?.contains("running") == true)
        #expect(toolProxy?.accessibilityPerformPress() == true)
        #expect(doc.isItemExpanded(id: "call-c1"))

        reducer.apply(.commandOutput(callID: "c1", command: "pytest tests/test_ui_surface.py", output: "line 1\nline 2"), reveal: true)
        if let idx = doc.indexOfItem(id: "call-c1"), case .tool(let streamingCall, let expanded) = doc.items[idx].payload {
            #expect(streamingCall.isRunning)
            #expect(expanded)
            #expect(streamingCall.output.contains("line 2"))
            // Within liveOutputDelaySeconds, collapsed row stays single-line (no height flash).
            let collapsedEarly = PCodeToolCardView.attributedText(for: streamingCall, isExpanded: false, typography: snap, theme: theme)
            #expect(!collapsedEarly.string.contains("╰"))
            // Once past liveOutputDelaySeconds, the newest output line streams beneath the command.
            let afterDelay = Date().addingTimeInterval(PCodePeekToolCall.liveOutputDelaySeconds + 0.1)
            let collapsedLive = PCodeToolCardView.attributedText(for: streamingCall, isExpanded: false, typography: snap, theme: theme, now: afterDelay)
            #expect(collapsedLive.string.hasSuffix("\n╰\tline 2"))
            #expect(PCodeToolCardView.trailingMetaText(for: streamingCall, isExpanded: false) == "2 lines")
        } else {
            Issue.record("Expected streaming tool item for call-c1")
        }

        // Settling via ToolSummary stops the running indicator and preserves final output.
        reducer.apply(.toolSummary(
            callID: "c1",
            parentCallID: "",
            name: "shell",
            detail: "pytest tests/test_ui_surface.py",
            command: "pytest tests/test_ui_surface.py",
            failed: false,
            elapsedSeconds: 1.2,
            error: "",
            result: "line 1\nline 2\n2 passed",
            isBackgroundJob: false), reveal: true)
        if let idx = doc.indexOfItem(id: "call-c1"), case .tool(let settledCall, let expanded) = doc.items[idx].payload {
            #expect(!settledCall.isRunning)
            #expect(expanded)
            #expect(settledCall.output.contains("2 passed"))
            #expect(settledCall.formattedElapsed == "1.2s")
        } else {
            Issue.record("Expected settled tool item for call-c1")
        }
    }

    @Test func steeringJournalRecordDecodesAsUserPrompt() {
        let event = PCodeHostEventDecoder.decodeJournalRecord([
            "kind": "steering", "run_id": "r1", "prompt": "also check the docs",
        ])
        #expect(event == .user(text: "also check the docs"))
        #expect(PCodeHostEventDecoder.decodeJournalRecord(["kind": "steering", "prompt": ""]) == nil)
    }

    @Test @MainActor func steeringMidTurnShowsPromptRowAndTurnContinues() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 640, height: 480)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        reducer.apply(.turnStarted(prompt: "Fix it", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.message(markdown: "Looking."), reveal: false)
        reducer.apply(.toolStarted(callID: "c1", parentCallID: "", name: "shell", detail: "make", command: "make", purpose: ""), reveal: false)
        reducer.apply(.user(text: "also check the docs"), reveal: false)
        reducer.apply(.message(markdown: "Will do."), reveal: false)

        func promptIndex(_ text: String) -> Int? {
            doc.items.firstIndex {
                if case .prompt(_, let prompt, _) = $0.payload { return prompt == text }
                return false
            }
        }
        func proseIndex(_ text: String) -> Int? {
            doc.items.firstIndex {
                if case .prose(let markdown, _, _, _, _, _) = $0.payload { return markdown.contains(text) }
                return false
            }
        }
        guard let steer = promptIndex("also check the docs"), let reply = proseIndex("Will do.") else {
            Issue.record("Expected the steering prompt row and the reply after it")
            return
        }
        #expect(promptIndex("Fix it")! < steer)
        #expect(steer < reply)
        // A steering message is not a new turn: the running tool keeps running.
        if let idx = doc.indexOfItem(id: "call-c1"), case .tool(let call, _) = doc.items[idx].payload {
            #expect(call.isRunning)
        } else {
            Issue.record("Expected tool item c1")
        }
    }

    @Test func peekFlattenIncludesMidTurnSteeringInOrder() {
        let turn = PCodePeekTurn(
            id: 0,
            prompt: "Start task",
            blocks: [
                .markdown(id: 0, text: "First step."),
                .steering(id: 1, text: "Also check docs"),
                .markdown(id: 2, text: "Checked docs too."),
            ],
            status: .complete,
            side: false)
        let items = PCodeTranscriptItem.flatten(turns: [turn])
        let prompts = items.compactMap { item -> String? in
            if case .prompt(_, let text, _) = item.payload { return text }
            return nil
        }
        #expect(prompts == ["Start task", "Also check docs"])
        let steerIdx = items.firstIndex {
            if case .prompt(_, let text, _) = $0.payload { return text == "Also check docs" }
            return false
        }!
        let firstMsgIdx = items.firstIndex {
            if case .prose(let md, _, _, _, _, _) = $0.payload { return md.contains("First step.") }
            return false
        }!
        let secondMsgIdx = items.firstIndex {
            if case .prose(let md, _, _, _, _, _) = $0.payload { return md.contains("Checked docs too.") }
            return false
        }!
        #expect(firstMsgIdx < steerIdx && steerIdx < secondMsgIdx)
    }

    @Test @MainActor func turnEndedAndShellModeSettleRunningTools() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 640, height: 480)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        // Instant settles here are about folding, not the minimum time on screen.
        doc.minimumLiveCardSeconds = 0
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        // Cancelled turn settles any still-running tool call as failed and not running.
        reducer.apply(.turnStarted(prompt: "Sleep", isSide: false, runID: "r2"), reveal: true)
        reducer.apply(.toolStarted(callID: "c2", parentCallID: "", name: "shell", detail: "sleep 60", command: "sleep 60", purpose: ""), reveal: true)
        reducer.apply(.turnEnded(status: .cancelled), reveal: true)
        if let idx = doc.indexOfItem(id: "call-c2"), case .tool(let call, _) = doc.items[idx].payload {
            #expect(!call.isRunning)
            #expect(call.failed)
        } else {
            Issue.record("Expected cancelled tool item c2 to settle")
        }

        // `!command` shell mode: user -> commandOutput -> dropOutput -> shellResult coalesces onto one row.
        reducer.apply(.user(text: "!echo hi"), reveal: true)
        reducer.apply(.commandOutput(callID: "shell_mode_abc", command: "echo hi", output: "hi"), reveal: true)
        reducer.apply(.dropOutput(callID: "shell_mode_abc"), reveal: true)
        reducer.apply(.shellResult(command: "echo hi", output: "hi\n", failed: false, elapsedSeconds: 0.1), reveal: true)
        if let idx = doc.indexOfItem(id: "call-shell_mode_abc"), case .tool(let call, _) = doc.items[idx].payload {
            #expect(!call.isRunning)
            #expect(!call.failed)
            #expect(call.output.contains("hi"))
        } else {
            Issue.record("Expected shell_mode_abc to settle in-place")
        }

        // Completed edit_file diff card must NOT be overwritten by settleRunningItems at turnEnded.
        reducer.apply(.turnStarted(prompt: "Edit file", isSide: false, runID: "r3"), reveal: true)
        reducer.apply(.toolStarted(callID: "e1", parentCallID: "", name: "edit_file", detail: "foo.py", command: "", purpose: ""), reveal: true)
        reducer.apply(.editCompleted(callID: "e1", parentCallID: "", path: "foo.py", operation: "edit", patch: "+a\n-b", added: 1, removed: 1, truncated: false), reveal: true)
        reducer.apply(.toolSummary(callID: "e1", parentCallID: "", name: "edit_file", detail: "foo.py", command: "", failed: false, elapsedSeconds: 0.3, error: "", result: nil, isBackgroundJob: false), reveal: true)
        reducer.apply(.turnEnded(status: .complete), reveal: true)
        if let idx = doc.indexOfItem(id: "call-e1"), case .diff(let payload, _) = doc.items[idx].payload {
            #expect(payload.path == "foo.py")
            #expect(payload.added == 1)
            #expect(!payload.isPreview)
        } else {
            Issue.record("Expected completed diff card e1 to survive turnEnded")
        }

        // Clearing EditPreview (empty path) removes the preview card cleanly.
        reducer.apply(.turnStarted(prompt: "Preview", isSide: false, runID: "r4"), reveal: true)
        reducer.apply(.editPreview(callID: "edit-preview:0", path: "bar.py", text: "+x", kind: "edit"), reveal: true)
        #expect(doc.indexOfItem(id: "call-edit-preview:0") != nil)
        reducer.apply(.editPreview(callID: "edit-preview:0", path: "", text: "", kind: "edit"), reveal: true)
        #expect(doc.indexOfItem(id: "call-edit-preview:0") == nil)

        // Expanding a running silent shell command auto-collapses when it settles with no output.
        reducer.apply(.toolStarted(callID: "s1", parentCallID: "", name: "shell", detail: "sleep 1", command: "sleep 1", purpose: ""), reveal: true)
        let children = (doc.accessibilityChildren() as? [PCodeTranscriptAccessibilityRowElement]) ?? []
        #expect(children.first { $0.itemID == "call-s1" }?.accessibilityPerformPress() == true)
        #expect(doc.isItemExpanded(id: "call-s1"))
        reducer.apply(.toolSummary(callID: "s1", parentCallID: "", name: "shell", detail: "sleep 1", command: "sleep 1", failed: false, elapsedSeconds: 1.0, error: "", result: "", isBackgroundJob: false), reveal: true)
        #expect(!doc.isItemExpanded(id: "call-s1"))
    }

    // MARK: - Copy

    @MainActor private func commandKey(_ characters: String, keyCode: UInt16) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0,
            context: nil, characters: characters, charactersIgnoringModifiers: characters,
            isARepeat: false, keyCode: keyCode)!
    }

    @Test @MainActor func commandCCopiesSelectionWithoutAMenuShortcut() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 400)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        // Keep intermediary narration as a full prose row to verify it still gets no copy icon.
        doc.demoteNotes = false
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        doc.pasteboard = pasteboard

        doc.beginStreamingTurn(prompt: "Explain")
        doc.beginStreamingMessage(id: "msg-1")
        doc.appendStreamingDelta("First paragraph with **bold** words.\n\n```swift\nlet x = 42\n```\n\n")
        doc.finishStreamingMessage()

        // No selection: Cmd+C leaves the pasteboard alone.
        doc.keyDown(with: commandKey("c", keyCode: 8))
        #expect(pasteboard.string(forType: .string) == nil)

        let rendered = doc.plainTextForCopy(at: 1) as NSString
        let range = rendered.range(of: "paragraph with bold")
        #expect(range.location != NSNotFound)
        doc.setSelection(PCodeTranscriptSelection(
            anchor: .init(itemIndex: 1, utf16Offset: range.location),
            focus: .init(itemIndex: 1, utf16Offset: NSMaxRange(range))))
        doc.keyDown(with: commandKey("c", keyCode: 8))
        #expect(pasteboard.string(forType: .string) == "paragraph with bold")

        // Cmd+A then Cmd+C takes every block, prose into code.
        doc.keyDown(with: commandKey("a", keyCode: 0))
        doc.keyDown(with: commandKey("c", keyCode: 8))
        let all = pasteboard.string(forType: .string) ?? ""
        #expect(all.contains("First paragraph with bold words."))
        #expect(all.contains("let x = 42"))
    }

    @Test @MainActor func finishedTurnShowsInlineRightCopyIconOnceOnLastLine() throws {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 500)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        // Keep intermediary narration as a full prose row to verify it still gets no copy icon.
        doc.demoteNotes = false
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        doc.pasteboard = pasteboard

        let markdown = "Intro **paragraph**.\n\n```swift\nlet x = 42\n```\n\n- one\n- two\n"
        doc.beginStreamingTurn(prompt: "Explain")
        // Intermediate narration before a tool call must NOT get a copy icon.
        doc.beginStreamingMessage(id: "msg-0")
        doc.appendStreamingDelta("Let me check first.\n")
        doc.appendStreamingToolCall(PCodePeekToolCall(
            id: 1, name: "read_file", detail: "README.md", failed: false, elapsedSeconds: 0.1, command: ""))
        doc.beginStreamingMessage(id: "msg-1")
        doc.appendStreamingDelta(markdown)
        doc.finishStreamingTurn(status: .complete)

        // No extra answerActions row when the turn ends with prose.
        #expect(doc.items.filter { $0.kind == .answerActions }.isEmpty)

        // Only the final prose block of the completed turn shows the inline copy icon.
        let proseRows = doc.subviews.compactMap { $0 as? PCodeProseRowView }
        #expect(proseRows.count == 3)
        let visibleCopyRows = proseRows.filter { !$0.copyButton.isHidden }
        #expect(visibleCopyRows.count == 1)
        let finalRow = try #require(visibleCopyRows.first)

        // Short last line ("- two"): icon floats flush-right on the last line with 0 extra height.
        #expect(finalRow.copyButton.frame.maxX >= finalRow.bounds.width - 8)
        #expect(finalRow.bounds.height == finalRow.textView.frame.height + 4)
        #expect(finalRow.copyButton.alphaValue < 0.9)
        finalRow.setHovered(true)
        #expect(finalRow.copyButton.alphaValue < 0.9)
        finalRow.setButtonHovered(true)
        #expect(finalRow.copyButton.alphaValue == 1.0)
        pasteboard.clearContents()
        finalRow.copyButton.performClick(nil)
        #expect(pasteboard.string(forType: .string) == markdown)

        // Repeated configure calls during the "Copied" flash do not drift button width.
        let flashedWidth = finalRow.copyButton.frame.width
        let attr = NSAttributedString(string: "Short line")
        _ = finalRow.configure(
            attributedText: attr, copyMarkdown: markdown, showCopyButton: true,
            width: 640, theme: theme, selectedRange: nil)
        _ = finalRow.configure(
            attributedText: attr, copyMarkdown: markdown, showCopyButton: true,
            width: 640, theme: theme, selectedRange: nil)
        #expect(finalRow.copyButton.frame.width == flashedWidth)

        // A full-width last line drops the copy icon cleanly below the text with zero overlap.
        let wideText = NSAttributedString(
            string: String(repeating: "w", count: 18),
            attributes: [.font: NSFont.systemFont(ofSize: 13)])
        let wrappedHeight = finalRow.configure(
            attributedText: wideText, copyMarkdown: markdown, showCopyButton: true,
            width: 200, theme: theme, selectedRange: nil)
        #expect(wrappedHeight > finalRow.textView.frame.height + 4)
        #expect(finalRow.copyButton.frame.minY >= finalRow.textView.frame.maxY)

        // Saved turns flattened for Peek attach showCopyButton only to the final prose block.
        let flattened = PCodeTranscriptItem.flatten(turns: [
            PCodePeekTurn(
                id: 0,
                prompt: "Explain",
                blocks: [
                    .markdown(id: 0, text: "Checking..."),
                    .tool(PCodePeekToolCall(id: 1, name: "read_file", detail: "a.swift", failed: false, elapsedSeconds: 0.1, command: "")),
                    .markdown(id: 1, text: markdown),
                ],
                status: .complete,
                side: false),
        ])
        let proseFlags = flattened.compactMap { item -> Bool? in
            guard case .prose(_, _, _, let showCopy, _, _) = item.payload else { return nil }
            return showCopy
        }
        #expect(proseFlags == [false, false, true])
        #expect(flattened.filter { $0.kind == .answerActions }.isEmpty)

        // A turn ending in a code block falls back to a right-aligned answerActions row.
        let codeOnly = PCodeTranscriptItem.flatten(turns: [
            PCodePeekTurn(
                id: 1,
                prompt: "Snippet",
                blocks: [.markdown(id: 0, text: "```swift\nlet y = 1\n```")],
                status: .complete,
                side: false),
        ])
        #expect(codeOnly.filter { $0.kind == .answerActions }.count == 1)
    }

    @Test func markdownCopyableSnippetsMatchCopyUISemantics() {
        let response = """
        Two things:

        - Report it and paste:
          > SAML login fails for
          > **all** users.
          lazy continuation

        ```bash
        zed schema read
        ```

        > outer
        > > nested
        """
        let extracted = PCodeTranscriptMarkdown.copyableSnippets(from: response)
        #expect(extracted.snippets == [
            PCodeCopySnippet(kind: .quote, text: "SAML login fails for **all** users. lazy continuation"),
            PCodeCopySnippet(kind: .code(language: "bash"), text: "zed schema read"),
            PCodeCopySnippet(kind: .quote, text: "outer\n> nested"),
        ])

        // Quote opening straight on a list marker line strips the marker and `>`.
        let markerQuote = PCodeTranscriptMarkdown.copyableSnippets(from: "2. > quoted in list\n   > and more\n")
        #expect(markerQuote.snippets == [
            PCodeCopySnippet(kind: .quote, text: "quoted in list and more"),
        ])

        // Soft breaks join, hard breaks (`  ` and `\`), blank lines, lists, and fences stay intact.
        let wrappedQuote = "> one\n> two  \n> hard\\\n> break\n>\n> - item\n>   wraps\n>\n> ```\n> a\n> b\n> ```\n"
        #expect(
            PCodeTranscriptMarkdown.copyableSnippets(from: wrappedQuote).snippets == [
                PCodeCopySnippet(kind: .quote, text: "one two\nhard\nbreak\n\n- item wraps\n\n```\na\nb\n```"),
            ])

        // Tables, nested quote markers, escaped backslashes, and U+2028 unwrap edge cases.
        #expect(
            PCodeTranscriptMarkdown.unwrapMarkdown("Intro\n| a | b |\n|---|---|\n| 1 | 2 |\n")
                == "Intro\n| a | b |\n|---|---|\n| 1 | 2 |")
        #expect(
            PCodeTranscriptMarkdown.unwrapMarkdown("> | a |\n> |---|\n> | 1 |\n")
                == "> | a |\n> |---|\n> | 1 |")
        #expect(
            PCodeTranscriptMarkdown.unwrapMarkdown("> - > a\n>   > b\n")
                == "> - > a b")
        #expect(
            PCodeTranscriptMarkdown.unwrapMarkdown("ends \\\\\nnext\n")
                == "ends \\\\ next")
        #expect(
            PCodeTranscriptMarkdown.unwrapMarkdown("one\u{2028}two\nthree\n\nfour\nfive\n")
                == "one\u{2028}two three\n\nfour five")
        // Trailing CRLF strips cleanly without leaving a dangling newline.
        #expect(PCodeTranscriptMarkdown.unwrapMarkdown("one\r\ntwo\r\n") == "one two")
        // Multiple trailing blank lines inside a fenced block are stripped (no auto-exec on paste).
        #expect(
            PCodeTranscriptMarkdown.copyableSnippets(from: "```sh\necho hi\n\n\n```").snippets == [
                PCodeCopySnippet(kind: .code(language: "sh"), text: "echo hi"),
            ])
        // Indented code blocks starting with `~` or backticks are not mistaken for fenced code.
        #expect(
            PCodeTranscriptMarkdown.copyableSnippets(from: "Run:\n\n    ~/bin/deploy\n\n    ```example\n").snippets.isEmpty)
    }

    @Test func markdownParseBlocksAttachesQuoteCopyTextToTopLevelAndListNestedQuotes() {
        let md = """
        Options:

        1. Short:
           > First line
           > second line

        2. > Marker quote
           > continued

        > Split quote:
        > ```sh
        > echo hi
        > ```
        > after
        """
        let blocks = PCodeTranscriptMarkdown.parseBlocks(md)
        let quoteTexts = blocks.compactMap { block -> String? in
            if case .prose(_, _, _, let quoteCopy) = block { return quoteCopy }
            return nil
        }
        #expect(quoteTexts == [
            "First line second line",
            "Marker quote continued",
            "Split quote:\n```sh\necho hi\n```\nafter",
        ])

        // Nested blockquote inside an outer quote does not produce a second copy payload.
        let nested = PCodeTranscriptMarkdown.parseBlocks("> outer\n> > inner\n")
        #expect(nested.count == 1)
        if case .prose(_, _, _, let quoteCopy) = nested[0] {
            #expect(quoteCopy == "outer\n> inner")
        } else {
            Issue.record("Expected single prose block for nested quote")
        }

        // Tab after a list marker before a quote keeps the standalone marker clean (no stray `>`).
        let tabMarker = PCodeTranscriptMarkdown.parseBlocks("1.\t> tabbed quote\n")
        #expect(tabMarker.count == 2)
        if case .prose(let markerMD, _, _, let markerQuote) = tabMarker[0],
           case .prose(let bodyMD, _, _, let bodyQuote) = tabMarker[1]
        {
            #expect(markerMD == "1.")
            #expect(markerQuote == nil)
            #expect(bodyMD == "> tabbed quote")
            #expect(bodyQuote == "tabbed quote")
        } else {
            Issue.record("Expected marker prose and quote prose for tab-separated list quote")
        }
    }

    @Test @MainActor func quotableSectionsGetTheirOwnCopyButtonThatStripsQuoteMarkers() throws {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 600)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        // Keep intermediary narration as a full prose row to verify it still gets no copy icon.
        doc.demoteNotes = false
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        doc.pasteboard = pasteboard

        let markdown = """
        Here's what you can send:

        > Hey team,
        > - Deploy is out
        > - All checks green
        """
        doc.beginStreamingTurn(prompt: "Draft a Slack update")
        doc.beginStreamingMessage(id: "msg-quote")
        doc.appendStreamingDelta(markdown)
        doc.finishStreamingTurn(status: .complete)

        // Ending a turn with a quote puts the whole-answer copy button in answerActions so it
        // never collides with the quote's own Copy button.
        #expect(doc.items.filter { $0.kind == .answerActions }.count == 1)
        #expect(PCodeNativeCommands.messages(doc.items).filter { $0.role == .assistant }.map(\.text) == [markdown])

        let proseRows = doc.subviews.compactMap { $0 as? PCodeProseRowView }
        let quoteRows = proseRows.filter { !$0.quoteCopyButton.isHidden }
        #expect(quoteRows.count == 1)
        let quoteRow = try #require(quoteRows.first)
        #expect(quoteRow.copyButton.isHidden)

        // Short first line ("Hey team,") places the Copy button inline with zero extra height.
        #expect(quoteRow.bounds.height == quoteRow.textView.frame.height + 4)
        #expect(quoteRow.quoteCopyButton.frame.maxX >= quoteRow.bounds.width - 8)

        pasteboard.clearContents()
        quoteRow.quoteCopyButton.performClick(nil)
        #expect(pasteboard.string(forType: .string) == "Hey team,\n- Deploy is out\n- All checks green")

        // Hit-testing for the context menu resolves quote copy text on the quote row only.
        let quoteRowPoint = CGPoint(x: quoteRow.frame.midX, y: quoteRow.frame.midY)
        #expect(doc.quoteCopyText(at: quoteRowPoint) == "Hey team,\n- Deploy is out\n- All checks green")
        #expect(doc.quoteCopyText(at: CGPoint(x: 40, y: 4)) == nil)

        // Repeated configure calls during the "Copied" flash do not drift button width.
        let flashedWidth = quoteRow.quoteCopyButton.frame.width
        let shortAttr = PCodeTranscriptMarkdown.attributedString(
            forProse: "> Short quote",
            typography: PCodeTypography.shared.snapshot,
            theme: theme)
        _ = quoteRow.configure(
            attributedText: shortAttr, copyMarkdown: markdown, showCopyButton: false,
            quoteCopyText: "Short quote", width: 640, theme: theme, selectedRange: nil)
        _ = quoteRow.configure(
            attributedText: shortAttr, copyMarkdown: markdown, showCopyButton: false,
            quoteCopyText: "Short quote", width: 640, theme: theme, selectedRange: nil)
        #expect(quoteRow.quoteCopyButton.frame.width == flashedWidth)

        // A full-width first line adds a compact Quote header strip above the text so the
        // Copy button never overlaps the quote's text.
        let longQuoteMD = "> " + String(repeating: "word ", count: 24)
        let longAttr = PCodeTranscriptMarkdown.attributedString(
            forProse: longQuoteMD,
            typography: PCodeTypography.shared.snapshot,
            theme: theme)
        let headerHeight = quoteRow.configure(
            attributedText: longAttr, copyMarkdown: markdown, showCopyButton: false,
            quoteCopyText: "long quote", width: 240, theme: theme, selectedRange: nil)
        #expect(headerHeight > quoteRow.textView.frame.height + 4)
        #expect(quoteRow.quoteCopyButton.frame.maxY <= quoteRow.textView.frame.minY)

        // Streaming a split blockquote with nested fenced code updates the settled quote copy
        // text once the message finishes, keeps the whole-answer copy button in answerActions
        // outside the quote rail, and resolves quoteCopyText on trailing split rows too.
        doc.beginStreamingTurn(prompt: "Steps")
        doc.beginStreamingMessage(id: "msg-split")
        doc.appendStreamingDelta("> Run:\n> ```sh\n> echo hi\n> ```\n")
        doc.appendStreamingDelta("> Then check.\n")
        doc.finishStreamingTurn(status: .complete)
        let splitQuoteTexts = doc.items.compactMap { item -> String? in
            if case .prose(_, _, _, _, _, let q) = item.payload { return q }
            return nil
        }
        #expect(splitQuoteTexts.last == "Run:\n```sh\necho hi\n```\nThen check.")
        #expect(doc.items.last?.kind == .answerActions)
        if let trailingIdx = doc.items.lastIndex(where: {
            if case .prose(let md, _, _, let showCopy, let indent, _) = $0.payload {
                return md == "Then check." && !showCopy && indent.quoteDepth == 1
            }
            return false
        }) {
            let entry = doc.layoutEngine.entries[trailingIdx]
            let pt = CGPoint(x: 40, y: entry.yOffset + entry.height * 0.5)
            #expect(doc.quoteCopyText(at: pt) == "Run:\n```sh\necho hi\n```\nThen check.")
        } else {
            Issue.record("Expected trailing split-quote prose row without inline answer copy button")
        }
    }

    @Test @MainActor func contextMenuOffersCopySelectAllAndTheAnswer() throws {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 400)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        // Keep intermediary narration as a full prose row to verify it still gets no copy icon.
        doc.demoteNotes = false
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        doc.pasteboard = pasteboard

        let markdown = "Only **paragraph**.\n"
        doc.beginStreamingTurn(prompt: "Explain")
        doc.beginStreamingMessage(id: "msg-1")
        doc.appendStreamingDelta(markdown)
        doc.finishStreamingMessage()

        // The prompt row has no answer to copy; the prose row does.
        #expect(doc.answerMarkdown(at: CGPoint(x: 40, y: 4)) == nil)
        let proseRect = try #require(doc.characterRects(forItemAt: 1, localRange: NSRange(location: 0, length: 4)).first)
        let prosePoint = CGPoint(x: proseRect.midX, y: proseRect.midY)
        #expect(doc.answerMarkdown(at: prosePoint) == markdown)
        // Blank space under the last row belongs to no answer.
        #expect(doc.answerMarkdown(at: CGPoint(x: prosePoint.x, y: doc.frame.height + 200)) == nil)

        let windowPoint = doc.convert(prosePoint, to: nil)
        let event = try #require(NSEvent.mouseEvent(
            with: .rightMouseDown, location: windowPoint, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        let menu = try #require(doc.menu(for: event))
        #expect(menu.items.filter { !$0.isSeparatorItem }.map(\.title) == ["Copy", "Copy Answer as Markdown", "Select All", "Group Tool Calls", "Prompt Style"])
        let styles = try #require(menu.items.last?.submenu)
        #expect(styles.items.map(\.title) == PCodePromptStyle.allCases.map(\.title))
        #expect(styles.items.filter { $0.state == .on }.count == 1)
        let original = PCodeTranscriptPreferences.shared.promptStyle
        defer { PCodeTranscriptPreferences.shared.promptStyle = original }
        let barItem = try #require(styles.items.first { $0.representedObject as? String == "bar" })
        doc.menus.setPromptStyleFromMenu(barItem)
        #expect(doc.promptStyle == .bar)

        // Copy is offered only with a selection; the other two always.
        #expect(!doc.validateUserInterfaceItem(menu.items[0]))
        #expect(doc.menus.validateUserInterfaceItem(menu.items[1]))
        doc.selectAll(nil)
        #expect(doc.validateUserInterfaceItem(menu.items[0]))

        doc.menus.copyTextFromMenu(menu.items[1])
        #expect(pasteboard.string(forType: .string) == markdown)
    }

    @Test @MainActor func linkMenuItemsAreEnabledWhenTheMenuOpens() throws {
        let doc = PCodeTranscriptDocumentView(
            typography: PCodeTypography.shared.snapshot,
            theme: PCodeTranscriptTheme.make(background: .black, foreground: .white))
        let url = try #require(URL(string: "https://example.com"))
        let menu = doc.menus.contextMenu(
            for: .init(link: .init(url: url, opensInPcode: true, hasSession: true)), textResponder: doc)
        // What AppKit does as a menu opens: ask each item's target whether it applies.
        menu.update()
        let linkItems = menu.items.prefix { !$0.isSeparatorItem }
        #expect(linkItems.count > 2)
        #expect(linkItems.filter { !$0.isEnabled }.map(\.title) == [])
    }

    @Test @MainActor func composerFocusStillCopiesTheTranscriptSelection() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 400)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        let composer = NSView()

        doc.beginStreamingTurn(prompt: "Explain")
        doc.appendStreamingDelta("A paragraph.\n")
        doc.finishStreamingMessage()

        // Nothing selected: Cmd+C stays with the composer.
        #expect(!scrollView.copiesSelectionForComposer(firstResponder: composer))

        doc.selectAll(nil)
        #expect(scrollView.copiesSelectionForComposer(firstResponder: composer))
        // The document view handles its own Cmd+C in keyDown.
        #expect(!scrollView.copiesSelectionForComposer(firstResponder: doc))
        // A selection in the composer wins.
        scrollView.composerHasSelection = { true }
        #expect(!scrollView.copiesSelectionForComposer(firstResponder: composer))
    }

    // MARK: - Tool Grouping (Collapsed Summary Above Active Tools)

    @Test func transcriptPreferencesDefaultsToGroupedAndPersists() {
        let scratch = PCodeScratchDefaults("prefs")
        defer { scratch.remove() }
        let defaults = scratch.defaults

        let prefs = PCodeTranscriptPreferences(defaults: defaults)
        #expect(prefs.groupTools == true)

        prefs.groupTools = false
        let reloaded = PCodeTranscriptPreferences(defaults: defaults)
        #expect(reloaded.groupTools == false)
    }

    @Test func autoExpandDefaultsToEditsAndPersistsEmptySelection() {
        let scratch = PCodeScratchDefaults("autoExpand")
        defer { scratch.remove() }
        let prefs = PCodeTranscriptPreferences(defaults: scratch.defaults)
        #expect(prefs.autoExpand == [.edits])
        prefs.autoExpand = [.search, .reads]
        #expect(PCodeTranscriptPreferences(defaults: scratch.defaults).autoExpand == [.search, .reads])
        prefs.autoExpand = []
        #expect(PCodeTranscriptPreferences(defaults: scratch.defaults).autoExpand.isEmpty)
    }

    @Test func promptStyleDefaultsToBandAndPersists() {
        let scratch = PCodeScratchDefaults("prefs")
        defer { scratch.remove() }
        let defaults = scratch.defaults

        #expect(PCodeTranscriptPreferences(defaults: defaults).promptStyle == .band)
        PCodeTranscriptPreferences(defaults: defaults).promptStyle = .rightPill
        #expect(PCodeTranscriptPreferences(defaults: defaults).promptStyle == .rightPill)
        PCodeTranscriptPreferences(defaults: defaults).promptStyle = .leftWash
        #expect(PCodeTranscriptPreferences(defaults: defaults).promptStyle == .leftWash)
        defaults.set("bogus", forKey: "PCodeTranscriptPromptStyle")
        #expect(PCodeTranscriptPreferences(defaults: defaults).promptStyle == .band)
    }

    @Test @MainActor func promptStylesFrameTheRowDifferently() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let text = NSAttributedString(string: "Hello")
        func configure(_ style: PCodePromptStyle) -> (CGFloat, PCodePromptRowView) {
            let row = PCodePromptRowView()
            let h = row.configure(
                attributedText: text, isSidePrompt: false, style: style,
                width: 400, theme: theme, selectedRange: nil)
            return (h, row)
        }
        let (rightH, rightRow) = configure(.rightPill)
        let (leftH, leftRow) = configure(.leftWash)
        let (bandH, bandRow) = configure(.band)
        let (barH, barRow) = configure(.bar)
        // Right pill aligns text to the right edge; left wash stays on the left rail.
        #expect(rightRow.textView.frame.minX > leftRow.textView.frame.minX)
        #expect(rightH == leftH)
        #expect(bandH > rightH)
        #expect(rightH > barH)
        #expect(rightRow.hasVisibleSurface)
        #expect(leftRow.hasVisibleSurface)
        #expect(bandRow.hasVisibleSurface)
        #expect(!barRow.hasVisibleSurface)
    }

    @Test @MainActor func bandPromptTextLinesUpWithProseAndIsFirmer() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let row = PCodePromptRowView()
        _ = row.configure(
            attributedText: NSAttributedString(string: "Hello"), isSidePrompt: false, style: .band,
            width: 800, theme: theme, selectedRange: nil, bandColumn: (originX: 100, width: 600))
        #expect(row.textView.frame.minX == 100 + PCodeProseRowView.textInsetX)
        #expect(row.textView.frame.width == 600 - PCodeProseRowView.textInsetX * 2)

        #expect(PCodePromptStyle.band.bodyWeight(base: .regular) == .medium)
        #expect(PCodePromptStyle.bar.bodyWeight(base: .semibold) == .bold)
        #expect(PCodePromptStyle.leftWash.bodyWeight(base: .regular) == nil)
        #expect(PCodePromptStyle.rightPill.bodyWeight(base: .regular) == nil)
    }

    @Test @MainActor func columnMetricsCentersProseAndSlidesWideRowsInside() {
        typealias Doc = PCodeTranscriptDocumentView
        let pad = Doc.horizontalPadding

        // Roomy window: prose is centered; wider rows share its left edge and grow right.
        let roomy = Doc.columnMetrics(forAvailableWidth: 1600, proseMeasure: 540, wideMeasure: 800)
        #expect(roomy.proseWidth == 540)
        #expect(roomy.wideWidth == 800)
        #expect(roomy.originX == 530)
        #expect(roomy.maxX == 1600 - pad)
        #expect(roomy.minX(forWidth: 540) == 530)
        #expect(roomy.minX(forWidth: 800) == 530)

        // Medium window: prose stays centered; a row that would pass the right padding
        // slides left just enough, and no further than the left padding.
        let medium = Doc.columnMetrics(forAvailableWidth: 1000, proseMeasure: 540, wideMeasure: 800)
        #expect(medium.wideWidth == 800)
        #expect(medium.originX == 230)
        #expect(medium.minX(forWidth: 540) == 230)
        #expect(medium.minX(forWidth: 700) == 230)
        #expect(medium.minX(forWidth: 760) == 1000 - pad - 760)
        #expect(medium.minX(forWidth: 800) == 1000 - pad - 800)
        #expect(medium.minX(forWidth: 800) >= pad)

        // Window narrower than the prose measure: both clamp to the usable width.
        let narrow = Doc.columnMetrics(forAvailableWidth: 500, proseMeasure: 540, wideMeasure: 800)
        #expect(narrow.originX == pad)
        #expect(narrow.proseWidth == 500 - pad * 2)
        #expect(narrow.wideWidth == narrow.proseWidth)
        #expect(narrow.maxX == 500 - pad)
        #expect(narrow.minX(forWidth: narrow.wideWidth) == pad)

        // Wide is never narrower than prose.
        let inverted = Doc.columnMetrics(forAvailableWidth: 1600, proseMeasure: 700, wideMeasure: 500)
        #expect(inverted.wideWidth == 700)
    }

    @Test @MainActor func readingMeasureScalesWithFontSizeAndStyle() {
        func measures(_ style: PCodeTypography.Style, _ size: Double) -> (prose: CGFloat, wide: CGFloat) {
            PCodeTranscriptDocumentView.readingMeasures(for: PCodeTypographySnapshot(
                style: style, size: size, weight: .regular, codeFamilyAvailable: false))
        }
        let sans12 = measures(.sansAndMono, 12), sans14 = measures(.sansAndMono, 14), sans18 = measures(.sansAndMono, 18)
        #expect(sans12.prose < sans14.prose && sans14.prose < sans18.prose)
        #expect(sans12.wide < sans14.wide && sans14.wide < sans18.wide)
        // ~114 average characters of Avenir at 14pt is roughly 680–820pt, under wide.
        #expect(sans14.prose > 680 && sans14.prose < 820)
        #expect(sans14.wide > sans14.prose)
        // Mono glyphs are wider, so the same character count needs a wider column.
        let mono14 = measures(.mono, 14)
        #expect(mono14.prose > sans14.prose)
        #expect(mono14.wide >= mono14.prose)

        // The prose-width setting scales the measure linearly; wide never drops below it.
        let wider = PCodeTranscriptDocumentView.readingMeasures(for: PCodeTypographySnapshot(
            style: .sansAndMono, size: 14, weight: .regular, codeFamilyAvailable: false, proseWidth: 171))
        #expect(abs(wider.prose - sans14.prose * 1.5) <= 2)
        #expect(wider.wide >= wider.prose)
    }

    @Test @MainActor func calmDarkThemeSoftensForegroundAndTintsInlineCodePills() {
        let dark = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let light = PCodeTranscriptTheme.make(background: .white, foreground: .black)

        // Dark-mode primary body text is softened off-white, not harsh pure white.
        let darkFg = dark.foreground.usingColorSpace(.sRGB)!
        #expect(darkFg.redComponent < 0.96 && darkFg.redComponent > 0.80)
        #expect(darkFg.greenComponent < 0.96 && darkFg.greenComponent > 0.80)
        #expect(darkFg.blueComponent < 0.96 && darkFg.blueComponent > 0.80)

        // Light-mode primary body text stays crisp.
        let lightFg = light.foreground.usingColorSpace(.sRGB)!
        #expect(lightFg.redComponent < 0.05)

        // Inline code pill in dark mode has a cool slate tint (blue > red).
        let pillFill = dark.inlineCodeFill.usingColorSpace(.sRGB)!
        #expect(pillFill.alphaComponent >= 0.12)
        #expect(pillFill.blueComponent > pillFill.redComponent)

        let inlineFg = dark.inlineCodeForeground.usingColorSpace(.sRGB)!
        #expect(inlineFg.blueComponent >= inlineFg.redComponent)

        // Typography uses airier line height and smaller inline code scale in sans+mono.
        #expect(PCodeTypographySnapshot.bodyLineHeightRatio >= 1.45 && PCodeTypographySnapshot.bodyLineHeightRatio <= 1.55)
        let snap = PCodeTypographySnapshot(style: .sansAndMono, size: 15, weight: .medium, codeFamilyAvailable: false)
        #expect(snap.inlineCodeScale <= 0.88)

        // A lone session's reading column fills ~780-820pt, whatever a split needs, and
        // clamps cleanly to 24pt padding when narrow.
        #expect(snap.proseWidth == 114)
        let wideCol = PCodeTranscriptDocumentView.columnMetrics(forAvailableWidth: 1400, typography: snap)
        #expect(wideCol.proseWidth >= 760 && wideCol.proseWidth <= 840)
        let narrowCol = PCodeTranscriptDocumentView.columnMetrics(forAvailableWidth: 500, typography: snap)
        #expect(narrowCol.originX == PCodeTranscriptDocumentView.horizontalPadding)
        #expect(narrowCol.proseWidth == 500 - PCodeTranscriptDocumentView.horizontalPadding * 2)
    }

    @Test @MainActor func proseAndCodeRowsShareLeftEdgeAndRelayoutOnFontAndResize() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let small = PCodeTypographySnapshot(style: .sansAndMono, size: 12, weight: .regular, codeFamilyAvailable: false)
        let large = PCodeTypographySnapshot(style: .sansAndMono, size: 18, weight: .regular, codeFamilyAvailable: false)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 1800, height: 900)
        let doc = scrollView.transcriptDocumentView
        doc.updateAppearance(typography: small, theme: theme)
        scrollView.layoutSubtreeIfNeeded()
        let longLine = "let x = " + String(repeating: "a", count: 200)
        doc.setItems([
            PCodeTranscriptItem(id: "p", payload: .prose(markdown: "Some prose to read.", referenceDefinitions: "", copyMarkdown: nil), spacingAfter: 10),
            PCodeTranscriptItem(id: "c", payload: .codeBlock(language: "swift", code: longLine, fullCopyCode: longLine, showHeader: true, groupID: nil), spacingAfter: 10),
        ], pinToBottom: true)
        scrollView.layoutSubtreeIfNeeded()

        func frames() -> (prose: CGRect, code: CGRect)? {
            guard let prose = doc.subviews.first(where: { $0 is PCodeProseRowView }),
                  let code = doc.subviews.first(where: { $0 is PCodeCodeBlockView })
            else { return nil }
            return (prose.frame, code.frame)
        }
        guard let before = frames() else {
            Issue.record("Expected mounted prose and code rows")
            return
        }
        let smallColumn = doc.columnMetrics(forAvailableWidth: doc.bounds.width)
        #expect(before.prose.minX == before.code.minX)
        #expect(before.code.width > before.prose.width)
        #expect(before.code.width == smallColumn.wideWidth)
        #expect(before.prose.width == smallColumn.proseWidth)
        #expect(doc.rowSpan(at: 0).width == before.prose.width)
        #expect(doc.rowSpan(at: 1).width == before.code.width)

        doc.updateAppearance(typography: large, theme: theme)
        scrollView.layoutSubtreeIfNeeded()
        guard let grown = frames() else {
            Issue.record("Expected rows after font change")
            return
        }
        #expect(grown.prose.width > before.prose.width)
        #expect(grown.code.width > before.code.width)
        #expect(grown.prose.minX == grown.code.minX)

        // Narrow window: everything clamps to the usable width.
        scrollView.frame = CGRect(x: 0, y: 0, width: 600, height: 900)
        scrollView.layoutSubtreeIfNeeded()
        guard let narrow = frames() else {
            Issue.record("Expected rows after resize")
            return
        }
        let usable = doc.bounds.width - PCodeTranscriptDocumentView.horizontalPadding * 2
        #expect(narrow.prose.width == usable)
        #expect(narrow.code.width == usable)
        #expect(narrow.prose.minX == PCodeTranscriptDocumentView.horizontalPadding)
    }

    @Test @MainActor func wideRowsFitTheirContentAndToolsKeepTheProseMeasure() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let typography = PCodeTypographySnapshot(style: .sansAndMono, size: 14, weight: .regular, codeFamilyAvailable: false)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 1800, height: 900)
        let doc = scrollView.transcriptDocumentView
        doc.updateAppearance(typography: typography, theme: theme)
        doc.foldsFinishedWork = false
        doc.groupTools = false
        doc.demoteNotes = false
        scrollView.layoutSubtreeIfNeeded()

        let column = doc.columnMetrics(forAvailableWidth: doc.bounds.width)
        let codeFont = typography.codeNSFont(scale: typography.codeBlockScale)
        let advance = PCodeCodeBlockView.widestLineWidth(in: "M", font: codeFont)
        // A line a bit past the prose measure, but well inside the wide one.
        let midCount = Int(ceil(column.proseWidth / advance)) + 4
        let mid = String(repeating: "m", count: midCount)
        let long = String(repeating: "w", count: 400)
        func code(_ id: String, _ text: String, group: String? = nil) -> PCodeTranscriptItem {
            PCodeTranscriptItem(id: id, payload: .codeBlock(language: nil, code: text, fullCopyCode: text, showHeader: false, groupID: group), spacingAfter: 10)
        }
        let call = PCodePeekToolCall(id: 1, name: "shell", detail: "ls", failed: false, elapsedSeconds: 0.1, command: "ls", output: long)
        let table = PCodeMarkdownTable(
            headers: [PCodeMarkdownTableCell(markdown: "a", plainText: "a")],
            alignments: [.left],
            rows: [[PCodeMarkdownTableCell(markdown: "b", plainText: "b")]])
        doc.setItems([
            code("short", "let x = 1"),
            code("mid", mid),
            code("long", long),
            code("chunk1", "short", group: "g"),
            code("chunk2", mid, group: "g"),
            PCodeTranscriptItem(id: "tool", payload: .tool(call, isExpanded: true), spacingAfter: 10),
            PCodeTranscriptItem(id: "table", payload: .table(table), spacingAfter: 10),
        ], pinToBottom: true)
        scrollView.layoutSubtreeIfNeeded()

        let midWidth = PCodeCodeBlockView.naturalWidth(code: mid, typography: typography)
        #expect(midWidth > column.proseWidth && midWidth < column.wideWidth)
        #expect(doc.rowSpan(at: 0).width == column.proseWidth)
        #expect(doc.rowSpan(at: 1).width == midWidth)
        #expect(doc.rowSpan(at: 2).width == column.wideWidth)
        // Chunks of one code block share the widest chunk's width.
        #expect(doc.rowSpan(at: 3).width == midWidth)
        #expect(doc.rowSpan(at: 4).width == midWidth)
        // Tool cards stay on the prose measure even with long output; they hang into the
        // gutter so their text keeps the prose's edge, and end where the column ends.
        let hang = PCodeToolRowHeader.hang
        #expect(doc.rowSpan(at: 5).width == column.proseWidth + hang)
        #expect(doc.rowSpan(at: 5).x == doc.rowSpan(at: 0).x - hang)
        #expect(doc.rowSpan(at: 6).width == column.proseWidth)
        #expect(Set([0, 1, 2, 3, 4, 6].map { doc.rowSpan(at: $0).x }).count == 1)
        #expect(doc.rowSpan(at: 0).x == floor((doc.bounds.width - column.proseWidth) * 0.5))

        // Medium window: prose stays centered; a full-width code row slides left to fit,
        // while a nested one keeps the column's edge and is capped at the right padding.
        doc.setItems([
            code("prose-width", "let x = 1"),
            code("long", long),
            PCodeTranscriptItem(id: "nested", payload: .codeBlock(language: nil, code: long, fullCopyCode: long, showHeader: false, groupID: nil), spacingAfter: 10, depth: 1),
        ], pinToBottom: true)
        // Usable width between `wideWidth` (so it isn't clamped) and `2 * wide - prose`
        // (past which the centered prose column leaves room for a wide row on its right).
        let usable = column.wideWidth + floor((column.wideWidth - column.proseWidth) * 0.5)
        scrollView.frame = CGRect(x: 0, y: 0, width: usable + PCodeTranscriptDocumentView.horizontalPadding * 2, height: 900)
        scrollView.layoutSubtreeIfNeeded()
        let medium = doc.columnMetrics(forAvailableWidth: doc.bounds.width)
        #expect(medium.originX > PCodeTranscriptDocumentView.horizontalPadding)
        #expect(doc.rowSpan(at: 0).x == medium.originX)
        let wide = doc.rowSpan(at: 1)
        #expect(wide.width == medium.wideWidth)
        #expect(wide.x < medium.originX)
        #expect(wide.x + wide.width == medium.maxX)
        let nested = doc.rowSpan(at: 2)
        #expect(nested.x == medium.originX + 16)
        #expect(nested.x + nested.width == medium.maxX)
    }

    @Test @MainActor func stackedSettledToolsCollapseGapsAndRestoreOnExpand() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 400)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = false

        let t1 = PCodePeekToolCall(id: 1, name: "read_file", detail: "a.swift", failed: false, elapsedSeconds: 0.1, command: "", output: "line1\nline2")
        let t2 = PCodePeekToolCall(id: 2, name: "read_file", detail: "b.swift", failed: false, elapsedSeconds: 0.1, command: "", output: "line1\nline2")
        let t3 = PCodePeekToolCall(id: 3, name: "read_file", detail: "c.swift", failed: false, elapsedSeconds: 0.1, command: "", output: "line1\nline2")
        doc.setItems([
            PCodeTranscriptItem(id: "t1", payload: .tool(t1, isExpanded: false), spacingAfter: 4),
            PCodeTranscriptItem(id: "t2", payload: .tool(t2, isExpanded: false), spacingAfter: 4),
            PCodeTranscriptItem(id: "t3", payload: .tool(t3, isExpanded: false), spacingAfter: 4),
        ], pinToBottom: true)

        // Consecutive settled tools collapse gaps to 0; last item keeps its trailing spacing.
        #expect(doc.items[0].spacingAfter == 0)
        #expect(doc.items[1].spacingAfter == 0)
        #expect(doc.items[2].spacingAfter == 4)
    }

    @Test @MainActor func toolGrouperFoldsSettledToolsAboveActiveRunningTools() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let doc = PCodeTranscriptDocumentView(typography: PCodeTypography.shared.snapshot, theme: theme)
        doc.foldsFinishedWork = false
        doc.groupTools = true
        // Instant settles here are about folding, not the minimum time on screen.
        doc.minimumLiveCardSeconds = 0
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        reducer.apply(.turnStarted(prompt: "Inspect repo", isSide: false, runID: "r1"), reveal: false)
        // Two tools start in parallel -> both show as full active running cards.
        reducer.apply(.toolStarted(callID: "t1", parentCallID: "", name: "read_file", detail: "a.swift", command: "", purpose: ""), reveal: true)
        reducer.apply(.toolStarted(callID: "t2", parentCallID: "", name: "shell", detail: "pytest", command: "pytest", purpose: ""), reveal: true)

        #expect(doc.items.count == 3) // prompt + t1(running) + t2(running)
        #expect(doc.items[1].kind == .tool)
        #expect(doc.items[2].kind == .tool)

        // First tool finishes while second is still running -> lone settled t1 stays ungrouped above active t2.
        reducer.apply(.toolSummary(callID: "t1", parentCallID: "", name: "read_file", detail: "a.swift", command: "", failed: false, elapsedSeconds: 0.2, error: "", result: nil, isBackgroundJob: false), reveal: true)

        #expect(doc.items.map(\.kind) == [.prompt, .tool, .tool])
        #expect(doc.items[1].id == "call-t1")
        if case .tool(let settledCall, _) = doc.items[1].payload {
            #expect(settledCall.isRunning == false)
        } else {
            Issue.record("Expected ungrouped settled tool at index 1")
        }
        #expect(doc.items[2].id == "call-t2")
        if case .tool(let activeCall, _) = doc.items[2].payload {
            #expect(activeCall.isRunning == true)
        } else {
            Issue.record("Expected running tool at index 2")
        }

        // Start a third tool and settle the second -> two settled tools fold into a group row above active t3.
        reducer.apply(.toolStarted(callID: "t3", parentCallID: "", name: "read_file", detail: "b.swift", command: "", purpose: ""), reveal: true)
        reducer.apply(.toolSummary(callID: "t2", parentCallID: "", name: "shell", detail: "pytest", command: "pytest", failed: false, elapsedSeconds: 1.4, error: "", result: "ok", isBackgroundJob: false), reveal: true)

        #expect(doc.items.map(\.kind) == [.prompt, .toolGroup, .tool]) // prompt + toolGroup([t1, t2]) + t3(running)
        let groupID = doc.items[1].id
        if case .toolGroup(let payload) = doc.items[1].payload {
            #expect(payload.totalCount == 2)
            #expect(payload.plainSummaryText == "2 tools · 1 read · 1 shell")
            #expect(payload.absorbPulse == 1)
        } else {
            Issue.record("Expected toolGroup payload at index 1")
        }
        #expect(doc.items[2].id == "call-t3")
        if case .tool(let activeCall, _) = doc.items[2].payload {
            #expect(activeCall.isRunning == true)
        } else {
            Issue.record("Expected running tool t3 at index 2")
        }

        // Third tool finishes -> folds into the SAME group row (stable ID, pulse incremented).
        reducer.apply(.toolSummary(callID: "t3", parentCallID: "", name: "read_file", detail: "b.swift", command: "", failed: false, elapsedSeconds: 0.3, error: "", result: nil, isBackgroundJob: false), reveal: true)

        #expect(doc.items.count == 2) // prompt + toolGroup([t1, t2, t3])
        #expect(doc.items[1].id == groupID)
        if case .toolGroup(let payload) = doc.items[1].payload {
            #expect(payload.totalCount == 3)
            #expect(payload.plainSummaryText == "3 tools · 2 reads · 1 shell")
            #expect(payload.absorbPulse == 2)
            #expect(payload.formattedTotalElapsed == "1.9s")
        } else {
            Issue.record("Expected updated toolGroup at index 1")
        }
    }

    @Test @MainActor func fastSettlingToolKeepsItsCardUntilMinimumTimeOnScreen() async throws {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let doc = PCodeTranscriptDocumentView(typography: PCodeTypography.shared.snapshot, theme: theme)
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.minimumLiveCardSeconds = 0.2
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        reducer.apply(.turnStarted(prompt: "Inspect repo", isSide: false, runID: "r1"), reveal: false)
        // Seed one settled tool so that once t1's hold expires, [t0, t1] fold into a group above active t2.
        reducer.apply(.toolSummary(callID: "t0", parentCallID: "", name: "read_file", detail: "seed.swift", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: nil, isBackgroundJob: false), reveal: false)
        reducer.apply(.toolStarted(callID: "t1", parentCallID: "", name: "read_file", detail: "a.swift", command: "", purpose: ""), reveal: true)
        reducer.apply(.toolStarted(callID: "t2", parentCallID: "", name: "shell", detail: "pytest", command: "pytest", purpose: ""), reveal: true)
        reducer.apply(.toolSummary(callID: "t1", parentCallID: "", name: "read_file", detail: "a.swift", command: "", failed: false, elapsedSeconds: 0.01, error: "", result: nil, isBackgroundJob: false), reveal: true)

        // Settled at once, so its card stays (now finished) instead of folding straight away.
        #expect(doc.items.map(\.kind) == [.prompt, .tool, .tool, .tool])
        #expect(doc.items[2].id == "call-t1")
        if case .tool(let call, _) = doc.items[2].payload {
            #expect(call.isRunning == false)
        } else {
            Issue.record("Expected the settled t1 card at index 2")
        }

        try await Task.sleep(nanoseconds: 500_000_000)

        #expect(doc.items.map(\.kind) == [.prompt, .toolGroup, .tool])
        if case .toolGroup(let payload) = doc.items[1].payload {
            #expect(payload.totalCount == 2)
            #expect(payload.plainSummaryText == "2 reads")
            #expect(payload.absorbPulse == 1)
        } else {
            Issue.record("Expected t0 and t1 folded into a group")
        }
        #expect(doc.items[2].id == "call-t2")
    }

    @Test @MainActor func heldToolCardIgnoresAnEarlierHoldsTimerAndWaitsWhileExpanded() async throws {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let doc = PCodeTranscriptDocumentView(typography: PCodeTypography.shared.snapshot, theme: theme)
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.minimumLiveCardSeconds = 0.4
        let reducer = PCodeTranscriptEventReducer(documentView: doc)
        func start() {
            reducer.apply(.toolStarted(callID: "t1", parentCallID: "", name: "read_file", detail: "a.swift", command: "", purpose: ""), reveal: true)
        }
        func settle() {
            reducer.apply(.toolSummary(callID: "t1", parentCallID: "", name: "read_file", detail: "a.swift", command: "", failed: false, elapsedSeconds: 0.01, error: "", result: nil, isBackgroundJob: false), reveal: true)
        }

        reducer.apply(.turnStarted(prompt: "Inspect repo", isSide: false, runID: "r1"), reveal: false)
        // Seed one settled tool so collapsing t1 forms a 2-tool group once its hold expires.
        reducer.apply(.toolSummary(callID: "t0", parentCallID: "", name: "read_file", detail: "seed.swift", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: nil, isBackgroundJob: false), reveal: false)
        reducer.apply(.toolStarted(callID: "t2", parentCallID: "", name: "shell", detail: "pytest", command: "pytest", purpose: ""), reveal: true)
        start()
        settle() // First hold: its timer fires at ~0.4s.
        try await Task.sleep(nanoseconds: 250_000_000)
        start()
        settle() // Second hold, armed at ~0.25s: due at ~0.65s.

        try await Task.sleep(nanoseconds: 250_000_000) // ~0.5s: past the first hold's timer.
        #expect(doc.items.map(\.kind) == [.prompt, .tool, .tool, .tool])

        // Expanded by the user: the fold waits rather than pulling it out from under them.
        doc.toggleExpansionForAccessibility(id: "call-t1")
        try await Task.sleep(nanoseconds: 400_000_000) // ~0.9s
        #expect(doc.items.contains { $0.id == "call-t1" })

        doc.toggleExpansionForAccessibility(id: "call-t1")
        try await Task.sleep(nanoseconds: 600_000_000)
        #expect(doc.items.map(\.kind) == [.prompt, .toolGroup, .tool])
    }

    @Test @MainActor func toolGrouperKeepsLoneSettledToolUngrouped() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let doc = PCodeTranscriptDocumentView(typography: PCodeTypography.shared.snapshot, theme: theme)
        doc.foldsFinishedWork = false
        doc.groupTools = true
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        reducer.apply(.turnStarted(prompt: "Read one file", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.toolStarted(callID: "solo", parentCallID: "", name: "read_file", detail: "README.md", command: "", purpose: ""), reveal: false)
        reducer.apply(.toolSummary(callID: "solo", parentCallID: "", name: "read_file", detail: "README.md", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: nil, isBackgroundJob: false), reveal: false)
        reducer.apply(.message(markdown: "Done."), reveal: false)

        #expect(doc.items.map(\.kind) == [.prompt, .tool, .prose])
    }

    @Test @MainActor func toolGrouperFoldsCompletedEditsAndReportsFailures() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let doc = PCodeTranscriptDocumentView(typography: PCodeTypography.shared.snapshot, theme: theme)
        doc.foldsFinishedWork = false
        doc.groupTools = true
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        doc.autoExpand = []
        reducer.apply(.turnStarted(prompt: "Fix bug", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.editPreview(callID: "e1", path: "a.swift", text: "+line", kind: "edit"), reveal: false)
        reducer.apply(.editCompleted(callID: "e1", parentCallID: "", path: "a.swift", operation: "edit", patch: "+line", added: 1, removed: 0, truncated: false), reveal: false)
        reducer.apply(.toolSummary(callID: "e1", parentCallID: "", name: "edit_file", detail: "a.swift", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: nil, isBackgroundJob: false), reveal: false)
        reducer.apply(.editCompleted(callID: "e2", parentCallID: "", path: "b.swift", operation: "edit", patch: "+line2", added: 1, removed: 0, truncated: false), reveal: false)
        reducer.apply(.toolSummary(callID: "e2", parentCallID: "", name: "edit_file", detail: "b.swift", command: "", failed: false, elapsedSeconds: 0.2, error: "", result: nil, isBackgroundJob: false), reveal: false)
        reducer.apply(.toolSummary(callID: "s1", parentCallID: "", name: "shell", detail: "make test", command: "make test", failed: true, elapsedSeconds: 0.9, error: "exit 1", result: "FAIL", isBackgroundJob: false), reveal: false)
        // Active edit preview stays below the settled group until it completes.
        reducer.apply(.editPreview(callID: "e3", path: "c.swift", text: "+wip", kind: "edit"), reveal: false)

        // Failed calls keep their own conspicuous row rather than being buried in a group.
        #expect(doc.items.count == 4) // prompt + toolGroup([e1, e2]) + failed tool(s1) + e3(preview)
        #expect(doc.items[1].kind == .toolGroup)
        #expect(doc.items[2].kind == .tool)
        #expect(doc.items[2].id == "call-s1")
        #expect(doc.items[3].kind == .diff)
        if case .toolGroup(let payload) = doc.items[1].payload {
            #expect(payload.totalCount == 2)
            #expect(payload.succeededCount == 2)
            #expect(payload.failedCount == 0)
            #expect(payload.plainSummaryText == "2 edits")
        } else {
            Issue.record("Expected toolGroup payload")
        }
    }

    @Test func toolSummaryExitCodeDecodesAsIntegerOnly() throws {
        // Fields arrive as `JSONSerialization` output, where a bool is an NSNumber too.
        let json = #"{"nonzero": {"name": "shell", "failed": false, "exit_code": 1},"#
            + #" "hard": {"name": "shell", "failed": true, "exit_code": 127},"#
            + #" "legacy": {"name": "shell", "failed": true},"#
            + #" "boolish": {"name": "shell", "failed": false, "exit_code": true}}"#
        let records = try #require(
            JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: [String: Any]])
        func decoded(_ key: String, kind: String = "ToolSummary") -> (failed: Bool, exitCode: Int?)? {
            guard case .toolSummary(_, _, _, _, _, let failed, _, _, _, _, let exitCode, _, _, _, _, _, _)? =
                PCodeHostEventDecoder.decodeRuntimeEvent(kind: kind, fields: records[key] ?? [:])
            else { return nil }
            return (failed, exitCode)
        }
        #expect(decoded("nonzero")! == (false, 1))
        #expect(decoded("nonzero", kind: "JobFinished")! == (false, 1))
        #expect(decoded("hard")! == (true, 127))
        #expect(decoded("legacy")! == (true, nil))
        #expect(decoded("boolish")! == (false, nil))
        #expect(PCodePeekToolCall.exitCode(from: 1.5) == nil)
        #expect(PCodePeekToolCall.exitCode(from: "1") == nil)
        #expect(PCodePeekToolCall.exitCode(from: -9) == -9)
    }

    @Test func settledToolGlyphSeparatesNonZeroExitFromFailureAndShowsNothingOnSuccess() {
        func call(failed: Bool, exitCode: Int?) -> PCodePeekToolCall {
            PCodePeekToolCall(
                id: 1, name: "shell", detail: "grep x", failed: failed, elapsedSeconds: 0.1,
                command: "grep x", exitCode: exitCode)
        }
        let nonzero = call(failed: false, exitCode: 1)
        #expect(nonzero.exitedNonZero)
        #expect(PCodeToolCardView.glyphStatus(for: nonzero) == .attention)
        #expect(PCodeRowDisclosureGlyph.statusSymbol(.attention)?.name == "exclamationmark.circle")

        let hard = call(failed: true, exitCode: 127)
        #expect(!hard.exitedNonZero)
        #expect(PCodeToolCardView.glyphStatus(for: hard) == .failed)
        #expect(PCodeRowDisclosureGlyph.statusSymbol(.failed)?.name == "xmark.circle")

        // Older transcripts carry no exit code: `failed` alone decides, as before. A plain
        // success carries no news, so it gets no status glyph at all (no checkmark).
        #expect(PCodeToolCardView.glyphStatus(for: call(failed: true, exitCode: nil)) == .failed)
        #expect(PCodeToolCardView.glyphStatus(for: call(failed: false, exitCode: nil)) == .none)
        #expect(PCodeToolCardView.glyphStatus(for: call(failed: false, exitCode: 0)) == .none)
        #expect(PCodeRowDisclosureGlyph.statusSymbol(.none) == nil)
    }

    @Test func gutterGlyphShowsStatusAtRestAndTheChevronOnHoverOrExpanded() {
        typealias G = PCodeRowDisclosureGlyph
        // A plain row that can expand always shows its chevron.
        #expect(G.showsChevron(status: .none, canExpand: true, isExpanded: false, hovered: false))
        // A row with news shows the news at rest...
        #expect(!G.showsChevron(status: .failed, canExpand: true, isExpanded: false, hovered: false))
        #expect(!G.showsChevron(status: .running, canExpand: true, isExpanded: false, hovered: false))
        // ...and the chevron while hovered or expanded, so the click target reads as one.
        #expect(G.showsChevron(status: .failed, canExpand: true, isExpanded: false, hovered: true))
        #expect(G.showsChevron(status: .attention, canExpand: true, isExpanded: true, hovered: false))
        // Nothing to expand: never a chevron.
        #expect(!G.showsChevron(status: .none, canExpand: false, isExpanded: false, hovered: true))
    }

    @Test @MainActor func runningAndFailedCollapsedToolsStackFlushWithoutBorderFlash() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let snap = PCodeTypography.shared.snapshot
        let doc = PCodeTranscriptDocumentView(typography: snap, theme: theme)
        doc.foldsFinishedWork = false
        doc.groupTools = false

        let settled = PCodePeekToolCall(id: 1, name: "read_file", detail: "a.swift", failed: false, elapsedSeconds: 0.1, command: "")
        let running = PCodePeekToolCall(id: 2, name: "shell", detail: "pytest", failed: false, elapsedSeconds: nil, command: "pytest", isRunning: true, startedAt: Date())
        let failed = PCodePeekToolCall(id: 3, name: "shell", detail: "grep missing", failed: true, elapsedSeconds: 0.2, command: "grep missing", exitCode: 1)

        doc.setItems([
            PCodeTranscriptItem(id: "t1", payload: .tool(settled, isExpanded: false), spacingAfter: 4),
            PCodeTranscriptItem(id: "t2", payload: .tool(running, isExpanded: false), spacingAfter: 4),
            PCodeTranscriptItem(id: "t3", payload: .tool(failed, isExpanded: false), spacingAfter: 4),
        ], pinToBottom: true)

        // Running and failed collapsed rows stack seamlessly (spacingAfter == 0) so settling causes zero vertical jump.
        #expect(doc.items[0].spacingAfter == 0)
        #expect(doc.items[1].spacingAfter == 0)
        #expect(doc.items[2].spacingAfter == 4)

        // Collapsed running and failed rows are lines of quiet text, like settled ones: no
        // fill and no border at rest, so settling never flashes a frame.
        let runningCard = PCodeToolCardView()
        let runningAttr = PCodeToolCardView.attributedText(for: running, isExpanded: false, typography: snap, theme: theme)
        _ = runningCard.configure(call: running, isExpanded: false, attributedText: runningAttr, width: 480, theme: theme, selectedRange: nil, onToggle: {})
        #expect(runningCard.layer?.borderWidth == 0)
        #expect(runningCard.layer?.backgroundColor == nil)
        #expect(runningCard.glyphView.status == .running)

        let failedCard = PCodeToolCardView()
        let failedAttr = PCodeToolCardView.attributedText(for: failed, isExpanded: false, typography: snap, theme: theme)
        _ = failedCard.configure(call: failed, isExpanded: false, attributedText: failedAttr, width: 480, theme: theme, selectedRange: nil, onToggle: {})
        #expect(failedCard.layer?.borderWidth == 0)
        #expect(failedCard.layer?.backgroundColor == nil)
        #expect(failedCard.glyphView.status == .failed)
        // Collapsed, the exit code rides in the trailing slot rather than in the text.
        #expect(!failedAttr.string.contains("exit 1"))
        #expect(failedCard.metaLabel.stringValue == "exit 1")

        // When detail already includes the exit code (e.g. pcode's shell summary), it is stated once.
        let withInlineExit = PCodePeekToolCall(id: 4, name: "shell", detail: "pytest → j4 · exit 1", failed: false, elapsedSeconds: 0.2, command: "pytest", exitCode: 1)
        let inlineExitAttr = PCodeToolCardView.attributedText(for: withInlineExit, isExpanded: false, typography: snap, theme: theme)
        #expect(inlineExitAttr.string == "$ pytest")
        #expect(PCodeToolCardView.trailingMetaText(for: withInlineExit, isExpanded: false) == "exit 1")
        let expandedExitAttr = PCodeToolCardView.attributedText(for: withInlineExit, isExpanded: true, typography: snap, theme: theme)
        #expect(expandedExitAttr.string.components(separatedBy: "exit 1").count == 2)
    }

    @Test @MainActor func expandedToolGroupStacksActiveSiblingsAndDiffsFlushWithoutSnap() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 500)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.minimumLiveCardSeconds = 3.0
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        doc.autoExpand = []
        reducer.apply(.turnStarted(prompt: "Edit and test", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.toolSummary(callID: "t1", parentCallID: "", name: "read_file", detail: "a.swift", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: nil, isBackgroundJob: false), reveal: false)
        reducer.apply(.editCompleted(callID: "e1", parentCallID: "", path: "a.swift", operation: "edit", patch: "@@ -1 +1 @@\n-old\n+new\n", added: 1, removed: 1, truncated: false), reveal: false)
        reducer.apply(.toolStarted(callID: "t2", parentCallID: "", name: "shell", detail: "pytest", command: "pytest", purpose: ""), reveal: true)

        // Expand the group while t2 is running.
        let groupID = doc.items[1].id
        doc.toggleExpansionForAccessibility(id: groupID)
        // prompt + group + t1(depth 1) + e1(diff, depth 1) + t2(running, depth 1)
        #expect(doc.items.map(\.kind) == [.prompt, .toolGroup, .tool, .diff, .tool])
        #expect(doc.items[2].depth == 1)
        #expect(doc.items[3].depth == 1)
        #expect(doc.items[4].depth == 1)
        // t1 -> e1 -> t2 all stack flush (spacingAfter == 0) with no separate detached pill.
        #expect(doc.items[2].spacingAfter == 0)
        #expect(doc.items[3].spacingAfter == 0)
        let runningYBefore = doc.layoutEngine.entries[4].yOffset

        // Finish t2: stays at depth 1 and the exact same yOffset (no snap up or right, no absorb pulse).
        reducer.apply(.toolSummary(callID: "t2", parentCallID: "", name: "shell", detail: "pytest", command: "pytest", failed: false, elapsedSeconds: 0.2, error: "", result: "ok", isBackgroundJob: false), reveal: true)
        #expect(doc.items.map(\.kind) == [.prompt, .toolGroup, .tool, .diff, .tool])
        #expect(doc.items[4].depth == 1)
        #expect(doc.items[3].spacingAfter == 0)
        #expect(abs(doc.layoutEngine.entries[4].yOffset - runningYBefore) < 0.5)
        if case .toolGroup(let payload) = doc.items[1].payload {
            #expect(payload.totalCount == 3)
            #expect(payload.absorbPulse == 0)
        } else {
            Issue.record("Expected expanded toolGroup payload at index 1")
        }
    }

    @Test @MainActor func slowSettlingToolAndSwitchedInSessionStillHoldBeforeFolding() async throws {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let doc = PCodeTranscriptDocumentView(typography: PCodeTypography.shared.snapshot, theme: theme)
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.minimumLiveCardSeconds = 0.2
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        // Seed an already-running tool via setItems (simulating switching into a live session).
        let t0 = PCodePeekToolCall(id: 1, name: "read_file", detail: "a.swift", failed: false, elapsedSeconds: 0.1, command: "")
        let t1 = PCodePeekToolCall(id: 2, name: "read_file", detail: "b.swift", failed: false, elapsedSeconds: 0.1, command: "")
        let running = PCodePeekToolCall(id: 3, name: "shell", detail: "pytest", failed: false, elapsedSeconds: nil, command: "pytest", isRunning: true, startedAt: Date())
        doc.setItems([
            PCodeTranscriptItem(id: "call-t0", payload: .tool(t0, isExpanded: false), spacingAfter: 4),
            PCodeTranscriptItem(id: "call-t1", payload: .tool(t1, isExpanded: false), spacingAfter: 4),
            PCodeTranscriptItem(id: "call-t2", payload: .tool(running, isExpanded: false), spacingAfter: 5),
        ], pinToBottom: true)

        // Wait longer than minimumLiveCardSeconds while still running (slow command).
        try await Task.sleep(nanoseconds: 250_000_000)

        // Finish the slow command: it must hold briefly in settled state rather than snapping up immediately.
        reducer.apply(.toolSummary(callID: "t2", parentCallID: "", name: "shell", detail: "pytest", command: "pytest", failed: false, elapsedSeconds: 4.2, error: "", result: "ok", isBackgroundJob: false), reveal: true)
        #expect(doc.items.map(\.kind) == [.toolGroup, .tool])
        #expect(doc.items[1].id == "call-t2")

        try await Task.sleep(nanoseconds: 350_000_000)
        #expect(doc.items.map(\.kind) == [.toolGroup])
    }

    @Test @MainActor func expandingGroupAbsorbsHeldOpenSettledRowImmediatelyAndStacksCollapsedDiffs() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let snap = PCodeTypography.shared.snapshot
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 500)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.minimumLiveCardSeconds = 3.0
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        doc.autoExpand = []
        reducer.apply(.turnStarted(prompt: "Inspect and edit", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.toolSummary(callID: "t1", parentCallID: "", name: "read_file", detail: "a.swift", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: nil, isBackgroundJob: false), reveal: false)
        reducer.apply(.toolSummary(callID: "t2", parentCallID: "", name: "read_file", detail: "b.swift", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: nil, isBackgroundJob: false), reveal: false)
        reducer.apply(.toolStarted(callID: "e1", parentCallID: "", name: "edit_file", detail: "a.swift", command: "", purpose: ""), reveal: true)
        reducer.apply(.editCompleted(callID: "e1", parentCallID: "", path: "a.swift", operation: "edit", patch: "@@ -1 +1 @@\n-old\n+new\n", added: 1, removed: 1, truncated: false), reveal: true)

        // e1 just settled, so while collapsed it is held open below the 2-tool row; collapsed
        // rows are one quiet line each and stack flush into an even list.
        #expect(doc.items.map(\.kind) == [.prompt, .toolGroup, .diff])
        #expect(doc.items[1].spacingAfter == 0)

        // Expanding the group immediately absorbs the held-open settled diff into payload.entries.
        let groupID = doc.items[1].id
        doc.toggleExpansionForAccessibility(id: groupID)
        #expect(doc.items.map(\.kind) == [.prompt, .toolGroup, .tool, .tool, .diff])
        #expect(doc.items[4].depth == 1)
        #expect(doc.items[3].spacingAfter == 0)
        if case .toolGroup(let payload) = doc.items[1].payload {
            #expect(payload.totalCount == 3)
        } else {
            Issue.record("Expected expanded group with held-open diff already included")
        }

        // Expanding the diff breaks it out of the stack (neighbor restores spacing); collapsing re-stacks flush.
        doc.toggleExpansionForAccessibility(id: "call-e1")
        #expect(doc.items[3].spacingAfter > 0)
        doc.toggleExpansionForAccessibility(id: "call-e1")
        #expect(doc.items[3].spacingAfter == 0)

        // Collapsing the group folds all 3 entries cleanly with no dangling held-open row below it.
        doc.toggleExpansionForAccessibility(id: groupID)
        #expect(doc.items.map(\.kind) == [.prompt, .toolGroup])

        // A collapsed PCodeDiffCardView is a quiet line too: no fill, no border.
        let diffCard = PCodeDiffCardView()
        let diffPayload = PCodeDiffPayload(callID: "e1", path: "a.swift", operation: "edit", patch: "@@ -1 +1 @@\n-old\n+new\n", added: 1, removed: 1, isPreview: false, truncated: false, depth: 1, toolName: "edit_file")
        _ = diffCard.configure(payload: diffPayload, isExpanded: false, attributedPatch: NSAttributedString(), width: 480, naturalWidth: 0, typography: snap, theme: theme, documentView: nil, selectedRange: nil, onToggle: {})
        #expect(diffCard.layer?.borderWidth == 0)
        #expect(diffCard.layer?.backgroundColor == nil)
        #expect(diffCard.headerText.textContentStorage.attributedString?.string == "edit  a.swift  +1 −1")
    }

    @Test func friendlyToolNamesAreConciseAndHumanReadable() {
        #expect(PCodePeekToolCall.friendlyToolName(for: "shell") == "$")
        #expect(PCodePeekToolCall.friendlyToolName(for: "bash") == "$")
        #expect(PCodePeekToolCall.friendlyToolName(for: "run_command") == "$")
        #expect(PCodePeekToolCall.friendlyToolName(for: "wait_for_job") == "$")
        #expect(PCodePeekToolCall.friendlyToolName(for: "start_command", isShellLike: true) == "start")
        #expect(PCodePeekToolCall.friendlyToolName(for: "read_file") == "read")
        #expect(PCodePeekToolCall.friendlyToolName(for: "edit_file") == "edit")
        #expect(PCodePeekToolCall.friendlyToolName(for: "write_file") == "write")
        #expect(PCodePeekToolCall.friendlyToolName(for: "search_files") == "search")
        #expect(PCodePeekToolCall.friendlyToolName(for: "find_files") == "find")
        #expect(PCodePeekToolCall.friendlyToolName(for: "list_directory") == "list")
        #expect(PCodePeekToolCall.friendlyToolName(for: "delegate_task") == "Sub-agent")
        #expect(PCodePeekToolCall.friendlyToolName(for: "mcp_pcode_list_hosts") == "pcode list hosts")
        #expect(PCodePeekToolCall.friendlyToolName(for: "Answering…") == "Answering…")
    }

    @Test func groupWindowRowGlyphSeparatesNonZeroExitFromFailure() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        func glyph(failed: Bool, exitCode: Int?) -> String {
            let call = PCodePeekToolCall(
                id: 1, name: "shell", detail: "grep x", failed: failed, elapsedSeconds: 0.1,
                command: "grep x", exitCode: exitCode)
            let entry = PCodeToolGroupEntry(id: "call-1", content: .tool(call), depth: 0)
            return PCodeToolGroupCardView.windowGlyph(for: entry, theme: theme).0
        }
        #expect(glyph(failed: false, exitCode: 1) == "•")
        #expect(glyph(failed: true, exitCode: 127) == "✗")
        #expect(glyph(failed: false, exitCode: 0) == "✓")
        #expect(glyph(failed: false, exitCode: nil) == "✓")
    }

    @Test @MainActor func nonZeroExitIsNotCountedAsFailureAndSurvivesReplay() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let doc = PCodeTranscriptDocumentView(typography: PCodeTypography.shared.snapshot, theme: theme)
        doc.foldsFinishedWork = false
        doc.groupTools = true
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        reducer.apply(.turnStarted(prompt: "Search", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.toolSummary(callID: "s1", parentCallID: "", name: "shell", detail: "grep x", command: "grep x", failed: false, elapsedSeconds: 0.1, error: "", result: "", isBackgroundJob: false, exitCode: 1), reveal: false)
        reducer.apply(.toolSummary(callID: "s2", parentCallID: "", name: "shell", detail: "ls", command: "ls", failed: false, elapsedSeconds: 0.1, error: "", result: "a", isBackgroundJob: false, exitCode: 0), reveal: false)

        guard case .toolGroup(let payload) = doc.items[1].payload else {
            Issue.record("Expected toolGroup payload")
            return
        }
        #expect(payload.failedCount == 0)
        guard case .tool(let call) = payload.entries[0].content else {
            Issue.record("Expected tool entry")
            return
        }
        #expect(call.exitCode == 1 && call.exitedNonZero)

        let turn = PCodePeekTurn(id: 0, prompt: "Search", blocks: [.tool(call)], status: .complete, side: false)
        let steps = PCodeTranscriptStreamReplayer.buildSteps(from: [turn])
        #expect(steps.contains(.toolCall(name: "shell", detail: "grep x", command: "grep x", failed: false, exitCode: 1, elapsed: 0.1, id: call.id)))
    }

    @Test @MainActor func toolGrouperExcludesDelegatesAndBackgroundJobs() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let doc = PCodeTranscriptDocumentView(typography: PCodeTypography.shared.snapshot, theme: theme)
        doc.foldsFinishedWork = false
        doc.groupTools = true
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        reducer.apply(.turnStarted(prompt: "Delegate work", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.toolSummary(callID: "d1", parentCallID: "", name: "delegate_task", detail: "audit", command: "", failed: false, elapsedSeconds: 2.0, error: "", result: nil, isBackgroundJob: false), reveal: false)
        reducer.apply(.toolSummary(callID: "c1", parentCallID: "d1", name: "read_file", detail: "x.py", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: nil, isBackgroundJob: false), reveal: false)
        reducer.apply(.toolSummary(callID: "c2", parentCallID: "d1", name: "read_file", detail: "y.py", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: nil, isBackgroundJob: false), reveal: false)
        reducer.apply(.toolSummary(callID: "bg1", parentCallID: "", name: "shell", detail: "build", command: "build", failed: false, elapsedSeconds: 5.0, error: "", result: nil, isBackgroundJob: true), reveal: false)

        // prompt + single-line delegate (with inline nested count) + background job
        #expect(doc.items.map(\.kind) == [.prompt, .tool, .tool])
        #expect(doc.items[1].depth == 0)
        #expect(doc.items[2].depth == 0)
        if case .tool(let dCall, _) = doc.items[1].payload {
            #expect(dCall.nestedSummary?.totalCount == 2)
        } else {
            Issue.record("Expected delegate tool item")
        }
    }

    @Test @MainActor func delegateTickerHumanizesOnlyRecognizedActivity() {
        func ticker(_ name: String, _ detail: String) -> String {
            let call = PCodePeekToolCall(
                id: 1, name: name, detail: detail, failed: false, elapsedSeconds: nil,
                command: name == "shell" ? detail : "", isRunning: true)
            let item = PCodeTranscriptItem(id: "child", payload: .tool(call, isExpanded: false))
            return PCodeToolGrouper.nestedTicker(for: item)
        }
        #expect(ticker("read_file", "src/path/main.swift → lines 1–10") == "Reading main.swift")
        #expect(ticker("write_file", "src/path/main.swift") == "Writing main.swift")
        #expect(ticker("grep", #""a in b" in src · glob "*.swift""#) == #"Searching for "a in b""#)
        #expect(ticker("shell", "rg 'a|b' src tests") == "Searching for a|b")
        #expect(ticker("shell", "cd src; head -44 path/main.swift") == "Reading main.swift")
        #expect(ticker("shell", "cat a | sort") == "Running cat a | sort")
        #expect(ticker("shell", "rg 'x' src; make") == "Running rg 'x' src; make")
        #expect(ticker("custom_tool", "opaque\ninput") == "custom tool opaque input")
        let diff = PCodeDiffPayload(
            callID: "edit", path: "src/main.swift", operation: "edit", patch: "",
            added: 1, removed: 2, isPreview: true, truncated: false, depth: 1)
        let item = PCodeTranscriptItem(id: "edit", payload: .diff(diff, isExpanded: false))
        #expect(PCodeToolGrouper.nestedTicker(for: item) == "Editing main.swift")
    }

    @Test @MainActor func subAgentCallsShowOneLiveRowAndCollapseWhenParentSettles() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let doc = PCodeTranscriptDocumentView(typography: PCodeTypography.shared.snapshot, theme: theme)
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.minimumLiveCardSeconds = 0
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        reducer.apply(.turnStarted(prompt: "Delegate", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.toolStarted(callID: "d1", parentCallID: "", name: "delegate_task", detail: "audit", command: "", purpose: ""), reveal: true)
        reducer.apply(.message(markdown: "Waiting on the worker."), reveal: true)

        func delegateCall() -> PCodePeekToolCall? {
            guard let idx = doc.indexOfItem(id: "call-d1"),
                  case .tool(let call, _) = doc.items[idx].payload
            else { return nil }
            return call
        }

        // While the sub-agent runs, its nested calls roll into a single inline ticker on the
        // sub-agent's own line: no separate nested row mounts or shifts content below it.
        for n in 1...5 {
            reducer.apply(.toolStarted(callID: "c\(n)", parentCallID: "d1", name: "read_file", detail: "f\(n).py", command: "", purpose: ""), reveal: true)
            for settle in [false, true] {
                if settle {
                    reducer.apply(.toolSummary(callID: "c\(n)", parentCallID: "d1", name: "read_file", detail: "f\(n).py", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: nil, isBackgroundJob: false), reveal: true)
                }
                guard let call = delegateCall(), let nested = call.nestedSummary else {
                    Issue.record("Expected inline nested summary on delegate after call \(n)")
                    return
                }
                #expect(nested.totalCount == n)
                #expect(nested.runningCount == (settle ? 0 : 1))
                #expect(nested.activeTicker == "Reading f\(n).py")
                // prompt + single-line delegate + prose, whatever state the calls are in.
                #expect(doc.items.count == 3)
            }
        }

        // Parallel nested calls: a fast sibling finishing does not mask the still-running call.
        reducer.apply(.toolStarted(callID: "c6", parentCallID: "d1", name: "shell", detail: "slow", command: "slow", purpose: ""), reveal: true)
        reducer.apply(.toolStarted(callID: "c7", parentCallID: "d1", name: "read_file", detail: "fast.py", command: "", purpose: ""), reveal: true)
        reducer.apply(.toolSummary(callID: "c7", parentCallID: "d1", name: "read_file", detail: "fast.py", command: "", failed: false, elapsedSeconds: 0.05, error: "", result: nil, isBackgroundJob: false), reveal: true)
        #expect(delegateCall()?.nestedSummary?.activeTicker == "Running slow")

        // Out-of-order settle: parent finishes while c6 is still running -> stays visually
        // active with c6's ticker until c6 finishes, then drops to quiet settled summary.
        reducer.apply(.toolSummary(callID: "d1", parentCallID: "", name: "delegate_task", detail: "audit", command: "", failed: false, elapsedSeconds: 4.0, error: "", result: "All clean.", isBackgroundJob: false), reveal: true)
        #expect(delegateCall().map(PCodeToolCardView.isEffectivelyRunning) == true)
        #expect(delegateCall()?.nestedSummary?.activeTicker == "Running slow")

        reducer.apply(.toolSummary(callID: "c6", parentCallID: "d1", name: "shell", detail: "slow", command: "slow", failed: false, elapsedSeconds: 0.5, error: "", result: nil, isBackgroundJob: false), reveal: true)
        guard let settledCall = delegateCall(), let settledNested = settledCall.nestedSummary else {
            Issue.record("Expected settled delegate with nested summary")
            return
        }
        #expect(!PCodeToolCardView.isEffectivelyRunning(settledCall))
        #expect(PCodeToolCardView.glyphStatus(for: settledCall) == .succeeded)
        #expect(settledNested.activeTicker == nil)
        #expect(settledNested.totalCount == 7)
        #expect(doc.items.count == 3)

        // Mounted document layout height stays strictly constant from active ticker to settled quiet row.
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 480)
        scrollView.layoutSubtreeIfNeeded()
        let liveDoc = scrollView.transcriptDocumentView
        liveDoc.foldsFinishedWork = false
        liveDoc.groupTools = true
        liveDoc.minimumLiveCardSeconds = 0
        let liveReducer = PCodeTranscriptEventReducer(documentView: liveDoc)
        liveReducer.apply(.turnStarted(prompt: "Run", isSide: false, runID: "r2"), reveal: false)
        liveReducer.apply(.toolStarted(callID: "ld1", parentCallID: "", name: "delegate_task", detail: "work", command: "", purpose: ""), reveal: false)
        liveReducer.apply(.toolStarted(callID: "lc1", parentCallID: "ld1", name: "read_file", detail: "a.swift", command: "", purpose: ""), reveal: false)
        liveReducer.apply(.message(markdown: "Later content below the sub-agent."), reveal: false)
        liveDoc.layoutSubtreeIfNeeded()
        let activeHeight = liveDoc.layoutEngine.entries[1].height
        let proseYBefore = liveDoc.layoutEngine.entries[2].yOffset
        liveReducer.apply(.toolSummary(callID: "lc1", parentCallID: "ld1", name: "read_file", detail: "a.swift", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: nil, isBackgroundJob: false), reveal: false)
        liveReducer.apply(.toolSummary(callID: "ld1", parentCallID: "", name: "delegate_task", detail: "work", command: "", failed: false, elapsedSeconds: 1.0, error: "", result: "ok", isBackgroundJob: false), reveal: false)
        liveDoc.layoutSubtreeIfNeeded()
        #expect(abs(liveDoc.layoutEngine.entries[1].height - activeHeight) < 0.5)
        #expect(abs(liveDoc.layoutEngine.entries[2].yOffset - proseYBefore) < 0.5)

        // Expanding is the user's call, and lists every nested call directly below the sub-agent.
        doc.toggleExpansionForAccessibility(id: "call-d1")
        #expect(doc.items.count == 3 + 7)
        #expect(doc.items[2].id == "call-c1")
        #expect(doc.items[2].depth == 1)
        doc.toggleExpansionForAccessibility(id: "call-d1")
        #expect(doc.items.count == 3)
    }

    @Test @MainActor func subAgentRowIsQuietWithGlyphOnlyStatusAndStacksLikeOtherRows() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let snap = PCodeTypography.shared.snapshot

        let runningDelegate = PCodePeekToolCall(
            id: 0, name: "delegate_task", detail: "worker · audit", failed: false,
            elapsedSeconds: nil, command: "", isRunning: true)
        let delegateCall = PCodePeekToolCall(
            id: 1, name: "delegate_task", detail: "worker · audit", failed: false,
            elapsedSeconds: 3.0, command: "", output: "Done")
        let failedDelegate = PCodePeekToolCall(
            id: 2, name: "delegate_task", detail: "worker · failed", failed: true,
            elapsedSeconds: 1.0, command: "", output: "Err")
        let regularCall = PCodePeekToolCall(
            id: 3, name: "read_file", detail: "a.swift", failed: false,
            elapsedSeconds: 0.1, command: "", output: "")

        // Only delegates show a checkmark on success; ordinary tools stay quiet.
        #expect(PCodeToolCardView.glyphStatus(for: runningDelegate) == .running)
        #expect(PCodeToolCardView.glyphStatus(for: delegateCall) == .succeeded)
        #expect(PCodeToolCardView.glyphStatus(for: failedDelegate) == .failed)
        #expect(PCodeToolCardView.glyphStatus(for: regularCall) == .none)
        // The failed sub-agent's label is not tinted: only the glyph carries the failure.
        let failedAttr = PCodeToolCardView.attributedText(for: failedDelegate, isExpanded: false, typography: snap, theme: theme)
        let failureTint = theme.toolFailureForeground
        var tinted = false
        failedAttr.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: failedAttr.length)) { value, _, _ in
            if let color = value as? NSColor, color == failureTint { tinted = true }
        }
        #expect(!tinted)

        // Collapsed, running or settled, a sub-agent is one quiet line at a constant height
        // on its neighbours' left edge: no fill, no rail, no indent, and a spinner while running.
        let card = PCodeToolCardView()
        let runningAttr = PCodeToolCardView.attributedText(for: runningDelegate, isExpanded: false, typography: snap, theme: theme)
        let runningH = card.configure(call: runningDelegate, isExpanded: false, attributedText: runningAttr, width: 480, theme: theme, selectedRange: nil, onToggle: {})
        #expect(card.delegateAccentRail.isHidden)
        #expect(card.glyphView.frame.minX == PCodeToolRowHeader.glyphX)
        #expect(card.textView.frame.minX == PCodeToolRowHeader.textX)
        #expect(card.layer?.backgroundColor == nil)
        #expect(card.glyphView.status == .running)

        let delegateAttr = PCodeToolCardView.attributedText(for: delegateCall, isExpanded: false, typography: snap, theme: theme)
        let settledH = card.configure(call: delegateCall, isExpanded: false, attributedText: delegateAttr, width: 480, theme: theme, selectedRange: nil, onToggle: {})
        #expect(card.delegateAccentRail.isHidden)
        #expect(card.textView.frame.minX == PCodeToolRowHeader.textX)
        #expect(card.layer?.backgroundColor == nil)
        #expect(abs(settledH - runningH) < 0.5)
        #expect(!card.glyphView.showsChevron)
        card.setHovered(true)
        #expect(card.glyphView.showsChevron)
        card.setHovered(false)
        #expect(!card.glyphView.showsChevron)

        // Expanded, a delegate brings back its rail spanning the full card height and a subtle border.
        let expandedAttr = PCodeToolCardView.attributedText(for: delegateCall, isExpanded: true, typography: snap, theme: theme)
        let expandedH = card.configure(call: delegateCall, isExpanded: true, attributedText: expandedAttr, width: 480, theme: theme, selectedRange: nil, onToggle: {})
        #expect(!card.delegateAccentRail.isHidden)
        #expect(abs(card.delegateAccentRail.frame.height - expandedH) < 0.5)
        #expect(card.layer?.borderWidth == 1)

        // Reuse as a regular tool clears the delegate rail.
        card.resetForTranscriptReuse()
        #expect(card.delegateAccentRail.isHidden)
        let regularAttr = PCodeToolCardView.attributedText(for: regularCall, isExpanded: false, typography: snap, theme: theme)
        _ = card.configure(call: regularCall, isExpanded: false, attributedText: regularAttr, width: 480, theme: theme, selectedRange: nil, onToggle: {})
        #expect(card.delegateAccentRail.isHidden)

        // In the document, a collapsed sub-agent stacks flush with its neighbours like any
        // other collapsed row, so the run reads as one even list.
        let doc = PCodeTranscriptDocumentView(typography: snap, theme: theme)
        doc.foldsFinishedWork = false
        doc.groupTools = false
        let reducer = PCodeTranscriptEventReducer(documentView: doc)
        reducer.apply(.turnStarted(prompt: "Run", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.toolSummary(callID: "t1", parentCallID: "", name: "read_file", detail: "a.swift", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: nil, isBackgroundJob: false), reveal: false)
        reducer.apply(.toolSummary(callID: "d1", parentCallID: "", name: "delegate_task", detail: "audit", command: "", failed: false, elapsedSeconds: 2.0, error: "", result: "ok", isBackgroundJob: false), reveal: false)
        reducer.apply(.toolSummary(callID: "t2", parentCallID: "", name: "read_file", detail: "b.swift", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: nil, isBackgroundJob: false), reveal: false)
        reducer.apply(.toolSummary(callID: "t3", parentCallID: "", name: "read_file", detail: "c.swift", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: nil, isBackgroundJob: false), reveal: false)
        #expect(doc.items[1].spacingAfter == 0)
        #expect(doc.items[2].spacingAfter == 0)
        #expect(doc.items[3].spacingAfter == 0)

        // Grouped mode: the finished sub-agent stays its own single line and never merges
        // into an anonymous tool pill with neighboring tools.
        doc.foldsFinishedWork = false
        doc.groupTools = true
        reducer.apply(.toolSummary(callID: "t0", parentCallID: "", name: "read_file", detail: "z.swift", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: nil, isBackgroundJob: false), reveal: false)
        #expect(doc.items.map(\.kind) == [.prompt, .tool, .tool, .toolGroup])
        #expect(doc.items[2].id == "call-d1")
        guard case .toolGroup(let trailing) = doc.items[3].payload else { return }
        #expect(trailing.entries.map(\.id) == ["call-t2", "call-t3", "call-t0"])
    }

    @Test @MainActor func expandedWindowSummaryTracksNonGroupableChildren() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let doc = PCodeTranscriptDocumentView(typography: PCodeTypography.shared.snapshot, theme: theme)
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.minimumLiveCardSeconds = 0
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        reducer.apply(.turnStarted(prompt: "Delegate", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.toolStarted(callID: "d1", parentCallID: "", name: "delegate_task", detail: "audit", command: "", purpose: ""), reveal: true)
        // A nested delegate updates its parent sub-agent's inline nested summary even while expanded.
        reducer.apply(.toolStarted(callID: "n1", parentCallID: "d1", name: "delegate_task", detail: "inner", command: "", purpose: ""), reveal: true)
        doc.toggleExpansionForAccessibility(id: "call-d1")
        #expect(doc.indexOfItem(id: "call-n1") != nil)

        reducer.apply(.toolSummary(callID: "n1", parentCallID: "d1", name: "delegate_task", detail: "inner", command: "", failed: false, elapsedSeconds: 1.0, error: "", result: nil, isBackgroundJob: false), reveal: true)
        guard case .tool(let parentCall, _) = doc.items[1].payload,
              let nested = parentCall.nestedSummary
        else {
            Issue.record("Expected inline nested summary on expanded delegate")
            return
        }
        #expect(nested.runningCount == 0)
        #expect(nested.totalCount == 1)
    }

    @Test @MainActor func toolGroupExpandCollapseAndLivePreferenceToggle() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 400)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = true
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        reducer.apply(.turnStarted(prompt: "Run tools", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.toolSummary(callID: "t1", parentCallID: "", name: "read_file", detail: "a.swift", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: nil, isBackgroundJob: false), reveal: false)
        reducer.apply(.toolSummary(callID: "t2", parentCallID: "", name: "shell", detail: "ls", command: "ls", failed: false, elapsedSeconds: 0.2, error: "", result: "a.swift", isBackgroundJob: false), reveal: false)

        #expect(doc.items.count == 2) // prompt + toolGroup
        let groupID = doc.items[1].id

        // Expand group -> children appear indented directly below the group header.
        doc.toggleExpansionForAccessibility(id: groupID)
        #expect(doc.items.count == 4) // prompt + toolGroup + t1 + t2
        #expect(doc.items[2].id == "call-t1")
        #expect(doc.items[2].depth == 1)
        #expect(doc.items[3].id == "call-t2")
        #expect(doc.items[3].depth == 1)

        // Collapse group -> back to single summary row.
        doc.toggleExpansionForAccessibility(id: groupID)
        #expect(doc.items.count == 2)

        // Toggle flat layout option -> shows all individual tools without group row.
        doc.foldsFinishedWork = false
        doc.groupTools = false
        #expect(doc.items.map(\.kind) == [.prompt, .tool, .tool])
        #expect(doc.items[1].depth == 0)
        #expect(doc.items[2].depth == 0)

        // Toggle back to grouped layout -> folds cleanly again.
        doc.foldsFinishedWork = false
        doc.groupTools = true
        #expect(doc.items.map(\.kind) == [.prompt, .toolGroup])
    }

    @Test @MainActor func expandedToolGroupAbsorbPreservesRevisionsAndSelectionRemapsAcrossExpand() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 500)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = true
        // Instant settles here are about folding, not the minimum time on screen.
        doc.minimumLiveCardSeconds = 0
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        reducer.apply(.turnStarted(prompt: "Inspect", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.toolSummary(callID: "t1", parentCallID: "", name: "read_file", detail: "a.swift", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: nil, isBackgroundJob: false), reveal: false)
        reducer.apply(.toolSummary(callID: "t2", parentCallID: "", name: "read_file", detail: "b.swift", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: nil, isBackgroundJob: false), reveal: false)
        reducer.apply(.toolStarted(callID: "t3", parentCallID: "", name: "shell", detail: "ls", command: "ls", purpose: ""), reveal: false)

        // Expand the group while t3 is running, then finish t3 (oldMid.count == newMid.count == 4).
        let groupID = doc.items[1].id
        doc.toggleExpansionForAccessibility(id: groupID)
        #expect(doc.items.count == 5) // prompt + group + t1 + t2 + t3(running)
        let t1RevBefore = doc.items[2].revision

        reducer.apply(.toolSummary(callID: "t3", parentCallID: "", name: "shell", detail: "ls", command: "ls", failed: false, elapsedSeconds: 0.2, error: "", result: "ok", isBackgroundJob: false), reveal: true)
        // t1's revision must stay synced with rawItems (no revision drift).
        #expect(doc.items[2].revision == t1RevBefore)
        if let rawIdx = doc.indexOfRawItem(id: "call-t1") {
            #expect(doc.items[2].revision == doc.rawItems[rawIdx].revision)
        }

        // Collapse group, append prose, select part of prose, then expand group above it:
        // selection must remap onto the prose row instead of shifting onto a tool row.
        doc.toggleExpansionForAccessibility(id: groupID)
        reducer.apply(.message(markdown: "Final answer text."), reveal: false)
        guard let proseIdxBefore = doc.items.firstIndex(where: { $0.kind == .prose }) else {
            Issue.record("Expected prose item")
            return
        }
        doc.setSelection(PCodeTranscriptSelection(
            anchor: .init(itemIndex: proseIdxBefore, utf16Offset: 0),
            focus: .init(itemIndex: proseIdxBefore, utf16Offset: 5)))
        #expect(doc.selectedPlainText() == "Final")

        doc.toggleExpansionForAccessibility(id: groupID)
        #expect(doc.selectedPlainText() == "Final")
        doc.toggleExpansionForAccessibility(id: groupID)
        #expect(doc.selectedPlainText() == "Final")
    }

    @Test @MainActor func outOfOrderParallelCompletionAndCustomParentToolGrouping() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let doc = PCodeTranscriptDocumentView(typography: PCodeTypography.shared.snapshot, theme: theme)
        doc.foldsFinishedWork = false
        doc.groupTools = true
        // Instant settles here are about folding, not the minimum time on screen.
        doc.minimumLiveCardSeconds = 0
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        reducer.apply(.turnStarted(prompt: "Parallel", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.toolStarted(callID: "p1", parentCallID: "", name: "shell", detail: "slow", command: "slow", purpose: ""), reveal: true)
        reducer.apply(.toolStarted(callID: "p2", parentCallID: "", name: "read_file", detail: "fast.swift", command: "", purpose: ""), reveal: true)
        reducer.apply(.toolStarted(callID: "p3", parentCallID: "", name: "read_file", detail: "fast2.swift", command: "", purpose: ""), reveal: true)

        // p2 finishes before p1 -> lone settled p2 moves above still-running p1/p3 without forming a 1-tool group.
        reducer.apply(.toolSummary(callID: "p2", parentCallID: "", name: "read_file", detail: "fast.swift", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: nil, isBackgroundJob: false), reveal: true)
        #expect(doc.items.map(\.kind) == [.prompt, .tool, .tool, .tool])
        #expect(doc.items[1].id == "call-p2")
        #expect(doc.items[2].id == "call-p1")

        // p3 finishes before p1 -> [p2, p3] fold into a group above still-running p1.
        reducer.apply(.toolSummary(callID: "p3", parentCallID: "", name: "read_file", detail: "fast2.swift", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: nil, isBackgroundJob: false), reveal: true)
        #expect(doc.items.map(\.kind) == [.prompt, .toolGroup, .tool])
        #expect(doc.items[2].id == "call-p1")
        let stableGroupID = doc.items[1].id

        // p1 finishes -> folds into the SAME group ID.
        reducer.apply(.toolSummary(callID: "p1", parentCallID: "", name: "shell", detail: "slow", command: "slow", failed: false, elapsedSeconds: 1.0, error: "", result: nil, isBackgroundJob: false), reveal: true)
        #expect(doc.items.map(\.kind) == [.prompt, .toolGroup])
        #expect(doc.items[1].id == stableGroupID)

        // Non-delegate parent tool with nested depth-1 children stays ungrouped so children aren't orphaned.
        reducer.apply(.message(markdown: "Running workflow."), reveal: false)
        reducer.apply(.toolSummary(callID: "wf", parentCallID: "", name: "run_workflow", detail: "audit", command: "", failed: false, elapsedSeconds: 1.0, error: "", result: nil, isBackgroundJob: false), reveal: false)
        reducer.apply(.toolSummary(callID: "wc1", parentCallID: "wf", name: "read_file", detail: "x.py", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: nil, isBackgroundJob: false), reveal: false)
        reducer.apply(.toolSummary(callID: "wc2", parentCallID: "wf", name: "read_file", detail: "y.py", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: nil, isBackgroundJob: false), reveal: false)

        let tailKinds = Array(doc.items.suffix(2).map(\.kind))
        #expect(tailKinds == [.tool, .toolGroup])
        #expect(doc.items[doc.items.count - 2].id == "call-wf")
        #expect(doc.items[doc.items.count - 1].depth == 1)
    }

    /// A long conversation's settled history, with grouped tools, nesting, thinking and prose.
    private static func sampleHistory(turns: Int) -> [PCodeHostEvent] {
        var events: [PCodeHostEvent] = []
        for turn in 0..<turns {
            events.append(.turnStarted(prompt: "Turn \(turn)", isSide: false, runID: "r\(turn)"))
            events.append(.thinking(text: "Considering turn \(turn)", elapsedSeconds: 1))
            for call in 0..<4 {
                let id = "t\(turn)-\(call)"
                events.append(.toolStarted(callID: id, parentCallID: "", name: "read_file", detail: "f\(call).py", command: "", purpose: ""))
                events.append(.toolSummary(callID: id, parentCallID: "", name: "read_file", detail: "f\(call).py", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: nil, isBackgroundJob: false))
            }
            events.append(.message(markdown: "Answer \(turn).\n\nA second paragraph that wraps " + String(repeating: "word ", count: 40)))
            events.append(.turnEnded(status: turn % 7 == 3 ? .cancelled : .complete))
        }
        // A tool the history leaves running settles as it loads.
        events.append(.toolStarted(callID: "dangling", parentCallID: "", name: "shell", detail: "sleep", command: "sleep", purpose: ""))
        return events
    }

    @Test @MainActor func batchedHistoryLoadMatchesEventByEventReplay() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        func makeDoc() -> PCodeTranscriptDocumentView {
            let doc = PCodeTranscriptDocumentView(typography: PCodeTypography.shared.snapshot, theme: theme)
            doc.foldsFinishedWork = false
            doc.groupTools = true
            doc.showThinking = true
            return doc
        }
        let events = Self.sampleHistory(turns: 12)

        let stepped = makeDoc()
        let steppedReducer = PCodeTranscriptEventReducer(documentView: stepped)
        for event in events {
            steppedReducer.apply(event, reveal: false, isLive: false)
        }
        // What loading also does at the end: settle the dangling tool.
        steppedReducer.apply(.turnStarted(prompt: "next", isSide: false, runID: ""), reveal: false, isLive: false)

        let batched = makeDoc()
        let batchedReducer = PCodeTranscriptEventReducer(documentView: batched)
        // Whatever was shown before is replaced.
        batched.setItems([PCodeTranscriptItem(id: "stale", payload: .status(.failed), spacingAfter: 0)], pinToBottom: false)
        batchedReducer.loadHistory(events)
        batchedReducer.apply(.turnStarted(prompt: "next", isSide: false, runID: ""), reveal: false, isLive: false)

        #expect(batched.items.map(\.id) == stepped.items.map(\.id))
        #expect(batched.items.map(\.kind) == stepped.items.map(\.kind))
        #expect(batched.rawItems.map(\.id) == stepped.rawItems.map(\.id))
        #expect(batched.layoutEngine.entries.count == batched.items.count)
        #expect(!batched.items.contains { $0.id == "stale" })
        #expect(batched.stickyBottom.mode == .pinnedToBottom)
    }

    @Test @MainActor func hostHistoryNotifyDecodesJournalRecords() {
        let event = PCodeHostEventDecoder.decodeRPCCall(
            method: "history",
            args: [[["kind": "turn_started", "prompt": "Hi"], ["kind": "RunStatus"], ["kind": "Message", "markdown": "Yo"]]],
            kwargs: [:])
        #expect(event == .history([.turnStarted(prompt: "Hi", isSide: false, runID: ""), .message(markdown: "Yo")]))
        #expect(PCodeHostEventDecoder.decodeRPCCall(method: "history", args: [], kwargs: [:]) == nil)

        let line = Data(#"{"version": 1, "time": "2026-01-01T00:00:00+00:00", "kind": "RunStatus", "text": "x"}"#.utf8)
        #expect(PCodeLiveTranscriptController.sniffJournalKind(line) == "RunStatus")
        #expect(PCodeLiveTranscriptController.sniffJournalKind(Data("{}".utf8)) == nil)
        // At the call site a line is a slice of the whole journal, indexed from its offset.
        let journal = Data("{\"kind\": \"Message\"}\n".utf8) + line
        #expect(PCodeLiveTranscriptController.sniffJournalKind(journal[20...]) == "RunStatus")
    }

    @Test func diskPreloadKeepsOnlyTheSelectedTreeBranch() throws {
        func line(_ record: [String: Any]) throws -> String {
            var record = record
            record["version"] = 1
            return String(decoding: try JSONSerialization.data(withJSONObject: record), as: UTF8.self)
        }
        func turn(_ id: String, parent: Any?, _ text: String) throws -> [String] {
            var start: [String: Any] = ["kind": "turn_started", "run_id": id, "prompt": "ask \(text)"]
            if let parent { start["parent_id"] = parent }
            return [
                try line(start),
                try line(["kind": "Message", "run_id": id, "markdown": text]),
                try line(["kind": "turn_completed", "run_id": id]),
            ]
        }
        func messages(_ journal: [String]) -> [String] {
            let data = Data((journal.joined(separator: "\n") + "\n").utf8)
            return PCodeLiveTranscriptController.settledEvents(inJournal: data).events.compactMap {
                if case .message(let markdown) = $0 { return markdown }
                return nil
            }
        }

        // Linear, and an old journal with no parent links: everything.
        let linear = try turn("a", parent: NSNull(), "A") + turn("b", parent: "a", "B")
        #expect(messages(linear) == ["A", "B"])
        #expect(messages(try turn("a", parent: nil, "A") + turn("b", parent: nil, "B")) == ["A", "B"])
        // `/tree` went back to `a` and branched: `b` is off the selected path.
        let branched = linear + [try line(["kind": "tree_selected", "node_id": "a"])]
            + (try turn("c", parent: "a", "C"))
        #expect(messages(branched) == ["A", "C"])
        // Selecting `b` again shows that branch instead.
        #expect(messages(branched + [try line(["kind": "tree_selected", "node_id": "b"])]) == ["A", "B"])
        // A compaction starts a new root the next turn hangs off.
        let compacted = linear + [try line(["kind": "compaction_checkpoint", "node_id": "k", "parent_id": "b", "messages": []])]
            + (try turn("d", parent: "k", "D"))
        #expect(messages(compacted) == ["A", "B", "D"])
    }

    @Test func hostWelcomeRedrawsOnlyWhatDiffersFromThePreload() {
        let history = Self.sampleHistory(turns: 3)
        func redraw(_ shown: [PCodeHostEvent]?, _ thinking: Bool? = nil) -> Bool {
            PCodeLiveTranscriptController.welcomeNeedsRedraw(
                shown: shown, welcome: history, showThinking: thinking, shownThinking: true)
        }
        #expect(!redraw(history))  // The disk preload already drew it.
        #expect(!redraw(history, true))
        #expect(redraw(history, false))  // Thinking visibility changes every row.
        #expect(redraw(nil))  // Live events were drawn on top.
        #expect(redraw(Array(history.dropLast())))  // The journal grew meanwhile.
    }

    @Test func thinkingVisibilityResolutionPriority() {
        // Host entry wins over composer, remembered host cache, and global preferences.
        #expect(PCodeThinkingVisibility.resolveInitialVisibility(
            hostEntryMode: "off", composerMode: "scrollback",
            rememberedHostVisibility: true, defaultVisibility: { true }) == false)
        #expect(PCodeThinkingVisibility.resolveInitialVisibility(
            hostEntryMode: "scrollback", composerMode: "off",
            rememberedHostVisibility: false, defaultVisibility: { false }) == true)

        // Without a host entry mode (older host), live composer mode wins over cache & default.
        #expect(PCodeThinkingVisibility.resolveInitialVisibility(
            hostEntryMode: nil, composerMode: "off",
            rememberedHostVisibility: true, defaultVisibility: { true }) == false)

        // Without host entry or composer mode, remembered host visibility wins over default.
        #expect(PCodeThinkingVisibility.resolveInitialVisibility(
            hostEntryMode: nil, composerMode: "",
            rememberedHostVisibility: false, defaultVisibility: { true }) == false)

        // Stopped/new session falls back to global preferences default.
        #expect(PCodeThinkingVisibility.resolveInitialVisibility(
            hostEntryMode: nil, composerMode: nil,
            rememberedHostVisibility: nil, defaultVisibility: { true }) == true)
        #expect(PCodeThinkingVisibility.resolveInitialVisibility(
            hostEntryMode: nil, composerMode: nil,
            rememberedHostVisibility: nil, defaultVisibility: { false }) == false)

        // Per-host remembered cache isolates distinct hosts.
        let hostA = "test-host-a-\(UUID().uuidString)"
        let hostB = "test-host-b-\(UUID().uuidString)"
        PCodeThinkingVisibility.remember(true, forHostID: hostA)
        PCodeThinkingVisibility.remember(false, forHostID: hostB)
        #expect(PCodeThinkingVisibility.rememberedVisibility(forHostID: hostA) == true)
        #expect(PCodeThinkingVisibility.rememberedVisibility(forHostID: hostB) == false)
    }

    @Test @MainActor func attachSetsShowThinkingBeforePreloadAvoidsFlash() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 760, height: 600)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        // Simulate preferences.json having thinking ON (e.g. turned on in another session).
        doc.showThinking = true
        #expect(doc.showThinking == true)

        // Switching to a session whose host has thinking OFF applies `false` immediately on attach.
        let controller = PCodeLiveTranscriptController(
            retryInterval: 60,
            resolveSocketPath: { _, _ in nil })
        controller.liveThinkingMode = { "off" }
        controller.attach(sessionID: "sess-thinking-off", hostID: "abcd1234", documentView: doc)
        #expect(doc.showThinking == false)

        // Any history subsequently loaded into `doc` already hides thinking with no redraw needed.
        let history = Self.sampleHistory(turns: 2)
        let reducer = PCodeTranscriptEventReducer(documentView: doc)
        reducer.loadHistory(history)
        #expect(!doc.items.contains { $0.kind == .thinking })
        #expect(!PCodeLiveTranscriptController.welcomeNeedsRedraw(
            shown: history, welcome: history, showThinking: false, shownThinking: doc.showThinking))

        // Unanimated `setShowThinking` hides thinking cleanly without leaving bottom slack.
        doc.setShowThinking(true, animate: false)
        #expect(doc.items.contains { $0.kind == .thinking })
        doc.setShowThinking(false, animate: false)
        #expect(!doc.items.contains { $0.kind == .thinking })
        let clip = scrollView.contentView
        let viewport = clip.bounds.height - scrollView.contentInsets.top - scrollView.contentInsets.bottom
        #expect(abs(doc.frame.height - max(doc.layoutEngine.totalHeight, viewport)) <= 0.5)
        controller.detach()
    }

    @Test @MainActor func loadedHistoryLandsOnTheTrueBottomWithNoBlankSlack() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 760, height: 600)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.showThinking = true
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        func expectAtTrueBottom(_ when: Comment) {
            let clip = scrollView.contentView
            let viewport = clip.bounds.height - scrollView.contentInsets.top - scrollView.contentInsets.bottom
            // No slack: the document is exactly the content (or the viewport, when shorter)...
            #expect(abs(doc.frame.height - max(doc.layoutEngine.totalHeight, viewport)) <= 0.5, when)
            // ...and the clip shows its end.
            let bottomY = PCodeStickyBottomState.bottomOriginY(
                documentHeight: doc.frame.height,
                clipHeight: clip.bounds.height,
                topInset: scrollView.contentInsets.top,
                bottomInset: scrollView.contentInsets.bottom)
            #expect(abs(clip.bounds.origin.y - bottomY) <= 0.5, when)
        }

        reducer.loadHistory(Self.sampleHistory(turns: 40))
        #expect(doc.layoutEngine.totalHeight > 2000)
        expectAtTrueBottom("after loading")

        // AppKit's overscan then measures rows above the viewport; their corrections must
        // move the origin with them instead of opening a gap under the last row.
        let visible = doc.visibleRect
        doc.prepareContent(in: visible.insetBy(dx: 0, dy: -visible.height * 2))
        expectAtTrueBottom("after measuring rows above")

        // Rewrapping at a new width settles on the new bottom too.
        scrollView.frame.size.width = 520
        scrollView.layoutSubtreeIfNeeded()
        expectAtTrueBottom("after a resize")
    }

    @Test @MainActor func scrollingUpMeasuresRowsBeforeTheyEnterViewWithoutShiftingContent() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 760, height: 600)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.showThinking = true
        let reducer = PCodeTranscriptEventReducer(documentView: doc)
        reducer.loadHistory(Self.sampleHistory(turns: 40))
        doc.unpinFromBottom()

        let clip = scrollView.contentView
        let step: CGFloat = 60
        var checkedSteps = 0
        while clip.bounds.origin.y > 1500 {
            // Track a row that is on screen now, by its position relative to the viewport.
            let visible = doc.visibleRect
            let range = doc.layoutEngine.visibleRange(in: visible)
            let trackedIdx = range.upperBound - 1
            let trackedID = doc.items[trackedIdx].id
            let screenYBefore = doc.layoutEngine.entries[trackedIdx].yOffset - clip.bounds.origin.y

            // Scroll up the way a wheel tick does: move the clip, no prepareContent call.
            clip.scroll(to: CGPoint(x: 0, y: clip.bounds.origin.y - step))
            scrollView.reflectScrolledClipView(clip)

            let idx = doc.items.firstIndex { $0.id == trackedID }!
            let screenYAfter = doc.layoutEngine.entries[idx].yOffset - clip.bounds.origin.y
            #expect(abs(screenYAfter - (screenYBefore + step)) <= 0.5, "content shifted at step \(checkedSteps)")

            // Rows just above the viewport are already measured, so entering view changes nothing.
            let above = CGRect(x: 0, y: doc.visibleRect.minY - 300, width: 760, height: 300)
            for i in doc.layoutEngine.visibleRange(in: above) {
                #expect(doc.layoutEngine.entries[i].isMeasured, "row \(i) above the viewport unmeasured")
            }
            checkedSteps += 1
        }
        #expect(checkedSteps > 10)
        #expect(doc.stickyBottom.mode == .userScrolledUp)
    }

    @Test @MainActor func backgroundMeasuringSettlesEveryRowWithoutMovingTheViewport() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 760, height: 600)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.showThinking = true
        let reducer = PCodeTranscriptEventReducer(documentView: doc)
        reducer.loadHistory(Self.sampleHistory(turns: 60))
        let clip = scrollView.contentView

        func expectAtTrueBottom(_ when: Comment) {
            let bottomY = PCodeStickyBottomState.bottomOriginY(
                documentHeight: doc.frame.height,
                clipHeight: clip.bounds.height,
                topInset: scrollView.contentInsets.top,
                bottomInset: scrollView.contentInsets.bottom)
            #expect(abs(clip.bounds.origin.y - bottomY) <= 0.5, when)
            let viewport = clip.bounds.height - scrollView.contentInsets.top - scrollView.contentInsets.bottom
            #expect(abs(doc.frame.height - max(doc.layoutEngine.totalHeight, viewport)) <= 0.5, when)
        }

        // Pinned: measuring everything above keeps the last row at the bottom with no slack.
        #expect(doc.layoutEngine.entries.contains { !$0.isMeasured })
        doc.measureOffscreenRows(budget: 0.0001)  // a tiny budget still makes progress
        doc.measureOffscreenRows(budget: 10)
        #expect(!doc.layoutEngine.entries.contains { !$0.isMeasured })
        #expect(!doc.layoutEngine.mayHaveUnmeasured)
        expectAtTrueBottom("after measuring while pinned")

        // Scrolled up mid-transcript after a rewrap: the rows on screen stay put while every
        // other row is measured, and a jump to the top then lands on settled heights.
        doc.unpinFromBottom()
        clip.scroll(to: CGPoint(x: 0, y: doc.layoutEngine.totalHeight / 2))
        scrollView.reflectScrolledClipView(clip)
        scrollView.frame.size.width = 600
        scrollView.layoutSubtreeIfNeeded()
        #expect(doc.layoutEngine.mayHaveUnmeasured)
        let range = doc.layoutEngine.visibleRange(in: doc.visibleRect)
        let trackedID = doc.items[range.lowerBound + 1].id
        func screenY() -> CGFloat {
            let idx = doc.items.firstIndex { $0.id == trackedID }!
            return doc.layoutEngine.entries[idx].yOffset - clip.bounds.origin.y
        }
        let before = screenY()
        doc.measureOffscreenRows(budget: 10)
        #expect(!doc.layoutEngine.entries.contains { !$0.isMeasured })
        #expect(abs(screenY() - before) <= 0.5)
        let heightBeforeJump = doc.layoutEngine.totalHeight
        clip.scroll(to: .zero)
        scrollView.reflectScrolledClipView(clip)
        #expect(doc.layoutEngine.totalHeight == heightBeforeJump)
    }

    @Test @MainActor func togglingShowThinkingOffAndOnWhilePinnedNeverLeavesBlankViewport() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 760, height: 600)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.showThinking = true
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        func expectAtTrueBottomWithVisibleRows(_ when: Comment) {
            let clip = scrollView.contentView
            let viewport = clip.bounds.height - scrollView.contentInsets.top - scrollView.contentInsets.bottom
            #expect(abs(doc.frame.height - max(doc.layoutEngine.totalHeight, viewport)) <= 0.5, when)
            let bottomY = PCodeStickyBottomState.bottomOriginY(
                documentHeight: doc.frame.height,
                clipHeight: clip.bounds.height,
                topInset: scrollView.contentInsets.top,
                bottomInset: scrollView.contentInsets.bottom)
            #expect(abs(clip.bounds.origin.y - bottomY) <= 0.5, when)
            let visible = doc.visibleRect
            let visibleSubviews = doc.subviews.filter { $0.frame.intersects(visible) }
            #expect(!visibleSubviews.isEmpty, when)
        }

        // Long thinking blocks so hiding them shrinks the document by well over a viewport height.
        var history: [PCodeHostEvent] = []
        for turn in 0..<30 {
            history.append(.turnStarted(prompt: "Turn \(turn)", isSide: false, runID: "r\(turn)"))
            history.append(.thinking(
                text: "Detailed reasoning for turn \(turn).\n\n" + String(repeating: "thinking line ", count: 35),
                elapsedSeconds: 2))
            history.append(.message(markdown: "Answer \(turn)."))
            history.append(.turnEnded(status: .complete))
        }
        reducer.loadHistory(history)
        let heightWithThinking = doc.layoutEngine.totalHeight
        expectAtTrueBottomWithVisibleRows("after loading with thinking on")

        // Turning thinking off directly via `showThinking` (as `/show-thinking off` does)
        // must drop bottom slack and re-mount visible rows at the new bottom.
        doc.showThinking = false
        #expect(!doc.items.contains { $0.kind == .thinking })
        #expect(heightWithThinking - doc.layoutEngine.totalHeight > 600)
        expectAtTrueBottomWithVisibleRows("after turning showThinking off")

        // Turning thinking back on must also re-render cleanly at the bottom.
        doc.showThinking = true
        #expect(doc.items.contains { $0.kind == .thinking })
        expectAtTrueBottomWithVisibleRows("after turning showThinking back on")
    }

    @Test @MainActor func togglingShowThinkingOffWhileScrolledUpPreservesNearbyRow() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 760, height: 500)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.showThinking = true
        let reducer = PCodeTranscriptEventReducer(documentView: doc)
        reducer.loadHistory(Self.sampleHistory(turns: 30))

        // Scroll up so a mid-transcript thinking row sits at the top of the viewport.
        let targetThinkingIdx = doc.items.indices.first { idx in
            idx > 20 && doc.items[idx].kind == .thinking
        }!
        let nextSurvivingID = doc.items[(targetThinkingIdx + 1)...].first { $0.kind != .thinking }!.id
        let thinkingTopY = doc.layoutEngine.entries[targetThinkingIdx].yOffset
        doc.unpinFromBottom()
        scrollView.contentView.scroll(to: CGPoint(x: 0, y: thinkingTopY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        doc.prepareContent(in: doc.visibleRect)
        #expect(doc.stickyBottom.mode == .userScrolledUp)

        doc.showThinking = false
        // Must stay scrolled up (not yanked to bottom) and keep the surviving neighbor visible.
        #expect(doc.stickyBottom.mode == .userScrolledUp)
        let visible = doc.visibleRect
        #expect(!doc.subviews.filter { $0.frame.intersects(visible) }.isEmpty)
        let survivingIdx = doc.items.firstIndex { $0.id == nextSurvivingID }!
        let survivingEntry = doc.layoutEngine.entries[survivingIdx]
        let survivingRect = CGRect(x: 0, y: survivingEntry.yOffset, width: 760, height: survivingEntry.height)
        #expect(survivingRect.intersects(visible))
    }

    @Test @MainActor func togglingGroupToolsOnWhilePinnedNeverLeavesBlankViewport() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 760, height: 500)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = false
        doc.showThinking = false
        let reducer = PCodeTranscriptEventReducer(documentView: doc)
        reducer.loadHistory(Self.sampleHistory(turns: 30))

        let ungroupedHeight = doc.layoutEngine.totalHeight
        doc.foldsFinishedWork = false
        doc.groupTools = true
        #expect(ungroupedHeight - doc.layoutEngine.totalHeight > 500)
        let clip = scrollView.contentView
        let viewport = clip.bounds.height - scrollView.contentInsets.top - scrollView.contentInsets.bottom
        #expect(abs(doc.frame.height - max(doc.layoutEngine.totalHeight, viewport)) <= 0.5)
        let visible = doc.visibleRect
        #expect(!doc.subviews.filter { $0.frame.intersects(visible) }.isEmpty)
    }

    @Test @MainActor func resizeAndPromptStylePreserveScrolledUpPosition() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 900, height: 500)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.showThinking = false
        let reducer = PCodeTranscriptEventReducer(documentView: doc)
        reducer.loadHistory(Self.sampleHistory(turns: 30))

        doc.unpinFromBottom()
        scrollView.contentView.scroll(to: CGPoint(x: 0, y: 200))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        doc.prepareContent(in: doc.visibleRect)
        #expect(doc.stickyBottom.mode == .userScrolledUp)

        // Resizing a wide window must not yank a scrolled-up reader to the bottom.
        scrollView.frame.size.width = 1040
        scrollView.layoutSubtreeIfNeeded()
        #expect(doc.stickyBottom.mode == .userScrolledUp)
        #expect(scrollView.contentView.bounds.origin.y < 400)

        // Changing prompt style while scrolled up must also keep the reader near the top.
        doc.promptStyle = doc.promptStyle.next
        #expect(doc.stickyBottom.mode == .userScrolledUp)
        #expect(scrollView.contentView.bounds.origin.y < 400)
    }

    @Test @MainActor func presentationToggleWhilePausedAwayDoesNotMarkUnread() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 760, height: 500)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.showThinking = false
        let reducer = PCodeTranscriptEventReducer(documentView: doc)
        reducer.loadHistory(Self.sampleHistory(turns: 20))

        var jumpToBottomVisible = false
        doc.onJumpToBottomVisibilityChanged = { jumpToBottomVisible = $0 }
        doc.setPaneActive(false)
        #expect(doc.stickyBottom.mode == .pausedAway)

        // Expanding thinking while paused away is a presentation change, not new streaming content.
        doc.showThinking = true
        #expect(!jumpToBottomVisible)
    }

    @Test @MainActor func hidingFullViewportThinkingBlockWhileScrolledUpAnchorsToFollowingRow() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 760, height: 240)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.showThinking = true
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        var history: [PCodeHostEvent] = []
        for turn in 0..<10 {
            history.append(.turnStarted(prompt: "Turn \(turn)", isSide: false, runID: "r\(turn)"))
            let thinkingBody = (turn == 4)
                ? String(repeating: "A long paragraph of model reasoning that fills more than one viewport height.\n\n", count: 14)
                : "Short thought \(turn)"
            history.append(.thinking(text: thinkingBody, elapsedSeconds: 3))
            history.append(.message(markdown: "Answer \(turn) after thinking."))
            history.append(.turnEnded(status: .complete))
        }
        reducer.loadHistory(history)

        // Scroll right into the middle of turn 4's huge thinking block so it is the ONLY row in `vis`.
        let hugeIdx = doc.items.firstIndex { item in
            if case .thinking(let payload) = item.payload {
                return payload.text.contains("fills more than one viewport height")
            }
            return false
        }!
        let followingID = doc.items[(hugeIdx + 1)...].first { $0.kind != .thinking }!.id
        // Measure the huge thinking row first so its height exceeds the 240pt viewport.
        doc.unpinFromBottom()
        scrollView.contentView.scroll(to: CGPoint(x: 0, y: doc.layoutEngine.entries[hugeIdx].yOffset))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        doc.prepareContent(in: doc.visibleRect)
        let hugeEntry = doc.layoutEngine.entries[hugeIdx]
        #expect(hugeEntry.height > 260)
        scrollView.contentView.scroll(to: CGPoint(x: 0, y: hugeEntry.yOffset + 20))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        doc.prepareContent(in: doc.visibleRect)

        doc.showThinking = false
        #expect(doc.stickyBottom.mode == .userScrolledUp)
        let visible = doc.visibleRect
        #expect(!doc.subviews.filter { $0.frame.intersects(visible) }.isEmpty)
        let followingIdx = doc.items.firstIndex { $0.id == followingID }!
        let followingEntry = doc.layoutEngine.entries[followingIdx]
        let followingRect = CGRect(x: 0, y: followingEntry.yOffset, width: 760, height: followingEntry.height)
        #expect(followingRect.intersects(visible))
    }

    @Test @MainActor func btwItemSyncDiffsAgainstRawItemsWhenGrouped() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let doc = PCodeTranscriptDocumentView(typography: PCodeTypography.shared.snapshot, theme: theme)
        doc.foldsFinishedWork = false
        doc.groupTools = true

        let t1 = PCodeTranscriptItem(id: "t1", kind: .tool, plainText: "read_file", secondaryText: "a.py")
        let t2 = PCodeTranscriptItem(id: "t2", kind: .tool, plainText: "shell", secondaryText: "ls")
        let prose = PCodeTranscriptItem(id: "p1", kind: .prose, plainText: "Done")

        PCodeTranscriptItemSync.apply([t1, t2], to: doc)
        #expect(doc.rawItems.count == 2)
        #expect(doc.items.map(\.kind) == [.toolGroup])

        // Re-applying with an appended prose row must not reset or duplicate tools.
        PCodeTranscriptItemSync.apply([t1, t2, prose], to: doc)
        #expect(doc.rawItems.count == 3)
        #expect(doc.items.map(\.kind) == [.toolGroup, .prose])
    }

    @Test func journalCacheEvictsOldestPastItsByteBudgetButKeepsTheNewest() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pcode-journal-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = PCodeJournalCache(maxBytes: 1000)
        func transcript(_ id: String, bytes: Int) throws -> String {
            let sessionDir = dir.appendingPathComponent(id)
            try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
            let path = sessionDir.appendingPathComponent("transcript.jsonl").path
            try String(repeating: "\n", count: bytes).write(toFile: path, atomically: true, encoding: .utf8)
            return path
        }
        _ = cache.loadSync(sessionID: "a", path: try transcript("a", bytes: 400))
        _ = cache.loadSync(sessionID: "b", path: try transcript("b", bytes: 400))
        #expect(cache.cachedSessionIDsForTesting == ["a", "b"])
        _ = cache.loadSync(sessionID: "c", path: try transcript("c", bytes: 400))
        #expect(cache.cachedSessionIDsForTesting == ["b", "c"])
        // One entry over the whole budget still stays: it is what is about to be shown.
        _ = cache.loadSync(sessionID: "d", path: try transcript("d", bytes: 5000))
        #expect(cache.cachedSessionIDsForTesting == ["d"])
    }

    @Test func displayLinkStepsDownWhenTheWindowIsNotLookedAt() {
        let active = PCodeTranscriptDocumentView.displayLinkFrameRate(for: .active)
        let background = PCodeTranscriptDocumentView.displayLinkFrameRate(for: .inactiveVisible)
        let hidden = PCodeTranscriptDocumentView.displayLinkFrameRate(for: .hidden)
        #expect(active.preferred == 120)
        #expect(background.maximum == 60)
        #expect(hidden.maximum == 30)
    }

    @Test func hostLogTailSkipsServingBannerAndReturnsErrorTail() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pcode-log-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let benign = dir.appendingPathComponent("aaaa1111.log")
        try "serving /tmp/aaaa1111.sock\n".write(to: benign, atomically: true, encoding: .utf8)
        #expect(PCodeSessionInfo.hostLogTail(hostID: "aaaa1111", in: dir) == nil)

        let crash = dir.appendingPathComponent("bbbb2222.log")
        try "serving /tmp/bbbb2222.sock\nTraceback:\nValueError: missing key\n".write(
            to: crash, atomically: true, encoding: .utf8)
        #expect(PCodeSessionInfo.hostLogTail(hostID: "bbbb2222", in: dir) == "Traceback:\nValueError: missing key")
        #expect(PCodeSessionInfo.hostLogTail(hostID: "missing0", in: dir) == nil)

        // Large log (> 8 KB) with multi-byte UTF-8 still decodes cleanly without mojibake.
        let large = dir.appendingPathComponent("cccc3333.log")
        let filler = String(repeating: "éééééééééé\n", count: 900)
        try (filler + "Fatal: café broke\n").write(to: large, atomically: true, encoding: .utf8)
        let largeTail = PCodeSessionInfo.hostLogTail(hostID: "cccc3333", in: dir, maxLines: 1)
        #expect(largeTail == "Fatal: café broke")

        // Current pcode writes into `logs/`, which wins over a legacy log of the same host.
        let logs = dir.appendingPathComponent("logs")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        try "Error: from logs dir\n".write(
            to: logs.appendingPathComponent("bbbb2222.log"), atomically: true, encoding: .utf8)
        #expect(PCodeSessionInfo.hostLogTail(hostID: "bbbb2222", in: dir) == "Error: from logs dir")
    }

    @Test @MainActor func liveTranscriptControllerKeepsRowsWhenBootingHostGainsID() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let doc = PCodeTranscriptDocumentView(typography: PCodeTypography.shared.snapshot, theme: theme)
        var resolved: [String?] = []
        let controller = PCodeLiveTranscriptController(
            retryInterval: 60,
            resolveSocketPath: { _, hostID in
                resolved.append(hostID)
                return nil
            })
        controller.attach(sessionID: "sess-keep-rows", hostID: nil, documentView: doc)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        // Stands in for the disk preload drawn while the host boots.
        doc.setItems([
            PCodeTranscriptItem(id: "p1", payload: .prompt(label: "", text: "hi", isSide: false), spacingAfter: 10),
        ], pinToBottom: true)

        // The host comes up: its ID arrives, and the drawn rows stay put.
        controller.attach(sessionID: "sess-keep-rows", hostID: "abcd1234", documentView: doc)
        #expect(doc.items.map(\.id) == ["p1"])
        #expect(controller.connectionState == .starting)
        #expect(resolved.last == "abcd1234")

        // Another session still starts from a blank transcript.
        controller.attach(sessionID: "sess-other", hostID: "abcd1234", documentView: doc)
        #expect(doc.items.isEmpty)
        controller.detach()
    }

    @Test @MainActor func liveTranscriptControllerAutoRelaunchesThenShowsFailureAndManualReopen() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let doc = PCodeTranscriptDocumentView(typography: PCodeTypography.shared.snapshot, theme: theme)
        var currentTime = Date(timeIntervalSinceReferenceDate: 1000)
        var outcomes: [PCodeLiveTranscriptController.RelaunchOutcome] = [
            .relaunched(attempt: 1, maxAttempts: 2),
            .failed("ValueError: bad config"),
            .relaunched(attempt: 1, maxAttempts: 2),
        ]
        var calls: [Bool] = []
        let controller = PCodeLiveTranscriptController(
            retryInterval: 0.01,
            hostStartTimeout: 5,
            hostStoppedTimeout: 3,
            now: { currentTime },
            resolveSocketPath: { _, _ in nil })
        controller.onRequestRelaunch = { isManual, _ in
            calls.append(isManual)
            return outcomes.removeFirst()
        }

        controller.attach(sessionID: "sess-retry-test", documentView: doc)
        #expect(controller.connectionState == .starting)

        // Advance past hostStartTimeout -> triggers automatic relaunch.
        currentTime = currentTime.addingTimeInterval(6)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        #expect(calls == [false])
        #expect(controller.connectionState == .relaunching(attempt: 1, maxAttempts: 2))
        #expect(!controller.connectionState.showsAction)

        // Advance past hostStartTimeout again -> retries exhausted, shows fallback card with Reopen.
        currentTime = currentTime.addingTimeInterval(6)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        #expect(calls == [false, false])
        #expect(controller.connectionState == .failedToStart("ValueError: bad config"))
        #expect(controller.connectionState.showsAction)

        // Manual Reopen button triggers manual relaunch.
        controller.reopenHost()
        #expect(calls == [false, false, true])
        #expect(controller.connectionState == .relaunching(attempt: 1, maxAttempts: 2))
        controller.detach()

        // Brand-new 0-turn pane (sessionID == nil, hostID == nil) still times out and triggers relaunch.
        var freshCalls = 0
        let freshController = PCodeLiveTranscriptController(
            retryInterval: 0.01,
            hostStartTimeout: 5,
            hostStoppedTimeout: 3,
            now: { currentTime },
            resolveSocketPath: { _, _ in nil })
        freshController.onRequestRelaunch = { _, _ in
            freshCalls += 1
            return .failed("Host exited")
        }
        freshController.attach(sessionID: nil, hostID: nil, documentView: doc)
        currentTime = currentTime.addingTimeInterval(6)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        #expect(freshCalls == 1)
        #expect(freshController.connectionState == .failedToStart("Host exited"))
        freshController.detach()
    }

    // MARK: - Pause-Away & Return-to-Pane Dwell

    @Test func stickyBottomPauseAwayAndResumingDwellStateMachine() {
        var state = PCodeStickyBottomState()
        #expect(state.mode == .pinnedToBottom)
        #expect(!state.showsJumpToBottomWhenUnread)

        // Leaving while pinned freezes in `.pausedAway`.
        state.didLeavePane()
        #expect(state.mode == .pausedAway)
        #expect(!state.shouldProgrammaticallyPin)
        #expect(state.showsJumpToBottomWhenUnread)

        // Returning with nothing below the fold resumes `.pinnedToBottom` immediately.
        #expect(state.didReturnToPane(distanceFromBottom: 4) == .pinnedToBottom)
        #expect(state.shouldProgrammaticallyPin)

        // Leaving again and returning with unread content below the fold enters `.resumingDwell`.
        state.didLeavePane()
        #expect(state.mode == .pausedAway)
        #expect(state.didReturnToPane(distanceFromBottom: 140) == .resumingDwell)
        #expect(!state.shouldProgrammaticallyPin)
        #expect(state.showsJumpToBottomWhenUnread)

        // Leaving mid-dwell returns to `.pausedAway`.
        state.didLeavePane()
        #expect(state.mode == .pausedAway)

        // Returning again enters `.resumingDwell`; finishing dwell resumes `.pinnedToBottom`.
        #expect(state.didReturnToPane(distanceFromBottom: 140) == .resumingDwell)
        state.didFinishResumingDwell()
        #expect(state.mode == .pinnedToBottom)

        // Instant bailout on live scroll during dwell.
        state.didLeavePane()
        #expect(state.didReturnToPane(distanceFromBottom: 140) == .resumingDwell)
        state.didStartLiveScroll()
        #expect(state.mode == .userScrolledUp)
        state.didEndLiveScroll(distanceFromBottom: 120)
        #expect(state.mode == .userScrolledUp)

        // Leaving and returning while already `.userScrolledUp` never auto-resumes.
        state.didLeavePane()
        #expect(state.mode == .userScrolledUp)
        #expect(state.didReturnToPane(distanceFromBottom: 0) == .userScrolledUp)
        #expect(state.mode == .userScrolledUp)

        // Legacy wheel scroll during dwell bails out to `.userScrolledUp` unless landing at bottom.
        state.pinToBottom()
        state.didLeavePane()
        #expect(state.didReturnToPane(distanceFromBottom: 120) == .resumingDwell)
        state.didLegacyWheelScroll(distanceFromBottom: 80, movedUpward: false)
        #expect(state.mode == .userScrolledUp)

        // Pinning while pane is inactive lands in `.pausedAway`.
        state.pinToBottom(isPaneActive: false)
        #expect(state.mode == .pausedAway)
    }

    @Test func smoothScrollGlideResumeModeStartsGentleAndDoesNotClamp() {
        var resume = PCodeSmoothScrollGlide()
        resume.startResumeGlide(offset: 4000)
        #expect(resume.isResumeGlide)
        #expect(resume.remainingOffset == 4000)
        #expect(resume.velocity == 0)

        // Additional streaming deltas during resume glide do not clamp to `maxOffset`.
        resume.addOffset(500)
        #expect(resume.remainingOffset == 4500)

        // Compare velocity after a few steps against a normal glide at the same offset.
        var normal = PCodeSmoothScrollGlide()
        normal.addOffset(2400)
        var gentle = PCodeSmoothScrollGlide()
        gentle.startResumeGlide(offset: 2400)
        for _ in 0..<30 {
            _ = normal.step(dt: 1.0 / 60.0)
            _ = gentle.step(dt: 1.0 / 60.0)
        }
        #expect(gentle.velocity < normal.velocity)

        // Draining to zero clears `isResumeGlide`.
        var shortResume = PCodeSmoothScrollGlide()
        shortResume.startResumeGlide(offset: 20)
        for _ in 0..<240 {
            if !shortResume.isActive { break }
            _ = shortResume.step(dt: 1.0 / 60.0)
        }
        #expect(!shortResume.isActive)
        #expect(!shortResume.isResumeGlide)
    }

    @Test @MainActor func pauseAwayFreezesViewportShowsJumpCueAndDwellsBeforeResuming() {
        let theme = PCodeTranscriptTheme.make(background: .white, foreground: .black)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 640, height: 300)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        let clip = scrollView.contentView
        doc.resumingDwellDuration = 0.05

        doc.beginStreamingTurn(prompt: "Start streaming")
        doc.beginStreamingMessage(id: "msg-pause")
        for i in 0..<25 {
            doc.appendStreamingDelta("Initial paragraph \(i) filling the viewport.\n\n")
        }
        #expect(doc.stickyBottom.mode == .pinnedToBottom)
        #expect(!scrollView.isJumpToBottomVisible)

        // Leave pane: viewport freezes in place while new content appends below the fold.
        doc.setPaneActive(false)
        #expect(doc.stickyBottom.mode == .pausedAway)
        let frozenY = clip.bounds.origin.y
        for i in 0..<20 {
            doc.appendStreamingDelta("Background paragraph \(i) arriving while unfocused.\n\n")
        }
        #expect(abs(clip.bounds.origin.y - frozenY) < 0.5)
        #expect(doc.stickyBottom.mode == .pausedAway)
        #expect(scrollView.isJumpToBottomVisible)

        // Return to pane: enters `.resumingDwell`, keeps viewport frozen and pill visible.
        doc.setPaneActive(true)
        #expect(doc.stickyBottom.mode == .resumingDwell)
        #expect(abs(clip.bounds.origin.y - frozenY) < 0.5)
        #expect(scrollView.isJumpToBottomVisible)

        // Wait for dwell timer to fire -> resumes `.pinnedToBottom` and hides pill.
        RunLoop.main.run(until: Date().addingTimeInterval(0.12))
        #expect(doc.stickyBottom.mode == .pinnedToBottom)
        #expect(!scrollView.isJumpToBottomVisible)
        #expect(clip.bounds.origin.y > frozenY)
    }

    @Test @MainActor func resumingDwellInstantBailoutAndIntentionalSkip() {
        let theme = PCodeTranscriptTheme.make(background: .white, foreground: .black)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 640, height: 300)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.resumingDwellDuration = 0.05

        doc.beginStreamingTurn(prompt: "Stream")
        doc.beginStreamingMessage(id: "msg-dwell")
        for i in 0..<25 {
            doc.appendStreamingDelta("Line \(i) in the initial viewport.\n\n")
        }

        // 1. Live scroll during dwell cancels dwell and transitions to `.userScrolledUp`.
        doc.setPaneActive(false)
        for i in 0..<15 {
            doc.appendStreamingDelta("Away chunk \(i).\n\n")
        }
        doc.setPaneActive(true)
        #expect(doc.stickyBottom.mode == .resumingDwell)
        doc.handleWillStartLiveScroll()
        #expect(doc.stickyBottom.mode == .userScrolledUp)
        doc.handleDidEndLiveScroll()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        #expect(doc.stickyBottom.mode == .userScrolledUp)

        // 2. Clicking "Jump to bottom" skips dwell immediately.
        doc.scrollToBottomAndPin()
        #expect(doc.stickyBottom.mode == .pinnedToBottom)
        doc.setPaneActive(false)
        for i in 0..<15 {
            doc.appendStreamingDelta("Second away chunk \(i).\n\n")
        }
        doc.setPaneActive(true)
        #expect(doc.stickyBottom.mode == .resumingDwell)
        doc.scrollToBottomAndPin()
        #expect(doc.stickyBottom.mode == .pinnedToBottom)
        #expect(!scrollView.isJumpToBottomVisible)

        // 3. Submitting a new prompt in an active dwelling pane skips dwell immediately.
        doc.setPaneActive(false)
        for i in 0..<15 {
            doc.appendStreamingDelta("Third away chunk \(i).\n\n")
        }
        doc.setPaneActive(true)
        #expect(doc.stickyBottom.mode == .resumingDwell)
        doc.beginStreamingTurn(prompt: "Follow-up prompt", forcePin: false)
        #expect(doc.stickyBottom.mode == .pinnedToBottom)
        #expect(!scrollView.isJumpToBottomVisible)
    }

    @Test @MainActor func pauseAwayCompletesRevealsAndStartsResumeGlideInWindow() {
        let theme = PCodeTranscriptTheme.make(background: .white, foreground: .black)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 640, height: 300)
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 640, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false)
        window.contentView = scrollView
        scrollView.layoutSubtreeIfNeeded()

        let doc = scrollView.transcriptDocumentView
        doc.paceMode = .typed
        doc.resumingDwellDuration = 5.0

        doc.beginStreamingTurn(prompt: "Typed reveal test")
        doc.beginStreamingMessage(id: "msg-reveal")
        for i in 0..<20 {
            doc.appendStreamingDelta("Visible streaming paragraph \(i).\n\n")
        }
        #expect(doc.pendingRevealCount > 0)

        // Leaving completes in-flight reveals so unfocused splits never freeze half-hidden,
        // and new blocks arriving while paused do not enqueue stale reveals.
        doc.setPaneActive(false)
        #expect(doc.pendingRevealCount == 0)
        for i in 0..<15 {
            doc.appendStreamingDelta("Missed paragraph \(i) while away.\n\n")
        }
        #expect(doc.pendingRevealCount == 0)

        // Returning enters dwell with zero pending reveals (no double-pace), then starts resume glide.
        doc.setPaneActive(true)
        #expect(doc.stickyBottom.mode == .resumingDwell)
        #expect(doc.pendingRevealCount == 0)

        doc.completeResumingDwellIfNeeded()
        #expect(doc.stickyBottom.mode == .pinnedToBottom)
        #expect(doc.isResumeGlideActive)
        #expect(!scrollView.isJumpToBottomVisible)
        window.contentView = nil
    }

    @Test @MainActor func pauseAwayRegressionEdgeCases() {
        let theme = PCodeTranscriptTheme.make(background: .white, foreground: .black)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 640, height: 300)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        let clip = scrollView.contentView

        // 1. Reloading history while inactive still settles to true bottom, so returning doesn't dwell.
        doc.setPaneActive(false)
        doc.reloadHistory {
            for i in 0..<25 {
                let item = PCodeTranscriptItem(
                    id: "hist-\(i)",
                    payload: .prose(
                        markdown: "Historical paragraph \(i) with enough wrapped text to exceed estimated height cleanly across multiple lines.",
                        referenceDefinitions: "",
                        copyMarkdown: nil),
                    spacingAfter: 8)
                doc.upsertItem(item, reveal: false)
            }
        }
        #expect(doc.stickyBottom.mode == .pausedAway)
        let distAfterReload = PCodeStickyBottomState.distanceFromBottom(
            clipOriginY: clip.bounds.origin.y,
            documentHeight: doc.frame.height,
            clipHeight: clip.bounds.height)
        #expect(distAfterReload <= 1.0)
        doc.setPaneActive(true)
        #expect(doc.stickyBottom.mode == .pinnedToBottom)
        #expect(!scrollView.isJumpToBottomVisible)

        // 2. Viewport shrink while paused with no new content snaps back cleanly without dwelling.
        doc.setPaneActive(false)
        scrollView.frame = CGRect(x: 0, y: 0, width: 640, height: 180)
        scrollView.layoutSubtreeIfNeeded()
        doc.setPaneActive(true)
        #expect(doc.stickyBottom.mode == .pinnedToBottom)
        #expect(!scrollView.isJumpToBottomVisible)

        // 3. In-place item growth (e.g. streaming tool output) while paused surfaces the pill.
        let tool = PCodePeekToolCall(
            id: 1, name: "shell", detail: "echo hi", failed: false,
            elapsedSeconds: nil, command: "echo hi", output: "line 0", isRunning: true)
        doc.upsertItem(PCodeTranscriptItem(id: "tool-grow", payload: .tool(tool, isExpanded: true), spacingAfter: 6), reveal: false)
        doc.setPaneActive(false)
        let bigOutput = (0..<40).map { "output line \($0)" }.joined(separator: "\n")
        let grownTool = PCodePeekToolCall(
            id: 1, name: "shell", detail: "echo hi", failed: false,
            elapsedSeconds: nil, command: "echo hi", output: bigOutput, isRunning: true)
        doc.upsertItem(PCodeTranscriptItem(id: "tool-grow", payload: .tool(grownTool, isExpanded: true), spacingAfter: 6, revision: 1), reveal: false)
        #expect(scrollView.isJumpToBottomVisible)

        // 4. Scrolling to the bottom of an unfocused split clears the pill and re-pins: the
        // reader asked to follow, so the next growth below the fold doesn't bring it back.
        let bottomY = PCodeStickyBottomState.bottomOriginY(
            documentHeight: doc.frame.height,
            clipHeight: clip.bounds.height)
        doc.handleWillStartLiveScroll()
        clip.scroll(to: CGPoint(x: 0, y: bottomY))
        doc.handleBoundsDidChange()
        doc.handleDidEndLiveScroll()
        #expect(doc.stickyBottom.mode == .pinnedToBottom)
        #expect(!scrollView.isJumpToBottomVisible)
        doc.setPaneActive(true)
        #expect(doc.stickyBottom.mode == .pinnedToBottom)
        doc.setPaneActive(false)

        // 5. ScrollView observer wiring (`isPaneActiveProvider` + `viewDidHide`/`viewDidUnhide` + window attach).
        var providerActive = true
        scrollView.isPaneActiveProvider = { providerActive }
        scrollView.refreshPaneActiveState()
        #expect(doc.isPaneActive)
        providerActive = false
        scrollView.viewDidHide()
        #expect(!doc.isPaneActive)
        #expect(doc.stickyBottom.mode == .pausedAway)
        providerActive = true
        scrollView.viewDidUnhide()
        #expect(doc.isPaneActive)
        #expect(doc.stickyBottom.mode == .pinnedToBottom)

        // 6. Clamping smooth glide downward on legacy wheel scroll never rubber-bands.
        var glide = PCodeSmoothScrollGlide()
        glide.startResumeGlide(offset: 1000)
        glide.clampToRemaining(400)
        #expect(glide.remainingOffset == 400)
        glide.clampToRemaining(0)
        #expect(!glide.isActive)
    }

    @Test func transcriptPausePolicyPausesOnCoverageNotFocus() {
        let uncovered = PCodeTranscriptPausePolicy.coverage(covered: false)
        // Focus in a side panel, or in another app's window, doesn't matter while uncovered.
        #expect(uncovered.evaluate(onScreen: true, isKeyWindow: false, hasAttachedSheet: false, focusInPane: false)
            == PCodePaneActivity(isActive: true, isOnScreen: true, isCovered: false))
        #expect(uncovered.paneIsActive(onScreen: true, isKeyWindow: true, hasAttachedSheet: false, focusInPane: false))
        // Covered by an overlay or a window sheet, or off screen: paused.
        #expect(PCodeTranscriptPausePolicy.coverage(covered: true).evaluate(
            onScreen: true, isKeyWindow: true, hasAttachedSheet: false, focusInPane: true)
            == PCodePaneActivity(isActive: false, isOnScreen: true, isCovered: true))
        #expect(uncovered.evaluate(onScreen: true, isKeyWindow: true, hasAttachedSheet: true, focusInPane: true)
            == PCodePaneActivity(isActive: false, isOnScreen: true, isCovered: true))
        #expect(uncovered.evaluate(onScreen: false, isKeyWindow: true, hasAttachedSheet: false, focusInPane: true)
            == PCodePaneActivity(isActive: false, isOnScreen: false, isCovered: false))
        // Side panes keep the focus rule, and still report sheet coverage.
        let focus = PCodeTranscriptPausePolicy.focus
        #expect(focus.evaluate(onScreen: true, isKeyWindow: true, hasAttachedSheet: false, focusInPane: true)
            == PCodePaneActivity(isActive: true, isOnScreen: true, isCovered: false))
        #expect(focus.evaluate(onScreen: true, isKeyWindow: true, hasAttachedSheet: false, focusInPane: false)
            == PCodePaneActivity(isActive: false, isOnScreen: true, isCovered: false))
        #expect(focus.evaluate(onScreen: true, isKeyWindow: false, hasAttachedSheet: false, focusInPane: true)
            == PCodePaneActivity(isActive: false, isOnScreen: true, isCovered: false))
        #expect(focus.evaluate(onScreen: true, isKeyWindow: true, hasAttachedSheet: true, focusInPane: true)
            == PCodePaneActivity(isActive: false, isOnScreen: true, isCovered: true))
    }

    private static func toolItem(_ index: Int, lines: Int, running: Bool, revision: UInt64) -> PCodeTranscriptItem {
        let call = PCodePeekToolCall(
            id: 900 + index, name: "shell", detail: "step \(index)", failed: false,
            elapsedSeconds: running ? nil : 1, command: "step \(index)",
            output: (0..<lines).map { "output line \($0)" }.joined(separator: "\n"), isRunning: running)
        return PCodeTranscriptItem(
            id: "probe-tool-\(index)", payload: .tool(call, isExpanded: running), spacingAfter: 6, revision: revision)
    }

    @Test @MainActor func coveragePolicyFollowsWithFocusInSidePanelAndPausesWhenCovered() {
        let theme = PCodeTranscriptTheme.make(background: .white, foreground: .black)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 640, height: 300)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        let clip = scrollView.contentView
        PCodeTranscriptEventReducer(documentView: doc).loadHistory(Self.sampleHistory(turns: 20))
        // The tool rows below stream in a running turn; only then does a return dwell.
        doc.beginStreamingTurn(prompt: "Run it")

        var focusInPane = true
        scrollView.paneActivityProvider = { [unowned scrollView] in
            scrollView.pausePolicy.evaluate(
                onScreen: true, isKeyWindow: true, hasAttachedSheet: false, focusInPane: focusInPane)
        }
        scrollView.pausePolicy = .coverage(covered: false)
        #expect(doc.isPaneActive)

        // Focus moves into the `/btw` panel or inspector beside the transcript: still following.
        focusInPane = false
        scrollView.refreshPaneActiveState()
        #expect(doc.isPaneActive)
        var revision: UInt64 = 0
        for step in 1...4 {
            revision += 1
            doc.upsertItem(Self.toolItem(0, lines: step * 6, running: true, revision: revision), reveal: false)
            #expect(doc.stickyBottom.mode == .pinnedToBottom)
            #expect(doc.contentDistanceFromBottom(in: scrollView) <= 1)
            #expect(!scrollView.isJumpToBottomVisible)
        }

        // An overlay covering the text pauses it: the viewport freezes and the pill shows.
        scrollView.pausePolicy = .coverage(covered: true)
        #expect(!doc.isPaneActive)
        #expect(doc.stickyBottom.mode == .pausedAway)
        let frozenY = clip.bounds.origin.y
        revision += 1
        doc.upsertItem(Self.toolItem(1, lines: 30, running: true, revision: revision), reveal: false)
        #expect(abs(clip.bounds.origin.y - frozenY) < 0.5)
        #expect(scrollView.isJumpToBottomVisible)

        // Uncovering resumes (after the usual dwell, since content arrived while covered).
        scrollView.pausePolicy = .coverage(covered: false)
        #expect(doc.isPaneActive)
        #expect(doc.stickyBottom.mode == .resumingDwell)

        // Side panes keep the focus rule: focus elsewhere pauses them.
        doc.scrollToBottomAndPin()
        scrollView.pausePolicy = .focus
        #expect(!doc.isPaneActive)
        #expect(doc.stickyBottom.mode == .pausedAway)
    }

    @Test @MainActor func jumpToBottomStaysPutWhilePausedAsBottomToolRowsChange() {
        let theme = PCodeTranscriptTheme.make(background: .white, foreground: .black)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 640, height: 300)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        PCodeTranscriptEventReducer(documentView: doc).loadHistory(Self.sampleHistory(turns: 20))
        doc.setPaneActive(false)

        // Tool rows at the bottom start, grow and collapse while paused: once the pill shows,
        // it stays, even when a collapse leaves nothing below the fold.
        var revision: UInt64 = 0
        var samples: [Bool] = []
        for index in 0..<4 {
            doc.upsertItem(Self.toolItem(index, lines: 1, running: true, revision: revision), reveal: false)
            samples.append(scrollView.isJumpToBottomVisible)
            for step in 1...3 {
                revision += 1
                doc.upsertItem(Self.toolItem(index, lines: step * 5, running: true, revision: revision), reveal: false)
                samples.append(scrollView.isJumpToBottomVisible)
            }
            revision += 1
            doc.upsertItem(Self.toolItem(index, lines: 15, running: false, revision: revision), reveal: false)
            samples.append(scrollView.isJumpToBottomVisible)
        }
        #expect(doc.stickyBottom.mode == .pausedAway)
        guard let firstShown = samples.firstIndex(of: true) else {
            Issue.record("the pill never showed while paused")
            return
        }
        #expect(samples[firstShown...].allSatisfy { $0 }, "pill samples: \(samples)")

        // Clicking the pill button re-pins for real and notifies `onUserScrolledToEnd`, so the
        // next growth follows instead of bringing the pill back.
        var scrolledToEndCalls = 0
        doc.onUserScrolledToEnd = { scrolledToEndCalls += 1 }
        scrollView.jumpToBottomButton.performClick(nil)
        #expect(scrolledToEndCalls == 1)
        #expect(doc.stickyBottom.mode == .pinnedToBottom)
        #expect(!scrollView.isJumpToBottomVisible)
        for step in 1...4 {
            revision += 1
            doc.upsertItem(Self.toolItem(9, lines: step * 6, running: true, revision: revision), reveal: false)
            #expect(!scrollView.isJumpToBottomVisible)
            #expect(doc.contentDistanceFromBottom(in: scrollView) <= 1)
        }
        // A later cover pauses it again.
        doc.setPaneActive(true)
        doc.setPaneActive(false)
        #expect(doc.stickyBottom.mode == .pausedAway)
    }

    @Test @MainActor func rePinnedInactivePanePausesAgainWhenHiddenOrCovered() {
        let theme = PCodeTranscriptTheme.make(background: .white, foreground: .black)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 640, height: 300)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 300),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = scrollView
        PCodeTestDisplay.show(window)
        defer { window.close() }
        scrollView.layoutSubtreeIfNeeded()

        let doc = scrollView.transcriptDocumentView
        PCodeTranscriptEventReducer(documentView: doc).loadHistory(Self.sampleHistory(turns: 20))

        var onScreen = true
        var hasAttachedSheet = false
        let focusInPane = false
        scrollView.paneActivityProvider = { [unowned scrollView] in
            scrollView.pausePolicy.evaluate(
                onScreen: onScreen,
                isKeyWindow: true,
                hasAttachedSheet: hasAttachedSheet,
                focusInPane: focusInPane)
        }
        scrollView.pausePolicy = .focus
        scrollView.refreshPaneActiveState()
        #expect(!doc.isPaneActive)
        #expect(doc.stickyBottom.mode == .pausedAway)

        // New content arrives below the fold while unfocused; clicking the pill re-pins.
        doc.upsertItem(Self.toolItem(0, lines: 25, running: true, revision: 1), reveal: false)
        #expect(scrollView.isJumpToBottomVisible)
        scrollView.jumpToBottomButton.performClick(nil)
        #expect(doc.stickyBottom.mode == .pinnedToBottom)
        #expect(!doc.isPaneActive)

        // Focus churn while still on screen and uncovered leaves the reader's re-pin alone.
        scrollView.refreshPaneActiveState()
        #expect(doc.stickyBottom.mode == .pinnedToBottom)

        // Smooth glide starts the display link when content grows while reader-pinned.
        doc.upsertItem(Self.toolItem(1, lines: 30, running: true, revision: 2), reveal: false)
        #expect(doc.stickyBottom.mode == .pinnedToBottom)

        // Going off screen (window minimized/occluded or view hidden) must pause it and stop
        // the display link even though `isPaneActive` was already false.
        onScreen = false
        scrollView.refreshPaneActiveState()
        #expect(doc.stickyBottom.mode == .pausedAway)
        #expect(!doc.isDisplayLinkRunningForTesting)

        // Same when a sheet opens over a reader-pinned unfocused pane.
        onScreen = true
        scrollView.refreshPaneActiveState()
        scrollView.jumpToBottomButton.performClick(nil)
        #expect(doc.stickyBottom.mode == .pinnedToBottom)
        doc.upsertItem(Self.toolItem(2, lines: 30, running: true, revision: 3), reveal: false)
        hasAttachedSheet = true
        scrollView.refreshPaneActiveState()
        #expect(doc.stickyBottom.mode == .pausedAway)
        #expect(!doc.isDisplayLinkRunningForTesting)
    }

    @Test @MainActor func nonReaderBoundsClampDoesNotRePinPausedPane() {
        var state = PCodeStickyBottomState()
        state.didLeavePane()
        #expect(state.mode == .pausedAway)
        state.didLegacyWheelScroll(distanceFromBottom: 0, movedUpward: false, isPaneActive: false)
        #expect(state.mode == .pausedAway)
        state.didLegacyWheelScroll(distanceFromBottom: 0, movedUpward: false, isPaneActive: true)
        #expect(state.mode == .pinnedToBottom)

        // At the document view level, an AppKit clip clamp (no scroll wheel event) while
        // paused must keep `.pausedAway` rather than re-pinning behind a cover or unfocused split.
        let theme = PCodeTranscriptTheme.make(background: .white, foreground: .black)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 640, height: 300)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        let clip = scrollView.contentView
        PCodeTranscriptEventReducer(documentView: doc).loadHistory(Self.sampleHistory(turns: 20))
        doc.setPaneActive(false)
        doc.upsertItem(Self.toolItem(0, lines: 25, running: true, revision: 1), reveal: false)
        #expect(doc.stickyBottom.mode == .pausedAway)

        let bottomY = PCodeStickyBottomState.bottomOriginY(
            documentHeight: doc.frame.height,
            clipHeight: clip.bounds.height)
        clip.scroll(to: CGPoint(x: 0, y: bottomY))
        doc.handleBoundsDidChange()
        #expect(doc.stickyBottom.mode == .pausedAway)
    }

    @Test @MainActor func evaluatePaneActivityChecksHiddenAndResponderHierarchy() {
        let theme = PCodeTranscriptTheme.make(background: .white, foreground: .black)
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 300))
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = NSRect(x: 0, y: 0, width: 500, height: 240)
        let composer = NSTextField(frame: NSRect(x: 0, y: 240, width: 500, height: 60))
        let sidePanel = NSTextField(frame: NSRect(x: 500, y: 0, width: 300, height: 300))
        container.addSubview(scrollView)
        container.addSubview(composer)
        container.addSubview(sidePanel)

        // Detached from any window: off screen and inactive.
        scrollView.pausePolicy = .coverage(covered: false)
        #expect(scrollView.evaluatePaneActivity(input: composer)
            == PCodePaneActivity(isActive: false, isOnScreen: false, isCovered: false))

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 300),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = container
        PCodeTestDisplay.show(window)
        defer { window.close() }

        // Hidden view is off screen regardless of policy.
        scrollView.isHidden = true
        #expect(scrollView.evaluatePaneActivity(input: composer)
            == PCodePaneActivity(isActive: false, isOnScreen: false, isCovered: false))
        scrollView.isHidden = false

        let visible = !window.isMiniaturized && window.occlusionState.contains(.visible)
        // Focus in sibling side panel: `.coverage(covered: false)` stays active whenever visible.
        window.makeFirstResponder(sidePanel)
        scrollView.pausePolicy = .coverage(covered: false)
        #expect(scrollView.evaluatePaneActivity(input: composer)
            == PCodePaneActivity(isActive: visible, isOnScreen: visible, isCovered: false))

        // Covering overlay pauses it.
        scrollView.pausePolicy = .coverage(covered: true)
        #expect(scrollView.evaluatePaneActivity(input: composer)
            == PCodePaneActivity(isActive: false, isOnScreen: visible, isCovered: true))

        // Focus policy pauses when focus sits in the sibling side panel.
        scrollView.pausePolicy = .focus
        #expect(!scrollView.evaluatePaneActivity(input: composer).isActive)

        // When the test window can become key, focus in the composer activates `.focus`.
        if window.isKeyWindow {
            window.makeFirstResponder(composer)
            #expect(scrollView.evaluatePaneActivity(input: composer).isActive == visible)
        }
    }

    @Test @MainActor func hostNotesRenderWithMutedTypographyAndToneColors() {
        let theme = PCodeTranscriptTheme.make(background: .white, foreground: .black)
        let typography = PCodeTypographySnapshot(
            style: .sansAndMono,
            size: 17,
            weight: .regular,
            codeFamilyAvailable: false)

        let infoAttr = PCodeNoteRowView.attributedText(
            for: "Loaded repository instructions: AGENTS.md",
            tone: .info,
            typography: typography,
            theme: theme)
        let warnAttr = PCodeNoteRowView.attributedText(
            for: "Heads up",
            tone: .warning,
            typography: typography,
            theme: theme)
        let errAttr = PCodeNoteRowView.attributedText(
            for: "Something failed",
            tone: .error,
            typography: typography,
            theme: theme)

        let infoFont = infoAttr.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        let proseFont = typography.proseNSFont()
        #expect(infoFont != nil)
        #expect(infoFont!.pointSize < proseFont.pointSize)
        #expect(abs(infoFont!.pointSize - proseFont.pointSize * PCodeNoteRowView.fontScale) < 0.25)

        let infoColor = infoAttr.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        let warnColor = warnAttr.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        let errColor = errAttr.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        #expect(infoColor == theme.secondaryForeground)
        #expect(warnColor == NSColor(calibratedRed: 0.70, green: 0.34, blue: 0.0, alpha: 1.0))
        #expect(errColor == .systemRed)

        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = NSRect(x: 0, y: 0, width: 640, height: 400)
        let doc = scrollView.transcriptDocumentView
        doc.updateAppearance(typography: typography, theme: theme)

        let reducer = PCodeTranscriptEventReducer(documentView: doc)
        reducer.apply(.note("Loaded repository instructions: AGENTS.md"), reveal: false)
        reducer.apply(.warning("Heads up"), reveal: false)
        reducer.apply(.error("Something failed"), reveal: false)
        doc.layoutSubtreeIfNeeded()

        #expect(doc.items.count == 3)
        if case .note(let text, let tone) = doc.items[0].payload {
            #expect(text == "Loaded repository instructions: AGENTS.md")
            #expect(tone == .info)
        } else {
            Issue.record("expected .note(.info) payload for host note")
        }
        if case .note(let text, let tone) = doc.items[1].payload {
            #expect(text == "Heads up")
            #expect(tone == .warning)
        } else {
            Issue.record("expected .note(.warning) payload for host warning")
        }
        if case .note(let text, let tone) = doc.items[2].payload {
            #expect(text == "Something failed")
            #expect(tone == .error)
        } else {
            Issue.record("expected .note(.error) payload for host error")
        }
        #expect(doc.plainTextForCopy(at: 0) == "Loaded repository instructions: AGENTS.md")

        // Verify mounted note row configures, measures non-zero height, and cleans up on reuse.
        let noteRow = PCodeNoteRowView()
        let h = noteRow.configure(attributedText: infoAttr, width: 400, selectedRange: NSRange(location: 0, length: 6))
        #expect(h > 10)
        noteRow.setCurtainRevealProgress(0.5)
        #expect(noteRow.layer?.mask != nil)
        noteRow.resetForTranscriptReuse()
        #expect(noteRow.textView.selectedRange == nil)
        #expect(noteRow.layer?.mask == nil)

        // Verify accessibility proxies expose concise labels without duplicating the full note body.
        let axChildren = (doc.accessibilityChildren() as? [NSAccessibilityElement]) ?? []
        #expect(axChildren.count == 3)
        #expect(axChildren[0].accessibilityLabel() == "System note")
        #expect((axChildren[0].accessibilityValue() as? String) == "Loaded repository instructions: AGENTS.md")
        #expect(axChildren[1].accessibilityLabel() == "Warning")
        #expect(axChildren[2].accessibilityLabel() == "Error")
    }

    @Test @MainActor func toolGroupCollapseTucksClippedBehindPillWithoutSquish() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 500)
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 720, height: 500),
            styleMask: [.titled],
            backing: .buffered,
            defer: false)
        window.contentView = scrollView
        scrollView.layoutSubtreeIfNeeded()

        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.minimumLiveCardSeconds = 0
        doc.minimumRunningLookSeconds = 0
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        func tuckLayers() -> [CALayer] {
            (doc.layer?.sublayers ?? []).filter { $0.animation(forKey: "pcode.tool.fold.clipHeight") != nil }
        }

        reducer.apply(.turnStarted(prompt: "Inspect", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.toolStarted(callID: "t1", parentCallID: "", name: "read_file", detail: "a.swift", command: "", purpose: ""), reveal: true)
        reducer.apply(.toolStarted(callID: "t2", parentCallID: "", name: "shell", detail: "pytest", command: "pytest", purpose: ""), reveal: true)
        scrollView.layoutSubtreeIfNeeded()

        // Lone settled tool stays ungrouped while t2 is still running -> no tuck layer needed.
        reducer.apply(.toolSummary(callID: "t1", parentCallID: "", name: "read_file", detail: "a.swift", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: nil, isBackgroundJob: false), reveal: true)
        #expect(tuckLayers().isEmpty)

        // Second tool settles below the pill -> tucks behind the pill with clipping and no vertical squish.
        reducer.apply(.toolSummary(callID: "t2", parentCallID: "", name: "shell", detail: "pytest", command: "pytest", failed: false, elapsedSeconds: 0.2, error: "", result: "ok", isBackgroundJob: false), reveal: true)
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let liveTucks = tuckLayers()
            #expect(liveTucks.count == 1)
            if let clip = liveTucks.first {
                #expect(clip.masksToBounds == true)
                #expect(clip.zPosition < 0)
                #expect(clip.sublayers?.first?.animation(forKey: "pcode.tool.fold.slide") != nil)
                #expect(clip.sublayers?.first?.animation(forKey: "pcode.tool.fold.fade") != nil)
            }
        }

        // Expand clears any in-flight fold layer; manual collapse then creates one fresh clipped tuck
        // containing both mounted children behind the pill.
        let groupID = doc.items[1].id
        doc.toggleExpansionForAccessibility(id: groupID)
        scrollView.layoutSubtreeIfNeeded()
        #expect(doc.items.count == 4) // prompt + group + t1 + t2
        #expect(tuckLayers().isEmpty)

        doc.toggleExpansionForAccessibility(id: groupID)
        #expect(doc.items.count == 2) // prompt + group
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let collapseTucks = tuckLayers()
            #expect(collapseTucks.count == 1)
            if let clip = collapseTucks.first {
                #expect(clip.masksToBounds == true)
                #expect(clip.zPosition < 0)
                #expect(clip.sublayers?.first?.sublayers?.count == 2)
                #expect(clip.sublayers?.first?.animation(forKey: "transform.scale.y") == nil)
            }
        }

        doc.setItems([], pinToBottom: false)
        #expect(tuckLayers().isEmpty)
        window.contentView = nil
    }

    @Test @MainActor func displayLinkPauseCompletesPartiallyRevealedTable() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 760, height: 500)
        let window = NSWindow(
            contentRect: scrollView.frame,
            styleMask: [.titled],
            backing: .buffered,
            defer: false)
        window.contentView = scrollView
        scrollView.layoutSubtreeIfNeeded()

        let doc = scrollView.transcriptDocumentView
        doc.paceMode = .rows
        doc.setPaneActive(true)

        // Fill well past the 500pt viewport so scrolling to .zero pushes the table below the fold.
        let filler = (0..<25).map { idx in
            PCodeTranscriptItem(
                id: "filler-\(idx)",
                payload: .prose(markdown: "Filler paragraph \(idx) with enough text to occupy space.", referenceDefinitions: "", copyMarkdown: nil),
                spacingAfter: 16)
        }
        doc.setItems(filler, pinToBottom: true)

        let tableMarkdown = """
        | Item | Status |
        |---|---|
        | 1. Reading column | Done |
        | 2. Nested code | Done |
        | 3. Vertical rhythm | Done |
        | 4. Heading line height | Done |
        | 5. H5/H6 size | Done |
        | 6. Line break | Done |
        | 7. Inline code pill | Done |
        | 8. Syntax palette | Done |
        | 9. Lists and links | Done |

        After table.
        """
        doc.beginStreamingMessage(id: "msg-table")
        doc.appendStreamingDelta(tableMarkdown, reveal: true)
        doc.finishStreamingMessage(reveal: true)

        guard let tableIdx = doc.items.firstIndex(where: { $0.kind == .table }) else {
            Issue.record("expected table item")
            window.contentView = nil
            return
        }

        // Advance until the table's curtain mask has actually progressed past 0 (partially revealed).
        var tableView: PCodeTableBlockView?
        var maskLead: Double = 0
        for _ in 0..<40 {
            doc.stepDisplayLinkForTesting(dt: 1.0 / 60.0)
            tableView = doc.subviews.compactMap { $0 as? PCodeTableBlockView }.first
            if let grad = tableView?.layer?.mask as? CAGradientLayer,
               let lead = grad.locations?.last?.doubleValue,
               lead > 0.05 && lead < 0.95
            {
                maskLead = lead
                break
            }
        }
        #expect(tableView != nil)
        #expect(maskLead > 0.05 && maskLead < 0.95)
        #expect(doc.pendingRevealCount > 0)

        // Scroll up just above the table so its yOffset >= visMaxY - 2, then keep it mounted via
        // overscan prepareContent so we verify stepDisplayLink clears the mask on a mounted view.
        doc.unpinFromBottom()
        let tableY = doc.layoutEngine.entries[tableIdx].yOffset
        let scrollY = max(0, tableY - scrollView.contentView.bounds.height + 1)
        scrollView.contentView.scroll(to: CGPoint(x: 0, y: scrollY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        doc.prepareContent(in: doc.visibleRect.insetBy(dx: 0, dy: -200))
        let mountedTable = doc.subviews.compactMap { $0 as? PCodeTableBlockView }.first
        #expect(mountedTable != nil)
        #expect(mountedTable?.layer?.mask != nil)

        doc.stepDisplayLinkForTesting(dt: 1.0 / 60.0)

        // The partially-revealed table must be completed immediately and its mask cleared in place.
        #expect(!doc.isDisplayLinkRunningForTesting)
        #expect(mountedTable?.layer?.mask == nil)
        // Re-mounting the table at the bottom should also have no mask.
        doc.scrollToBottomAndPin()
        let remountedTable = doc.subviews.compactMap { $0 as? PCodeTableBlockView }.first
        #expect(remountedTable != nil)
        #expect(remountedTable?.layer?.mask == nil)
        window.contentView = nil
    }

    @Test @MainActor func mountingVisibleQueuedRevealRestartsPausedDisplayLink() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 760, height: 320)
        let window = NSWindow(
            contentRect: scrollView.frame,
            styleMask: [.titled],
            backing: .buffered,
            defer: false)
        window.contentView = scrollView
        scrollView.layoutSubtreeIfNeeded()

        let doc = scrollView.transcriptDocumentView
        doc.paceMode = .rows
        doc.setPaneActive(true)

        let filler = (0..<12).map { idx in
            PCodeTranscriptItem(
                id: "pad-\(idx)",
                payload: .prose(markdown: "Padding line \(idx) to push queued table offscreen.", referenceDefinitions: "", copyMarkdown: nil),
                spacingAfter: 16)
        }
        doc.setItems(filler, pinToBottom: true)

        // Scroll to the top so a newly appended table starts completely offscreen below the fold.
        doc.unpinFromBottom()
        scrollView.contentView.scroll(to: .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)

        let tableMD = "| A | B |\n|---|---|\n| 1 | 2 |\n| 3 | 4 |\n\n"
        doc.beginStreamingMessage(id: "msg-offscreen")
        doc.appendStreamingDelta(tableMD, reveal: true)
        doc.finishStreamingMessage(reveal: true)

        // Mount the queued table into the overscan band while still offscreen, then pause the display link.
        doc.prepareContent(in: CGRect(x: 0, y: 0, width: 760, height: 1400))
        doc.stepDisplayLinkForTesting(dt: 1.0 / 60.0)
        #expect(!doc.isDisplayLinkRunningForTesting)
        #expect(doc.pendingRevealCount > 0)

        // Growing the window height while unpinned brings the already-mounted overscan row into
        // visibleRect; layout() must wake the paused display link via wakeRevealIfVisible().
        window.setContentSize(CGSize(width: 760, height: 1400))
        scrollView.layoutSubtreeIfNeeded()
        #expect(doc.isDisplayLinkRunningForTesting)
        window.contentView = nil
    }

    @Test @MainActor func revealWaitsWhileRowIsHiddenUnderBottomInset() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 760, height: 500)
        let window = NSWindow(
            contentRect: scrollView.frame,
            styleMask: [.titled],
            backing: .buffered,
            defer: false)
        window.contentView = scrollView
        scrollView.bottomContentInset = 200
        scrollView.layoutSubtreeIfNeeded()

        let doc = scrollView.transcriptDocumentView
        doc.paceMode = .rows
        doc.setPaneActive(true)
        let filler = (0..<25).map { idx in
            PCodeTranscriptItem(
                id: "pad-\(idx)",
                payload: .prose(markdown: "Padding line \(idx) above the queued table.", referenceDefinitions: "", copyMarkdown: nil),
                spacingAfter: 16)
        }
        doc.setItems(filler, pinToBottom: true)
        doc.unpinFromBottom()
        scrollView.contentView.scroll(to: .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)

        doc.beginStreamingMessage(id: "msg-inset")
        doc.appendStreamingDelta("| A | B |\n|---|---|\n| 1 | 2 |\n| 3 | 4 |\n\n", reveal: true)
        doc.finishStreamingMessage(reveal: true)
        guard let tableIdx = doc.items.firstIndex(where: { $0.kind == .table }) else {
            Issue.record("expected table item")
            window.contentView = nil
            return
        }
        let tableID = doc.items[tableIdx].id
        let tableY = doc.layoutEngine.entries[tableIdx].yOffset
        let clipH = scrollView.contentView.bounds.height

        // Table top sits 100pt above the clip bottom: inside the 200pt band under the dock.
        scrollView.contentView.scroll(to: CGPoint(x: 0, y: tableY - clipH + 100))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        for _ in 0..<5 { doc.stepDisplayLinkForTesting(dt: 1.0 / 60.0) }
        #expect(doc.revealProgressForTesting(itemID: tableID) == 0)

        // Table top now 60pt above the dock's top edge: the reader can see it, so it reveals.
        scrollView.contentView.scroll(to: CGPoint(x: 0, y: tableY - clipH + 260))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        doc.stepDisplayLinkForTesting(dt: 1.0 / 60.0)
        #expect((doc.revealProgressForTesting(itemID: tableID) ?? .infinity) > 0)
        window.contentView = nil
    }

    /// Streams one tall block into a short pinned pane and steps the display link, returning
    /// the furthest the reveal ever got past the visible bottom (negative = stayed above it),
    /// how many frames were sampled and held, and whether it finished. `revealedBottom`
    /// reports the lowest revealed point of a row, in document y.
    @MainActor private static func deepestRevealBelowFold(
        paceMode: PCodeStreamingPaceMode,
        markdown: String,
        kind: PCodeTranscriptItem.Kind,
        revealedBottom: (any PCodeTranscriptRowHosting, PCodeTranscriptDocumentView) -> CGFloat?
    ) -> (overshoot: CGFloat, samples: Int, heldFrames: Int, finished: Bool) {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 760, height: 400)
        let window = NSWindow(
            contentRect: scrollView.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = scrollView
        scrollView.bottomContentInset = 80
        scrollView.layoutSubtreeIfNeeded()
        defer { window.contentView = nil }

        let doc = scrollView.transcriptDocumentView
        doc.paceMode = paceMode
        doc.setPaneActive(true)
        doc.beginStreamingTurn(prompt: "Stream one tall block")
        doc.beginStreamingMessage(id: "msg-tall")
        doc.appendStreamingDelta(markdown, reveal: true)
        doc.finishStreamingMessage(reveal: true)
        doc.layoutSubtreeIfNeeded()

        var overshoot = -CGFloat.infinity
        var samples = 0
        var heldFrames = 0
        var lastProgress: CGFloat = -1
        for _ in 0..<3000 where doc.pendingRevealCount > 0 {
            doc.stepDisplayLinkForTesting(dt: 1.0 / 120.0)
            guard let idx = doc.items.firstIndex(where: { $0.kind == kind }),
                  let progress = doc.revealProgressForTesting(itemID: doc.items[idx].id)
            else { continue }
            if progress > 0, progress == lastProgress { heldFrames += 1 }
            lastProgress = progress
            let clip = scrollView.contentView
            let fold = doc.convert(clip.bounds, from: clip).maxY - scrollView.contentInsets.bottom
            let rowTop = doc.layoutEngine.entries[idx].yOffset
            guard let row = doc.subviews.lazy.compactMap({ $0 as? any PCodeTranscriptRowHosting })
                .first(where: { abs($0.frame.minY - rowTop) < 0.5 }),
                let bottom = revealedBottom(row, doc)
            else { continue }
            overshoot = max(overshoot, bottom - fold)
            samples += 1
        }
        return (overshoot, samples, heldFrames, doc.pendingRevealCount == 0)
    }

    /// A tall paragraph's ink sweep outruns the scroll glide; it must wait at the fold rather
    /// than uncover lines under the composer dock that then glide up already drawn.
    @Test @MainActor func inkSweepNeverRevealsLinesBelowTheFold() {
        let sentence = "The sweep must wait for the glide to bring each line of a tall paragraph into view. "
        let result = Self.deepestRevealBelowFold(
            paceMode: .typed,
            markdown: String(repeating: sentence, count: 90) + "\n\n",
            kind: .prose
        ) { row, doc in
            guard let textView = row.primaryTextView, let frontier = textView.inkSweepFrontier else { return nil }
            // Bottom of the lowest line the frontier has started on.
            var cursor: CGFloat = 0
            var lowestBottom: CGFloat?
            for line in textView.lineFrames(limit: .max).frames {
                guard cursor < frontier - 0.5 else { break }
                lowestBottom = line.maxY
                cursor += max(1, ceil(line.width))
            }
            return lowestBottom.map { textView.convert(CGPoint(x: 0, y: $0), to: doc).y }
        }
        #expect(result.samples > 20)
        #expect(result.overshoot <= 0.5, "ink sweep revealed a line reaching \(result.overshoot)pt below the fold")
        #expect(result.overshoot > -40, "the sweep should keep up with the fold, not lag behind it")
        #expect(result.heldFrames > 0, "expected the sweep to outrun the glide and wait at the fold")
        #expect(result.finished)
    }

    /// Same for a tall code block: the curtain's leading edge stops at the fold.
    @Test @MainActor func curtainNeverRevealsBelowTheFold() {
        let code = (0..<70).map { (n: Int) -> String in "let value\(n) = compute(\(n))" }.joined(separator: "\n")
        let result = Self.deepestRevealBelowFold(
            paceMode: .typed,
            markdown: "```swift\n\(code)\n```\n\n",
            kind: .codeBlock
        ) { row, _ in
            guard let mask = row.layer?.mask as? CAGradientLayer,
                  let lead = mask.locations?.last?.doubleValue
            else { return nil }
            return row.frame.minY + CGFloat(lead) * row.bounds.height
        }
        // No held-frame check here: the curtain's cap moves with the glide every frame.
        #expect(result.samples > 20)
        #expect(result.overshoot <= 0.5, "curtain revealed \(result.overshoot)pt below the fold")
        #expect(result.overshoot > -40, "the curtain should reach the fold, not lag behind it")
        #expect(result.finished)
    }

    @Test @MainActor func detachingFromWindowCompletesInFlightReveals() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 760, height: 500)
        let window = NSWindow(
            contentRect: scrollView.frame,
            styleMask: [.titled],
            backing: .buffered,
            defer: false)
        window.contentView = scrollView
        scrollView.layoutSubtreeIfNeeded()

        let doc = scrollView.transcriptDocumentView
        doc.paceMode = .rows
        doc.setPaneActive(true)

        let tableMD = "| A | B |\n|---|---|\n| 1 | 2 |\n| 3 | 4 |\n| 5 | 6 |\n\n"
        doc.beginStreamingMessage(id: "msg-detach")
        doc.appendStreamingDelta(tableMD, reveal: true)
        doc.finishStreamingMessage(reveal: true)
        doc.stepDisplayLinkForTesting(dt: 1.0 / 60.0)

        let tableView = doc.subviews.compactMap { $0 as? PCodeTableBlockView }.first
        #expect(tableView?.layer?.mask != nil)
        #expect(doc.pendingRevealCount > 0)

        // Detaching from the window must clear in-flight masks and stop the display link.
        window.contentView = nil
        #expect(doc.pendingRevealCount == 0)
        #expect(!doc.isDisplayLinkRunningForTesting)
        #expect(tableView?.layer?.mask == nil)
    }

    @Test @MainActor func replayedTurnFailedRendersErrorMessageWithoutLiveDuplicate() {
        let rateLimitRecord: [String: Any] = [
            "kind": "turn_failed",
            "error": [
                "type": "ClaudeHTTPError",
                "status": 429,
                "provider_message": "You've hit your 5-hour limit · resets 7:40pm",
                "provider_type": "rate_limit",
            ],
        ]
        #expect(
            PCodeHostEventDecoder.journalErrorText(from: rateLimitRecord["error"])
                == "HTTP 429: You've hit your 5-hour limit · resets 7:40pm")
        #expect(
            PCodeHostEventDecoder.journalErrorText(from: [
                "type": "OperationalError",
                "provider_message": "   ",
                "message": "unable to open database file",
            ]) == "OperationalError: unable to open database file")
        #expect(
            PCodeHostEventDecoder.journalErrorText(from: [
                "type": "ClaudeHTTPError",
                "status": true,
                "message": "ClaudeHTTPError: already prefixed",
            ]) == "ClaudeHTTPError: already prefixed")
        #expect(PCodeHostEventDecoder.journalErrorText(from: "plain error") == "plain error")
        #expect(PCodeHostEventDecoder.journalErrorText(from: nil) == nil)

        // Failed /btw side turns store `side_error` instead of `error`.
        let sideFail = PCodeHostEventDecoder.decodeJournalRecord([
            "kind": "turn_failed",
            "side_error": "Side request timed out",
        ])
        if case .turnEnded(let status, let errorText) = sideFail {
            #expect(status == .failed)
            #expect(errorText == "Side request timed out")
        } else {
            Issue.record("Expected side_error turn_failed to decode")
        }

        // Replaying a failed turn with partial streaming text flushes the text BEFORE the error note
        // and suppresses the redundant `.status(.failed)` badge since the error note already explains it.
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 640, height: 480)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        let reducer = PCodeTranscriptEventReducer(documentView: doc)
        let event = PCodeHostEventDecoder.decodeJournalRecord(rateLimitRecord)
        reducer.apply(.turnStarted(prompt: "continue", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.textDelta("Partial answer"), reveal: false)
        if let event {
            reducer.apply(event, reveal: false)
        } else {
            Issue.record("Expected turn_failed journal record to decode")
        }

        let proseIdx = doc.items.firstIndex {
            if case .prose(let md, _, _, _, _, _) = $0.payload { return md.contains("Partial answer") }
            return false
        }
        let errorIdx = doc.items.firstIndex {
            if case .note(let text, let tone) = $0.payload, tone == .error {
                return text == "HTTP 429: You've hit your 5-hour limit · resets 7:40pm"
            }
            return false
        }
        let statusIdx = doc.items.firstIndex {
            if case .status(.failed) = $0.payload { return true }
            return false
        }
        #expect(proseIdx != nil && errorIdx != nil)
        #expect(statusIdx == nil)
        if let proseIdx, let errorIdx {
            #expect(proseIdx < errorIdx)
            #expect(doc.items[errorIdx].spacingAfter == 22)
        }

        // Live RPC `after_turn("failed")` leaves error nil so the separate `error` RPC isn't duplicated.
        let liveEnd = PCodeHostEventDecoder.decodeRPCCall(method: "after_turn", args: ["failed"], kwargs: [:])
        if case .turnEnded(let status, let errorText) = liveEnd {
            #expect(status == .failed)
            #expect(errorText == nil)
        } else {
            Issue.record("Expected after_turn(failed) to decode as .turnEnded")
        }

        // Peek builder surfaces `turn.error` on failed turns and omits stale errors on completed turns.
        let failedPeekTurn = PCodePeekTurn(
            id: 1,
            prompt: "continue",
            blocks: [],
            status: .failed,
            side: false,
            error: "HTTP 429: You've hit your 5-hour limit · resets 7:40pm")
        let peekItems = PCodeTranscriptItem.flatten(turns: [failedPeekTurn])
        let peekErrors = peekItems.compactMap { item -> String? in
            if case .note(let text, let tone) = item.payload, tone == .error { return text }
            return nil
        }
        #expect(peekErrors == ["HTTP 429: You've hit your 5-hour limit · resets 7:40pm"])

        // Continued turn that later succeeds clears the stale error in Peek parsing and flattening.
        let continuedJSONL = """
        {"kind": "turn_started", "prompt": "fix it", "run_id": "r1"}
        {"kind": "turn_failed", "run_id": "r1", "error": {"type": "ClaudeHTTPError", "status": 429, "provider_message": "rate limited"}}
        {"kind": "turn_started", "prompt": "fix it", "continuation": true, "run_id": "r2"}
        {"kind": "Message", "run_id": "r2", "markdown": "Done."}
        {"kind": "turn_completed", "run_id": "r2"}
        """
        let parsed = PCodeTranscriptLoader.parseTranscript(Data(continuedJSONL.utf8))
        #expect(parsed.count == 1)
        #expect(parsed.first?.status == .complete)
        #expect(parsed.first?.error == nil)
        let completedItems = PCodeTranscriptItem.flatten(turns: parsed)
        let completedErrors = completedItems.filter {
            if case .note(_, .error) = $0.payload { return true }
            return false
        }
        #expect(completedErrors.isEmpty)
    }

    @Test func peekTurnsCarryForkableTurnIDs() {
        // Main turns keep their `/tree` node (the last continuation's, so a fork keeps the
        // whole turn); `/btw` side turns have none. Prompt rows carry it for turn actions.
        let jsonl = """
        {"kind": "turn_started", "prompt": "first", "run_id": "r1"}
        {"kind": "turn_completed", "run_id": "r1"}
        {"kind": "turn_started", "prompt": "aside?", "side": true, "run_id": "s1"}
        {"kind": "turn_completed", "run_id": "s1"}
        {"kind": "turn_started", "prompt": "second", "run_id": "r2"}
        {"kind": "turn_cancelled", "run_id": "r2"}
        {"kind": "turn_started", "prompt": "second", "continuation": true, "run_id": "r3"}
        {"kind": "turn_completed", "run_id": "r3"}
        """
        let turns = PCodeTranscriptLoader.parseTranscript(Data(jsonl.utf8))
        #expect(turns.map(\.turnID) == ["r1", nil, "r3"])
        let promptIDs = PCodeTranscriptItem.flatten(turns: turns).compactMap { item -> String?? in
            if case .prompt = item.payload { return .some(item.turnID) }
            return nil
        }
        #expect(promptIDs == ["r1", nil, "r3"])
    }

    @Test @MainActor func toolGrouperSingleSettledStaysUngroupedAndSingleCategorySummaryOmitsToolCount() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let snap = PCodeTypography.shared.snapshot

        // settled.count == 1 stays ungrouped even while a second tool is actively running.
        let oneSettled = PCodeTranscriptItem(
            id: "call-1",
            payload: .tool(
                PCodePeekToolCall(id: 1, name: "read_file", detail: "a.swift", failed: false, elapsedSeconds: 0.1, command: ""),
                isExpanded: false),
            spacingAfter: 4)
        let oneRunning = PCodeTranscriptItem(
            id: "call-2",
            payload: .tool(
                PCodePeekToolCall(id: 2, name: "shell", detail: "swift test", failed: false, elapsedSeconds: nil, command: "swift test", isRunning: true),
                isExpanded: false),
            spacingAfter: 4)

        let ungrouped = PCodeToolGrouper.project(
            rawItems: [oneSettled, oneRunning],
            groupTools: true,
            expandedGroupIDs: [],
            absorbPulses: [:])
        #expect(ungrouped.items.map(\.kind) == [.tool, .tool])
        #expect(ungrouped.items.map(\.id) == ["call-1", "call-2"])
        #expect(ungrouped.groupIDByRawItemID.isEmpty)

        // Five settled reads fold into one group whose summary omits "5 tools · " ("5 reads").
        let fiveReads = (1...5).map { idx in
            PCodeTranscriptItem(
                id: "call-r\(idx)",
                payload: .tool(
                    PCodePeekToolCall(id: idx, name: "read_file", detail: "f\(idx).swift", failed: false, elapsedSeconds: 0.1, command: ""),
                    isExpanded: false),
                spacingAfter: 4)
        }
        let grouped = PCodeToolGrouper.project(
            rawItems: fiveReads,
            groupTools: true,
            expandedGroupIDs: [],
            absorbPulses: [:])
        #expect(grouped.items.map(\.kind) == [.toolGroup])
        if case .toolGroup(let payload) = grouped.items[0].payload {
            #expect(payload.totalCount == 5)
            #expect(payload.plainSummaryText == "5 reads")
            let rendered = PCodeToolGroupCardView.attributedText(for: payload, typography: snap, theme: theme)
            #expect(rendered.string == "5 reads")
        } else {
            Issue.record("Expected single-category toolGroup for 5 reads")
        }

        // A failed call stays on its own conspicuous row instead of folding into the group.
        var withFailure = Array(fiveReads.prefix(2))
        withFailure.append(PCodeTranscriptItem(
            id: "call-fail",
            payload: .tool(
                PCodePeekToolCall(id: 9, name: "read_file", detail: "missing.swift", failed: true, elapsedSeconds: 0.1, command: ""),
                isExpanded: false),
            spacingAfter: 4))
        let failedProjection = PCodeToolGrouper.project(
            rawItems: withFailure,
            groupTools: true,
            expandedGroupIDs: [],
            absorbPulses: [:])
        #expect(failedProjection.items.map(\.kind) == [.toolGroup, .tool])
        #expect(failedProjection.items[1].id == "call-fail")
        if case .toolGroup(let payload) = failedProjection.items[0].payload {
            #expect(payload.plainSummaryText == "2 reads")
            let rendered = PCodeToolGroupCardView.attributedText(for: payload, typography: snap, theme: theme)
            #expect(rendered.string == "2 reads")
        } else {
            Issue.record("Expected single-category toolGroup before failed row")
        }
        // Group payload summary formatting still appends the quiet failure count when a group carries failures.
        let failedSummary = PCodeToolGroupPayload(
            entries: [("r1", "f1.swift", false), ("r2", "f2.swift", false), ("r3", "missing.swift", true)]
                .enumerated().map { index, row in
                    PCodeToolGroupEntry(
                        id: row.0,
                        content: .tool(PCodePeekToolCall(
                            id: index + 1, name: "read_file", detail: row.1, failed: row.2,
                            elapsedSeconds: 0.1, command: "")),
                        depth: 0)
                },
            isExpanded: false)
        #expect(failedSummary.plainSummaryText == "3 reads · 1 failed")
        #expect(PCodeToolGroupCardView.attributedText(for: failedSummary, typography: snap, theme: theme).string == "3 reads · 1 failed")
    }

    @Test @MainActor func flushHeldOpenToolFoldsWhenProseCommitsAndSkipsExpandedCard() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let doc = PCodeTranscriptDocumentView(typography: PCodeTypography.shared.snapshot, theme: theme)
        doc.foldsFinishedWork = false
        doc.groupTools = true
        // Long hold ensures only the synchronous flush (not the timer) can fold t1/t3.
        doc.minimumLiveCardSeconds = 10
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        reducer.apply(.turnStarted(prompt: "Inspect files", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.toolSummary(callID: "t0", parentCallID: "", name: "read_file", detail: "a.swift", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: "ok", isBackgroundJob: false), reveal: false)
        reducer.apply(.toolStarted(callID: "t1", parentCallID: "", name: "read_file", detail: "b.swift", command: "", purpose: ""), reveal: true)
        reducer.apply(.toolSummary(callID: "t1", parentCallID: "", name: "read_file", detail: "b.swift", command: "", failed: false, elapsedSeconds: 0.01, error: "", result: "ok", isBackgroundJob: false), reveal: true)

        // t1 is held open before prose commits.
        #expect(doc.items.map(\.kind) == [.prompt, .tool, .tool])
        #expect(doc.indexOfItem(id: "call-t1") != nil)

        // Committing a settled prose block flushes held-open non-in-use tool folds synchronously.
        reducer.apply(.textDelta("First paragraph.\n\n"), reveal: true)
        #expect(doc.items.map(\.kind) == [.prompt, .toolGroup, .prose])
        if case .toolGroup(let payload) = doc.items[1].payload {
            #expect(payload.totalCount == 2)
            #expect(payload.plainSummaryText == "2 reads")
        } else {
            Issue.record("Expected held-open t1 to flush into toolGroup on prose commit")
        }
        reducer.apply(.message(markdown: "First paragraph."), reveal: true)

        // An expanded (in-use) held-open tool card is NOT pulled out from under the user on prose commit.
        reducer.apply(.toolSummary(callID: "t2", parentCallID: "", name: "read_file", detail: "c.swift", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: "ok", isBackgroundJob: false), reveal: false)
        reducer.apply(.toolStarted(callID: "t3", parentCallID: "", name: "read_file", detail: "d.swift", command: "", purpose: ""), reveal: true)
        reducer.apply(.toolSummary(callID: "t3", parentCallID: "", name: "read_file", detail: "d.swift", command: "", failed: false, elapsedSeconds: 0.01, error: "", result: "line 1\nline 2", isBackgroundJob: false), reveal: true)
        doc.toggleExpansionForAccessibility(id: "call-t3")
        #expect(doc.isItemExpanded(id: "call-t3"))

        reducer.apply(.textDelta("Second paragraph.\n\n"), reveal: true)
        #expect(doc.indexOfItem(id: "call-t3") != nil)
        #expect(doc.isItemExpanded(id: "call-t3"))
    }

    @Test @MainActor func contentDistanceFromBottomIgnoresBottomSlack() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 300)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.minimumLiveCardSeconds = 0
        doc.minimumRunningLookSeconds = 0
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        // Overflow the 300pt viewport, then open 6 running tools while pinned at bottom.
        reducer.apply(.turnStarted(prompt: "Check build", isSide: false, runID: "r1"), reveal: false)
        let filler = (1...14).map { "Paragraph \($0) with enough text to overflow the short viewport." }.joined(separator: "\n\n")
        reducer.apply(.message(markdown: filler), reveal: false)
        for idx in 1...6 {
            reducer.apply(.toolStarted(callID: "s\(idx)", parentCallID: "", name: "read_file", detail: "file\(idx).swift", command: "", purpose: ""), reveal: true)
        }
        scrollView.layoutSubtreeIfNeeded()
        doc.scrollToBottomAndPin()

        // Settle all 6 tools so they fold into one compact group, creating bottomSlack while pinned.
        for idx in 1...6 {
            reducer.apply(.toolSummary(callID: "s\(idx)", parentCallID: "", name: "read_file", detail: "file\(idx).swift", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: nil, isBackgroundJob: false), reveal: true)
        }
        scrollView.layoutSubtreeIfNeeded()

        let slack = doc.frame.size.height - doc.layoutEngine.totalHeight
        #expect(slack > 40)

        // Pause the pane and add a bottom inset smaller than `slack`: the raw document frame
        // (which includes slack) appears off-bottom, but `contentDistanceFromBottom` ignores slack.
        doc.setPaneActive(false)
        let smallInset = min(30, slack * 0.5)
        scrollView.contentInsets.bottom = smallInset

        let rawFrameDist = PCodeStickyBottomState.distanceFromBottom(
            clipOriginY: scrollView.contentView.bounds.origin.y,
            documentHeight: doc.frame.size.height,
            clipHeight: scrollView.contentView.bounds.height,
            topInset: scrollView.contentInsets.top,
            bottomInset: scrollView.contentInsets.bottom)
        #expect(rawFrameDist > doc.stickyBottom.bottomThreshold)
        #expect(doc.contentDistanceFromBottom(in: scrollView) <= 0)

        // When scrolled/inset past the slack by 80pt, contentDistanceFromBottom reports ~80pt (not 80 + slack).
        scrollView.contentInsets.bottom = slack + 80
        let contentDist = doc.contentDistanceFromBottom(in: scrollView)
        #expect(abs(contentDist - 80) < 1.0)
        #expect(!doc.hasUnreadStreamingContent)
    }

    @Test @MainActor func revealItemAutoExpandsCollapsedToolGroupAndScrollsToCall() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 300)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.minimumLiveCardSeconds = 0
        doc.minimumRunningLookSeconds = 0
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        reducer.apply(.turnStarted(prompt: "Inspect repo", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.toolSummary(callID: "t1", parentCallID: "", name: "read_file", detail: "a.swift", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: "a", isBackgroundJob: false), reveal: false)
        reducer.apply(.toolSummary(callID: "t2", parentCallID: "", name: "shell", detail: "swift test", command: "swift test", failed: false, elapsedSeconds: 0.5, error: "", result: "ok", isBackgroundJob: false), reveal: false)
        reducer.apply(.toolSummary(callID: "t3", parentCallID: "", name: "read_file", detail: "b.swift", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: "b", isBackgroundJob: false), reveal: false)
        let longBody = (1...24).map { "Result paragraph \($0) pushing the collapsed tool group well above the viewport." }.joined(separator: "\n\n")
        reducer.apply(.message(markdown: longBody), reveal: false)
        scrollView.layoutSubtreeIfNeeded()
        doc.scrollToBottomAndPin()

        // Before reveal: t2 is collapsed inside its tool group and viewport is scrolled far below it.
        #expect(doc.indexOfItem(id: "call-t2") == nil)
        #expect(scrollView.documentVisibleRect.minY > 200)

        // Reveal by raw callID: auto-expands the group, unpins from bottom, and scrolls t2 into view.
        #expect(doc.revealItem(callID: "t2"))
        guard let revealedIdx = doc.indexOfItem(id: "call-t2") else {
            Issue.record("Expected call-t2 to be expanded and indexed after revealItem")
            return
        }
        #expect(doc.stickyBottom.mode == .userScrolledUp)
        let entry = doc.layoutEngine.entries[revealedIdx]
        let itemRect = CGRect(x: 0, y: entry.yOffset, width: 720, height: max(1, entry.height))
        #expect(scrollView.documentVisibleRect.intersects(itemRect))

        // Prefixed callID also works; empty and unknown callIDs return false.
        #expect(doc.revealItem(callID: "call-t3"))
        #expect(!doc.revealItem(callID: ""))
        #expect(!doc.revealItem(callID: "nonexistent"))
    }

    @Test @MainActor func settledCollapsedToolAlignsItsDurationAtTheTrailingEdge() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let snap = PCodeTypography.shared.snapshot
        let call = PCodePeekToolCall(
            id: 1,
            name: "shell",
            detail: "git status --short",
            failed: false,
            elapsedSeconds: 1.4,
            command: "git status --short",
            output: "M file.swift\nM other.swift")

        let collapsedText = PCodeToolCardView.attributedText(
            for: call, isExpanded: false, typography: snap, theme: theme)
        #expect(!collapsedText.string.contains("1.4s"))
        #expect(!collapsedText.string.contains("2 lines"))

        let expandedText = PCodeToolCardView.attributedText(
            for: call, isExpanded: true, typography: snap, theme: theme)
        #expect(!expandedText.string.contains("1.4s"))

        let card = PCodeToolCardView()
        let width: CGFloat = 520
        _ = card.configure(
            call: call,
            isExpanded: false,
            attributedText: collapsedText,
            width: width,
            theme: theme,
            selectedRange: nil,
            onToggle: {})
        #expect(!card.elapsedLabel.isHidden)
        #expect(card.elapsedLabel.stringValue == "1.4s")
        #expect(card.elapsedLabel.alignment == .right)
        // The line count has its own slot ahead of the clock, which takes the standard width
        // so stacked rows end their metadata on one edge. It waits there for the pointer.
        #expect(card.metaLabel.isHidden)
        card.setHovered(true)
        #expect(!card.metaLabel.isHidden)
        #expect(card.metaLabel.stringValue == "2 lines")
        card.setHovered(false)
        #expect(card.metaLabel.isHidden)
        #expect(card.metaLabel.frame.maxX + PCodeToolRowHeader.metaGap == card.elapsedLabel.frame.minX)
        #expect(card.metaLabel.frame.minX >= card.textView.frame.maxX)
        #expect(card.elapsedLabel.frame.width == PCodeToolRowHeader.clockSlotWidth("1.4s"))
        #expect(card.elapsedLabel.frame.width > PCodeToolRowHeader.durationWidth("1.4s"))
        #expect(abs(card.hugRect.maxX - (width - PCodeToolRowHeader.trailingInset)) <= 1)
        #expect(abs(card.hugRect.maxX - (card.elapsedLabel.frame.maxX + PCodeToolRowHeader.hugTrailingPad)) < 0.5)
        // The text shares the prose's left edge; the chevron hangs in the gutter before it.
        #expect(card.textView.frame.minX == PCodeToolRowHeader.textX)
        #expect(card.glyphView.frame.maxX <= card.textView.frame.minX)
        #expect(card.glyphView.showsChevron)

        // Expanded, the duration stays on the header line, right after it.
        _ = card.configure(
            call: call,
            isExpanded: true,
            attributedText: expandedText,
            width: width,
            theme: theme,
            selectedRange: nil,
            onToggle: {})
        #expect(!card.elapsedLabel.isHidden)
        #expect(card.elapsedLabel.stringValue == "1.4s")
        #expect(card.metaLabel.isHidden)
        #expect(card.elapsedLabel.frame.width == PCodeToolRowHeader.durationWidth("1.4s"))
        #expect(card.elapsedLabel.frame.maxY <= PCodeToolRowHeader.height)
        #expect(card.elapsedLabel.frame.maxX < width * 0.75)
    }

    @Test @MainActor func runningClockTicksInPlaceWithoutMovingAnything() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let snap = PCodeTypography.shared.snapshot
        let started = Date(timeIntervalSinceNow: -5)
        let call = PCodePeekToolCall(
            id: 1, name: "shell", detail: "make test", failed: false, elapsedSeconds: nil,
            command: "make test", isRunning: true, startedAt: started)
        let card = PCodeToolCardView()
        _ = card.configure(
            call: call,
            isExpanded: false,
            attributedText: PCodeToolCardView.attributedText(for: call, isExpanded: false, typography: snap, theme: theme),
            width: 520,
            theme: theme,
            selectedRange: nil,
            onToggle: {},
            onInspect: {})
        let header = PCodeToolRowHeader.self
        // Within one character count the clock ticks in place: nothing moves.
        card.updateLiveElapsed(now: started.addingTimeInterval(5))
        let frame = card.elapsedLabel.frame
        let hug = card.hugRect
        card.updateLiveElapsed(now: started.addingTimeInterval(7))
        #expect(card.elapsedLabel.stringValue == "7.0s")
        #expect(card.elapsedLabel.frame == frame)
        #expect(card.hugRect == hug)
        // The highlight hugs the clock it shows, with no empty reserved stretch.
        #expect(abs(card.hugRect.maxX - (frame.maxX + header.hugTrailingPad)) < 0.5)
        #expect(frame.width == header.durationWidth("7.0s"))

        // Gaining characters widens the slot without shifting the right edge.
        card.updateLiveElapsed(now: started.addingTimeInterval(754))
        #expect(card.elapsedLabel.stringValue == "12m34s")
        #expect(card.elapsedLabel.frame.maxX == frame.maxX)
        #expect(card.elapsedLabel.frame.width >= header.durationWidth("12m34s"))
        let minutesFrame = card.elapsedLabel.frame
        card.updateLiveElapsed(now: started.addingTimeInterval(767))
        #expect(card.elapsedLabel.frame == minutesFrame)

        // A hundred minutes and more still fit, unclipped.
        card.updateLiveElapsed(now: started.addingTimeInterval(6005))
        #expect(card.elapsedLabel.stringValue == "100m05s")
        let needed = ceil(("100m05s" as NSString).size(withAttributes: [.font: header.durationFont]).width)
        #expect(card.elapsedLabel.frame.width >= needed)
        #expect(abs(card.hugRect.maxX - (card.elapsedLabel.frame.maxX + header.hugTrailingPad)) < 0.5)

        // Trailing metadata (a running job's id) survives live clock ticks and width growth.
        let jobCall = PCodePeekToolCall(
            id: 2, name: "shell", detail: "build · make → j7 · still running",
            failed: false, elapsedSeconds: nil, command: "make",
            output: "a\nb\nc\nd\ne", isRunning: true, startedAt: started,
            isBackgroundJob: true, purpose: "build", streamsOutput: true)
        let jobCard = PCodeToolCardView()
        _ = jobCard.configure(
            call: jobCall, isExpanded: false,
            attributedText: PCodeToolCardView.attributedText(for: jobCall, isExpanded: false, typography: snap, theme: theme),
            width: 520, theme: theme, selectedRange: nil, onToggle: {}, onInspect: {})
        jobCard.updateLiveElapsed(now: started.addingTimeInterval(7))
        #expect(jobCard.metaLabel.stringValue == "j7")
        #expect(PCodeToolCardView.trailingMetaText(for: jobCall, isExpanded: false) == "j7 · 5 lines")
        #expect(jobCard.elapsedLabel.stringValue == "7.0s")
        let metaFrame = jobCard.metaLabel.frame
        let clockFrame = jobCard.elapsedLabel.frame
        // A longer clock still fits the standard slot, so neither it nor the metadata moves.
        jobCard.updateLiveElapsed(now: started.addingTimeInterval(754))
        #expect(jobCard.metaLabel.stringValue == "j7")
        #expect(jobCard.elapsedLabel.stringValue == "12m34s")
        #expect(jobCard.elapsedLabel.frame == clockFrame)
        #expect(jobCard.metaLabel.frame == metaFrame)
        // Past the slot, the clock widens leftward and the metadata steps aside whole.
        jobCard.updateLiveElapsed(now: started.addingTimeInterval(60005))
        #expect(jobCard.elapsedLabel.stringValue == "1000m05s")
        #expect(jobCard.elapsedLabel.frame.width > clockFrame.width)
        #expect(jobCard.elapsedLabel.frame.maxX == clockFrame.maxX)
        #expect(jobCard.metaLabel.frame.maxX + PCodeToolRowHeader.metaGap == jobCard.elapsedLabel.frame.minX)
        #expect(jobCard.metaLabel.frame.width == metaFrame.width)
    }

    @Test @MainActor func runningRowWithALiveLineHighlightsBothLines() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let snap = PCodeTypography.shared.snapshot
        let call = PCodePeekToolCall(
            id: 1, name: "shell", detail: "make test", failed: false, elapsedSeconds: nil,
            command: "make test", output: "compiling a\ncompiling a much longer second module name",
            isRunning: true, startedAt: Date(timeIntervalSinceNow: -60))
        let text = PCodeToolCardView.attributedText(for: call, isExpanded: false, typography: snap, theme: theme)
        #expect(text.string.contains("\n╰\t"))
        let card = PCodeToolCardView()
        let height = card.configure(
            call: call, isExpanded: false, attributedText: text, width: 600, theme: theme,
            selectedRange: nil, onToggle: {})
        let lines = card.textView.lineFrames(limit: 4).frames
        #expect(lines.count == 3)
        // Glyph through the widest line, and all live lines tall: one click target for the block.
        #expect(card.hugRect.height > PCodeToolRowHeader.height)
        #expect(card.hugRect.maxY >= card.textView.frame.minY + (lines.last?.maxY ?? 0))
        #expect(card.hugRect.maxX >= card.textView.frame.minX + PCodeToolRowHeader.usedWidth(of: card.textView, lines: 3))
        #expect(card.hugRect.maxY <= height)
        #expect(card.headerTapButton.frame == card.hugRect)
        // A running row doesn't peek.
        #expect(card.peekAnchorRect == nil)
    }

    @Test @MainActor func longSummaryRunsToTheRowEdgeBeforeTruncating() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let snap = PCodeTypography.shared.snapshot
        let longCommand = "python3 -c '" + String(repeating: "print(\"x\"); ", count: 30) + "'"
        let call = PCodePeekToolCall(
            id: 1, name: "shell", detail: longCommand, failed: false, elapsedSeconds: 2.5,
            command: longCommand, output: "x")
        let text = PCodeToolCardView.attributedText(for: call, isExpanded: false, typography: snap, theme: theme)
        // No character cap where the string is built: truncation is the layout's job.
        #expect(text.string.contains(longCommand))
        #expect(!text.string.contains("…"))

        let width: CGFloat = 520
        let card = PCodeToolCardView()
        _ = card.configure(
            call: call,
            isExpanded: false,
            attributedText: text,
            width: width,
            theme: theme,
            selectedRange: nil,
            onToggle: {},
            onInspect: {})
        // The inspector slot is reserved at rest so hovering doesn't move the clock.
        let room = PCodeToolRowHeader.maxTextWidth(
            rowWidth: width,
            metaWidth: PCodeToolRowHeader.metaWidth("1 line"),
            durationWidth: PCodeToolRowHeader.clockSlotWidth("2.5s"),
            controlsWidth: PCodeToolRowHeader.controlsWidth(count: 1))
        #expect(card.textView.frame.width == room)
        #expect(PCodeToolRowHeader.usedWidth(of: card.textView) > room - 24)
        #expect(card.elapsedLabel.frame.maxX <= width)

        let clock = card.elapsedLabel.frame
        let restingHeight = card.bounds.height
        card.frame = CGRect(x: 0, y: 0, width: width, height: restingHeight)
        card.setHovered(true)
        #expect(card.elapsedLabel.frame == clock)
        #expect(card.textView.frame.width == room)
        #expect(!card.inspectButton.isHidden)
        #expect(card.inspectButton.frame.minX >= card.elapsedLabel.frame.maxX)
        #expect(card.inspectButton.frame.minX >= card.hugRect.maxX)
        #expect(card.inspectButton.frame.maxX <= width)
        #expect(card.bounds.height == restingHeight)
        card.setHovered(false)
        #expect(card.textView.frame.width == room)
    }

    @Test @MainActor func groupRowIncludesTrailingClockInHoverAndClicks() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let snap = PCodeTypography.shared.snapshot
        let entries = (0..<3).map { n in
            PCodeToolGroupEntry(
                id: "call-\(n)",
                content: .tool(PCodePeekToolCall(
                    id: n, name: "shell", detail: "echo \(n)", failed: false, elapsedSeconds: 5,
                    command: "echo \(n)")),
                depth: 0)
        }
        let payload = PCodeToolGroupPayload(entries: entries, isExpanded: false)
        let width: CGFloat = 600
        let card = PCodeToolGroupCardView()
        var toggles = 0
        let height = card.configure(
            payload: payload,
            attributedText: PCodeToolGroupCardView.attributedText(for: payload, typography: snap, theme: theme),
            width: width,
            lineHeight: PCodeToolGroupCardView.lineHeight(snap),
            theme: theme,
            selectedRange: nil,
            onToggle: { toggles += 1 },
            onInspect: {})
        #expect(height == PCodeToolRowHeader.height)
        #expect(card.elapsedLabel.stringValue == "15s")
        // The click target reaches the trailing clock but not the inspector slot.
        #expect(card.tapButton.frame == card.hugRect)
        #expect(card.hugRect.maxX > width * 0.8)
        #expect(abs(card.hugRect.maxX - (card.elapsedLabel.frame.maxX + PCodeToolRowHeader.hugTrailingPad)) < 0.5)
        #expect(card.hoverRegionContains(CGPoint(x: card.hugRect.midX, y: card.hugRect.midY)))
        #expect(card.hoverRegionContains(CGPoint(x: width - 10, y: card.hugRect.midY)))
        #expect(!card.hoverRegionContains(CGPoint(x: width + 1, y: card.hugRect.midY)))
        // The hover-only control sits right after the highlight and counts as hovering.
        #expect(card.inspectButton.isHidden)
        card.setHovered(true)
        #expect(!card.inspectButton.isHidden)
        #expect(abs(card.inspectButton.frame.minX - (card.hugRect.maxX + PCodeToolRowHeader.controlGap)) < 0.5)
        #expect(card.hoverRegionContains(CGPoint(x: card.inspectButton.frame.midX, y: card.inspectButton.frame.midY)))
        // No checkmark: a plain success shows just its chevron.
        #expect(card.glyphView.status == .none)
        #expect(card.glyphView.showsChevron)
        _ = card.tapButton.accessibilityPerformPress()
        #expect(toggles == 1)
        #expect(card.tapButton.accessibilityLabel()?.contains("3 shells") == true)
    }

    @Test @MainActor func disclosureHeaderTogglesOnlyOnStillSingleClick() {
        let start = NSPoint(x: 10, y: 10)
        #expect(PCodeDisclosureHeaderButton.isToggleClick(from: start, to: NSPoint(x: 12, y: 11), clickCount: 1))
        #expect(!PCodeDisclosureHeaderButton.isToggleClick(from: start, to: NSPoint(x: 30, y: 10), clickCount: 1))
        #expect(!PCodeDisclosureHeaderButton.isToggleClick(from: start, to: start, clickCount: 2))

        // The header hit target hugs the header's content and fires the row's toggle.
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let snap = PCodeTypography.shared.snapshot
        let call = PCodePeekToolCall(
            id: 1, name: "shell", detail: "ls", failed: false, elapsedSeconds: 0.3,
            command: "ls", output: "a\nb")
        var toggles = 0
        let card = PCodeToolCardView()
        _ = card.configure(
            call: call,
            isExpanded: false,
            attributedText: PCodeToolCardView.attributedText(for: call, isExpanded: false, typography: snap, theme: theme),
            width: 400,
            theme: theme,
            selectedRange: nil,
            onToggle: { toggles += 1 })
        #expect(!card.headerTapButton.isHidden)
        #expect(card.headerTapButton.frame == card.hugRect)
        #expect(card.headerTapButton.frame.minX < card.glyphView.frame.minX)
        #expect(card.headerTapButton.frame.maxX > card.elapsedLabel.frame.maxX)
        #expect(card.headerTapButton.frame.maxX == 400 - PCodeToolRowHeader.trailingInset)
        #expect(card.headerTapButton.accessibilityLabel()?.hasPrefix("Expand") == true)
        // Outside a window the press reports false, but it still fires the action.
        _ = card.headerTapButton.accessibilityPerformPress()
        #expect(toggles == 1)
    }

    @Test @MainActor func disclosureHeaderSeesLinksUnderTheClickSoItDoesNotToggle() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let call = PCodePeekToolCall(
            id: 1, name: "shell", detail: "open", failed: false, elapsedSeconds: 0.3,
            command: "open", output: "a\nb")
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let text = NSMutableAttributedString(
            string: "https://example.com",
            attributes: [.font: font, .link: URL(string: "https://example.com")!])
        text.append(NSAttributedString(string: "  plain words after the link", attributes: [.font: font]))
        let card = PCodeToolCardView()
        _ = card.configure(
            call: call,
            isExpanded: false,
            attributedText: text,
            width: 600,
            theme: theme,
            selectedRange: nil,
            onToggle: {})
        let button = card.headerTapButton
        let textFrame = card.textView.frame
        let onLink = button.convert(NSPoint(x: textFrame.minX + 4, y: textFrame.midY), from: card)
        #expect(button.linkURL(at: onLink)?.host == "example.com")
        let pastText = button.convert(NSPoint(x: textFrame.maxX - 2, y: textFrame.midY), from: card)
        #expect(button.linkURL(at: pastText) == nil)
        let onIcon = button.convert(NSPoint(x: 10, y: textFrame.midY), from: card)
        #expect(button.linkURL(at: onIcon) == nil)
    }

    // MARK: Header click through real mouse events

    /// A windowed transcript holding one collapsed, expandable tool row.
    @MainActor private func headerClickHarness() -> (NSWindow, PCodeTranscriptDocumentView) {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 400)
        let window = NSWindow(contentRect: scrollView.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = scrollView
        scrollView.layoutSubtreeIfNeeded()
        let call = PCodePeekToolCall(
            id: 1, name: "shell", detail: "git status --short", failed: false, elapsedSeconds: 1.4,
            command: "git status --short", output: "M file.swift\nM other.swift")
        let doc = scrollView.transcriptDocumentView
        doc.setItems([PCodeTranscriptItem(id: "call-1", payload: .tool(call, isExpanded: false), spacingAfter: 5)],
                     pinToBottom: false)
        doc.layoutSubtreeIfNeeded()
        return (window, doc)
    }

    @MainActor private func mountedHeaderButton(in doc: PCodeTranscriptDocumentView) -> PCodeDisclosureHeaderButton? {
        doc.subviews.compactMap { $0 as? PCodeToolCardView }.first?.headerTapButton
    }

    @MainActor private func sendMouse(
        _ type: NSEvent.EventType, at windowPoint: NSPoint, clickCount: Int = 1,
        to button: PCodeDisclosureHeaderButton, in window: NSWindow
    ) throws {
        let event = try #require(NSEvent.mouseEvent(
            with: type, location: windowPoint, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clickCount, pressure: 1))
        switch type {
        case .leftMouseDown: button.mouseDown(with: event)
        case .leftMouseDragged: button.mouseDragged(with: event)
        default: button.mouseUp(with: event)
        }
    }

    @Test @MainActor func headerStillClickTogglesOnce() throws {
        let (window, doc) = headerClickHarness()
        defer { window.contentView = nil }
        let button = try #require(mountedHeaderButton(in: doc))
        let point = button.convert(NSPoint(x: 120, y: 12), to: nil)
        try sendMouse(.leftMouseDown, at: point, to: button, in: window)
        try sendMouse(.leftMouseDragged, at: NSPoint(x: point.x + 1, y: point.y), to: button, in: window)
        try sendMouse(.leftMouseUp, at: NSPoint(x: point.x + 1, y: point.y), to: button, in: window)
        #expect(doc.isItemExpanded(id: "call-1"))
        #expect(doc.selection == nil)
    }

    @Test @MainActor func headerDragSelectsTextWithoutToggling() throws {
        let (window, doc) = headerClickHarness()
        defer { window.contentView = nil }
        let button = try #require(mountedHeaderButton(in: doc))
        let start = button.convert(NSPoint(x: 30, y: 12), to: nil)
        let end = NSPoint(x: start.x + 120, y: start.y)
        try sendMouse(.leftMouseDown, at: start, to: button, in: window)
        try sendMouse(.leftMouseDragged, at: NSPoint(x: start.x + 60, y: start.y), to: button, in: window)
        try sendMouse(.leftMouseDragged, at: end, to: button, in: window)
        try sendMouse(.leftMouseUp, at: end, to: button, in: window)
        #expect(!doc.isItemExpanded(id: "call-1"))
        let selection = try #require(doc.selection)
        #expect(!selection.isEmpty)
    }

    @Test @MainActor func headerDoubleClickTogglesOnceInTotal() throws {
        let (window, doc) = headerClickHarness()
        defer { window.contentView = nil }
        let first = try #require(mountedHeaderButton(in: doc))
        let point = first.convert(NSPoint(x: 120, y: 12), to: nil)
        try sendMouse(.leftMouseDown, at: point, clickCount: 1, to: first, in: window)
        try sendMouse(.leftMouseUp, at: point, clickCount: 1, to: first, in: window)
        #expect(doc.isItemExpanded(id: "call-1"))
        // The row remounted expanded; the second click lands on whatever header is there now.
        let second = try #require(mountedHeaderButton(in: doc))
        try sendMouse(.leftMouseDown, at: point, clickCount: 2, to: second, in: window)
        try sendMouse(.leftMouseUp, at: point, clickCount: 2, to: second, in: window)
        #expect(doc.isItemExpanded(id: "call-1"))
    }

    @Test @MainActor func headerClickOnLinkDoesNotToggle() throws {
        let (window, doc) = headerClickHarness()
        defer { window.contentView = nil }
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let call = PCodePeekToolCall(
            id: 2, name: "shell", detail: "open", failed: false, elapsedSeconds: 0.3,
            command: "open", output: "a\nb")
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let text = NSMutableAttributedString(
            string: "https://example.com",
            attributes: [.font: font, .link: URL(string: "https://example.com")!])
        text.append(NSAttributedString(string: "  plain words", attributes: [.font: font]))
        // A standalone card below every transcript row, so the document view finds no link of
        // its own there (nothing opens) and only the header's link check decides.
        let card = PCodeToolCardView()
        var toggles = 0
        let height = card.configure(
            call: call, isExpanded: false, attributedText: text, width: 600, theme: theme,
            selectedRange: nil, onToggle: { toggles += 1 })
        card.frame = CGRect(x: 0, y: doc.frame.height + 40, width: 600, height: height)
        doc.addSubview(card)
        defer { card.removeFromSuperview() }

        let button = card.headerTapButton
        let onLink = card.convert(NSPoint(x: card.textView.frame.minX + 4, y: card.textView.frame.midY), to: nil)
        try sendMouse(.leftMouseDown, at: onLink, to: button, in: window)
        try sendMouse(.leftMouseUp, at: onLink, to: button, in: window)
        #expect(toggles == 0)

        // Control: a still click off the link on the same header does toggle.
        let offLink = card.convert(NSPoint(x: card.textView.frame.maxX - 2, y: card.textView.frame.midY), to: nil)
        try sendMouse(.leftMouseDown, at: offLink, to: button, in: window)
        try sendMouse(.leftMouseUp, at: offLink, to: button, in: window)
        #expect(toggles == 1)
    }

    @Test @MainActor func mixedOutcomeToolGroupKeepsNeutralLabelAndShowsFailureInItsGlyph() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let snap = PCodeTypography.shared.snapshot
        let okCall = PCodePeekToolCall(
            id: 1, name: "read_file", detail: "a.swift", failed: false, elapsedSeconds: 0.2, command: "", output: "ok")
        let failCall = PCodePeekToolCall(
            id: 2, name: "shell", detail: "exit 1", failed: true, elapsedSeconds: 0.5, command: "exit 1", output: "err")

        let mixedPayload = PCodeToolGroupPayload(
            entries: [
                PCodeToolGroupEntry(id: "c1", content: .tool(okCall), depth: 0),
                PCodeToolGroupEntry(id: "c2", content: .tool(failCall), depth: 0),
            ],
            isExpanded: false)
        let mixedCard = PCodeToolGroupCardView()
        let mixedAttr = PCodeToolGroupCardView.attributedText(for: mixedPayload, typography: snap, theme: theme)
        _ = mixedCard.configure(
            payload: mixedPayload,
            attributedText: mixedAttr,
            width: 500,
            lineHeight: PCodeToolGroupCardView.lineHeight(snap),
            theme: theme,
            selectedRange: nil,
            onToggle: {})
        #expect(mixedCard.layer?.borderWidth == 0)
        #expect(mixedCard.layer?.backgroundColor == nil)
        #expect(mixedAttr.string == "2 tools · 1 read · 1 shell · 1 failed")
        #expect(!mixedAttr.string.contains("ok"))
        // A group where only some calls failed (e.g. a retried tool) gets the muted
        // attention mark, not the failure cross.
        #expect(PCodeToolGroupCardView.glyphStatus(for: mixedPayload) == .attention)
        #expect(mixedCard.glyphView.status == .attention)
        let expandedMixed = PCodeToolGroupPayload(entries: mixedPayload.entries, isExpanded: true)
        #expect(PCodeToolGroupCardView.glyphStatus(for: expandedMixed) == .attention)

        // The failure count is plain metadata: only the glyph is tinted.
        let failedRange = (mixedAttr.string as NSString).range(of: "1 failed")
        #expect(failedRange.location != NSNotFound)
        let failedColor = mixedAttr.attribute(.foregroundColor, at: failedRange.location, effectiveRange: nil) as? NSColor
        #expect(failedColor == PCodeToolRowHeader.secondaryColor(theme))

        // All-failed collapsed group also keeps the calm borderless surface and uses a subtle outline mark.
        let allFailedPayload = PCodeToolGroupPayload(
            entries: [PCodeToolGroupEntry(id: "c2", content: .tool(failCall), depth: 0)],
            isExpanded: false)
        let failCard = PCodeToolGroupCardView()
        let failAttr = PCodeToolGroupCardView.attributedText(for: allFailedPayload, typography: snap, theme: theme)
        _ = failCard.configure(
            payload: allFailedPayload,
            attributedText: failAttr,
            width: 500,
            lineHeight: PCodeToolGroupCardView.lineHeight(snap),
            theme: theme,
            selectedRange: nil,
            onToggle: {})
        #expect(failCard.layer?.borderWidth == 0)
        #expect(failCard.layer?.backgroundColor == nil)
        #expect(failAttr.string == "1 shell · 1 failed")
        #expect(PCodeToolGroupCardView.glyphStatus(for: allFailedPayload) == .failed)
        #expect(failCard.glyphView.status == .failed)
        #expect(!failCard.glyphView.showsChevron)
    }

    @Test @MainActor func subtleToolFailureStylingStaysMutedOnLightAndDarkThemes() {
        let solarizedLight = PCodeTranscriptTheme.make(
            background: NSColor(srgbRed: 0.99, green: 0.96, blue: 0.89, alpha: 1),
            foreground: NSColor(srgbRed: 0.40, green: 0.48, blue: 0.51, alpha: 1))
        let standardLight = PCodeTranscriptTheme.make(background: .white, foreground: .black)
        let dark = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let snap = PCodeTypography.shared.snapshot

        for theme in [solarizedLight, standardLight, dark] {
            let srgb = theme.toolFailureForeground.usingColorSpace(.sRGB)
            let bg = theme.background.usingColorSpace(.sRGB)
            #expect(srgb != nil)
            if let srgb, let bg {
                // Desaturated and lower opacity so it reads like secondary metadata, not an alert.
                let a = srgb.alphaComponent
                #expect(a < 0.80)
                let cr = srgb.redComponent * a + bg.redComponent * (1 - a)
                let cg = srgb.greenComponent * a + bg.greenComponent * (1 - a)
                let cb = srgb.blueComponent * a + bg.blueComponent * (1 - a)
                let chroma = max(cr, cg, cb) - min(cr, cg, cb)
                #expect(chroma < 0.25)
            }

            // Exit tags are plain metadata in an expanded header (the gutter glyph carries
            // the failure). Collapsed they ride in the trailing slot, where only a failed
            // row's code wears the same muted failure tint as its glyph.
            let failedCall = PCodePeekToolCall(
                id: 1, name: "shell", detail: "pytest", failed: true, elapsedSeconds: 0.3,
                command: "pytest", exitCode: 2)
            let nonZeroCall = PCodePeekToolCall(
                id: 2, name: "shell", detail: "grep missing", failed: false, elapsedSeconds: 0.1,
                command: "grep missing", exitCode: 1)
            #expect(PCodeToolCardView.collapsedExitTag(for: failedCall) == "exit 2")
            #expect(PCodeToolCardView.collapsedExitTag(for: nonZeroCall) == "exit 1")
            func metaExitColor(_ call: PCodePeekToolCall) -> NSColor? {
                let card = PCodeToolCardView(frame: .zero)
                _ = card.configure(
                    call: call, isExpanded: false,
                    attributedText: PCodeToolCardView.attributedText(
                        for: call, isExpanded: false, typography: snap, theme: theme),
                    width: 640, theme: theme, selectedRange: nil, onToggle: {})
                let attr = card.metaLabel.attributedStringValue
                guard attr.length > 0 else { return nil }
                return attr.attribute(.foregroundColor, at: attr.length - 1, effectiveRange: nil) as? NSColor
            }
            #expect(metaExitColor(failedCall) == theme.toolFailureForeground)
            #expect(metaExitColor(nonZeroCall) == PCodeToolRowHeader.metaColor(theme))
            for expanded in [true] {
                let failedAttr = PCodeToolCardView.attributedText(
                    for: failedCall, isExpanded: expanded, typography: snap, theme: theme)
                let failedExitRange = (failedAttr.string as NSString).range(of: "exit 2")
                #expect(failedExitRange.location != NSNotFound)
                let failedExitColor = failedAttr.attribute(.foregroundColor, at: failedExitRange.location, effectiveRange: nil) as? NSColor
                #expect(failedExitColor == PCodeToolRowHeader.secondaryColor(theme))

                let nonZeroAttr = PCodeToolCardView.attributedText(
                    for: nonZeroCall, isExpanded: expanded, typography: snap, theme: theme)
                let nonZeroExitRange = (nonZeroAttr.string as NSString).range(of: "exit 1")
                #expect(nonZeroExitRange.location != NSNotFound)
                let nonZeroExitColor = nonZeroAttr.attribute(.foregroundColor, at: nonZeroExitRange.location, effectiveRange: nil) as? NSColor
                #expect(nonZeroExitColor == PCodeToolRowHeader.secondaryColor(theme))
            }

            // A failed edit gets the same gutter cross.
            let failedDiff = PCodeDiffPayload(
                callID: "e1", path: "a.swift", operation: "edit", patch: "", added: 0, removed: 0,
                isPreview: false, truncated: false, depth: 0, toolName: "edit_file", failed: true)
            #expect(PCodeDiffCardView.glyphStatus(for: failedDiff) == .failed)

            // Nested window glyphs match the muted palette.
            let failGlyph = PCodeToolGroupCardView.windowGlyph(
                for: PCodeToolGroupEntry(id: "f", content: .tool(failedCall), depth: 1),
                theme: theme)
            #expect(failGlyph.0 == "✗")
            #expect(failGlyph.1 == theme.toolFailureForeground)

            let nonZeroGlyph = PCodeToolGroupCardView.windowGlyph(
                for: PCodeToolGroupEntry(id: "nz", content: .tool(nonZeroCall), depth: 1),
                theme: theme)
            #expect(nonZeroGlyph.0 == "•")
            #expect(nonZeroGlyph.1 == theme.secondaryForeground.withAlphaComponent(0.68))

            // Single- and multi-category groups with both running and failed calls keep plain/attributed parity.
            let runningShell = PCodePeekToolCall(
                id: 3, name: "shell", detail: "make test", failed: false, elapsedSeconds: nil,
                command: "make test", isRunning: true, startedAt: Date())
            let okRead = PCodePeekToolCall(
                id: 4, name: "read_file", detail: "a.swift", failed: false, elapsedSeconds: 0.1, command: "")

            let singleRunningFailed = PCodeToolGroupPayload(
                entries: [
                    PCodeToolGroupEntry(id: "s1", content: .tool(failedCall), depth: 1),
                    PCodeToolGroupEntry(id: "s2", content: .tool(runningShell), depth: 1),
                ],
                isExpanded: false)
            #expect(singleRunningFailed.plainSummaryText == "2 shells · 1 running · 1 failed")
            #expect(PCodeToolGroupCardView.attributedText(for: singleRunningFailed, typography: snap, theme: theme).string == singleRunningFailed.plainSummaryText)

            let multiRunningFailed = PCodeToolGroupPayload(
                entries: [
                    PCodeToolGroupEntry(id: "m1", content: .tool(okRead), depth: 1),
                    PCodeToolGroupEntry(id: "m2", content: .tool(failedCall), depth: 1),
                    PCodeToolGroupEntry(id: "m3", content: .tool(runningShell), depth: 1),
                ],
                isExpanded: false)
            #expect(multiRunningFailed.plainSummaryText == "3 tools · 1 running · 2 shells · 1 read · 1 failed")
            #expect(PCodeToolGroupCardView.attributedText(for: multiRunningFailed, typography: snap, theme: theme).string == multiRunningFailed.plainSummaryText)

            // Turn-level errors and turn-failed status remain full-contrast systemRed.
            let noteAttr = PCodeNoteRowView.attributedText(for: "Turn failed", tone: .error, typography: snap, theme: theme)
            let noteColor = noteAttr.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
            #expect(noteColor == .systemRed)

            let statusAttr = PCodeStatusRowView.attributedText(for: .failed, typography: snap, theme: theme)
            let statusColor = statusAttr.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
            #expect(statusColor == .systemRed)
        }
    }

    @Test @MainActor func reducerSuppressesDuplicateFailedBadgeWhenErrorNoteEmitted() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 640, height: 480)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        // Turn 1: `.error(...)` followed by `.turnEnded(status: .failed, error: nil)` -> no Failed badge.
        reducer.apply(.turnStarted(prompt: "first", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.error("Connection reset"), reveal: false)
        reducer.apply(.turnEnded(status: .failed, error: nil), reveal: false)
        let failedStatusesAfterTurn1 = doc.items.filter {
            if case .status(.failed) = $0.payload { return true }
            return false
        }
        #expect(failedStatusesAfterTurn1.isEmpty)
        #expect(doc.items.last?.spacingAfter == 22)

        // Turn 2: fails with NO error note -> keeps Failed badge (proves flag reset on `.turnStarted`).
        reducer.apply(.turnStarted(prompt: "second", isSide: false, runID: "r2"), reveal: false)
        reducer.apply(.turnEnded(status: .failed, error: nil), reveal: false)
        let failedStatusesAfterTurn2 = doc.items.filter {
            if case .status(.failed) = $0.payload { return true }
            return false
        }
        #expect(failedStatusesAfterTurn2.count == 1)

        // Turn 3: cancelled even after an error note -> always keeps Cancelled badge.
        reducer.apply(.turnStarted(prompt: "third", isSide: false, runID: "r3"), reveal: false)
        reducer.apply(.error("Transient warning"), reveal: false)
        reducer.apply(.turnEnded(status: .cancelled, error: nil), reveal: false)
        let cancelledStatuses = doc.items.filter {
            if case .status(.cancelled) = $0.payload { return true }
            return false
        }
        #expect(cancelledStatuses.count == 1)
    }

    @Test func bareURLAutolinkingSkipsCodeAndStripsUnbalancedPunctuation() {
        let darkTheme = PCodeTranscriptTheme.make(
            background: NSColor(srgbRed: 0.12, green: 0.12, blue: 0.14, alpha: 1),
            foreground: .white)
        let snap = PCodeTypography.shared.snapshot
        let markdown = """
        See https://example.com/docs, (https://en.wikipedia.org/wiki/Foo_(bar)), and http://localhost:8080/test;.
        Inline `https://code.example.com/ignored` stays literal.
        """
        let attr = PCodeTranscriptMarkdown.attributedString(
            forProse: markdown, typography: snap, theme: darkTheme)

        var links: [(String, URL)] = []
        attr.enumerateAttribute(.link, in: NSRange(location: 0, length: attr.length)) { value, range, _ in
            if let url = value as? URL {
                links.append(((attr.string as NSString).substring(with: range), url))
            }
        }
        #expect(links.map(\.0) == [
            "https://example.com/docs",
            "https://en.wikipedia.org/wiki/Foo_(bar)",
            "http://localhost:8080/test",
        ])
        #expect(links.map(\.1.absoluteString) == [
            "https://example.com/docs",
            "https://en.wikipedia.org/wiki/Foo_(bar)",
            "http://localhost:8080/test",
        ])

        // Dark-mode links use `theme.linkColor`, distinct from raw `.controlAccentColor`.
        let firstLinkRange = (attr.string as NSString).range(of: "https://example.com/docs")
        let linkFG = attr.attribute(.foregroundColor, at: firstLinkRange.location, effectiveRange: nil) as? NSColor
        #expect(linkFG == darkTheme.linkColor)

        // Fenced code blocks are split into `.codeBlock` items and never autolinked by prose renderer.
        let fencedBlocks = PCodeTranscriptMarkdown.parseBlocks("```sh\ncurl https://fenced.example.com\n```")
        #expect(fencedBlocks.count == 1)
        if case .codeBlock(_, let code, _, _, _, _) = fencedBlocks[0] {
            #expect(code.contains("https://fenced.example.com"))
        } else {
            Issue.record("Expected fenced code block")
        }
    }

    @Test @MainActor func bandPromptUsesOnePixelHairlinesAndLightWarningUsesBurntAmber() {
        let darkTheme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let lightTheme = PCodeTranscriptTheme.make(background: .white, foreground: .black)
        let snap = PCodeTypography.shared.snapshot

        let promptView = PCodePromptRowView()
        let attr = NSAttributedString(string: "hello world", attributes: [.font: snap.proseNSFont()])
        _ = promptView.configure(
            attributedText: attr,
            isSidePrompt: false,
            style: .band,
            width: 500,
            theme: darkTheme,
            selectedRange: nil)
        let expectedScale = max(1.0, NSScreen.main?.backingScaleFactor ?? 2.0)
        let expectedHairline = 1.0 / expectedScale
        #expect(abs(promptView.topDivider.frame.height - expectedHairline) < 0.001)
        #expect(abs(promptView.bottomDivider.frame.height - expectedHairline) < 0.001)

        // Light-mode warning uses deeper burnt amber rather than raw `.systemOrange`.
        let lightWarn = PCodeNoteRowView.attributedText(for: "Watch out", tone: .warning, typography: snap, theme: lightTheme)
        let darkWarn = PCodeNoteRowView.attributedText(for: "Watch out", tone: .warning, typography: snap, theme: darkTheme)
        let lightColor = lightWarn.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        let darkColor = darkWarn.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        #expect(darkColor == .systemOrange)
        #expect(lightColor != .systemOrange)
        #expect(lightColor == NSColor(calibratedRed: 0.70, green: 0.34, blue: 0.0, alpha: 1.0))

        // The idle copy icon is quiet but findable, and the row keeps its height.
        let actionsRow = PCodeAnswerActionsRowView()
        let actionsHeight = actionsRow.configure(copyMarkdown: "Answer", width: 400, theme: darkTheme)
        #expect(abs(actionsRow.copyButton.alphaValue - PCodeAnswerActionsRowView.idleButtonAlpha) < 0.01)
        #expect(PCodeAnswerActionsRowView.idleButtonAlpha >= 0.5 && PCodeAnswerActionsRowView.idleButtonAlpha < 0.78)
        #expect(actionsHeight == PCodeAnswerActionsRowView.rowHeight)
        actionsRow.setHovered(true)
        #expect(actionsRow.copyButton.alphaValue > PCodeAnswerActionsRowView.idleButtonAlpha)
    }

    /// The code card's header: the language at the code's left inset and Copy at the right,
    /// both on the header's midline, in one face; a long language name stops before Copy.
    @Test @MainActor func codeHeaderAlignsLanguageAndCopy() {
        #expect(PCodeCodeBlockView.headerHeight == 28)
        #expect(PCodeCodeBlockView.languageTitle("python") == "python")
        #expect(PCodeCodeBlockView.languageTitle(" ") == "code")
        #expect(PCodeCodeBlockView.languageTitle(nil) == "code")

        let label = NSTextField(labelWithString: "python")
        label.font = PCodeBlockActionButton.titleFont
        label.sizeToFit()
        let button = PCodeBlockActionButton(title: "Copy", symbol: "doc.on.doc")
        let frames = PCodeCodeBlockView.headerFrames(
            width: 600, labelSize: label.frame.size, buttonWidth: button.frame.width)
        #expect(frames.label.minX == PCodeCodeBlockView.textInsetX)
        #expect(frames.button.maxX == 600 - PCodeCodeBlockView.copyButtonTrailing)
        #expect(abs(frames.label.midY - frames.button.midY) <= 1)
        #expect(abs(frames.button.midY - PCodeCodeBlockView.headerHeight / 2) <= 1)
        #expect(frames.label.width >= ceil(label.frame.width))

        let long = PCodeCodeBlockView.headerFrames(
            width: 160, labelSize: CGSize(width: 400, height: label.frame.height), buttonWidth: button.frame.width)
        #expect(long.label.maxX <= long.button.minX)
        #expect(long.button.maxY <= PCodeCodeBlockView.headerHeight)
    }

    /// New rows share symbol images instead of asking the asset catalog per button,
    /// and the copied flash still swaps in its own symbol and back.
    @Test @MainActor func actionButtonsShareSymbolImages() {
        let first = PCodeBlockActionButton(title: "Copy", symbol: "doc.on.doc")
        let second = PCodeBlockActionButton(title: "Copy", symbol: "doc.on.doc")
        #expect(first.image != nil)
        #expect(first.image === second.image)
        let idle = first.image
        first.flashCopied()
        #expect(first.image !== idle)
        #expect(first.image === PCodeBlockActionButton.symbolImage("checkmark", pointSize: 10, accessibilityTitle: "Copied"))
        first.cancelCopiedFlash()
        #expect(first.image === idle)
        #expect(second.image === idle)
    }

    @Test func promptStyleSlashCommandRoutesAndListsInCatalog() {
        #expect(PCodeNativeCommands.route(for: "/prompt-style") == .promptStyle(nil))
        #expect(PCodeNativeCommands.route(for: "/prompt-style band") == .promptStyle(.band))
        #expect(PCodeNativeCommands.route(for: "/prompt-style left-wash") == .promptStyle(.leftWash))
        #expect(PCodeNativeCommands.route(for: "/prompt-style right-pill") == .promptStyle(.rightPill))
        #expect(PCodeNativeCommands.route(for: "/prompt-style bar") == .promptStyle(.bar))
        if case .usage(let msg) = PCodeNativeCommands.route(for: "/prompt-style bogus") {
            #expect(msg.contains("band|left-wash|right-pill|bar"))
        } else {
            Issue.record("Expected usage message for invalid /prompt-style argument")
        }
        let catalogEntry = PCodeCommandCatalog.builtInCommands.first { $0.name == "/prompt-style" }
        #expect(catalogEntry != nil)
        #expect(catalogEntry?.arguments == ["band", "left-wash", "right-pill", "bar"])
    }

    @Test func continuationEventsDecodeFromJournalAndRPC() {
        // Explicit `continue_kind` from newer hosts (both journal & live RPC).
        let retryJournal = PCodeHostEventDecoder.decodeJournalRecord([
            "kind": "turn_started",
            "prompt": "Fix the bug",
            "continuation": false,
            "continue_kind": "retry",
            "run_id": "r2",
        ])
        #expect(retryJournal == .turnStarted(prompt: "Fix the bug", isSide: false, runID: "r2", continuation: .retry))

        let checkpointRPC = PCodeHostEventDecoder.decodeRPCCall(
            method: "turn_started",
            args: ["Fix the bug"],
            kwargs: ["echo": true, "continuation": true, "continue_kind": "checkpoint"])
        #expect(checkpointRPC == .turnStarted(prompt: "Fix the bug", isSide: false, runID: "", continuation: .checkpoint))

        // Legacy journal without `continue_kind`: `continuation: true` -> `.checkpoint`.
        let legacyCont = PCodeHostEventDecoder.decodeJournalRecord([
            "kind": "turn_started",
            "prompt": "",
            "continuation": true,
            "run_id": "r3",
        ])
        #expect(legacyCont == .turnStarted(prompt: "", isSide: false, runID: "r3", continuation: .checkpoint))

        // Legacy interrupted-tools briefing journal (`request` non-empty) -> `.interruptedTools`.
        let legacyBriefing = PCodeHostEventDecoder.decodeJournalRecord([
            "kind": "turn_started",
            "prompt": "Your previous turn was interrupted...",
            "continuation": false,
            "request": "Fix the bug",
            "run_id": "r4",
        ])
        #expect(legacyBriefing == .turnStarted(
            prompt: "Your previous turn was interrupted...",
            isSide: false,
            runID: "r4",
            continuation: .interruptedTools))

        // Legacy RPC provider wake (`echo: false`, empty prompt) -> `.background`.
        let legacyWake = PCodeHostEventDecoder.decodeRPCCall(
            method: "turn_started",
            args: [""],
            kwargs: ["echo": false])
        #expect(legacyWake == .turnStarted(prompt: "", isSide: false, runID: "", continuation: .background))

        // Unknown non-empty `continue_kind` falls back to `.checkpoint` instead of a prompt bubble.
        let unknownKind = PCodeHostEventDecoder.decodeJournalRecord([
            "kind": "turn_started",
            "prompt": "Fix the bug",
            "continuation": false,
            "continue_kind": "future_kind",
            "run_id": "r5",
        ])
        #expect(unknownKind == .turnStarted(prompt: "Fix the bug", isSide: false, runID: "r5", continuation: .checkpoint))

        // Side turns never decode as continuations.
        let side = PCodeHostEventDecoder.decodeJournalRecord([
            "kind": "turn_started",
            "prompt": "Quick side?",
            "side": true,
            "continuation": true,
            "run_id": "s1",
        ])
        #expect(side == .turnStarted(prompt: "Quick side?", isSide: true, runID: "s1", continuation: nil))
    }

    @Test @MainActor func continuationRendersDividerWithoutDuplicatingPromptAndReconcilesTurnIDs() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 640, height: 480)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        // Live flow: Turn 1 fails, user hits Continue -> RPC sends previous prompt with continuation kind.
        reducer.apply(.turnStarted(prompt: "Fix the bug", isSide: false, runID: ""), reveal: false)
        reducer.apply(.error("HTTP 429: rate limited"), reveal: false)
        reducer.apply(.turnEnded(status: .failed, error: nil), reveal: false)
        reducer.apply(
            .turnStarted(prompt: "Fix the bug", isSide: false, runID: "", continuation: .checkpoint),
            reveal: false)
        reducer.apply(.message(markdown: "All fixed now."), reveal: false)
        reducer.apply(.turnEnded(status: .complete, error: nil), reveal: false)

        // Only ONE prompt bubble exists (no duplicate user request!).
        let prompts = doc.items.filter { $0.kind == .prompt }
        #expect(prompts.count == 1)
        #expect(prompts.first?.plainText == "Fix the bug")

        // A continuation divider row clearly explains what happened.
        let continuations = doc.items.filter { $0.kind == .continuation }
        #expect(continuations.count == 1)
        #expect(continuations.first?.plainText == "Continued from checkpoint")
        #expect(continuations.first?.isMainTurnPrompt == false)

        // Untagged live continuation never inherits the earlier prompt's turnID.
        let proseBeforeReconcile = doc.items.firstIndex { $0.kind == .prose }!
        #expect(PCodeTranscriptRowTurn.owning(itemAt: proseBeforeReconcile, in: doc.items) == nil)

        // Reconciling with tree snapshot maps prompt -> r1 and continuation -> r2,
        // even when an earlier auto-retry (r_auto) exists on disk for the same prompt.
        doc.applyTreeSnapshot(PCodeTranscriptTreeSnapshot(
            activePromptTurnIDs: ["r1"],
            continuationsByPromptTurnID: ["r1": ["r_auto", "r2"]],
            activeHeadTurnID: "r2",
            siblingInfoByTurnID: [:],
            turnNumberByID: ["r1": 1, "r_auto": 2, "r2": 3],
            isBusy: false))

        let promptIndex = doc.items.firstIndex { $0.kind == .prompt }!
        let contIndex = doc.items.firstIndex { $0.kind == .continuation }!
        let proseIndex = doc.items.firstIndex { $0.kind == .prose }!
        #expect(PCodeTranscriptRowTurn.owning(itemAt: promptIndex, in: doc.items)?.turnID == "r1")
        #expect(PCodeTranscriptRowTurn.owning(itemAt: promptIndex, in: doc.items)?.isPromptRow == true)
        #expect(PCodeTranscriptRowTurn.owning(itemAt: contIndex, in: doc.items)?.turnID == "r2")
        #expect(PCodeTranscriptRowTurn.owning(itemAt: proseIndex, in: doc.items)?.turnID == "r2")
        #expect(PCodeTranscriptRowTurn.owning(itemAt: proseIndex, in: doc.items)?.promptText == "Fix the bug")
        #expect(PCodeTranscriptRowTurn.owning(itemAt: proseIndex, in: doc.items)?.isPromptRow == false)

        // Intervening `/btw` side prompt between main prompt and continuation never drops turn actions.
        reducer.apply(.turnStarted(prompt: "Second task", isSide: false, runID: "r3"), reveal: false)
        reducer.apply(.turnStarted(prompt: "Quick side?", isSide: true, runID: "s1"), reveal: false)
        reducer.apply(.turnEnded(status: .complete, error: nil), reveal: false)
        reducer.apply(.turnStarted(prompt: "", isSide: false, runID: "r4", continuation: .checkpoint), reveal: false)
        reducer.apply(.message(markdown: "Second done."), reveal: false)
        reducer.apply(.turnEnded(status: .complete, error: nil), reveal: false)
        let secondProse = doc.items.lastIndex { $0.kind == .prose }!
        #expect(PCodeTranscriptRowTurn.owning(itemAt: secondProse, in: doc.items)?.turnID == "r4")
        #expect(PCodeTranscriptRowTurn.owning(itemAt: secondProse, in: doc.items)?.promptText == "Second task")

        // Continuation row view configures with positive height and expected selectable text.
        let rowView = PCodeContinuationRowView()
        let attr = PCodeContinuationRowView.attributedText(
            for: .retry,
            typography: PCodeTypography.shared.snapshot,
            theme: theme)
        let height = rowView.configure(
            attributedText: attr,
            width: 500,
            typography: PCodeTypography.shared.snapshot,
            theme: theme,
            selectedRange: nil)
        #expect(height >= PCodeContinuationRowView.estimatedHeight)
        #expect(rowView.selectableTextLength == ("Retried previous request" as NSString).length)
    }

    @Test func peekCollapsesRetryAndInterruptedToolsContinuations() {
        let jsonl = """
        {"kind": "turn_started", "prompt": "Deploy fix", "run_id": "r1"}
        {"kind": "turn_failed", "run_id": "r1", "error": "timeout"}
        {"kind": "turn_started", "prompt": "Deploy fix", "continuation": false, "continue_kind": "retry", "run_id": "r2"}
        {"kind": "turn_cancelled", "run_id": "r2"}
        {"kind": "turn_started", "prompt": "Your previous turn was interrupted...", "continuation": false, "continue_kind": "interrupted_tools", "request": "Deploy fix", "run_id": "r3"}
        {"kind": "Message", "run_id": "r3", "markdown": "Deployed."}
        {"kind": "turn_completed", "run_id": "r3"}
        """
        let turns = PCodeTranscriptLoader.parseTranscript(Data(jsonl.utf8))
        #expect(turns.count == 1)
        #expect(turns.first?.prompt == "Deploy fix")
        #expect(turns.first?.turnID == "r3")
        #expect(turns.first?.status == .complete)
        #expect(turns.first?.error == nil)
    }

    @Test @MainActor func clipViewportRectIgnoresAncestorClippingAndGuardsDisjointBounds() {
        final class FlippedDocView: NSView {
            override var isFlipped: Bool { true }
        }

        let clipAncestor = NSView(frame: CGRect(x: 0, y: 0, width: 420, height: 600))
        clipAncestor.clipsToBounds = true

        let scrollView = NSScrollView(frame: CGRect(x: 500, y: 0, width: 420, height: 600))
        let doc = FlippedDocView(frame: CGRect(x: 0, y: 0, width: 420, height: 2400))
        scrollView.documentView = doc
        // Parked completely off-screen to the right (like `.transition(.move(edge: .trailing))`
        // inside `.clipped()` or `PCodeDrawer`'s off-screen `.offset(x:)`).
        clipAncestor.addSubview(scrollView)
        clipAncestor.layoutSubtreeIfNeeded()

        scrollView.contentView.scroll(to: CGPoint(x: 0, y: 1200))
        scrollView.reflectScrolledClipView(scrollView.contentView)

        #expect(doc.visibleRect.isEmpty)
        let viewport = doc.pcodeClipViewportRect
        #expect(!viewport.isEmpty)
        #expect(abs(viewport.minY - 1200) <= 0.5)
        #expect(abs(viewport.height - 600) <= 0.5)

        // Effective prepare rect for `.zero` must preserve the scrolled viewport without stretching to y = 0.
        let prepared = doc.pcodeEffectivePrepareRect(for: .zero)
        #expect(prepared == viewport)

        // Effective prepare rect with a partial strip must union with the full clip viewport.
        let strip = CGRect(x: 0, y: 900, width: 420, height: 150)
        let unioned = doc.pcodeEffectivePrepareRect(for: strip)
        #expect(abs(unioned.minY - 900) <= 0.5)
        #expect(abs(unioned.maxY - 1800) <= 0.5)

        // Disjoint clip and view bounds must clamp to `.zero`, never `CGRect.null`.
        let offscreenChild = NSView(frame: CGRect(x: 0, y: 0, width: 420, height: 100))
        doc.addSubview(offscreenChild)
        let disjoint = offscreenChild.pcodeClipViewportRect
        #expect(!disjoint.isNull)
        #expect(disjoint == .zero)

        // Degenerate zero-width and zero-height intersections must normalize to `.zero`
        // (and pcodeEffectivePrepareRect must fall back to a non-empty requestedRect).
        let zeroWidthChild = NSView(frame: CGRect(x: 0, y: 1200, width: 0, height: 100))
        doc.addSubview(zeroWidthChild)
        #expect(zeroWidthChild.pcodeClipViewportRect == .zero)
        let fallbackRect = CGRect(x: 0, y: 20, width: 100, height: 80)
        #expect(zeroWidthChild.pcodeEffectivePrepareRect(for: fallbackRect) == fallbackRect)

        let zeroHeightChild = NSView(frame: CGRect(x: 0, y: 1200, width: 420, height: 0))
        doc.addSubview(zeroHeightChild)
        #expect(zeroHeightChild.pcodeClipViewportRect == .zero)

        // Standalone view outside an NSScrollView falls back to visibleRect.
        let standalone = NSView(frame: CGRect(x: 0, y: 0, width: 200, height: 150))
        #expect(standalone.pcodeClipViewportRect == standalone.visibleRect)
    }

    @Test @MainActor func virtualizedScrollViewSyncsWidthAndReconcilesOnWindowAttachAndUnhide() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        let doc = scrollView.transcriptDocumentView
        let items = (0..<8).map { idx in
            PCodeTranscriptItem(
                id: "attach-\(idx)",
                payload: .prose(markdown: "Line \(idx) content.", referenceDefinitions: "", copyMarkdown: nil),
                spacingAfter: 10)
        }
        doc.setItems(items, pinToBottom: true)
        #expect(doc.subviews.isEmpty)

        // Give the scroll view a non-zero frame while hidden, then attach to a window and unhide.
        scrollView.isHidden = true
        scrollView.frame = CGRect(x: 0, y: 0, width: 420, height: 500)
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 420, height: 500),
            styleMask: [.titled],
            backing: .buffered,
            defer: false)
        window.contentView = scrollView
        scrollView.isHidden = false

        #expect(abs(doc.frame.width - 420) <= 1)
        #expect(doc.subviews.count == items.count)
        #expect(doc.stickyBottom.mode == .pinnedToBottom)
        window.contentView = nil
    }

    @Test @MainActor func transcriptMountsRowsWhileAncestorClippedOffscreenBeforeSlideIn() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let clipAncestor = NSView(frame: CGRect(x: 0, y: 0, width: 420, height: 500))
        clipAncestor.clipsToBounds = true

        // Mirror SwiftUI's makeNSView -> layout order: populate at zero frame, then lay out
        // off-screen inside a clipped ancestor (so `visibleRect` stays `.zero`).
        for pinToBottom in [true, false] {
            let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
            let doc = scrollView.transcriptDocumentView
            let items = (0..<24).map { idx in
                PCodeTranscriptItem(
                    id: "row-\(idx)",
                    payload: .prose(
                        markdown: "Paragraph \(idx) with enough text to wrap across lines in a narrow side card.",
                        referenceDefinitions: "",
                        copyMarkdown: nil),
                    spacingAfter: 12)
            }
            doc.setItems(items, pinToBottom: pinToBottom)
            #expect(doc.subviews.isEmpty)

            scrollView.frame = CGRect(x: 480, y: 0, width: 420, height: 500)
            clipAncestor.addSubview(scrollView)
            clipAncestor.layoutSubtreeIfNeeded()

            #expect(doc.visibleRect.isEmpty)
            #expect(!doc.pcodeClipViewportRect.isEmpty)
            #expect(!doc.subviews.isEmpty)

            // AppKit calling `prepareContent(in: .zero)` while still ancestor-clipped must not
            // unmount the viewport rows or expand the mounting band all the way to y = 0.
            let mountedBefore = doc.subviews.count
            doc.prepareContent(in: .zero)
            #expect(!doc.subviews.isEmpty)
            #expect(doc.subviews.count <= mountedBefore + 4)

            scrollView.removeFromSuperview()
        }
    }

    @Test @MainActor func transcriptReconcilesWhenHeightGainsSizeWithoutWidthChangeOrPin() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 420, height: 0)
        scrollView.layoutSubtreeIfNeeded()

        let doc = scrollView.transcriptDocumentView
        let items = (0..<6).map { idx in
            PCodeTranscriptItem(
                id: "item-\(idx)",
                payload: .prose(markdown: "Line \(idx)", referenceDefinitions: "", copyMarkdown: nil),
                spacingAfter: 10)
        }
        doc.setItems(items, pinToBottom: false)
        #expect(doc.subviews.isEmpty)

        // Growing height alone (width unchanged, not pinned) must mount rows via layout().
        scrollView.frame.size.height = 400
        scrollView.layoutSubtreeIfNeeded()
        #expect(doc.subviews.count == items.count)
    }

    @Test @MainActor func sideOriginMainPromptsShowFromSideThreadHeaderAndSideTint() {
        let rpcTurn = PCodeHostEventDecoder.decodeRPCCall(
            method: "turn_started",
            args: ["Summary from side"],
            kwargs: ["echo": true, "source": "side"])
        #expect(rpcTurn == .turnStarted(prompt: "Summary from side", isSide: false, runID: "", continuation: nil, source: "side"))

        let rpcSteer = PCodeHostEventDecoder.decodeRPCCall(
            method: "user",
            args: ["Steer from side"],
            kwargs: ["source": "side"])
        #expect(rpcSteer == .user(text: "Steer from side", source: "side"))

        let journalTurn = PCodeHostEventDecoder.decodeJournalRecord([
            "kind": "turn_started",
            "prompt": "Summary from side",
            "run_id": "t-side-1",
            "source": "side",
        ])
        #expect(journalTurn == .turnStarted(prompt: "Summary from side", isSide: false, runID: "t-side-1", continuation: nil, source: "side"))

        let journalSteer = PCodeHostEventDecoder.decodeJournalRecord([
            "kind": "steering",
            "prompt": "Steer from side",
            "source": "side",
        ])
        #expect(journalSteer == .user(text: "Steer from side", source: "side"))

        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 640, height: 480)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        let reducer = PCodeTranscriptEventReducer(documentView: doc)
        reducer.apply(journalTurn!, reveal: false)
        reducer.apply(journalSteer!, reveal: false)

        #expect(doc.items.count == 2)
        if case .prompt(let label, let text, let isSide) = doc.items[0].payload {
            #expect(label == "From side thread")
            #expect(text == "Summary from side")
            #expect(isSide == false)
            #expect(doc.items[0].fromSide == true)
            #expect(doc.items[0].isMainTurnPrompt == true)
        } else {
            Issue.record("Expected prompt item for side-origin turn")
        }
        if case .prompt(let label, let text, let isSide) = doc.items[1].payload {
            #expect(label == "From side thread")
            #expect(text == "Steer from side")
            #expect(isSide == false)
            #expect(doc.items[1].fromSide == true)
            #expect(doc.items[1].isMainTurnPrompt == false)
        } else {
            Issue.record("Expected prompt item for side-origin steering")
        }

        // Live RPC turn_started(source: "side") preserves `fromSide` across tree reconciliation.
        let liveScroll = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        liveScroll.frame = CGRect(x: 0, y: 0, width: 640, height: 480)
        liveScroll.layoutSubtreeIfNeeded()
        let liveDoc = liveScroll.transcriptDocumentView
        let liveReducer = PCodeTranscriptEventReducer(documentView: liveDoc)
        liveReducer.apply(rpcTurn!, reveal: false)
        liveDoc.reconcilePromptTurnIDs(["t-live-1"])
        #expect(liveDoc.items.count == 1)
        #expect(liveDoc.items[0].turnID == "t-live-1")
        #expect(liveDoc.items[0].fromSide == true)
        #expect(liveDoc.items[0].isMainTurnPrompt == true)
        if case .prompt(let label, _, let isSide) = liveDoc.items[0].payload {
            #expect(label == "From side thread")
            #expect(isSide == false)
        }

        // Peek parser + flatten preserve `fromSide` on both turn_started and steering.
        let peekJSONL = """
        {"kind": "turn_started", "prompt": "Summary from side", "run_id": "p1", "source": "side"}
        {"kind": "steering", "run_id": "p1", "prompt": "Steer from side", "source": "side"}
        {"kind": "Message", "run_id": "p1", "markdown": "Done."}
        {"kind": "turn_completed", "run_id": "p1"}
        """
        let peekTurns = PCodeTranscriptLoader.parseTranscript(Data(peekJSONL.utf8))
        let flattened = PCodeTranscriptItem.flatten(turns: peekTurns)
        let peekPrompts = flattened.filter { $0.kind == .prompt }
        #expect(peekPrompts.count == 2)
        #expect(peekPrompts[0].fromSide == true)
        #expect(peekPrompts[1].fromSide == true)
        if case .prompt(let label, _, _) = peekPrompts[0].payload { #expect(label == "From side thread") }
        if case .prompt(let label, _, _) = peekPrompts[1].payload { #expect(label == "From side thread") }

        // Side-origin prompts never consume the user's own un-echoed local pending stand-in.
        #expect(PCodeLiveTranscriptController.echoedPrompt(rpcTurn!) == nil)
        #expect(PCodeLiveTranscriptController.echoedPrompt(rpcSteer!) == nil)
    }

    @Test(arguments: ["job", "schedule"]) @MainActor
    func automatedPromptIsLabelledLiveAndOnReload(source: String) {
        let expected = source == "job" ? "Job finished" : "Scheduled follow-up"
        let notice = source == "job" ? "[j1] Run tests → exit 0 after 2s." : "Check status"
        let rpcTurn = PCodeHostEventDecoder.decodeRPCCall(
            method: "turn_started", args: [notice], kwargs: ["echo": false, "source": source])
        #expect(rpcTurn == .turnStarted(
            prompt: notice, isSide: false, runID: "", continuation: nil, source: source))

        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 640, height: 480)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        PCodeTranscriptEventReducer(documentView: doc).apply(rpcTurn!, reveal: false)
        #expect(doc.items.count == 1)
        if case .prompt(let label, _, _) = doc.items.first?.payload {
            #expect(label == expected)
        } else {
            Issue.record("Expected automated prompt item")
        }

        let journal = """
        {"kind": "turn_started", "prompt": "\(notice)", "run_id": "w1", "source": "\(source)"}
        {"kind": "turn_completed", "run_id": "w1"}
        """
        let prompts = PCodeTranscriptItem.flatten(
            turns: PCodeTranscriptLoader.parseTranscript(Data(journal.utf8))
        ).filter { $0.kind == .prompt }
        #expect(prompts.count == 1)
        if case .prompt(let label, _, _) = prompts.first?.payload {
            #expect(label == expected)
        } else {
            Issue.record("Expected restored automated prompt item")
        }
    }

    @Test @MainActor func workerPromptsProjectOnceAcrossLiveAndReplay() throws {
        let journal = #"""
        {"kind":"turn_started","prompt":"Delegate","run_id":"r"}
        {"kind":"ToolStarted","name":"delegate_task","call_id":"d"}
        {"kind":"WorkerStatus","call_id":"d","worker_id":"w1","model":"model"}
        {"kind":"ToolStarted","name":"delegate_task","call_id":"d","activity":"Working"}
        {"kind":"ToolStarted","name":"ask_parent","call_id":"d:q","parent_call_id":"d","arguments":"{\"question\":\"A or B?\"}"}
        {"kind":"ToolStarted","name":"manage_worker","call_id":"a","arguments":"{\"worker_id\":\"w1\",\"action\":\"answer\",\"text\":\"B\"}"}
        {"kind":"ToolSummary","name":"manage_worker","call_id":"a","result":"Answered worker w1."}
        {"kind":"ToolSummary","name":"ask_parent","call_id":"d:q","parent_call_id":"d","result":"The parent answered: B"}
        {"kind":"ToolStarted","name":"ask_parent","call_id":"d:q2","parent_call_id":"d","arguments":"{\"question\":\"Sure?\"}"}
        {"kind":"ToolSummary","name":"ask_parent","call_id":"d:q2","parent_call_id":"d","result":"Timed out"}
        {"kind":"ToolSummary","name":"delegate_task","call_id":"d","execution":"background","result":"---\nworker_id: w1\nworkspace_mode: shared\n---\n\n## Done\n\nWith B"}
        {"kind":"turn_completed","run_id":"r"}
        """#
        let events = try journal.split(separator: "\n").map { line in
            let fields = try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
            return try #require(PCodeHostEventDecoder.decodeJournalRecord(fields))
        }
        let history = PCodeTranscriptEventReducer.prepareHistory(events, preproject: false)
        let peek = PCodeTranscriptItem.flatten(turns: PCodeTranscriptLoader.parseTranscript(Data(journal.utf8)))
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        let doc = scrollView.transcriptDocumentView
        let reducer = PCodeTranscriptEventReducer(documentView: doc)
        for event in events {
            reducer.apply(event, reveal: false)
            if case .toolStarted("d:q", _, "ask_parent", _, _, _, _, _, _, _, _, _, _, _) = event {
                let echo = try #require(PCodeHostEventDecoder.decodeRuntimeEvent(
                    kind: "WorkerStatus", fields: ["call_id": "d", "worker_id": "w1", "question": "A or B?"]))
                reducer.apply(echo, reveal: false)
                let pending = PCodeTranscriptItem.projectWorkerPrompts(in: doc.rawItems)
                #expect(pending.filter { $0.promptSource == "worker_question" }.count == 1)
            }
        }
        let expected = ["worker_question", "worker_message", "worker_question", "worker"]
        #expect(doc.items.filter { $0.kind == .prompt && $0.hasWorkerPrompt }.map(\.promptSource) == expected)
        for raw in [history.rawItems, peek, doc.rawItems] {
            #expect(raw.filter { $0.kind == .tool }.count == 4)
            let projected = PCodeTranscriptItem.projectWorkerPrompts(in: raw)
            #expect(projected.filter { $0.kind == .tool }.count == 1)
            let prompts = projected.filter { $0.kind == .prompt && !$0.isMainTurnPrompt }
            #expect(prompts.map(\.promptSource) == expected)
            let text = prompts.compactMap { item -> String? in
                guard case .prompt(_, let text, false) = item.payload else { return nil }
                return text
            }
            #expect(text == ["w1\nA or B?", "w1\nB", "w1\nSure?", "w1\n## Done\n\nWith B"])
            #expect(prompts.allSatisfy { $0.withPayload($0.payload).promptSource == $0.promptSource })
        }
    }

    @Test func workerPromptProjectionPreservesToolErrorsAndIgnoresNonMessages() throws {
        let message = try #require(PCodeWorkerPrompt.started(
            name: "manage_worker", arguments: #"{"worker_id":"w2","action":"message","text":"Check"}"#,
            parentWorkerID: nil))
        #expect(message.text == "w2\nCheck")
        let failed = PCodePeekToolCall(
            id: 1, name: "manage_worker", detail: "Failed", failed: true, elapsedSeconds: nil,
            command: "", workerPrompt: message)
        let raw = PCodeTranscriptItem(id: "call-a", payload: .tool(failed, isExpanded: false))
        #expect(PCodeTranscriptItem.projectWorkerPrompts(in: [raw]).first?.kind == .tool)
        #expect(PCodeWorkerPrompt.started(name: "manage_worker", arguments: #"{"action":"list"}"#, parentWorkerID: nil) == nil)
        #expect(PCodeWorkerPrompt.report(name: "delegate_task", result: "Still running.") == nil)
    }

    @Test @MainActor func conductorPromptSourcePropagatesAndRendersCompactMarkdown() {
        let rpcTurn = PCodeHostEventDecoder.decodeRPCCall(
            method: "turn_started",
            args: ["### Context\n- Check `src/pcode/task_prompt.py`\n- **Bold** item\n\n> Rule\n\nLine 1\nLine 2"],
            kwargs: ["echo": true, "source": "conductor"])
        #expect(rpcTurn == .turnStarted(
            prompt: "### Context\n- Check `src/pcode/task_prompt.py`\n- **Bold** item\n\n> Rule\n\nLine 1\nLine 2",
            isSide: false,
            runID: "",
            continuation: nil,
            source: "conductor"))

        let rpcSteer = PCodeHostEventDecoder.decodeRPCCall(
            method: "user",
            args: ["Follow up with `PCodeNarration`"],
            kwargs: ["source": "conductor"])
        #expect(rpcSteer == .user(text: "Follow up with `PCodeNarration`", source: "conductor"))

        // Conductor-origin prompts never consume a local composer stand-in.
        #expect(PCodeLiveTranscriptController.echoedPrompt(rpcTurn!) == nil)
        #expect(PCodeLiveTranscriptController.echoedPrompt(rpcSteer!) == nil)

        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 640, height: 480)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        let reducer = PCodeTranscriptEventReducer(documentView: doc)
        reducer.apply(rpcTurn!, reveal: false)
        reducer.apply(rpcSteer!, reveal: false)
        doc.reconcilePromptTurnIDs(["t-cond-1"])

        #expect(doc.items.count == 2)
        #expect(doc.items[0].promptSource == "conductor")
        #expect(doc.items[0].fromSide == false)
        #expect(doc.items[0].turnID == "t-cond-1")
        if case .prompt(let label, _, _) = doc.items[0].payload {
            #expect(label == "From Conductor")
        } else {
            Issue.record("Expected conductor prompt item")
        }
        #expect(doc.items[1].promptSource == "conductor")
        if case .prompt(let label, _, _) = doc.items[1].payload {
            #expect(label == "From Conductor")
        } else {
            Issue.record("Expected conductor steering prompt item")
        }

        // Peek parser + flatten preserve `promptSource == "conductor"`.
        let peekJSONL = """
        {"kind": "turn_started", "prompt": "### Goal\\nDo `work`.", "run_id": "c1", "source": "conductor"}
        {"kind": "steering", "run_id": "c1", "prompt": "Also **verify**.", "source": "conductor"}
        {"kind": "Message", "run_id": "c1", "markdown": "Done."}
        {"kind": "turn_completed", "run_id": "c1"}
        """
        let peekTurns = PCodeTranscriptLoader.parseTranscript(Data(peekJSONL.utf8))
        let flattened = PCodeTranscriptItem.flatten(turns: peekTurns)
        let peekPrompts = flattened.filter { $0.kind == .prompt }
        #expect(peekPrompts.count == 2)
        #expect(peekPrompts[0].promptSource == "conductor")
        #expect(peekPrompts[1].promptSource == "conductor")
        if case .prompt(let label, _, _) = peekPrompts[0].payload { #expect(label == "From Conductor") }
        if case .prompt(let label, _, _) = peekPrompts[1].payload { #expect(label == "From Conductor") }

        // Compact Markdown rendering for agent prompts: headings scaled down, bold + inline code + softbreaks preserved.
        let typography = PCodeTypographySnapshot(style: .sansAndMono, size: 14, weight: .regular, codeFamilyAvailable: false)
        let promptAttr = PCodeTranscriptMarkdown.attributedString(
            forPromptMarkdown: "# Title\n- Check `src/pcode/task_prompt.py`\n- **Bold** item\n\nLine 1\nLine 2",
            typography: typography,
            theme: theme)
        let proseH1Attr = PCodeTranscriptMarkdown.attributedString(
            forProse: "# Title",
            typography: typography,
            theme: theme)
        let promptH1Font = promptAttr.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        let proseH1Font = proseH1Attr.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        #expect((promptH1Font?.pointSize ?? 0) < (proseH1Font?.pointSize ?? 0))
        #expect(!promptAttr.string.contains("**Bold**"))
        #expect(promptAttr.string.contains("Bold item"))
        #expect(promptAttr.string.contains("Line 1\u{2028}Line 2"))

        let pathRange = (promptAttr.string as NSString).range(of: "src/pcode/task_prompt.py")
        #expect(pathRange.location != NSNotFound)
        #expect(promptAttr.attribute(.pcodeInlineCodeFill, at: pathRange.location, effectiveRange: nil) != nil)
        #expect(promptAttr.attribute(.link, at: pathRange.location, effectiveRange: nil) != nil)
    }

    @Test @MainActor func humanPromptHighlightsOnlyBalancedSingleLineBackticks() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let typography = PCodeTypographySnapshot(style: .sansAndMono, size: 14, weight: .regular, codeFamilyAvailable: false)
        let input = "Look at `src/pcode/ui.py` and ``a`b`` — keep **bold**, ```fence```, and `   ` literal.\nunclosed `tick on its own line\nopen `line1\nline2` close"
        let attr = PCodeTranscriptMarkdown.attributedString(
            forHumanPrompt: input,
            typography: typography,
            theme: theme,
            baseWeight: .regular)

        #expect(attr.string.contains("**bold**"))
        #expect(attr.string.contains("unclosed `tick on its own line"))
        #expect(attr.string.contains("```fence```"))
        #expect(attr.string.contains("`   `"))
        #expect(attr.string.contains("open `line1\nline2` close"))

        let pathRange = (attr.string as NSString).range(of: "src/pcode/ui.py")
        #expect(pathRange.location != NSNotFound)
        #expect(attr.attribute(.pcodeInlineCodeFill, at: pathRange.location, effectiveRange: nil) != nil)
        #expect(attr.attribute(.link, at: pathRange.location, effectiveRange: nil) != nil)

        let doubleRange = (attr.string as NSString).range(of: "a`b")
        #expect(doubleRange.location != NSNotFound)
        #expect(attr.attribute(.pcodeInlineCodeFill, at: doubleRange.location, effectiveRange: nil) != nil)

        let boldRange = (attr.string as NSString).range(of: "**bold**")
        #expect(boldRange.location != NSNotFound)
        #expect(attr.attribute(.pcodeInlineCodeFill, at: boldRange.location, effectiveRange: nil) == nil)

        // CRLF lines never bridge backticks across lines, nor kern onto `\r\n`.
        let crlfInput = "open `here\r\nclose` there\r\n`code` after crlf"
        let crlfAttr = PCodeTranscriptMarkdown.attributedString(
            forHumanPrompt: crlfInput,
            typography: typography,
            theme: theme,
            baseWeight: .regular)
        #expect(crlfAttr.string.contains("open `here\r\nclose` there"))
        let crlfCodeRange = (crlfAttr.string as NSString).range(of: "code")
        #expect(crlfCodeRange.location != NSNotFound)
        #expect(crlfAttr.attribute(.pcodeInlineCodeFill, at: crlfCodeRange.location, effectiveRange: nil) != nil)
        #expect(crlfAttr.attribute(.kern, at: crlfCodeRange.location - 1, effectiveRange: nil) == nil)

        // Surrogate-pair emoji kerning and CommonMark single-space trimming.
        let emojiAttr = PCodeTranscriptMarkdown.attributedString(
            forHumanPrompt: "🚀`code`🎉 and `🚀` and ` spaced ` and `` ` ``",
            typography: typography,
            theme: theme,
            baseWeight: .regular)
        #expect(emojiAttr.string == "🚀code🎉 and 🚀 and spaced and `")

        // Bold contrast stays stronger than prose even when `.band`/`.bar` bumps weight at `.semibold`.
        let semiboldTypo = PCodeTypographySnapshot(style: .sansAndMono, size: 14, weight: .semibold, codeFamilyAvailable: false)
        let bumpedWeight = PCodePromptStyle.band.bodyWeight(base: semiboldTypo.weight)
        let contrastAttr = PCodeTranscriptMarkdown.attributedString(
            forPromptMarkdown: "plain **bold**",
            typography: semiboldTypo,
            theme: theme,
            baseWeight: bumpedWeight)
        let plainFont = contrastAttr.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        let boldWordRange = (contrastAttr.string as NSString).range(of: "bold")
        let boldFont = contrastAttr.attribute(.font, at: boldWordRange.location, effectiveRange: nil) as? NSFont
        let plainWeight = NSFontManager.shared.weight(of: plainFont!)
        let boldWeight = NSFontManager.shared.weight(of: boldFont!)
        #expect(boldWeight > plainWeight)

        // `.rightPill` accounts for fenced code block negative tailIndent so short lines don't char-wrap.
        let codePromptAttr = PCodeTranscriptMarkdown.attributedString(
            forPromptMarkdown: "```\nabcdefghijklmnopqrstuvwx\n```",
            typography: typography,
            theme: theme)
        let pillRow = PCodePromptRowView()
        _ = pillRow.configure(
            attributedText: codePromptAttr,
            isSidePrompt: false,
            style: .rightPill,
            width: 720,
            theme: theme,
            selectedRange: nil)
        let wideRow = PCodePromptRowView()
        _ = wideRow.configure(
            attributedText: codePromptAttr,
            isSidePrompt: false,
            style: .band,
            width: 720,
            theme: theme,
            selectedRange: nil)
        #expect(abs(pillRow.textView.frame.height - wideRow.textView.frame.height) < 1.0)
    }

    @MainActor
    private func waitForMainCondition(
        maxAttempts: Int = 60,
        stepNanoseconds: UInt64 = 50_000_000,
        _ condition: () -> Bool
    ) async throws {
        for _ in 0..<maxAttempts {
            if condition() { return }
            try await Task.sleep(nanoseconds: stepNanoseconds)
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async { cont.resume() }
            }
        }
    }

    @Test @MainActor func fastToolHoldsRunningLookWithFrozenClockBeforeSettling() async throws {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 480)
        let window = NSWindow(
            contentRect: scrollView.frame,
            styleMask: [.titled],
            backing: .buffered,
            defer: false)
        window.contentView = scrollView
        scrollView.layoutSubtreeIfNeeded()
        defer { window.contentView = nil }

        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.minimumRunningLookSeconds = 0.35
        doc.minimumLiveCardSeconds = 0.35
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        reducer.apply(.turnStarted(prompt: "Check file", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.toolSummary(callID: "t0", parentCallID: "", name: "read_file", detail: "seed.swift", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: nil, isBackgroundJob: false), reveal: false)
        reducer.apply(.toolStarted(callID: "t1", parentCallID: "", name: "read_file", detail: "fast.swift", command: "", purpose: ""), reveal: true)
        reducer.apply(.toolSummary(callID: "t1", parentCallID: "", name: "read_file", detail: "fast.swift", command: "", failed: false, elapsedSeconds: 0.02, error: "", result: nil, isBackgroundJob: false), reveal: true)

        // Still within minimumRunningLookSeconds: drawn as running with clock frozen at its real duration.
        #expect(doc.items.map(\.kind) == [.prompt, .tool, .tool])
        if case .tool(let call, _) = doc.items[2].payload {
            #expect(call.isRunning == true)
            #expect(call.isClockFrozen == true)
            #expect(call.elapsedSeconds == 0.02)
        } else {
            Issue.record("Expected held running tool row for t1")
        }

        // Wait until t1 settles in place (still held before batch fold, or already folded if slow).
        var sawSettledBeforeFold = false
        try await waitForMainCondition {
            if doc.items.count == 3, case .tool(let call, _) = doc.items[2].payload, !call.isRunning {
                #expect(call.isClockFrozen == false)
                sawSettledBeforeFold = true
                return true
            }
            return doc.items.map(\.kind) == [.prompt, .toolGroup]
        }
        // After the quiet hold expires, t0 and t1 fold into one group.
        try await waitForMainCondition {
            doc.items.map(\.kind) == [.prompt, .toolGroup]
        }
        #expect(sawSettledBeforeFold || doc.items.map(\.kind) == [.prompt, .toolGroup])
        #expect(doc.items.map(\.kind) == [.prompt, .toolGroup])
    }

    @Test @MainActor func batchFoldFoldsMultipleSettledToolsInOneMotion() async throws {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let doc = PCodeTranscriptDocumentView(typography: PCodeTypography.shared.snapshot, theme: theme)
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.minimumRunningLookSeconds = 0
        doc.minimumLiveCardSeconds = 0.45
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        reducer.apply(.turnStarted(prompt: "Inspect files", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.toolStarted(callID: "t1", parentCallID: "", name: "read_file", detail: "a.swift", command: "", purpose: ""), reveal: true)
        reducer.apply(.toolStarted(callID: "t2", parentCallID: "", name: "read_file", detail: "b.swift", command: "", purpose: ""), reveal: true)
        reducer.apply(.toolStarted(callID: "t3", parentCallID: "", name: "read_file", detail: "c.swift", command: "", purpose: ""), reveal: true)

        reducer.apply(.toolSummary(callID: "t1", parentCallID: "", name: "read_file", detail: "a.swift", command: "", failed: false, elapsedSeconds: 0.02, error: "", result: nil, isBackgroundJob: false), reveal: true)
        reducer.apply(.toolSummary(callID: "t2", parentCallID: "", name: "read_file", detail: "b.swift", command: "", failed: false, elapsedSeconds: 0.03, error: "", result: nil, isBackgroundJob: false), reveal: true)
        reducer.apply(.toolSummary(callID: "t3", parentCallID: "", name: "read_file", detail: "c.swift", command: "", failed: false, elapsedSeconds: 0.04, error: "", result: nil, isBackgroundJob: false), reveal: true)

        // All three stay open together as a single batch until the shared fold timer fires.
        #expect(doc.items.map(\.kind) == [.prompt, .tool, .tool, .tool])

        // Once the batch timer fires, all three fold together in a single pulse.
        try await waitForMainCondition {
            doc.items.map(\.kind) == [.prompt, .toolGroup]
        }
        #expect(doc.items.map(\.kind) == [.prompt, .toolGroup])
        if case .toolGroup(let payload) = doc.items[1].payload {
            #expect(payload.totalCount == 3)
            #expect(payload.absorbPulse == 1)
        } else {
            Issue.record("Expected all three tools folded together into one group")
        }
    }

    @Test @MainActor func cardSettlingLateInABatchGetsItsOwnTimeOnScreen() async throws {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let doc = PCodeTranscriptDocumentView(typography: PCodeTypography.shared.snapshot, theme: theme)
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.minimumRunningLookSeconds = 0
        // Longer than `foldQuietSeconds`, so only the batch deadline can cut a card short.
        doc.minimumLiveCardSeconds = 2.5
        let reducer = PCodeTranscriptEventReducer(documentView: doc)
        func call(_ id: String) {
            reducer.apply(.toolStarted(callID: id, parentCallID: "", name: "read_file", detail: "\(id).swift", command: "", purpose: ""), reveal: true)
            reducer.apply(.toolSummary(callID: id, parentCallID: "", name: "read_file", detail: "\(id).swift", command: "", failed: false, elapsedSeconds: 0.01, error: "", result: nil, isBackgroundJob: false), reveal: true)
        }

        reducer.apply(.turnStarted(prompt: "Read", isSide: false, runID: "r1"), reveal: false)
        // Already settled, so the first card has something to group with: a lone call keeps its row.
        reducer.apply(.toolSummary(callID: "t0", parentCallID: "", name: "read_file", detail: "seed.swift", command: "", failed: false, elapsedSeconds: 0.1, error: "", result: nil, isBackgroundJob: false), reveal: false)
        call("t1")
        try await Task.sleep(nanoseconds: 1_500_000_000)
        call("t2")
        let lateSettledAt = CACurrentMediaTime()

        // The deadline folds the first card but leaves the one that only just settled.
        try await waitForMainCondition { doc.items.contains { $0.kind == .toolGroup } }
        #expect(doc.items.map(\.id).contains("call-t2"))
        #expect(!doc.items.map(\.id).contains("call-t1"))

        // It folds by itself once it has had its time.
        try await waitForMainCondition { !doc.items.map(\.id).contains("call-t2") }
        #expect(CACurrentMediaTime() - lateSettledAt >= PCodeTranscriptDocumentView.foldQuietSeconds - 0.1)
        #expect(doc.items.map(\.kind) == [.prompt, .toolGroup])
    }

    @Test @MainActor func proseArrivingSettlesAndFoldsTheBatchFirstSoTheAnswerNeverJumps() async throws {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 480)
        let window = NSWindow(
            contentRect: scrollView.frame,
            styleMask: [.titled],
            backing: .buffered,
            defer: false)
        window.contentView = scrollView
        scrollView.layoutSubtreeIfNeeded()
        defer { window.contentView = nil }

        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.minimumRunningLookSeconds = 0.35
        doc.minimumLiveCardSeconds = 1.5
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        reducer.apply(.turnStarted(prompt: "Read two", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.toolStarted(callID: "t1", parentCallID: "", name: "read_file", detail: "a.swift", command: "", purpose: ""), reveal: true)
        reducer.apply(.toolStarted(callID: "t2", parentCallID: "", name: "read_file", detail: "b.swift", command: "", purpose: ""), reveal: true)
        reducer.apply(.toolSummary(callID: "t1", parentCallID: "", name: "read_file", detail: "a.swift", command: "", failed: false, elapsedSeconds: 0.01, error: "", result: nil, isBackgroundJob: false), reveal: true)
        reducer.apply(.toolSummary(callID: "t2", parentCallID: "", name: "read_file", detail: "b.swift", command: "", failed: false, elapsedSeconds: 0.01, error: "", result: nil, isBackgroundJob: false), reveal: true)

        // Prose arrives immediately while both fast tools are still in their running look.
        doc.beginStreamingMessage(id: "m1")
        doc.appendStreamingDelta("Here is what I found.\n\n")

        // Prose cuts the running look short: both rows settle and fold in ONE pulse before the
        // answer is drawn, so nothing above it changes height once it is on screen.
        #expect(doc.items.map(\.kind) == [.prompt, .toolGroup, .prose])
        doc.layoutSubtreeIfNeeded()
        let answerY = doc.layoutEngine.entries[2].yOffset - scrollView.contentView.bounds.origin.y
        try await Task.sleep(nanoseconds: 600_000_000)
        doc.layoutSubtreeIfNeeded()
        #expect(doc.items.map(\.kind) == [.prompt, .toolGroup, .prose])
        #expect(doc.layoutEngine.entries[2].yOffset - scrollView.contentView.bounds.origin.y >= answerY - 0.5)
        if case .toolGroup(let payload) = doc.items[1].payload {
            #expect(payload.totalCount == 2)
            #expect(payload.absorbPulse == 1)
        } else {
            Issue.record("Expected both tools folded in a single batch above prose")
        }
    }

    @Test @MainActor func editPreviewMorphsIntoCallRowWithoutVanishingAndHandlesFailure() async throws {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 480)
        let window = NSWindow(
            contentRect: scrollView.frame,
            styleMask: [.titled],
            backing: .buffered,
            defer: false)
        window.contentView = scrollView
        scrollView.layoutSubtreeIfNeeded()
        defer { window.contentView = nil }

        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.minimumRunningLookSeconds = 0.25
        doc.minimumLiveCardSeconds = 0
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        reducer.apply(.turnStarted(prompt: "Edit file", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.editPreview(callID: "edit-preview:0", path: "a.swift", text: "+hello", kind: "edit"), reveal: true)
        #expect(doc.items.map(\.id) == [doc.items[0].id, "call-edit-preview:0"])

        // Clear with successor keeps the row on screen (no vanishing gap).
        reducer.apply(.editPreview(callID: "edit-preview:0", path: "", text: "", kind: "edit", successor: "e1"), reveal: true)
        #expect(doc.items.count == 2)
        #expect(doc.items[1].id == "call-edit-preview:0")

        // ToolStarted adopts the preview row in place under call-e1.
        reducer.apply(.toolStarted(callID: "e1", parentCallID: "", name: "edit_file", detail: "a.swift", command: "", purpose: ""), reveal: true)
        #expect(doc.items.count == 2)
        #expect(doc.items[1].id == "call-e1")
        if case .diff(let payload, _) = doc.items[1].payload {
            #expect(payload.isPreview == true)
            #expect(payload.callID == "e1")
            #expect(payload.path == "a.swift")
        } else {
            Issue.record("Expected adopted preview diff row")
        }

        // Fast EditCompleted + ToolSummary keep the preview look until minimumRunningLookSeconds elapses.
        reducer.apply(.editCompleted(callID: "e1", parentCallID: "", path: "a.swift", operation: "edit", patch: "@@ -1 +1 @@\n-old\n+hello\n", added: 1, removed: 1, truncated: false), reveal: true)
        reducer.apply(.toolSummary(callID: "e1", parentCallID: "", name: "edit_file", detail: "a.swift", command: "", failed: false, elapsedSeconds: 0.03, error: "", result: nil, isBackgroundJob: false), reveal: true)
        if case .diff(let payload, _) = doc.items[1].payload {
            #expect(payload.isPreview == true)
        } else {
            Issue.record("Expected preview look held for minimumRunningLookSeconds")
        }

        try await waitForMainCondition {
            if case .diff(let payload, _) = doc.items[1].payload { return !payload.isPreview }
            return false
        }
        if case .diff(let payload, _) = doc.items[1].payload {
            #expect(payload.isPreview == false)
            #expect(payload.added == 1)
            #expect(payload.elapsedSeconds == 0.03)
        } else {
            Issue.record("Expected settled diff row after minimumRunningLookSeconds")
        }

        // Failed edit (no EditCompleted): adopted preview becomes a plain failed tool row.
        doc.minimumRunningLookSeconds = 0
        reducer.apply(.editPreview(callID: "edit-preview:1", path: "b.swift", text: "+bad", kind: "edit"), reveal: true)
        reducer.apply(.editPreview(callID: "edit-preview:1", path: "", text: "", kind: "edit", successor: "e2"), reveal: true)
        reducer.apply(.toolStarted(callID: "e2", parentCallID: "", name: "edit_file", detail: "b.swift", command: "", purpose: ""), reveal: true)
        reducer.apply(.toolSummary(callID: "e2", parentCallID: "", name: "edit_file", detail: "b.swift", command: "", failed: true, elapsedSeconds: 0.05, error: "target not found", result: nil, isBackgroundJob: false), reveal: true)
        if let rawIdx = doc.indexOfRawItem(id: "call-e2") {
            let raw = doc.rawItems[rawIdx]
            #expect(raw.kind == .tool)
            if case .tool(let call, _) = raw.payload {
                #expect(call.failed == true)
                #expect(call.isRunning == false)
            }
        } else {
            Issue.record("Expected failed edit row call-e2")
        }
    }

    @Test @MainActor func nestedDelegateTickerDwellsAndSkipsIntermediateCalls() async throws {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 480)
        let window = NSWindow(
            contentRect: scrollView.frame,
            styleMask: [.titled],
            backing: .buffered,
            defer: false)
        window.contentView = scrollView
        scrollView.layoutSubtreeIfNeeded()
        defer { window.contentView = nil }

        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.minimumTickerSeconds = 0.25
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        reducer.apply(.turnStarted(prompt: "Delegate work", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.toolStarted(callID: "d1", parentCallID: "", name: "delegate_task", detail: "investigate", command: "", purpose: "investigate"), reveal: true)
        reducer.apply(.toolStarted(callID: "n1", parentCallID: "d1", name: "read_file", detail: "first.swift", command: "", purpose: ""), reveal: true)

        func delegateRow() -> PCodePeekToolCall? {
            for item in doc.items where item.id == "call-d1" {
                if case .tool(let call, _) = item.payload { return call }
            }
            return nil
        }

        let firstTicker = delegateRow()?.nestedSummary?.activeTicker
        #expect(firstTicker?.contains("first.swift") == true)

        // Rapidly start n2 and n3 inside the dwell window: ticker stays on first.swift while count updates.
        reducer.apply(.toolSummary(callID: "n1", parentCallID: "d1", name: "read_file", detail: "first.swift", command: "", failed: false, elapsedSeconds: 0.01, error: "", result: nil, isBackgroundJob: false), reveal: true)
        reducer.apply(.toolStarted(callID: "n2", parentCallID: "d1", name: "read_file", detail: "middle.swift", command: "", purpose: ""), reveal: true)
        reducer.apply(.toolSummary(callID: "n2", parentCallID: "d1", name: "read_file", detail: "middle.swift", command: "", failed: false, elapsedSeconds: 0.01, error: "", result: nil, isBackgroundJob: false), reveal: true)
        reducer.apply(.toolStarted(callID: "n3", parentCallID: "d1", name: "read_file", detail: "latest.swift", command: "", purpose: ""), reveal: true)

        let heldCall = delegateRow()
        #expect(heldCall?.nestedSummary?.totalCount == 3)
        #expect(heldCall?.nestedSummary?.activeTicker == firstTicker)

        // Once the dwell expires, the ticker jumps straight to latest.swift (skipping middle.swift).
        try await waitForMainCondition {
            delegateRow()?.nestedSummary?.activeTicker?.contains("latest.swift") == true
        }
        #expect(delegateRow()?.nestedSummary?.activeTicker?.contains("latest.swift") == true)
    }

    @Test func liveShellOutputLineWaitsForDelayAndSuppressesFrozenClock() {
        let now = Date()
        let fresh = PCodePeekToolCall(
            id: 1, name: "shell", detail: "git status", failed: false, elapsedSeconds: nil,
            command: "git status", output: "On branch master\n", isRunning: true,
            startedAt: now.addingTimeInterval(-0.3))
        #expect(fresh.showsLiveOutput(now: now) == false)
        #expect(PCodeToolCardView.latestOutputLine(for: fresh, now: now) == nil)

        let longRunning = PCodePeekToolCall(
            id: 2, name: "shell", detail: "pytest", failed: false, elapsedSeconds: nil,
            command: "pytest", output: "running tests...\n", isRunning: true,
            startedAt: now.addingTimeInterval(-(PCodePeekToolCall.liveOutputDelaySeconds + 0.2)))
        #expect(longRunning.showsLiveOutput(now: now) == true)
        #expect(PCodeToolCardView.latestOutputLine(for: longRunning, now: now) == "running tests...")

        let frozen = longRunning.withFrozenClock(elapsedSeconds: 0.4)
        #expect(frozen.isClockFrozen == true)
        #expect(frozen.showsLiveOutput(now: now) == false)
        #expect(PCodeToolCardView.latestOutputLine(for: frozen, now: now) == nil)
    }

    @Test @MainActor func turnEndedFlushesDeferredSettlesSoNothingStaysSpinning() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 480)
        let window = NSWindow(
            contentRect: scrollView.frame,
            styleMask: [.titled],
            backing: .buffered,
            defer: false)
        window.contentView = scrollView
        scrollView.layoutSubtreeIfNeeded()
        defer { window.contentView = nil }

        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.minimumRunningLookSeconds = 5.0
        doc.minimumLiveCardSeconds = 5.0
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        reducer.apply(.turnStarted(prompt: "Quick check", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.toolStarted(callID: "t1", parentCallID: "", name: "read_file", detail: "a.swift", command: "", purpose: ""), reveal: true)
        reducer.apply(.toolSummary(callID: "t1", parentCallID: "", name: "read_file", detail: "a.swift", command: "", failed: false, elapsedSeconds: 0.01, error: "", result: nil, isBackgroundJob: false), reveal: true)
        // Still spinning while turn is active.
        if case .tool(let call, _) = doc.items[1].payload {
            #expect(call.isRunning == true)
        } else {
            Issue.record("Expected t1 held in running look")
        }

        // Turn cancelled / ended: everything settles immediately.
        reducer.apply(.turnEnded(status: .cancelled, error: nil), reveal: true)
        if case .tool(let call, _) = doc.items[1].payload {
            #expect(call.isRunning == false)
        } else {
            Issue.record("Expected t1 settled when turn ended")
        }
    }

    @Test @MainActor func adoptedEditPreviewCancelledBecomesFailedToolAndDeferredFailureHoldsRunningLook() async throws {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 480)
        let window = NSWindow(
            contentRect: scrollView.frame,
            styleMask: [.titled],
            backing: .buffered,
            defer: false)
        window.contentView = scrollView
        scrollView.layoutSubtreeIfNeeded()
        defer { window.contentView = nil }

        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.minimumRunningLookSeconds = 0.25
        doc.minimumLiveCardSeconds = 0
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        // 1) Adopted edit preview fails via ToolSummary while minimumRunningLookSeconds > 0:
        // holds preview look, then morphs from .diff to plain failed .tool.
        reducer.apply(.turnStarted(prompt: "Try edit", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.editPreview(callID: "edit-preview:0", path: "a.swift", text: "+bad", kind: "edit"), reveal: true)
        reducer.apply(.editPreview(callID: "edit-preview:0", path: "", text: "", kind: "edit", successor: "e1"), reveal: true)
        reducer.apply(.toolStarted(callID: "e1", parentCallID: "", name: "edit_file", detail: "a.swift", command: "", purpose: ""), reveal: true)
        reducer.apply(.toolSummary(callID: "e1", parentCallID: "", name: "edit_file", detail: "a.swift", command: "", failed: true, elapsedSeconds: 0.02, error: "no match", result: nil, isBackgroundJob: false), reveal: true)

        if case .diff(let payload, _) = doc.items[1].payload {
            #expect(payload.isPreview == true)
        } else {
            Issue.record("Expected adopted preview held during minimumRunningLookSeconds")
        }

        try await waitForMainCondition {
            doc.items.count > 1 && doc.items[1].kind == .tool
        }
        if case .tool(let call, _) = doc.items[1].payload {
            #expect(call.failed == true)
            #expect(call.isRunning == false)
        } else {
            Issue.record("Expected deferred failure to morph preview into failed .tool row")
        }

        // 2) Adopted edit preview interrupted by turnEnded(.cancelled) never freezes as a settled .diff.
        reducer.apply(.editPreview(callID: "edit-preview:1", path: "b.swift", text: "+unapplied", kind: "edit"), reveal: true)
        reducer.apply(.editPreview(callID: "edit-preview:1", path: "", text: "", kind: "edit", successor: "e2"), reveal: true)
        reducer.apply(.toolStarted(callID: "e2", parentCallID: "", name: "edit_file", detail: "b.swift", command: "", purpose: ""), reveal: true)
        reducer.apply(.turnEnded(status: .cancelled, error: nil), reveal: true)

        if let rawIdx = doc.indexOfRawItem(id: "call-e2") {
            let raw = doc.rawItems[rawIdx]
            #expect(raw.kind == .tool)
            if case .tool(let call, _) = raw.payload {
                #expect(call.failed == true)
                #expect(call.isRunning == false)
                #expect(call.detail == "b.swift")
            }
        } else {
            Issue.record("Expected cancelled adopted preview to settle as a plain failed tool row")
        }
    }

    @Test @MainActor func turnStartedAndNonLiveSettleFlushDeferredSettles() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 480)
        let window = NSWindow(
            contentRect: scrollView.frame,
            styleMask: [.titled],
            backing: .buffered,
            defer: false)
        window.contentView = scrollView
        scrollView.layoutSubtreeIfNeeded()
        defer { window.contentView = nil }

        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.minimumRunningLookSeconds = 5.0
        doc.minimumLiveCardSeconds = 5.0
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        // 1) A non-live settle (`reveal: false`) bypasses an existing deferred settle immediately.
        reducer.apply(.turnStarted(prompt: "Turn 1", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.toolStarted(callID: "t1", parentCallID: "", name: "read_file", detail: "a.swift", command: "", purpose: ""), reveal: true)
        reducer.apply(.toolSummary(callID: "t1", parentCallID: "", name: "read_file", detail: "a.swift", command: "", failed: false, elapsedSeconds: 0.01, error: "", result: nil, isBackgroundJob: false), reveal: true)
        if case .tool(let call, _) = doc.items[1].payload { #expect(call.isRunning == true) }
        reducer.apply(.toolSummary(callID: "t1", parentCallID: "", name: "read_file", detail: "a.swift", command: "", failed: false, elapsedSeconds: 0.01, error: "", result: nil, isBackgroundJob: false), reveal: false)
        if case .tool(let call, _) = doc.items[1].payload {
            #expect(call.isRunning == false)
        } else {
            Issue.record("Expected non-live settle to settle deferred t1 immediately")
        }

        // 2) Starting a new turn without a prior turnEnded flushes deferred settles above the new prompt.
        reducer.apply(.toolStarted(callID: "t2", parentCallID: "", name: "read_file", detail: "b.swift", command: "", purpose: ""), reveal: true)
        reducer.apply(.toolSummary(callID: "t2", parentCallID: "", name: "read_file", detail: "b.swift", command: "", failed: false, elapsedSeconds: 0.01, error: "", result: nil, isBackgroundJob: false), reveal: true)
        reducer.apply(.turnStarted(prompt: "Turn 2", isSide: false, runID: "r2"), reveal: true)
        if let rawIdx = doc.indexOfRawItem(id: "call-t2"), case .tool(let call, _) = doc.rawItems[rawIdx].payload {
            #expect(call.isRunning == false)
        } else {
            Issue.record("Expected turnStarted to flush deferred settle for t2")
        }
    }

    @Test @MainActor func nestedWorkflowWindowDwellsAndSkipsIntermediateCalls() async throws {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 480)
        let window = NSWindow(
            contentRect: scrollView.frame,
            styleMask: [.titled],
            backing: .buffered,
            defer: false)
        window.contentView = scrollView
        scrollView.layoutSubtreeIfNeeded()
        defer { window.contentView = nil }

        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.minimumTickerSeconds = 0.25
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        reducer.apply(.turnStarted(prompt: "Run workflow", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.toolStarted(callID: "wf1", parentCallID: "", name: "run_workflow", detail: "audit", command: "", purpose: "audit"), reveal: true)
        reducer.apply(.toolStarted(callID: "c1", parentCallID: "wf1", name: "read_file", detail: "one.swift", command: "", purpose: ""), reveal: true)

        func nestedWindowEntryID() -> String? {
            for item in doc.items {
                if case .toolGroup(let group) = item.payload, group.windowRows == 1 {
                    return group.windowEntries.first?.id
                }
            }
            return nil
        }

        #expect(nestedWindowEntryID() == "call-c1")

        // Rapidly advance to c2 and c3 inside the dwell window: window stays pinned on c1.
        reducer.apply(.toolSummary(callID: "c1", parentCallID: "wf1", name: "read_file", detail: "one.swift", command: "", failed: false, elapsedSeconds: 0.01, error: "", result: nil, isBackgroundJob: false), reveal: true)
        reducer.apply(.toolStarted(callID: "c2", parentCallID: "wf1", name: "read_file", detail: "two.swift", command: "", purpose: ""), reveal: true)
        reducer.apply(.toolSummary(callID: "c2", parentCallID: "wf1", name: "read_file", detail: "two.swift", command: "", failed: false, elapsedSeconds: 0.01, error: "", result: nil, isBackgroundJob: false), reveal: true)
        reducer.apply(.toolStarted(callID: "c3", parentCallID: "wf1", name: "read_file", detail: "three.swift", command: "", purpose: ""), reveal: true)
        #expect(nestedWindowEntryID() == "call-c1")

        // Once dwell expires, window jumps straight to call-c3 (skipping call-c2).
        try await waitForMainCondition {
            nestedWindowEntryID() == "call-c3"
        }
        #expect(nestedWindowEntryID() == "call-c3")
    }
}

// MARK: - Nested fenced code splitting helpers

private let nestedSplitTypography = PCodeTypographySnapshot(
    style: .sansAndMono, size: 14, weight: .medium, codeFamilyAvailable: false)
private let nestedSplitTheme = PCodeTranscriptTheme.make(background: .black, foreground: .white)

/// `prose(listDepth,quoteDepth):markdown` / `code(listDepth,quoteDepth) lang:code` per block.
private func nestedSplitSummary(_ blocks: [PCodeMarkdownBlock]) -> [String] {
    blocks.map { block in
        switch block {
        case .prose(let markdown, _, let indent, _):
            return "prose(\(indent.listDepth),\(indent.quoteDepth)):\(markdown)"
        case .codeBlock(let language, let code, _, _, _, let indent):
            return "code(\(indent.listDepth),\(indent.quoteDepth)) \(language ?? "-"):\(code)"
        case .table:
            return "table"
        }
    }
}

struct PCodeToolCardLineCountTests {
    /// The previous `countLines`, kept as the reference the byte scan must match.
    private static func referenceCountLines(_ raw: String) -> Int {
        var s = raw[...]
        if s.last?.isNewline == true { s = s.dropLast() }
        guard !s.isEmpty else { return 0 }
        return s.split(separator: "\n", omittingEmptySubsequences: false).count
    }

    @Test @MainActor func countLinesMatchesCharacterSplit() {
        let samples = [
            "", "\n", "a", "a\n", "a\n\n", "\n\na", "a\nb\nc", "a\r\nb\r\nc\r\n", "a\rb\nc",
            "a\u{2028}b\nc", "é\nñ\n👍🏽\nx", "\r\n", "\r\n\n", "a\n\r\nb", "\u{85}a\nb\u{85}",
            "x\n\u{301}y",
        ]
        for sample in samples {
            #expect(PCodeToolCardView.countLines(sample) == Self.referenceCountLines(sample), "\(sample.debugDescription)")
        }
    }

    @Test @MainActor func expandableLineCountMemoUpdatesWhenOutputChanges() {
        func call(_ output: String) -> PCodePeekToolCall {
            PCodePeekToolCall(
                id: 987_654, name: "shell", detail: "stream", failed: false, elapsedSeconds: 1,
                command: "make", output: output, isRunning: true)
        }
        let first = call("a\nb")
        #expect(PCodeToolCardView.expandableLineCount(for: first) == 2)
        #expect(PCodeToolCardView.expandableLineCount(for: first) == 2)
        #expect(PCodeToolCardView.expandableLineCount(for: call("a\nb\nc")) == 3)
        // Same length, different content still recounts.
        #expect(PCodeToolCardView.expandableLineCount(for: call("a\nbcd")) == 2)
        #expect(PCodeToolCardView.expandableLineCount(for: call("ab\nc\nd")) == 3)
        #expect(PCodeToolCardView.expandableLineCount(for: call("line\n[j8 · exit 0 · 2.0s]")) == 1)
    }
}

extension PCodeTranscriptTests {
    /// Notes draw `code` spans as inline code and long bare URLs as a short link that still
    /// opens the whole URL.
    @Test func noteRendersInlineCodeAndShortLinks() throws {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let url = "https://accounts.example.com/o/oauth2/auth?response_type=code&client_id=abc123&scope=openid"
        let attr = PCodeNoteRowView.attributedText(
            for: "Run `/login example`. If the browser didn't open, sign in at \(url).",
            tone: .info,
            typography: PCodeTypography.shared.snapshot,
            theme: theme)
        #expect(attr.string == "Run /login example. If the browser didn't open, sign in at accounts.example.com/o/oauth2/auth\u{2026}.")
        let codeAt = (attr.string as NSString).range(of: "/login example").location
        #expect(attr.attribute(.pcodeInlineCodeFill, at: codeAt, effectiveRange: nil) != nil)
        let linkAt = (attr.string as NSString).range(of: "accounts.example.com").location
        #expect((attr.attribute(.link, at: linkAt, effectiveRange: nil) as? URL)?.absoluteString == url)
        // A short URL reads as written; a lone backtick stays literal.
        let plain = PCodeNoteRowView.attributedText(
            for: "See https://example.com/docs and a stray ` mark.",
            tone: .info,
            typography: PCodeTypography.shared.snapshot,
            theme: theme)
        #expect(plain.string == "See https://example.com/docs and a stray ` mark.")
    }

    @Test @MainActor func errorNoteShowsTheWholeURLItTellsYouToVisit() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let url = "https://console.example.com/apis/api/platform.example.com/overview?project=sandbox-project"
        let text = "HTTP 403: The API is disabled. Enable it by visiting \(url) then retry."
        for tone in [PCodeNoteTone.error, .warning, .resolvedError] {
            let attr = PCodeNoteRowView.attributedText(
                for: text, tone: tone, typography: PCodeTypography.shared.snapshot, theme: theme)
            #expect(attr.string == text)
            let linkAt = (attr.string as NSString).range(of: url).location
            #expect((attr.attribute(.link, at: linkAt, effectiveRange: nil) as? URL)?.absoluteString == url)
        }
        // The row wraps the URL rather than eliding it: every character is laid out.
        let view = PCodeNoteRowView(frame: .zero)
        let attr = PCodeNoteRowView.attributedText(
            for: text, tone: .error, typography: PCodeTypography.shared.snapshot, theme: theme)
        let narrow = view.configure(attributedText: attr, width: 260, selectedRange: nil, tone: .error)
        let wide = view.configure(attributedText: attr, width: 2000, selectedRange: nil, tone: .error)
        #expect(narrow > wide)
        #expect(view.selectableTextLength == (text as NSString).length)
    }

    @Test @MainActor func inlineCodeInATableCellGetsTheSamePillAsInParagraphs() throws {
        let snap = PCodeTypography.shared.snapshot
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let attr = PCodeTranscriptMarkdown.attributedString(
            forInlineCell: "use `current` or `previous`", typography: snap, theme: theme)
        let cell = PCodeTableGridView.CellText(attr, width: 600, plainStart: 0, plainLength: attr.length)
        let pills = cell.inlineCodePills()
        #expect(pills.count == 2)
        let codeRange = (attr.string as NSString).range(of: "current")
        let glyphs = cell.layoutManager.glyphRange(forCharacterRange: codeRange, actualCharacterRange: nil)
        let box = cell.layoutManager.boundingRect(forGlyphRange: glyphs, in: cell.container)
        let pill = try #require(pills.first)
        // Wraps the code's glyphs with the paragraph pill's outset, inside its own line.
        #expect(pill.rect.minX < box.minX)
        #expect(pill.rect.maxX > box.midX)
        #expect(pill.rect.minY <= box.midY && pill.rect.maxY >= box.midY)
        #expect(pill.rect.height <= box.height + 0.5)
        #expect(pill.fill == theme.inlineCodeFill)
        // Code that ends the cell: its trailing kern (spacing for a next word that isn't
        // there) is left out, and the pill still covers every glyph of the code.
        let ending = PCodeTranscriptMarkdown.attributedString(forInlineCell: "see `previous`", typography: snap, theme: theme)
        let endCell = PCodeTableGridView.CellText(ending, width: 600, plainStart: 0, plainLength: ending.length)
        let endPill = try #require(endCell.inlineCodePills().first)
        let endRange = (ending.string as NSString).range(of: "previous")
        let kern = (ending.attribute(.kern, at: NSMaxRange(endRange) - 1, effectiveRange: nil) as? CGFloat) ?? 0
        let endBox = endCell.layoutManager.boundingRect(
            forGlyphRange: endCell.layoutManager.glyphRange(forCharacterRange: endRange, actualCharacterRange: nil),
            in: endCell.container)
        let outset = PCodeTextLayoutFragment.inlineCodePillOutset
        #expect(endCell.inlineCodePills().count == 1)
        #expect(endPill.rect.minX < endBox.minX)
        #expect(abs(endPill.rect.maxX - (endBox.maxX - kern + outset)) < 0.5)
        #expect(endPill.rect.maxX > endBox.maxX - kern)
        // A cell without code draws no pill.
        let plain = PCodeTranscriptMarkdown.attributedString(forInlineCell: "plain words", typography: snap, theme: theme)
        #expect(PCodeTableGridView.CellText(plain, width: 600, plainStart: 0, plainLength: plain.length)
            .inlineCodePills().isEmpty)
    }

    @Test @MainActor func jumpToBottomFadesTheTextUnderItAndStepsAsideForAToast() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 400)
        scrollView.bottomContentInset = 80
        scrollView.layoutSubtreeIfNeeded()
        let notify = scrollView.transcriptDocumentView.onJumpToBottomVisibilityChanged
        #expect(!scrollView.jumpToBottomScrim.isActive)

        notify?(true)
        #expect(scrollView.isJumpToBottomVisible)
        // A scrim behind the pill fades the lines under it, so the pill never sits on legible text.
        #expect(scrollView.jumpToBottomScrim.isActive)
        let pill = scrollView.jumpToBottomButton.frame
        let scrim = scrollView.jumpToBottomScrim.frame
        #expect(scrim.width == scrollView.bounds.width)
        #expect(scrim.minY <= pill.minY && scrim.maxY >= pill.maxY)
        #expect(scrim.height > pill.height + PCodeTranscriptScrollView.jumpToBottomGap)

        // The composer's toast shows in the pill's spot: the pill hides until it goes.
        let toast = PassthroughSubject<String?, Never>()
        scrollView.followComposerToast(toast.eraseToAnyPublisher())
        toast.send("Thinking: off.")
        #expect(!scrollView.isJumpToBottomVisible)
        #expect(!scrollView.jumpToBottomScrim.isActive)
        toast.send(nil)
        #expect(scrollView.isJumpToBottomVisible)
        #expect(scrollView.jumpToBottomScrim.isActive)

        // A toast ending never brings back a pill the transcript no longer wants.
        notify?(false)
        toast.send("Copied.")
        toast.send(nil)
        #expect(!scrollView.isJumpToBottomVisible)
        #expect(!scrollView.jumpToBottomScrim.isActive)
    }

    /// Notes right after a failed turn (a sign-in, its outcome) join its block: the turn's
    /// closing gap moves below the newest note instead of opening between them. An error a
    /// fresh prompt (not a retry) followed stays an error.
    @Test @MainActor func notesAfterAFailedTurnJoinItsBlock() throws {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let doc = PCodeTranscriptDocumentView(typography: PCodeTypography.shared.snapshot, theme: theme)
        let reducer = PCodeTranscriptEventReducer(documentView: doc)
        reducer.apply(.turnStarted(prompt: "Fix the bug", isSide: false, runID: "r1"), reveal: false)
        Self.failLive(reducer, "Example credentials expired.")
        let notes = { doc.items.filter { $0.kind == .note } }
        #expect(notes().map(\.spacingAfter) == [PCodeTranscriptDocumentView.turnEndSpacing])
        reducer.apply(.note("Signing in to Example in the browser."), reveal: false)
        reducer.apply(.note("Signed in to Example."), reveal: false)
        #expect(notes().map(\.spacingAfter) == [6, 4, PCodeTranscriptDocumentView.turnEndSpacing])

        reducer.apply(.turnStarted(prompt: "Something else", isSide: false, runID: "r2"), reveal: false)
        reducer.apply(.message(markdown: "Done."), reveal: false)
        reducer.apply(.turnEnded(status: .complete, error: nil), reveal: false)
        guard case .note(_, let tone) = try #require(notes().first).payload else {
            Issue.record("error row is no longer a note")
            return
        }
        #expect(tone == .error)
        // A note after a finished turn is left as it was.
        reducer.apply(.note("Context switched."), reveal: false)
        #expect(notes().last?.spacingAfter == 4)
    }

    /// What a host sends when a turn fails: the error, its `turn_outcome` push, then an
    /// `after_turn` with no outcome (which decodes as complete).
    @MainActor static func failLive(_ reducer: PCodeTranscriptEventReducer, _ error: String) {
        reducer.apply(.error(error), reveal: false)
        reducer.apply(.sessionState(PCodeHostSessionDelta(turnOutcome: "failed")), reveal: false)
        reducer.apply(.turnEnded(status: .complete, error: nil), reveal: false)
    }

    private static func noteTone(_ id: String, _ doc: PCodeTranscriptDocumentView) -> PCodeNoteTone? {
        guard case .note(_, let tone) = doc.item(withID: id)?.payload else { return nil }
        return tone
    }

    /// A retry that fails again leaves the first failure red; one that succeeds calms it. A
    /// side thread ending in between settles nothing.
    @Test @MainActor func onlyASuccessfulRetryCalmsTheFailure() throws {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let doc = PCodeTranscriptDocumentView(typography: PCodeTypography.shared.snapshot, theme: theme)
        let reducer = PCodeTranscriptEventReducer(documentView: doc)
        reducer.apply(.turnStarted(prompt: "Fix the bug", isSide: false, runID: "r1"), reveal: false)
        Self.failLive(reducer, "Example credentials expired.")
        let firstError = try #require(doc.items.last(where: { $0.kind == .note })?.id)
        // The live failure ends as one: no status badge, as in a replay.
        #expect(!doc.items.contains { $0.kind == .status })

        reducer.apply(.turnStarted(prompt: "Fix the bug", isSide: false, runID: "r2", continuation: .retry), reveal: false)
        Self.failLive(reducer, "Example credentials expired.")
        #expect(Self.noteTone(firstError, doc) == .error)

        reducer.apply(.turnStarted(prompt: "Fix the bug", isSide: false, runID: "r3", continuation: .retry), reveal: false)
        reducer.apply(.turnStarted(prompt: "Quick side?", isSide: true, runID: "s1"), reveal: false)
        reducer.apply(.turnEnded(status: .complete, error: nil), reveal: false)
        reducer.apply(.message(markdown: "Fixed it."), reveal: false)
        reducer.apply(.turnEnded(status: .complete, error: nil), reveal: false)
        let errors = doc.items.filter { $0.kind == .note }.map(\.id)
        // The second failure is the one the successful retry got past; the first was already
        // superseded by it and stays as it was.
        #expect(Self.noteTone(errors.last!, doc) == .resolvedError)
        #expect(Self.noteTone(firstError, doc) == .error)
    }

    /// A regenerated answer doesn't retry a failure, so it calms nothing.
    @Test @MainActor func regenerateDoesNotCalmAFailure() throws {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let doc = PCodeTranscriptDocumentView(typography: PCodeTypography.shared.snapshot, theme: theme)
        let reducer = PCodeTranscriptEventReducer(documentView: doc)
        reducer.apply(.turnStarted(prompt: "Fix the bug", isSide: false, runID: "r1"), reveal: false)
        Self.failLive(reducer, "Something broke.")
        let errorID = try #require(doc.items.last(where: { $0.kind == .note })?.id)
        reducer.apply(.turnStarted(prompt: "", isSide: false, runID: "r2", continuation: .regenerate), reveal: false)
        reducer.apply(.message(markdown: "Again."), reveal: false)
        reducer.apply(.turnEnded(status: .complete, error: nil), reveal: false)
        #expect(Self.noteTone(errorID, doc) == .error)
    }

    @Test @MainActor func interruptedStatusRowAndUnterminatedTurnFinalizationPreserveAnswerStability() throws {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let typography = PCodeTypography.shared.snapshot
        #expect(PCodeStatusRowView.displayLabel(for: .interrupted) == "Interrupted")
        let styled = PCodeStatusRowView.attributedText(for: .interrupted, typography: typography, theme: theme)
        #expect(styled.string == "Interrupted")
        #expect((styled.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor) == .systemOrange)

        // Preloading a history whose trailing main turn never received `.turnEnded` tracks
        // `hasOpenMainTurn == true` WITHOUT prematurely emitting an `.interrupted` status row
        // (because a live host may still be running that turn).
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 480)
        scrollView.layoutSubtreeIfNeeded()
        defer { withExtendedLifetime(scrollView) {} }
        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = false
        doc.demoteNotes = false
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        let events: [PCodeHostEvent] = [
            .turnStarted(prompt: "First turn", isSide: false, runID: "r1"),
            .message(markdown: "First answer stays put."),
            .turnEnded(status: .complete, error: nil),
            .turnStarted(prompt: "Crashed turn", isSide: false, runID: "r2"),
            .toolStarted(
                callID: "c1", parentCallID: "", name: "shell",
                detail: "pytest", command: "pytest", purpose: "Run tests"),
            .toolStarted(
                callID: "d1", parentCallID: "", name: "delegate_task",
                detail: "Review patch", command: "", purpose: "Review patch"),
        ]
        let prepared = PCodeTranscriptEventReducer.prepareHistory(events, showThinking: false, preproject: false)
        reducer.loadPreparedHistory(prepared, showThinking: false)

        #expect(reducer.hasOpenMainTurn)
        #expect(!doc.items.contains { $0.kind == .status })
        let answerIndex = try #require(doc.items.firstIndex { item in
            if case .prose(let md, _, _, _, _, _) = item.payload { return md.contains("First answer stays put.") }
            return false
        })
        let answerYBefore = doc.layoutEngine.entries[answerIndex].yOffset

        // Once an idle host `welcome` confirms `!busy && catchUpCalls.isEmpty`, finalizing the
        // unterminated turn marks hanging tools failed/interrupted and appends `.status(.interrupted)`
        // at the tail without moving earlier answer prose upward.
        reducer.finalizeInterruptedTurn(reveal: false)
        #expect(!reducer.hasOpenMainTurn)
        #expect(doc.layoutEngine.entries[answerIndex].yOffset >= answerYBefore)

        let statuses = doc.items.compactMap { item -> PCodePeekTurn.Status? in
            if case .status(let status) = item.payload { return status }
            return nil
        }
        #expect(statuses == [.interrupted])

        if case .tool(let shellCall, _) = doc.item(withID: "call-c1")?.payload {
            #expect(!shellCall.isRunning && shellCall.failed)
        } else {
            Issue.record("Expected settled shell tool call-c1")
        }
        if case .tool(let delegateCall, _) = doc.item(withID: "call-d1")?.payload {
            #expect(!delegateCall.isRunning && delegateCall.failed)
            #expect(delegateCall.detail.contains("Interrupted"))
        } else {
            Issue.record("Expected settled delegate tool call-d1")
        }

        // Calling finalizeInterruptedTurn again (e.g. after reconnect) is a no-op.
        let itemCountAfterFirstFinalize = doc.items.count
        reducer.finalizeInterruptedTurn(reveal: false)
        #expect(doc.items.count == itemCountAfterFirstFinalize)

        // A completed main turn followed by an open side turn does not flag `hasOpenMainTurn`.
        reducer.loadHistory([
            .turnStarted(prompt: "Done", isSide: false, runID: "r3"),
            .message(markdown: "All good."),
            .turnEnded(status: .complete, error: nil),
            .turnStarted(prompt: "Aside", isSide: true, runID: "s1"),
        ])
        #expect(!reducer.hasOpenMainTurn)
        let countBefore = doc.items.count
        reducer.finalizeInterruptedTurn(reveal: false)
        #expect(doc.items.count == countBefore)
    }

    @Test @MainActor func liveControllerFinalizesInterruptedTurnWithCatchUpCallsAndBootHistoryReplay() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-interrupted-live-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let sid = "interrupted-live-\(UUID().uuidString.prefix(8))"
        let sockPath = "/tmp/pcode-int-live-\(UUID().uuidString.prefix(8)).sock"

        let welcomeHistory: [[String: Any]] = [
            ["kind": "turn_started", "prompt": "Check build", "run_id": "run-1"],
            ["kind": "ToolStarted", "call_id": "c1", "name": "shell", "detail": "make test", "command": "make test", "run_id": "run-1"],
        ]
        // Idle host with routine buffered non-turn catch-up calls (`state` + `note`).
        let welcomeObj: [String: Any] = [
            "type": "ready",
            "version": 1,
            "id": "deadbeef",
            "session_id": sid,
            "state": "idle",
            "paced_scrollback": "rows",
            "show_thinking": "off",
            "history": welcomeHistory,
            "calls": [
                ["state", [["busy": false]], [String: Any]()],
                ["note", ["Resumed session"], [String: Any]()],
            ],
        ]
        let welcomeData = try JSONSerialization.data(withJSONObject: welcomeObj)
        let welcomeLine = String(decoding: welcomeData, as: UTF8.self) + "\n"

        unlink(sockPath)
        let listenFD = socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(listenFD >= 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: Array(sockPath.utf8))
            raw[sockPath.utf8.count] = 0
        }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        #expect(bound == 0)
        #expect(listen(listenFD, 2) == 0)
        var clientFDs: [Int32] = []
        let fdLock = NSLock()
        defer {
            Darwin.close(listenFD)
            let fds = fdLock.withLock {
                let fds = clientFDs
                clientFDs.removeAll()
                return fds
            }
            for fd in fds { Darwin.close(fd) }
            unlink(sockPath)
        }
        let payload = Array(welcomeLine.utf8)
        Thread {
            let client = accept(listenFD, nil, nil)
            guard client >= 0 else { return }
            fdLock.lock()
            clientFDs.append(client)
            fdLock.unlock()
            var noSigPipe: Int32 = 1
            _ = setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            var buf = [UInt8](repeating: 0, count: 4096)
            _ = read(client, &buf, buf.count)
            payload.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var offset = 0
                while offset < raw.count {
                    let n = Darwin.write(client, base.advanced(by: offset), raw.count - offset)
                    if n > 0 { offset += n } else if n < 0 && errno == EINTR { continue } else { break }
                }
            }
        }.start()

        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let doc = PCodeTranscriptDocumentView(typography: PCodeTypography.shared.snapshot, theme: theme)
        doc.foldsFinishedWork = false
        doc.groupTools = false
        doc.demoteNotes = false
        let controller = PCodeLiveTranscriptController(
            retryInterval: 60,
            resolveSocketPath: { _, _ in sockPath },
            resolveShowThinking: { _, _ in false },
            sessionRoot: root)
        defer { controller.detach() }

        var interruptedHostEvents = 0
        controller.onHostEvent = { event in
            if case .turnEnded(let status, _) = event, status == .interrupted {
                interruptedHostEvents += 1
            }
        }

        controller.attach(sessionID: sid, hostID: "deadbeef", documentView: doc)
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if controller.connectionState == .connected && !doc.items.isEmpty { break }
            try await Task.sleep(for: .milliseconds(20))
        }

        #expect(controller.connectionState == .connected)
        #expect(interruptedHostEvents == 1)
        let statusesAfterWelcome = doc.items.compactMap { item -> PCodePeekTurn.Status? in
            if case .status(let status) = item.payload { return status }
            return nil
        }
        #expect(statusesAfterWelcome == [.interrupted])
        if case .tool(let call, _) = doc.item(withID: "call-c1")?.payload {
            #expect(!call.isRunning && call.failed)
        } else {
            Issue.record("Expected hanging tool call-c1 to be marked failed after idle welcome")
        }

        // A later boot `.history` replay arriving while idle must re-finalize the interrupted
        // turn rather than wiping out the `.interrupted` status row.
        controller.receiveHostEvent(.history([
            .turnStarted(prompt: "Check build", isSide: false, runID: "run-1"),
            .toolStarted(callID: "c1", parentCallID: "", name: "shell", detail: "make test", command: "make test", purpose: ""),
        ]))
        let statusesAfterBootReplay = doc.items.compactMap { item -> PCodePeekTurn.Status? in
            if case .status(let status) = item.payload { return status }
            return nil
        }
        #expect(statusesAfterBootReplay == [.interrupted])
        #expect(interruptedHostEvents == 2)
    }

    @Test func didEndLiveScrollUnpinsWhenLandingFarFromBottom() {
        var state = PCodeStickyBottomState()
        #expect(state.mode == .pinnedToBottom)

        // Even if a live scroll missed an upward delta and ends far from bottom,
        // finishing above `bottomThreshold` must transition to `.userScrolledUp`.
        state.didStartLiveScroll()
        state.didEndLiveScroll(distanceFromBottom: 420)
        #expect(state.mode == .userScrolledUp)
        #expect(!state.shouldProgrammaticallyPin)

        // Ending back within `unpinThreshold` re-pins cleanly.
        state.didStartLiveScroll()
        state.didEndLiveScroll(distanceFromBottom: 4)
        #expect(state.mode == .pinnedToBottom)

        // A `.pausedAway` pane ending far from bottom keeps `.pausedAway` rather than switching to `.userScrolledUp`.
        state.didLeavePane()
        #expect(state.mode == .pausedAway)
        state.didStartLiveScroll()
        state.didEndLiveScroll(distanceFromBottom: 300)
        #expect(state.mode == .pausedAway)
    }

    @Test @MainActor func upwardScrollFromOvershootPrepareContentAndOffscreenMeasureNeverSnapBack() {
        let theme = PCodeTranscriptTheme.make(background: .white, foreground: .black)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 640, height: 320)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        let clip = scrollView.contentView

        let reducer = PCodeTranscriptEventReducer(documentView: doc)
        reducer.loadHistory(Self.sampleHistory(turns: 30))
        scrollView.layoutSubtreeIfNeeded()
        let bottomY = clip.bounds.origin.y
        #expect(bottomY > 1000)

        // 1. Upward move starting slightly past bottom (overshoot) and landing past `unpinThreshold`
        // must unpin rather than being ignored as elastic bounce-back.
        doc.handleWillStartLiveScroll()
        clip.scroll(to: CGPoint(x: 0, y: bottomY + 12))
        doc.handleBoundsDidChange()
        #expect(doc.stickyBottom.mode == .pinnedToBottom)
        clip.scroll(to: CGPoint(x: 0, y: bottomY - 120))
        doc.handleBoundsDidChange()
        doc.handleDidEndLiveScroll()
        #expect(doc.stickyBottom.mode == .userScrolledUp)

        // 2. Even with `boundsDidChange` notifications suppressed (simulating responsive
        // scrolling calling `prepareContent(in:)` before `boundsDidChange`), scrolling up
        // reconciles the clip-origin delta and unpins instead of mounting as pinned.
        doc.scrollToBottomAndPin()
        #expect(doc.stickyBottom.mode == .pinnedToBottom)
        let pinnedBottom = clip.bounds.origin.y
        let wasPosting = clip.postsBoundsChangedNotifications
        clip.postsBoundsChangedNotifications = false
        clip.scroll(to: CGPoint(x: 0, y: pinnedBottom - 360))
        doc.prepareContent(in: doc.visibleRect)
        clip.postsBoundsChangedNotifications = wasPosting
        #expect(doc.stickyBottom.mode == .userScrolledUp)
        #expect(clip.bounds.origin.y < pinnedBottom - 200)

        // 3. Even if `stickyBottom` is still `.pinnedToBottom` while positioned far above bottom,
        // `measureOffscreenRows` defensively unpins instead of yanking back to the bottom.
        doc.scrollToBottomAndPin()
        scrollView.frame.size.width = 520
        scrollView.layoutSubtreeIfNeeded()
        doc.finishWidthSettling()
        let rewrappedBottom = clip.bounds.origin.y
        doc.withInsetAdjustmentSuppressed {
            clip.scroll(to: CGPoint(x: 0, y: max(0, rewrappedBottom - 600)))
            scrollView.reflectScrolledClipView(clip)
        }
        // `withInsetAdjustmentSuppressed` leaves `stickyBottom.mode == .pinnedToBottom`.
        #expect(doc.stickyBottom.mode == .pinnedToBottom)
        let scrolledUpY = clip.bounds.origin.y
        let anchorIdx = doc.layoutEngine.visibleRange(in: clip.bounds).lowerBound
        let anchorID = doc.items[anchorIdx].id
        let anchorScreenY = doc.layoutEngine.entries[anchorIdx].yOffset - scrolledUpY
        _ = doc.measureOffscreenRows(budget: 10)
        #expect(doc.stickyBottom.mode == .userScrolledUp)
        // No snap-back: the rows on screen stay where they were. The clip origin itself may
        // move by however much the rows measured above the viewport differ from their
        // estimates (that shift is what keeps the visible rows still), so it is not the measure.
        let anchorAfter = doc.indexOfItem(id: anchorID).map { doc.layoutEngine.entries[$0].yOffset - clip.bounds.origin.y }
        #expect(anchorAfter.map { abs($0 - anchorScreenY) < 1 } == true)
        #expect(doc.contentDistanceFromBottom(in: scrollView) > doc.stickyBottom.bottomThreshold)
    }

    @Test @MainActor func localPromptEchoSwapCoalescesWithoutBlankingOrCurtainReveal() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 640, height: 320)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        let controller = PCodeLiveTranscriptController(
            retryInterval: 60,
            resolveShowThinking: { _, _ in false })
        defer { controller.detach() }

        controller.attach(sessionID: nil, hostID: nil, documentView: doc)
        var hasItemsTransitions: [Bool] = []
        let originalOnHasItemsChange = doc.onHasItemsChange
        doc.onHasItemsChange = { hasItems in
            hasItemsTransitions.append(hasItems)
            originalOnHasItemsChange?(hasItems)
        }

        let promptText = (1...8).map { "Line \($0) of a tall submitted prompt." }.joined(separator: "\n")
        controller.showLocalPrompt(promptText)
        controller.markLocalPromptsSent()
        #expect(hasItemsTransitions == [true])
        #expect(controller.hasItems)
        #expect(doc.items.count == 1)

        controller.receiveHostEvent(.turnStarted(prompt: promptText, isSide: false, runID: "turn-1"))

        // `items` must never drop to empty (`onHasItemsChange` never flickers to `false`)
        // and the echoed prompt must not be re-masked by `.curtain`.
        #expect(hasItemsTransitions == [true])
        #expect(controller.hasItems)
        #expect(doc.items.count == 1)
        #expect(!doc.items[0].id.hasPrefix(PCodeLocalPrompt.idPrefix))
        #expect(doc.revealProgressForTesting(itemID: doc.items[0].id) == nil)
        #expect(!doc.hasActiveReveal)
    }

    @Test @MainActor func showsJumpToBottomHidesAndClearsUnreadWhenContentFits() {
        var state = PCodeStickyBottomState()
        state.unpinForUserAction()
        #expect(!state.showsJumpToBottom(
            hasUnread: true, distanceFromBottom: 0, viewportHeight: 500, currentlyVisible: false))
        #expect(!state.showsJumpToBottom(
            hasUnread: true, distanceFromBottom: state.unpinThreshold, viewportHeight: 500, currentlyVisible: true))
        #expect(state.showsJumpToBottom(
            hasUnread: true, distanceFromBottom: state.unpinThreshold + 4, viewportHeight: 500, currentlyVisible: false))

        let theme = PCodeTranscriptTheme.make(background: .white, foreground: .black)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 500)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView

        doc.beginStreamingTurn(prompt: "Short question")
        doc.beginStreamingMessage(id: "msg-fit")
        doc.unpinFromBottom()
        doc.appendStreamingDelta("Short answer that fits comfortably inside the viewport.\n\n")
        #expect(doc.contentDistanceFromBottom(in: scrollView) <= doc.stickyBottom.unpinThreshold)
        #expect(!doc.hasUnreadStreamingContent)
        #expect(!scrollView.isJumpToBottomVisible)
    }

    @Test @MainActor func pausedAwayClearsUnreadAndHidesJumpToBottomWhenComposerShrinksToZeroOverflow() {
        var paused = PCodeStickyBottomState()
        paused.didLeavePane()
        #expect(paused.showsJumpToBottom(
            hasUnread: true, distanceFromBottom: 0, viewportHeight: 500,
            currentlyVisible: true, hasScrollableOverflow: true))
        #expect(!paused.showsJumpToBottom(
            hasUnread: true, distanceFromBottom: 0, viewportHeight: 500,
            currentlyVisible: true, hasScrollableOverflow: false))

        let theme = PCodeTranscriptTheme.make(background: .white, foreground: .black)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 500)
        // Tall composer leaves a short unobstructed viewport so a 1-turn reply overflows.
        scrollView.bottomContentInset = 360
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.setPaneActive(false)
        #expect(doc.stickyBottom.mode == .pausedAway)

        doc.beginStreamingTurn(prompt: "Short question")
        doc.beginStreamingMessage(id: "msg-paused-fit")
        let reply = (1...6).map { "Paragraph \($0) of a concise reply." }.joined(separator: "\n\n") + "\n\n"
        doc.appendStreamingDelta(reply)
        scrollView.layoutSubtreeIfNeeded()
        #expect(doc.stickyBottom.mode == .pausedAway)
        #expect(doc.hasUnreadStreamingContent)
        #expect(scrollView.isJumpToBottomVisible)

        // Composer shrinks after submit so the entire 1-turn conversation fits on screen.
        scrollView.bottomContentInset = 60
        scrollView.layoutSubtreeIfNeeded()
        #expect(doc.stickyBottom.mode == .pausedAway)
        #expect(doc.layoutEngine.totalHeight <= 440)
        #expect(!doc.hasUnreadStreamingContent)
        #expect(!scrollView.isJumpToBottomVisible)
    }

    @Test @MainActor func measureOffscreenRowsDuringPendingVerticalShrinkKeepsPinnedToBottom() {
        let theme = PCodeTranscriptTheme.make(background: .white, foreground: .black)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 640, height: 420)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView

        let reducer = PCodeTranscriptEventReducer(documentView: doc)
        reducer.loadHistory(Self.sampleHistory(turns: 25))
        scrollView.layoutSubtreeIfNeeded()
        #expect(doc.stickyBottom.mode == .pinnedToBottom)
        #expect(doc.contentDistanceFromBottom(in: scrollView) <= 1)

        // Shrink vertically (as happens when composer grows, trust banner opens, or window
        // resizes) without running `layout()` yet: `scrollView.needsLayout` is true and the
        // clip is temporarily above the new bottom until `layoutVirtualizedContent()` repins.
        scrollView.frame.size.height = 220
        #expect(scrollView.needsLayout)
        #expect(doc.contentDistanceFromBottom(in: scrollView) > doc.stickyBottom.bottomThreshold)

        _ = doc.measureOffscreenRows(budget: 10)
        #expect(doc.stickyBottom.mode == .pinnedToBottom)

        scrollView.layoutSubtreeIfNeeded()
        #expect(doc.stickyBottom.mode == .pinnedToBottom)
        #expect(doc.contentDistanceFromBottom(in: scrollView) <= 1)
    }
}
