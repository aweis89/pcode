import AppKit
import SwiftUI
import Testing
@testable import Ghostty

@MainActor
struct PCodeAgentOverviewTests {
    private func delegate(_ id: String) -> PCodeHostEvent {
        .toolStarted(callID: id, parentCallID: "", name: "delegate_task", detail: "Review",
                     command: "", purpose: "check the changes")
    }

    @Test func liveDelegationStaysHiddenUntilExplicitlyOpened() {
        let dir = FileManager.default.temporaryDirectory.path
        let session = PCodeComposerSession(directory: dir, resumeSessionID: nil,
                                           launchHostID: "deadbeef", existingHostID: "deadbeef")
        defer { session.stop() }
        let pane = PCodeSessionPane(composer: session, directory: dir, sessionID: "overview")
        pane.inspectorState.close()
        let store = pane.agentsStore
        let overview = store.overview
        pane.applyInspectorEvent(.history([
            .turnStarted(prompt: "Earlier", isSide: false, runID: "a"), delegate("old"), .turnEnded(status: .complete),
        ]))
        #expect(pane.hasDeferredInspectorEvents)
        #expect(overview.mode == .hidden)
        pane.applyInspectorEvent(.turnStarted(prompt: "Current", isSide: false, runID: "b"))
        pane.applyInspectorEvent(delegate("first"))
        #expect(!pane.hasDeferredInspectorEvents)
        #expect(!pane.inspectorState.isOpen)
        #expect(overview.mode == .hidden)
        #expect(!overview.hidesComposerWhenDocked)
        overview.toggleExpanded()
        #expect(overview.mode == .expanded)
        overview.toggleExpanded()
        #expect(overview.mode == .collapsed)
        #expect(overview.cards(in: store.agents).map(\.id) == ["first"])
        pane.applyInspectorEvent(delegate("second"))
        store.updateWorkerState(callID: "first", status: .waiting, pendingQuestion: "Which format?")
        store.updateWorkerState(callID: "second", status: .completed)
        #expect(overview.cards(in: store.agents).map(\.id) == ["first", "second"])
        #expect(overview.mode == .collapsed)
        pane.inspectorState.openSource()
        pane.showAgentOverview(callID: "old")
        #expect(overview.mode == .docked)
        #expect(pane.inspectorState.isOpen) // A side-by-side file stays visible.
        #expect(overview.focusedID == "old")
        // Live workers stay ahead of finished ones (creation order within each group).
        #expect(overview.cards(in: store.agents).map(\.id) == ["first", "old", "second"])
        overview.inspectorOverlays = true
        pane.showAgentOverview()
        #expect(!pane.inspectorState.isOpen)
        #expect(overview.focusedID == nil)
        #expect(overview.cards(in: store.agents).map(\.id) == ["first", "second"])
        pane.applyInspectorEvent(.turnEnded(status: .complete))
        #expect(overview.mode == .docked)
        pane.applyInspectorEvent(.turnStarted(prompt: "New topic", isSide: false, runID: "c"))
        #expect(overview.mode == .hidden)
        pane.applyInspectorEvent(delegate("third"))
        #expect(overview.mode == .hidden)
    }

    @Test func searchHitUncoversTheAnswerWithoutLosingWorkerDraftsOrSplitFiles() {
        let dir = FileManager.default.temporaryDirectory.path
        let session = PCodeComposerSession(directory: dir, resumeSessionID: nil,
                                           launchHostID: "deadbeef", existingHostID: "deadbeef")
        defer { session.stop() }
        let pane = PCodeSessionPane(composer: session, directory: dir, sessionID: "search")
        let overview = pane.agentsStore.overview
        overview.open()
        overview.input(for: "one").draft = "Check edge cases"
        overview.toggleExpanded()
        pane.inspectorState.openSource()
        pane.inspectorState.isExpanded = true
        pane.inspectorState.isFileListDropdownPresented = true
        pane.uncoverSearchResult(width: 900)
        #expect(overview.mode == .docked)
        #expect(overview.input(for: "one").draft == "Check edge cases")
        #expect(pane.inspectorState.isOpen)
        #expect(!pane.inspectorState.isExpanded)
        #expect(!pane.inspectorState.isFileListDropdownPresented)
        overview.collapse()
        overview.toggleExpanded()
        pane.uncoverSearchResult(width: 650)
        #expect(overview.mode == .collapsed)
        #expect(!pane.inspectorState.isOpen)
        #expect(overview.input(for: "one").draft == "Check edge cases")
    }

