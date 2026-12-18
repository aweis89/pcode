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

    @Test func firstDelegationOpensWithInspectorShutButHistoryDoesNot() {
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
        #expect(overview.mode == .docked)
        #expect(overview.cards(in: store.agents).map(\.id) == ["first"])
        pane.applyInspectorEvent(delegate("second"))
        store.updateWorkerState(callID: "first", status: .waiting, pendingQuestion: "Which format?")
        store.updateWorkerState(callID: "second", status: .completed)
        #expect(overview.cards(in: store.agents).map(\.id) == ["first", "second"])
        pane.inspectorState.openSource()
        pane.showAgentOverview(callID: "old")
        #expect(pane.inspectorState.isOpen) // A side-by-side file stays visible.
        #expect(overview.focusedID == "old")
        #expect(overview.cards(in: store.agents).map(\.id) == ["old", "first", "second"])
        overview.inspectorOverlays = true
        pane.showAgentOverview()
        #expect(!pane.inspectorState.isOpen)
        #expect(overview.focusedID == nil)
        #expect(overview.cards(in: store.agents).map(\.id) == ["first", "second"])
        pane.applyInspectorEvent(.turnEnded(status: .complete))
        #expect(overview.mode == .docked)
        pane.applyInspectorEvent(.turnStarted(prompt: "New topic", isSide: false, runID: "c"))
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
        store.overview.input(for: "one").draft = "Check edge cases"
        store.overview.collapse()
        store.apply(delegate("two"))
        #expect(store.overview.mode == .collapsed)
        #expect(store.overview.input(for: "one").draft == "Check edge cases")
        #expect(store.overview.input(for: "two").draft.isEmpty)
        store.apply(.turnEnded(status: .complete))
        #expect(store.overview.input(for: "one").draft.isEmpty)
        store.apply(.turnStarted(prompt: "Next", isSide: false, runID: "b"))
        #expect(store.overview.mode == .hidden)
        store.apply(delegate("three"))
        #expect(store.overview.mode == .collapsed)
        other.apply(delegate("other"))
        #expect(other.overview.mode == .docked)
        store.overview.open(callID: "three")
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
        #expect(state.mode == .docked) // Automatic fallback is the bar.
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
        #expect(state.mode == .docked)
    }

    @Test func explicitRequestInShortWindowExpandsInsteadOfOnlyShowingTheBar() {
        let state = PCodeAgentOverviewState()
        state.canDock = false
        state.workersChanged([PCodeInspectorAgentItem(id: "w", role: "Check")])
        #expect(state.mode == .docked)
        state.open(callID: "w")
        #expect(state.mode == .expanded)
        state.collapse()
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
            actions: PCodeInspectorActions(), theme: .make(background: .black, foreground: .white), sessionDirectory: nil))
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

    @Test func gridIsAlwaysTwoByTwoCellsWhateverTheTeamSize() {
        let viewport = CGSize(width: 1100, height: 600)
        let cell = CGSize(width: 545, height: 295)
        // One, two, odd or even: every card is the same quarter of the grid, and a short
        // last row leaves its second cell empty instead of widening the odd card.
        for count in 1...9 {
            let layout = PCodeOverviewLayout(viewport: viewport, count: count)
            #expect(layout.columns == 2)
            #expect(layout.cardSize == cell)
            for index in 0..<count {
                #expect(layout.frame(at: index).size == cell)
                #expect(layout.frame(at: index).minX == (index.isMultiple(of: 2) ? 0 : 555))
            }
        }
        let four = PCodeOverviewLayout(viewport: viewport, count: 4)
        #expect(four.frame(at: 3).maxX == 1100)
        #expect(four.frame(at: 3).maxY == 600)
        #expect(four.contentSize == viewport)
        #expect(!four.frame(at: 1).intersects(four.frame(at: 3)))
        #expect(PCodeOverviewLayout(viewport: viewport, count: 1).contentSize == viewport)
        // Past four, rows keep their size and the rest scrolls.
        let many = PCodeOverviewLayout(viewport: viewport, count: 9)
        #expect(many.rows == 5)
        #expect(many.frame(at: 8) == CGRect(x: 0, y: 4 * 305, width: 545, height: 295))
        #expect(many.contentSize.height > viewport.height)
        // A short tray keeps rows readable and scrolls instead of squeezing them.
        let short = PCodeOverviewLayout(viewport: CGSize(width: 800, height: 200), count: 4)
        #expect(short.cardSize.height == PCodeOverviewLayout.minimumRowHeight)
        #expect(short.contentSize.height > 200)
        let wide = PCodeOverviewLayout(viewport: CGSize(width: 1180, height: 300), count: 5)
        let zoom = PCodeOverviewLayout(viewport: wide.viewport, count: 5, focus: 4)
        #expect(zoom.frame(at: 4) == CGRect(origin: .zero, size: wide.viewport))
        #expect(zoom.contentSize == wide.viewport)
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
        let shell = PCodeAgentOverviewSize(height: 800, shell: true, fraction: 1.2)
        #expect(shell.docked == 500)
        let short = PCodeAgentOverviewSize(height: 450, shell: false, fraction: 0.4)
        #expect(short.visibleHeight(.docked) == PCodeAgentOverviewSize.bar)
        #expect(short.visibleHeight(.expanded) == 450)
    }

    @Test func scrollingDownPastTheComposerPullsTheCollapsedDrawerOpen() {
        let distance: CGFloat = 300
        func step(_ pull: inout PCodeAgentOverviewPull, _ phase: NSEvent.Phase, momentum: NSEvent.Phase = [],
                  dx: CGFloat = 0, dy: CGFloat, at time: TimeInterval,
                  region: PCodeAgentOverviewPull.Region = .composer,
                  enabled: Bool = true) -> PCodeAgentOverviewPull.Action {
            pull.step(phase: phase, momentumPhase: momentum, dx: dx, dy: dy, time: time,
                      region: region, enabled: enabled, distance: distance)
        }

        // A slow pull past the threshold docks it; the tray tracks the fingers with resistance.
        var pull = PCodeAgentOverviewPull()
        #expect(step(&pull, .mayBegin, dy: 0, at: 0) == .pass)
        #expect(step(&pull, .began, dy: 0, at: 0.01) == .hold)
        var shown: [CGFloat] = []
        for i in 1...12 {
            guard case .track(let reveal) = step(&pull, .changed, dy: -15, at: 0.01 + Double(i) * 0.05)
            else { Issue.record("expected tracking"); return }
            shown.append(reveal)
        }
        #expect(shown == shown.sorted())
        #expect(shown.last! < 180 && shown.last! > PCodeAgentOverviewPull.openFraction * distance)
        #expect(step(&pull, .ended, dy: 0, at: 1.0) == .open)
        // The release's momentum stays out of the transcript.
        #expect(step(&pull, [], momentum: .began, dy: -8, at: 1.01) == .swallow)
        #expect(step(&pull, [], momentum: .ended, dy: 0, at: 1.2) == .swallow)
        #expect(pull.mode == .idle)

        // A short pull springs back, also from the bar or a transcript already at its bottom.
        for region in [PCodeAgentOverviewPull.Region.composer, .bar, .transcriptAtBottom] {
            pull = PCodeAgentOverviewPull()
            #expect(step(&pull, .began, dy: -10, at: 0, region: region) != .pass)
            #expect(step(&pull, .changed, dy: -10, at: 0.05) != .pass)
            #expect(step(&pull, .ended, dy: 0, at: 0.5) == .close)
        }

        // A quick flick opens however short; flicking back down closes however far.
        pull = PCodeAgentOverviewPull()
        _ = step(&pull, .began, dy: 0, at: 0)
        _ = step(&pull, .changed, dy: -10, at: 0.01)
        _ = step(&pull, .changed, dy: -14, at: 0.02)
        #expect(step(&pull, .ended, dy: 0, at: 0.03) == .open)
        pull = PCodeAgentOverviewPull()
        _ = step(&pull, .began, dy: 0, at: 0)
        for i in 1...10 { _ = step(&pull, .changed, dy: -30, at: Double(i) * 0.05) }
        _ = step(&pull, .changed, dy: 20, at: 0.51)
        _ = step(&pull, .changed, dy: 25, at: 0.52)
        #expect(step(&pull, .ended, dy: 0, at: 0.53) == .close)

        // Momentum alone never pulls, even arriving at the bottom over the composer.
        pull = PCodeAgentOverviewPull()
        #expect(step(&pull, [], momentum: .began, dy: -20, at: 0) == .pass)
        #expect(step(&pull, [], momentum: .changed, dy: -20, at: 0.01) == .pass)
        #expect(step(&pull, [], momentum: .ended, dy: 0, at: 0.02) == .pass)
        #expect(pull.mode == .idle)

        // Not while docked/expanded/without cards, nor from a transcript scrolled up.
        pull = PCodeAgentOverviewPull()
        #expect(step(&pull, .began, dy: -5, at: 0, enabled: false) == .pass)
        #expect(step(&pull, .changed, dy: -50, at: 0.05, enabled: false) == .pass)
        #expect(step(&pull, .ended, dy: 0, at: 0.1, enabled: false) == .pass)
        #expect(step(&pull, .began, dy: -5, at: 1, region: .outside) == .pass)
        #expect(step(&pull, .changed, dy: -50, at: 1.05) == .pass)
        #expect(step(&pull, .ended, dy: 0, at: 1.1) == .pass)

        // Scrolling up (or sideways) hands the held start back and lets the rest through.
        pull = PCodeAgentOverviewPull()
        #expect(step(&pull, .began, dy: 0, at: 0) == .hold)
        #expect(step(&pull, .changed, dy: 6, at: 0.01) == .flushAndPass)
        #expect(step(&pull, .changed, dy: -40, at: 0.02) == .pass)
        #expect(step(&pull, .ended, dy: 0, at: 0.03) == .pass)
        pull = PCodeAgentOverviewPull()
        #expect(step(&pull, .began, dx: 8, dy: -2, at: 0) == .flushAndPass)
        #expect(pull.mode == .ignoring)

        // Legacy mouse wheels are ignored.
        pull = PCodeAgentOverviewPull()
        #expect(step(&pull, [], dy: -30, at: 0) == .pass)
        #expect(pull.mode == .idle)

        // The drawer stopping being pullable mid-gesture lets the rest through.
        pull = PCodeAgentOverviewPull()
        _ = step(&pull, .began, dy: -10, at: 0)
        pull.abandon()
        #expect(step(&pull, .changed, dy: -10, at: 0.05) == .pass)
        // Docking disables the drawer before the release's momentum arrives; keep swallowing it.
        pull = PCodeAgentOverviewPull()
        _ = step(&pull, .began, dy: 0, at: 0)
        _ = step(&pull, .changed, dy: -10, at: 0.01)
        _ = step(&pull, .changed, dy: -14, at: 0.02)
        #expect(step(&pull, .ended, dy: 0, at: 0.03) == .open)
        pull.abandon()
        #expect(step(&pull, [], momentum: .changed, dy: -8, at: 0.05) == .swallow)
        // A stationary event before the first movement keeps the held start.
        pull = PCodeAgentOverviewPull()
        #expect(step(&pull, .began, dy: 0, at: 0) == .hold)
        #expect(step(&pull, .stationary, dy: 0, at: 0.01) == .hold)
        #expect(step(&pull, .changed, dy: 6, at: 0.02) == .flushAndPass)

        // Resistance never passes the docked height.
        #expect(PCodeAgentOverviewPull.reveal(pull: 10_000, distance: distance) <= distance)
        #expect(PCodeAgentOverviewPull.reveal(pull: -5, distance: distance) == 0)
    }
}