    @Test func collapseIsRespectedAcrossLiveEventsAndTurnsAndScopedToOneSession() {
        let store = PCodeInspectorAgentsStore()
        let other = PCodeInspectorAgentsStore()
        store.apply(.history([delegate("past")]))
        #expect(store.overview.mode == .hidden)
        store.apply(delegate("one"))
        store.overview.open()
        store.overview.input(for: "one").draft = "Check edge cases"
        store.overview.collapse()
        store.apply(delegate("two"))
        #expect(store.overview.mode == .collapsed)
        #expect(store.overview.input(for: "one").draft == "Check edge cases")
        #expect(store.overview.input(for: "two").draft.isEmpty)
        store.updateWorkerState(callID: "one", status: .completed)
        #expect(store.overview.input(for: "one").draft == "Check edge cases")
        store.apply(.turnEnded(status: .complete))
        #expect(store.overview.input(for: "one").draft == "Check edge cases")
        store.apply(.turnStarted(prompt: "Next", isSide: false, runID: "b"))
        #expect(store.overview.mode == .hidden)
        #expect(store.overview.input(for: "one").draft.isEmpty)
        store.apply(delegate("three"))
        #expect(store.overview.mode == .hidden)
        store.overview.open(callID: "three")
        other.apply(delegate("other"))
        #expect(other.overview.mode == .hidden)
        #expect(store.overview.mode == .docked)
        store.overview.toggleExpanded()
        store.apply(delegate("four"))
        #expect(store.overview.mode == .expanded)
        #expect(store.overview.focusedID == "three")
        store.apply(.conversationReset)
        #expect(store.overview.mode == .hidden)
        #expect(store.overview.focusedID == nil)
    }

    @Test func returningToACompletedTeamKeepsFocusUntilANewMainTurn() {
        let store = PCodeInspectorAgentsStore()
        let start = PCodeHostEvent.turnStarted(prompt: "Check", isSide: false, runID: "")
        let team = [start, delegate("a"), delegate("b"), PCodeHostEvent.turnEnded(status: .complete)]
        for event in team { store.apply(event) }
        store.overview.open(callID: "b")
        store.overview.toggleExpanded()
        store.coalescingRebuilds {
            store.apply(.history([]))
            for event in team { store.apply(event) }
        }
        #expect(store.overview.mode == .expanded)
        #expect(store.overview.focusedID == "b")

        // The host advanced while away. Even an identical prompt is a new turn.
        store.coalescingRebuilds {
            store.apply(.history(team))
            store.apply(start)
        }
        #expect(store.overview.mode == .hidden)
        #expect(store.overview.focusedID == nil)
    }

    @Test func promotedOverviewUsesFirstMeasurementOnlyForExplicitOpen() {
        let state = PCodeAgentOverviewState()
        state.workersChanged([PCodeInspectorAgentItem(id: "w", role: "Check")])
        state.canDock = false
        #expect(state.mode == .hidden)
        state.canDock = nil
        state.open(callID: "w")
        state.canDock = false
        #expect(state.mode == .expanded)
        #expect(state.focusedID == "w")
        state.toggleExpanded()
        state.canDock = nil
        state.open()
        state.canDock = true
        state.canDock = false // A later resize must not expand the grid on its own.
        #expect(state.mode == .collapsed)
    }

    @Test func explicitRequestInShortWindowExpandsAndRestoresMain() {
        let state = PCodeAgentOverviewState()
        state.canDock = false
        state.workersChanged([PCodeInspectorAgentItem(id: "w", role: "Check")])
        #expect(state.mode == .hidden)
        state.open(callID: "w")
        #expect(state.mode == .expanded)
        state.toggleExpanded()
        #expect(state.mode == .collapsed)
        state.toggleExpanded()
        state.toggleExpanded()
        #expect(state.mode == .collapsed)
    }

    @Test func threadsMountOnlyTheSelectedComposerAndKeepGridFocusAndDraft() async throws {
        let store = PCodeInspectorAgentsStore()
        for id in ["a", "b"] {
            store.apply(delegate(id))
            store.updateWorkerState(callID: id, workerID: id, status: .waiting, pendingQuestion: "Continue?")
        }
        let state = store.overview
        state.open(callID: "a")
        state.input(for: "b").draft = "Yes"
        state.threadID = "b"
        let host = NSHostingView(rootView: PCodeAgentThreads(store: store, selected: "b",
            actions: PCodeInspectorActions(), theme: .make(background: .black, foreground: .white), sessionDirectory: nil,
            showTranscript: { _ in }))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 780, height: 320),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        func fields(_ view: NSView) -> [String] {
            if let field = view as? NSTextField, field.isEditable { return [field.stringValue] }
            return view.subviews.flatMap(fields)
        }
        for width: CGFloat in [780, 400] {
            window.setContentSize(NSSize(width: width, height: 320))
            let deadline = ContinuousClock.now + .seconds(3)
            repeat {
                window.layoutIfNeeded()
                if fields(host) == ["Yes"] { break }
                try await Task.sleep(for: .milliseconds(10))
            } while ContinuousClock.now < deadline
            #expect(fields(host) == ["Yes"])
        }
        state.threadID = nil
        #expect(state.focusedID == "a")
        #expect(state.input(for: "b").draft == "Yes")
    }

    @Test func scrollingGridKeepsNativeTranscriptsWhenFocusingAndRestoresTheRow() async throws {
        let store = PCodeInspectorAgentsStore()
        for id in ["a", "b", "c"] {
            store.apply(delegate(id))
            store.apply(.childText(callID: id, text: "Reviewing \(id)", thinking: false, start: true))
        }
        let team = store.overview.cards(in: store.agents)
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        func grid(focus: String?) -> some View {
            PCodeOverviewGrid(items: team, focusedID: focus) { agent in
                PCodeEventTranscriptView(feed: store.streamFeed(for: agent.id), theme: theme)
            }
        }
        let host = NSHostingView(rootView: grid(focus: nil))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 534, height: 267),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        // SwiftUI commits a new scroll position on a later run loop turn. During a
        // parallel suite the main actor can be busy for more than a frame.
        func layout(until ready: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            repeat {
                window.layoutIfNeeded()
                if ready() { return }
                try await Task.sleep(for: .milliseconds(10))
            } while ContinuousClock.now < deadline
        }
        func transcripts(_ view: NSView) -> [PCodeEventTranscriptHostView] {
            if let child = view as? PCodeEventTranscriptHostView { return [child] }
            return view.subviews.flatMap(transcripts)
        }
        try await layout { transcripts(host).count == 3 && transcripts(host).allSatisfy { $0.bounds.height == PCodeOverviewLayout.minimumRowHeight } }
        func transcript(_ id: String) -> PCodeEventTranscriptHostView? {
            transcripts(host).first { $0.driver.feedID == store.streamFeed(for: id).id }
        }
        let first = try #require(transcript("a"))
        let third = try #require(transcript("c"))
        let scroll = try #require(third.enclosingScrollView)
        let document = try #require(scroll.documentView)
        func visible(_ child: NSView) -> Bool {
            // A sliver of the next row is visible even before scrolling. Check the whole card.
            let rect = document.convert(child.bounds, from: child)
            return scroll.documentVisibleRect.insetBy(dx: -1, dy: -1).contains(rect)
        }
        #expect(document.bounds.height > scroll.contentSize.height)
        #expect(visible(first))
        #expect(!visible(third))
        // The scroll view inside the card hands edge gestures to this outer grid. Reveal
        // the last row directly: macOS can discard wheel events for offscreen windows.
        #expect(first.scrollView.forwardsEdgeScrollToOuter)
        #expect(first.scrollView.superview?.enclosingScrollView === scroll)
        // With a row out of view, a gesture over a card's own scroller moves the grid.
        func router(_ view: NSView) -> PCodeOverviewScrollRouter.RouterView? {
            (view as? PCodeOverviewScrollRouter.RouterView) ?? view.subviews.lazy.compactMap(router).first
        }
        let wheel = try #require(router(host))
        func overCard(_ child: NSView) -> NSPoint {
            child.convert(NSPoint(x: child.bounds.midX, y: child.bounds.midY), to: nil)
        }
        #expect(wheel.gridScrollView(at: overCard(first)) === scroll)
        document.scrollToVisible(document.convert(third.bounds, from: third))
        try await layout { visible(third) }
        #expect(visible(third))

        host.rootView = grid(focus: "c")
        try await layout { third.bounds.height == 267 && visible(third) }
        #expect(transcripts(host).contains { $0 === third })
        #expect(third.bounds.height == 267)
        #expect(visible(third))
        // A zoomed card fills the grid, so it scrolls its own transcript again.
        let focusedHit = window.contentView?.superview?.hitTest(overCard(third)) ?? window.contentView?.hitTest(overCard(third))
        #expect(focusedHit?.isDescendant(of: third) == true)
        #expect(wheel.gridScrollView(at: overCard(third)) == nil)
        host.rootView = grid(focus: nil)
        try await layout { third.bounds.height < 267 && visible(third) }
        #expect(third.bounds.height < 267)
        #expect(transcripts(host).contains { $0 === third })
        #expect(visible(third), "\(scroll.documentVisibleRect) / \(document.convert(third.bounds, from: third))")

        // A waiting shortcut can focus a worker from any scroll position.
        let second = try #require(transcript("b"))
        host.rootView = grid(focus: "b")
        try await layout { second.bounds.height == 267 && visible(second) }
        #expect(second.bounds.height == 267)
        #expect(visible(second))
        withAnimation(PCodeMotion.panel()) { host.rootView = grid(focus: nil) }
        try await layout { second.bounds.height < 267 && visible(second) }
        #expect(second.bounds.height < 267)
        #expect(visible(second), "\(scroll.documentVisibleRect) / \(document.convert(second.bounds, from: second))")
    }

    @Test func gridAdaptsColumnsToCountAndWidthAndFitsContentHeights() {
        let wide = CGSize(width: 960, height: 600)
        // 1 card stops at the preview width; 2 split evenly in one row; 3 fill 3 columns on wide panes;
        // 4 form a balanced 2×2; 5 split 3 + 2 with the short last row filling the full width.
        let one = PCodeOverviewLayout(viewport: wide, heights: [220], limit: 400)
        #expect(one.columns == 1)
        #expect(one.frame(at: 0) == CGRect(x: 0, y: 0, width: PCodeOverviewLayout.maximumCardWidth, height: 220))
        #expect(one.contentSize.height == 220)

        let two = PCodeOverviewLayout(viewport: wide, heights: [300, 90], limit: 400)
        #expect(two.columns == 2)
        #expect(two.frame(at: 0) == CGRect(x: 0, y: 0, width: 475, height: 300))
        #expect(two.frame(at: 1) == CGRect(x: 485, y: 0, width: 475, height: 90))
        #expect(two.contentSize.height == 300)

        let three = PCodeOverviewLayout(viewport: wide, heights: [260, 140, 90], limit: 400)
        #expect(three.columns == 3)
        #expect(three.rows == 1)
        #expect(three.frame(at: 2).maxX == 960)

        // On a narrower pane (< 3 columns), 3 cards lay out 2 + 1 with the 3rd spanning full width.
        let narrow = CGSize(width: 620, height: 400)
        let threeNarrow = PCodeOverviewLayout(viewport: narrow, heights: [180, 150, 120], limit: 400)
        #expect(threeNarrow.columns == 2)
        #expect(threeNarrow.rows == 2)
        #expect(threeNarrow.frame(at: 2).width == 620)
        #expect(threeNarrow.frame(at: 2).minY == 190)

        let four = PCodeOverviewLayout(viewport: wide, heights: [180, 180, 160, 160], limit: 500)
        #expect(four.columns == 2)
        #expect(four.rows == 2)
        #expect(four.frame(at: 3).maxX == 960)
        #expect(!four.frame(at: 1).intersects(four.frame(at: 3)))

        let five = PCodeOverviewLayout(viewport: wide, heights: [200, 120, 200, 100, 220], limit: 350)
        #expect(five.columns == 3)
        #expect(five.rows == 2)
        #expect(five.frame(at: 3).width == 475)
        #expect(five.frame(at: 4).maxX == 960)
        // Water-filling shares the 350pt limit evenly across two tall rows (170pt each + 10pt gap).
        #expect(five.frame(at: 0).height == 170)
        #expect(five.frame(at: 4).height == 170)
        #expect(five.contentSize.height == 350)

        // Folded finished cards group into compact rows below open live cards with zero empty columns.
        let mixed = PCodeOverviewLayout(
            viewport: wide,
            heights: [240, 220, 32],
            folded: [false, false, true],
            limit: 340)
        #expect(mixed.rows == 2)
        #expect(mixed.frame(at: 0).width == 475)
        #expect(mixed.frame(at: 1).width == 475)
        #expect(mixed.frame(at: 2) == CGRect(x: 0, y: 250, width: PCodeOverviewLayout.maximumCardWidth, height: 32))
        #expect(mixed.contentSize.height == 282)

        // A short folded row keeps its full height while the tall live row takes everything left.
        let mixedCapped = PCodeOverviewLayout(
            viewport: wide,
            heights: [500, 32],
            folded: [false, true],
            limit: 300)
        #expect(mixedCapped.frame(at: 1).height == 32)
        #expect(mixedCapped.frame(at: 0).height == 258)
        #expect(mixedCapped.contentSize.height == 300)

        // Past readable row height, rows keep minimumRowHeight and the grid scrolls.
        let many = PCodeOverviewLayout(viewport: wide, heights: Array(repeating: 300, count: 9), limit: 350)
        #expect(many.rows == 3)
        #expect(many.frame(at: 0).height == PCodeOverviewLayout.minimumRowHeight)
        #expect(many.contentSize.height > 350)

        // Zooming a card fills the viewport and leaves the split unchanged.
        let zoom = PCodeOverviewLayout(viewport: wide, heights: [200, 200, 200], limit: 350, focus: 2)
        #expect(zoom.frame(at: 2) == CGRect(origin: .zero, size: wide))
        #expect(zoom.contentSize == wide)
    }

    @Test func previewBoundsApplyBeforeAndAfterMeasurementButNotWhenFocused() {
        let large = CGSize(width: 2000, height: 1200)
        let preview = PCodeOverviewLayout(viewport: large, count: 1)
        let measured = PCodeOverviewLayout(viewport: large, heights: [5000])
        let focused = PCodeOverviewLayout(viewport: large, heights: [5000], focus: 0)
        #expect(preview.frame(at: 0) == measured.frame(at: 0))
        #expect(measured.frame(at: 0).width == PCodeOverviewLayout.maximumCardWidth)
        #expect(measured.frame(at: 0).height == PCodeOverviewLayout.maximumCardHeight)
        #expect(focused.frame(at: 0).size == large)
    }

    @Test func finishedCardsFoldWhileOthersRunAndComposerHidesByDefaultWhenDocked() {
        let state = PCodeAgentOverviewState()
        let live = PCodeInspectorAgentItem(id: "live", role: "Run", status: .running, createdSequence: 2)
        let done = PCodeInspectorAgentItem(id: "done", role: "Done", status: .completed, createdSequence: 1)
        state.workersChanged([done, live])
        state.open()
        #expect(state.mode == .docked)
        #expect(state.hidesComposerWhenDocked)
        let ordered = state.cards(in: [done, live])
        #expect(ordered.map(\.id) == ["live", "done"])
        #expect(state.folded(live) == nil)
        #expect(state.folded(done) == true)

        // Manual unfold sticks until the worker is gone or starts running again.
        state.setFolded("done", false)
        #expect(state.folded(done) == false)

        // Toggling the composer button reveals it; collapsing resets back to hidden on next dock.
        state.composerVisibleWhileDocked = true
        #expect(!state.hidesComposerWhenDocked)
        state.collapse()
        #expect(!state.hidesComposerWhenDocked)
        #expect(!state.composerVisibleWhileDocked)
        state.open()
        #expect(state.hidesComposerWhenDocked)

        // Completing the last worker does not expand any reports.
        let bothDone = [
            PCodeInspectorAgentItem(id: "done", role: "Done", status: .completed, createdSequence: 1),
            PCodeInspectorAgentItem(id: "live", role: "Run", status: .completed, createdSequence: 2),
        ]
        state.workersChanged(bothDone)
        #expect(state.folded(bothDone[0]) == false)
        #expect(state.folded(bothDone[1]) == true)
        state.open(callID: "live")
        #expect(state.folded(bothDone[1]) == nil)
    }

    @Test func scrollRouterHoldsUndecidedGesturesAndRoutesCleanly() {
        var router = PCodeOverviewScrollRouter.State()

        // Zero-delta `.mayBegin` + `.began` stay held until movement decides, so the card
        // never receives an unclosed live-scroll begin before the grid takes over.
        #expect(router.step(phase: .mayBegin, momentumPhase: [], dx: 0, dy: 0, overGrid: true, canScrollHorizontally: false) == .hold)
        #expect(router.step(phase: .began, momentumPhase: [], dx: 0, dy: 0, overGrid: true, canScrollHorizontally: false) == .hold)
        #expect(router.step(phase: .changed, momentumPhase: [], dx: 0.2, dy: 0.05, overGrid: true, canScrollHorizontally: false) == .hold)
        #expect(router.step(phase: .changed, momentumPhase: [], dx: 0.1, dy: 3.0, overGrid: true, canScrollHorizontally: false) == .flushToGridAndRoute)
        #expect(router.step(phase: .changed, momentumPhase: [], dx: 0, dy: 5.0, overGrid: true, canScrollHorizontally: false) == .routeToGrid)
        #expect(router.step(phase: .ended, momentumPhase: [], dx: 0, dy: 0, overGrid: true, canScrollHorizontally: false) == .routeToGrid)
        #expect(router.step(phase: [], momentumPhase: .began, dx: 0, dy: 4.0, overGrid: false, canScrollHorizontally: false) == .routeToGrid)
        #expect(router.step(phase: [], momentumPhase: .ended, dx: 0, dy: 0, overGrid: false, canScrollHorizontally: false) == .routeToGrid)
        #expect(router.mode == .idle)

        // Horizontal scroll over a wide code block flushes held events to the card and passes.
        #expect(router.step(phase: .mayBegin, momentumPhase: [], dx: 0, dy: 0, overGrid: true, canScrollHorizontally: true) == .hold)
        #expect(router.step(phase: .began, momentumPhase: [], dx: 0, dy: 0, overGrid: true, canScrollHorizontally: true) == .hold)
        #expect(router.step(phase: .changed, momentumPhase: [], dx: 4.0, dy: 1.0, overGrid: true, canScrollHorizontally: true) == .flushToCardAndPass)
        #expect(router.step(phase: .changed, momentumPhase: [], dx: 0, dy: 4.0, overGrid: true, canScrollHorizontally: true) == .pass)
        #expect(router.step(phase: .ended, momentumPhase: [], dx: 0, dy: 0, overGrid: true, canScrollHorizontally: true) == .pass)
        #expect(router.step(phase: [], momentumPhase: .ended, dx: 0, dy: 0, overGrid: true, canScrollHorizontally: true) == .pass)
        #expect(router.mode == .idle)

        // Two-finger rest and lift without moving swallows the orphan end cleanly.
        #expect(router.step(phase: .mayBegin, momentumPhase: [], dx: 0, dy: 0, overGrid: true, canScrollHorizontally: false) == .hold)
        #expect(router.step(phase: .cancelled, momentumPhase: [], dx: 0, dy: 0, overGrid: true, canScrollHorizontally: false) == .swallow)
        #expect(router.mode == .idle)

        // A gesture ending without momentum doesn't leak its target if another monitor eats the next `.began`.
        #expect(router.step(phase: .began, momentumPhase: [], dx: 0, dy: 3.0, overGrid: true, canScrollHorizontally: false) == .routeToGrid)
        #expect(router.step(phase: .ended, momentumPhase: [], dx: 0, dy: 0, overGrid: true, canScrollHorizontally: false) == .routeToGrid)
        #expect(router.step(phase: .changed, momentumPhase: [], dx: 0, dy: 3.0, overGrid: false, canScrollHorizontally: false) == .pass)
        #expect(router.step(phase: .ended, momentumPhase: [], dx: 0, dy: 0, overGrid: false, canScrollHorizontally: false) == .pass)

        // Legacy mouse wheel decides per event; Shift+wheel sideways passes through.
        #expect(router.step(phase: [], momentumPhase: [], dx: 0, dy: -3.0, overGrid: true, canScrollHorizontally: false) == .routeToGrid)
        #expect(router.mode == .idle)
        #expect(router.step(phase: [], momentumPhase: [], dx: 3.0, dy: 0, overGrid: true, canScrollHorizontally: false) == .pass)
        #expect(router.step(phase: [], momentumPhase: [], dx: 0, dy: -3.0, overGrid: false, canScrollHorizontally: false) == .pass)
    }

    @Test func dividerClampsAndKeepsRoomForConversationAndShell() {
        let tall = PCodeAgentOverviewSize(height: 1000, shell: false, fraction: 0.4)
        #expect(tall.visibleHeight(.docked) == 400)
        #expect(tall.visibleHeight(.expanded) == 1000)
        #expect(tall.visibleHeight(.hidden) == 0)
        #expect(tall.visibleHeight(.collapsed) == 0)
        #expect(tall.dragged(from: 400, by: 500) == PCodeAgentOverviewSize.minimum)
        #expect(tall.dragged(from: 400, by: -500) == tall.maximum)
        let resized = tall.dragged(from: 400, by: -120)
        let reopened = PCodeAgentOverviewSize(height: tall.height, shell: false, fraction: resized / tall.height)
        #expect(reopened.visibleHeight(.docked) == 520)

        let shell = PCodeAgentOverviewSize(height: 800, shell: true, fraction: 1.2)
        #expect(shell.docked == 500)
        let hiddenComposer = PCodeAgentOverviewSize(height: 800, shell: false, fraction: 1.2, composerHidden: true)
        #expect(hiddenComposer.maximum == 660)
        // Short panes (320..<392) never flip `fits` across the composer toggle, so clicking
        // Composer cannot collapse the docked tray or poison `canDock`.
        for h: CGFloat in [320, 360, 391] {
            let shown = PCodeAgentOverviewSize(height: h, shell: false, fraction: 0.5, composerHidden: false)
            let hidden = PCodeAgentOverviewSize(height: h, shell: false, fraction: 0.5, composerHidden: true)
            #expect(!shown.fits)
            #expect(!hidden.fits)
            #expect(shown.visibleHeight(.docked) == 0)
            #expect(hidden.visibleHeight(.docked) == 0)
        }
        let borderShown = PCodeAgentOverviewSize(height: 392, shell: false, fraction: 0.5, composerHidden: false)
        let borderHidden = PCodeAgentOverviewSize(height: 392, shell: false, fraction: 0.5, composerHidden: true)
        #expect(borderShown.fits && borderHidden.fits)
        #expect(borderHidden.maximum > borderShown.maximum)
    }

    @Test func dockedComposerVisibilitySyncsDraftsAndRespectsExplicitHide() {
        let state = PCodeAgentOverviewState()
        state.canDock = true
        state.open()
        #expect(state.hidesComposerWhenDocked)

        // Pre-existing draft on dock reveals the composer automatically.
        state.syncComposerForDocked(hasDraft: true, hasPopover: false)
        #expect(state.composerVisibleWhileDocked)
        #expect(!state.hidesComposerWhenDocked)

        // Clicking "Hide composer" explicitly tucks it away even while a draft exists.
        state.toggleComposerWhileDocked()
        #expect(!state.composerVisibleWhileDocked)
        #expect(state.userHidComposer)
        #expect(state.hidesComposerWhenDocked)
        state.syncComposerForDocked(hasDraft: true, hasPopover: false)
        #expect(!state.composerVisibleWhileDocked)

        // Programmatic reveal (new draft / popover) clears the explicit hide flag.
        state.setComposerVisibleWhileDocked(true)
        #expect(state.composerVisibleWhileDocked)
        #expect(!state.userHidComposer)

        // Collapse and dismiss reset both flags.
        state.toggleComposerWhileDocked()
        #expect(state.userHidComposer)
        state.collapse()
        #expect(!state.composerVisibleWhileDocked)
        #expect(!state.userHidComposer)
    }

    @Test func foldMeasurementTagAndZoomAvoidStaleSizing() {
        // Folded vs open measurements carry their state so a 32pt folded height cannot leak
        // into an unfolded card. Zoom fills the viewport without changing the split.
        let folded = PCodeOverviewCardMeasurement(height: 32, folded: true)
        let open = PCodeOverviewCardMeasurement(height: 180, folded: false)
        #expect(folded != open)
        let focusedLayout = PCodeOverviewLayout(
            viewport: CGSize(width: 900, height: 400),
            heights: [160, 32],
            folded: [false, true],
            focus: 0)
        #expect(focusedLayout.contentSize.height == 400)
        let unfocusedLayout = PCodeOverviewLayout(
            viewport: CGSize(width: 900, height: 400),
            heights: [160, 32],
            folded: [false, true],
            focus: nil)
        #expect(unfocusedLayout.contentSize.height == 160 + PCodeOverviewLayout.gap + 32)
        // Unfolding replaces the 32pt folded card with open floor height immediately.
        let unfoldedLayout = PCodeOverviewLayout(
            viewport: CGSize(width: 900, height: 400),
            heights: [160, PCodeOverviewLayout.floor],
            folded: [false, false],
            focus: nil)
        #expect(unfoldedLayout.frame(at: 1).height == PCodeOverviewLayout.floor)
    }
}
