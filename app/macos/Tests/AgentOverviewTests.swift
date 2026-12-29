import AppKit
import Combine
import SwiftUI
import Testing
@testable import Pcode

@MainActor
struct AgentOverviewTests {
    private func delegate(_ id: String) -> HostEvent {
        .toolStarted(callID: id, parentCallID: "", name: "delegate_task", detail: "Review",
                     command: "", purpose: "check the changes")
    }

    @Test func liveDelegationStaysHiddenUntilExplicitlyOpened() {
        let dir = FileManager.default.temporaryDirectory.path
        let session = ComposerSession(directory: dir, resumeSessionID: nil,
                                           launchHostID: "deadbeef", existingHostID: "deadbeef")
        defer { session.stop() }
        let pane = SessionPane(composer: session, directory: dir, sessionID: "overview")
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
        #expect(overview.pinnedID == "old")
        #expect(overview.scrollRequest?.id == "old")
        // Live workers stay ahead of finished ones (creation order within each group).
        #expect(overview.cards(in: store.agents).map(\.id) == ["first", "old", "second"])
        overview.inspectorOverlays = true
        pane.showAgentOverview()
        #expect(!pane.inspectorState.isOpen)
        #expect(overview.pinnedID == nil)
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
        let session = ComposerSession(directory: dir, resumeSessionID: nil,
                                           launchHostID: "deadbeef", existingHostID: "deadbeef")
        defer { session.stop() }
        let pane = SessionPane(composer: session, directory: dir, sessionID: "search")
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
        let store = InspectorAgentsStore()
        let other = InspectorAgentsStore()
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
        #expect(store.overview.pinnedID == "three")
        store.apply(.conversationReset)
        #expect(store.overview.mode == .hidden)
        #expect(store.overview.pinnedID == nil)
        #expect(store.overview.scrollRequest == nil)
    }

    @Test func returningToACompletedTeamKeepsPinnedWorkerUntilANewMainTurn() {
        let store = InspectorAgentsStore()
        let start = HostEvent.turnStarted(prompt: "Check", isSide: false, runID: "")
        let team = [start, delegate("a"), delegate("b"), HostEvent.turnEnded(status: .complete)]
        for event in team { store.apply(event) }
        store.overview.open(callID: "b")
        store.overview.toggleExpanded()
        store.coalescingRebuilds {
            store.apply(.history([]))
            for event in team { store.apply(event) }
        }
        #expect(store.overview.mode == .expanded)
        #expect(store.overview.pinnedID == "b")

        // The host advanced while away. Even an identical prompt is a new turn.
        store.coalescingRebuilds {
            store.apply(.history(team))
            store.apply(start)
        }
        #expect(store.overview.mode == .hidden)
        #expect(store.overview.pinnedID == nil)
    }

    @Test func promotedOverviewUsesFirstMeasurementOnlyForExplicitOpen() {
        let state = AgentOverviewState()
        state.workersChanged([InspectorAgentItem(id: "w", role: "Check")])
        state.canDock = false
        #expect(state.mode == .hidden)
        state.canDock = nil
        state.open(callID: "w")
        state.canDock = false
        #expect(state.mode == .expanded)
        #expect(state.pinnedID == "w")
        state.toggleExpanded()
        state.canDock = nil
        state.open()
        state.canDock = true
        state.canDock = false // A later resize must not expand the grid on its own.
        #expect(state.mode == .collapsed)
    }

    @Test func explicitRequestInShortWindowExpandsAndRestoresMain() {
        let state = AgentOverviewState()
        state.canDock = false
        state.workersChanged([InspectorAgentItem(id: "w", role: "Check")])
        #expect(state.mode == .hidden)
        state.open(callID: "w")
        #expect(state.mode == .expanded)
        state.toggleExpanded()
        #expect(state.mode == .collapsed)
        state.toggleExpanded()
        state.toggleExpanded()
        #expect(state.mode == .collapsed)
    }

    @Test func threadsMountOnlyTheSelectedComposerAndKeepPinAndDraft() async throws {
        let store = InspectorAgentsStore()
        for id in ["a", "b"] {
            store.apply(delegate(id))
            store.updateWorkerState(callID: id, workerID: id, status: .waiting, pendingQuestion: "Continue?")
        }
        let state = store.overview
        state.open(callID: "a")
        state.input(for: "b").draft = "Yes"
        state.threadID = "b"
        let host = NSHostingView(rootView: AgentThreads(store: store, selected: "b",
            actions: InspectorActions(), theme: .make(background: .black, foreground: .white), sessionDirectory: nil,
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
        #expect(state.pinnedID == "a")
        #expect(state.input(for: "b").draft == "Yes")
    }

    @Test func scrollingGridScrollsToRequestedWorkerWithoutHidingSiblings() async throws {
        let store = InspectorAgentsStore()
        for id in ["a", "b", "c"] {
            store.apply(delegate(id))
            store.apply(.childText(callID: id, text: "Reviewing \(id)", thinking: false, start: true))
        }
        let team = store.overview.cards(in: store.agents)
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        var handledNonces: [UUID] = []
        func grid(target: OverviewScrollTarget<String>?, folded: Set<String> = []) -> some View {
            OverviewGrid(
                items: team,
                foldedIDs: folded,
                scrollTarget: target,
                onScrollHandled: { nonce in
                    handledNonces.append(nonce)
                    store.overview.consumeScrollRequest(nonce)
                }
            ) { agent in
                EventTranscriptView(feed: store.streamFeed(for: agent.id), theme: theme)
            }
        }
        let host = NSHostingView(rootView: grid(target: nil))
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
        func transcripts(_ view: NSView) -> [EventTranscriptHostView] {
            if let child = view as? EventTranscriptHostView { return [child] }
            return view.subviews.flatMap(transcripts)
        }
        try await layout { transcripts(host).count == 3 && transcripts(host).allSatisfy { $0.bounds.height == OverviewLayout.minimumRowHeight } }
        func transcript(_ id: String, in root: NSView = host) -> EventTranscriptHostView? {
            transcripts(root).first { $0.driver.feedID == store.streamFeed(for: id).id }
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
        func isVisible(_ id: String, in root: NSView) -> Bool {
            guard let child = transcript(id, in: root),
                  let outer = child.enclosingScrollView,
                  let doc = outer.documentView else { return false }
            let rect = doc.convert(child.bounds, from: child)
            return outer.documentVisibleRect.insetBy(dx: -1, dy: -1).contains(rect)
        }
        #expect(document.bounds.height > scroll.contentSize.height)
        #expect(visible(first))
        #expect(!visible(third))
        // The scroll view inside the card hands edge gestures to this outer grid.
        #expect(first.scrollView.forwardsEdgeScrollToOuter)
        #expect(first.scrollView.superview?.enclosingScrollView === scroll)
        // With a row out of view, a gesture over a card's own scroller moves the grid.
        func router(_ view: NSView) -> OverviewScrollRouter.RouterView? {
            (view as? OverviewScrollRouter.RouterView) ?? view.subviews.lazy.compactMap(router).first
        }
        let wheel = try #require(router(host))
        func overCard(_ child: NSView) -> NSPoint {
            child.convert(NSPoint(x: child.bounds.midX, y: child.bounds.midY), to: nil)
        }
        #expect(wheel.gridScrollView(at: overCard(first)) === scroll)

        // A scroll target reveals an off-screen worker while keeping all siblings mounted,
        // and consumes the request so a later remount (e.g. session switch) does not replay it.
        store.overview.open(callID: "c")
        let firstTarget = try #require(store.overview.scrollRequest)
        host.rootView = grid(target: firstTarget)
        try await layout { visible(third) && store.overview.scrollRequest == nil }
        #expect(transcripts(host).count == 3)
        #expect(transcripts(host).contains { $0 === third })
        #expect(third.bounds.height == OverviewLayout.minimumRowHeight)
        #expect(visible(third))
        #expect(handledNonces.contains(firstTarget.nonce))
        #expect(store.overview.scrollRequest == nil)

        // Remounting after consumption starts at the top instead of replaying the old scroll.
        let remountHost = NSHostingView(rootView: grid(target: store.overview.scrollRequest))
        window.contentView = remountHost
        try await layout { isVisible("a", in: remountHost) }
        #expect(isVisible("a", in: remountHost))
        #expect(!isVisible("c", in: remountHost))

        // Repeated requests for the same worker scroll back after the reader scrolls away.
        window.contentView = host
        document.scrollToVisible(document.convert(first.bounds, from: first))
        try await layout { visible(first) && !visible(third) }
        host.rootView = grid(target: OverviewScrollTarget(id: "c"))
        try await layout { visible(third) }
        #expect(visible(third))

        // A freshly mounted grid opened with a target scrolls to it after first measurement.
        let freshHost = NSHostingView(rootView: grid(target: OverviewScrollTarget(id: "c")))
        window.contentView = freshHost
        try await layout { isVisible("c", in: freshHost) }
        #expect(isVisible("c", in: freshHost))

        // Unfolding a folded card that causes overflow scrolls the newly opened card into view.
        let unfoldHost = NSHostingView(rootView: grid(target: nil, folded: ["b", "c"]))
        window.contentView = unfoldHost
        try await layout { transcripts(unfoldHost).count == 3 && isVisible("a", in: unfoldHost) }
        unfoldHost.rootView = grid(target: OverviewScrollTarget(id: "c"), folded: [])
        try await layout {
            guard let card = transcript("c", in: unfoldHost) else { return false }
            return card.bounds.height == OverviewLayout.minimumRowHeight && isVisible("c", in: unfoldHost)
        }
        #expect(isVisible("c", in: unfoldHost))
    }

    @Test func openCardsTileTheViewportEvenly() {
        func layout(_ size: CGSize, open: Int, folded: Int = 0) -> OverviewLayout {
            OverviewLayout(
                viewport: size,
                folded: Array(repeating: false, count: open) + Array(repeating: true, count: folded))
        }
        let wide = CGSize(width: 960, height: 600)

        // Neighbours share one height and reach the bottom of the tray.
        let two = layout(wide, open: 2)
        #expect(two.frame(at: 0) == CGRect(x: 0, y: 0, width: 475, height: 600))
        #expect(two.frame(at: 1) == CGRect(x: 485, y: 0, width: 475, height: 600))
        #expect(two.contentSize == wide)

        let three = layout(wide, open: 3)
        #expect(three.columns == 3)
        #expect(three.rows == 1)
        #expect(three.frame(at: 2).maxX == 960)

        // On a narrower pane, 3 cards lay out 2 + 1 with the 3rd spanning full width.
        let narrow = layout(CGSize(width: 620, height: 400), open: 3)
        #expect(narrow.columns == 2)
        #expect(narrow.frame(at: 2) == CGRect(x: 0, y: 205, width: 620, height: 195))

        let four = layout(wide, open: 4)
        #expect(four.columns == 2)
        #expect(four.frame(at: 3) == CGRect(x: 485, y: 305, width: 475, height: 295))

        let five = layout(wide, open: 5)
        #expect(five.columns == 3)
        #expect(five.frame(at: 3).width == 475)
        #expect(five.frame(at: 4).maxX == 960)

        // Finished cards form a strip along the bottom, capped at maximumCardWidth and centered.
        let mixed = layout(wide, open: 2, folded: 1)
        #expect(mixed.frame(at: 0).height == 558)
        #expect(mixed.frame(at: 2) == CGRect(x: 100, y: 568, width: OverviewLayout.maximumCardWidth, height: OverviewLayout.foldedHeight))
        #expect(mixed.contentSize.height == 600)

        // With nothing open, folded cards stay compact at the top.
        #expect(layout(wide, open: 0, folded: 2).contentSize.height == OverviewLayout.foldedHeight)

        // Past readable row height, rows keep minimumRowHeight and the grid scrolls.
        let many = layout(CGSize(width: 960, height: 350), open: 9)
        #expect(many.rows == 3)
        #expect(many.frame(at: 0).height == OverviewLayout.minimumRowHeight)
        #expect(many.contentSize.height > 350)
    }

    @Test func largeViewportsCapAndCenterAllRows() {
        let ultraWide = CGSize(width: 2400, height: 1200)
        let cap = OverviewLayout.maximumCardWidth
        let gap = OverviewLayout.gap

        // 1 open + 1 folded: both cap to 760pt and share centered edges.
        let oneAndOne = OverviewLayout(viewport: ultraWide, folded: [false, true])
        #expect(oneAndOne.frame(at: 0).width == cap)
        #expect(oneAndOne.frame(at: 0).midX == 1200)
        #expect(oneAndOne.frame(at: 1).minX == oneAndOne.frame(at: 0).minX)
        #expect(oneAndOne.frame(at: 1).width == cap)

        // 5 open (3 + 2): row 1 is 3×760, row 2 is 2×760 centered.
        let five = OverviewLayout(viewport: ultraWide, folded: Array(repeating: false, count: 5))
        #expect(five.frame(at: 0).width == cap)
        #expect(five.frame(at: 3).width == cap)
        #expect(five.frame(at: 4).width == cap)
        let twoWidth = 2 * cap + gap
        #expect(five.frame(at: 3).minX == (2400 - twoWidth) / 2)
        #expect(five.frame(at: 4).maxX == 2400 - (2400 - twoWidth) / 2)

        // 7 open (3 + 3 + 1): last single card caps at 760pt and centers.
        let seven = OverviewLayout(viewport: ultraWide, folded: Array(repeating: false, count: 7))
        #expect(seven.frame(at: 6).width == cap)
        #expect(seven.frame(at: 6).midX == 1200)

        // 3 open + 1 folded: single folded bar caps at 760pt and centers.
        let threeAndFolded = OverviewLayout(viewport: ultraWide, folded: [false, false, false, true])
        #expect(threeAndFolded.frame(at: 0).width == cap)
        #expect(threeAndFolded.frame(at: 3).width == cap)
        #expect(threeAndFolded.frame(at: 3).midX == 1200)
    }

    @Test func finishedCardsFoldWhileOthersRunAndComposerHidesByDefaultWhenDocked() {
        let state = AgentOverviewState()
        let live = InspectorAgentItem(id: "live", role: "Run", status: .running, createdSequence: 2)
        let done = InspectorAgentItem(id: "done", role: "Done", status: .completed, createdSequence: 1)
        state.workersChanged([done, live])
        state.open()
        #expect(state.mode == .docked)
        #expect(state.hidesComposerWhenDocked)
        let ordered = state.cards(in: [done, live])
        #expect(ordered.map(\.id) == ["live", "done"])
        #expect(state.folded(live) == nil)
        #expect(state.folded(done) == true)

        // Manual unfold sticks until the worker is gone or starts running again, and requests scroll.
        state.setFolded("done", false)
        #expect(state.folded(done) == false)
        #expect(state.scrollRequest?.id == "done")

        // Opening an active worker with unfoldFinished: false does not prevent it from folding on completion.
        state.open(callID: "live", unfoldFinished: false)
        #expect(state.scrollRequest?.id == "live")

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
            InspectorAgentItem(id: "done", role: "Done", status: .completed, createdSequence: 1),
            InspectorAgentItem(id: "live", role: "Run", status: .completed, createdSequence: 2),
        ]
        state.workersChanged(bothDone)
        #expect(state.folded(bothDone[0]) == false)
        #expect(state.folded(bothDone[1]) == true)
        state.open(callID: "live", unfoldFinished: true)
        #expect(state.folded(bothDone[1]) == false)
        #expect(state.scrollRequest?.id == "live")
    }

    @Test func scrollRouterHoldsUndecidedGesturesAndRoutesCleanly() {
        var router = OverviewScrollRouter.State()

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
        let tall = AgentOverviewSize(height: 1000, shell: false, fraction: 0.4)
        #expect(tall.visibleHeight(.docked) == 400)
        #expect(tall.visibleHeight(.expanded) == 1000)
        #expect(tall.visibleHeight(.hidden) == 0)
        #expect(tall.visibleHeight(.collapsed) == 0)
        #expect(tall.dragged(from: 400, by: 500) == AgentOverviewSize.minimum)
        #expect(tall.dragged(from: 400, by: -500) == tall.maximum)
        let resized = tall.dragged(from: 400, by: -120)
        let reopened = AgentOverviewSize(height: tall.height, shell: false, fraction: resized / tall.height)
        #expect(reopened.visibleHeight(.docked) == 520)

        let shell = AgentOverviewSize(height: 800, shell: true, fraction: 1.2)
        #expect(shell.docked == 500)
        let hiddenComposer = AgentOverviewSize(height: 800, shell: false, fraction: 1.2, composerHidden: true)
        #expect(hiddenComposer.maximum == 660)
        // Short panes (320..<392) never flip `fits` across the composer toggle, so clicking
        // Composer cannot collapse the docked tray or poison `canDock`.
        for h: CGFloat in [320, 360, 391] {
            let shown = AgentOverviewSize(height: h, shell: false, fraction: 0.5, composerHidden: false)
            let hidden = AgentOverviewSize(height: h, shell: false, fraction: 0.5, composerHidden: true)
            #expect(!shown.fits)
            #expect(!hidden.fits)
            #expect(shown.visibleHeight(.docked) == 0)
            #expect(hidden.visibleHeight(.docked) == 0)
        }
        let borderShown = AgentOverviewSize(height: 392, shell: false, fraction: 0.5, composerHidden: false)
        let borderHidden = AgentOverviewSize(height: 392, shell: false, fraction: 0.5, composerHidden: true)
        #expect(borderShown.fits && borderHidden.fits)
        #expect(borderHidden.maximum > borderShown.maximum)
    }

    @Test func dockedComposerVisibilitySyncsDraftsAndRespectsExplicitHide() {
        let state = AgentOverviewState()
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

    @Test func clickingWorkersOpensTheirCardsSideBySideAndClosesThem() {
        let dir = FileManager.default.temporaryDirectory.path
        let session = ComposerSession(directory: dir, resumeSessionID: nil,
                                           launchHostID: "deadbeef", existingHostID: "deadbeef")
        defer { session.stop() }
        let pane = SessionPane(composer: session, directory: dir, sessionID: "cards")
        let store = pane.agentsStore
        let overview = store.overview
        func shown() -> [String] { overview.cards(in: store.agents).map(\.id) }
        pane.applyInspectorEvent(.turnStarted(prompt: "Run", isSide: false, runID: "1"))
        for id in ["a", "b", "c"] { pane.applyInspectorEvent(delegate(id)) }

        #expect(!pane.toggleAgentCard("ghost", in: nil))
        #expect(overview.mode == .hidden)

        #expect(pane.toggleAgentCard("b", in: nil))
        overview.canDock = true
        #expect(overview.mode == .docked && shown() == ["b"])
        _ = pane.toggleAgentCard("a", in: nil)
        #expect(shown() == ["b", "a"])

        // A worker that finishes keeps its place and stays readable.
        store.updateWorkerState(callID: "b", status: .completed)
        #expect(shown() == ["b", "a"])
        #expect(overview.folded(store.agent(for: "b")!) == nil)

        _ = pane.toggleAgentCard("b", in: nil)
        #expect(shown() == ["a"] && overview.mode == .docked)
        _ = pane.toggleAgentCard("a", in: nil)
        #expect(overview.mode == .collapsed && overview.picked == nil)

        // Putting a card away leaves the Inspector alone; opening one makes room.
        _ = pane.toggleAgentCard("a", in: nil)
        pane.inspectorState.selectTab(.activity)
        #expect(pane.inspectorState.isOpen)
        _ = pane.toggleAgentCard("a", in: nil)
        #expect(overview.mode == .collapsed && pane.inspectorState.isOpen)
        _ = pane.toggleAgentCard("a", in: nil)
        #expect(!pane.inspectorState.isOpen)
        overview.collapse()

        // Opening the team shows everyone, and a click there only brings a worker up.
        pane.showAgentOverview()
        _ = pane.toggleAgentCard("b", in: nil)
        #expect(Set(shown()) == ["a", "b", "c"] && overview.pinnedID == "b" && overview.mode == .docked)

        // Off screen (another session is showing) the split isn't there to close a card in.
        overview.collapse()
        _ = pane.toggleAgentCard("a", in: nil)
        overview.canDock = nil
        _ = pane.toggleAgentCard("a", in: nil)
        #expect(overview.mode == .docked && shown() == ["a"])

        store.apply(.conversationReset)
        #expect(overview.mode == .hidden && overview.picked == nil)
    }

    @Test func aReportOpensItsWorkersThread() {
        let dir = FileManager.default.temporaryDirectory.path
        let session = ComposerSession(directory: dir, resumeSessionID: nil,
                                           launchHostID: "deadbeef", existingHostID: "deadbeef")
        defer { session.stop() }
        let pane = SessionPane(composer: session, directory: dir, sessionID: "thread")
        let overview = pane.agentsStore.overview
        pane.applyInspectorEvent(.turnStarted(prompt: "Run", isSide: false, runID: "1"))
        for id in ["a", "b"] { pane.applyInspectorEvent(delegate(id)) }
        #expect(!pane.showAgentThread(worker: "", in: nil) && !pane.showAgentThread(worker: "w9", in: nil))
        #expect(overview.mode == .hidden)
        #expect(pane.showAgentThread(worker: "a", in: nil))
        overview.canDock = true
        #expect(overview.threadID == "a" && overview.mode == .docked)
        var opened: Set<String> = []
        let following = overview.opened.sink { opened = $0 }
        defer { following.cancel() }
        #expect(opened.isEmpty)
        // Delegations always lead to cards, even from Threads.
        _ = pane.toggleAgentCard("b", in: nil)
        #expect(overview.threadID == nil && overview.mode == .docked && opened == ["b"])
        _ = pane.toggleAgentCard("b", in: nil)
        #expect(overview.mode == .collapsed && opened.isEmpty)
        // Repeating a link scrolls back to that exchange without closing the thread.
        for _ in 0..<2 {
            let previous = overview.threadScrollRequest?.nonce
            #expect(pane.showAgentThread(worker: "a", in: nil, messageID: "tool:m"))
            #expect(overview.threadID == "a" && opened.isEmpty && overview.mode == .docked)
            #expect(overview.threadScrollRequest?.id == "tool:m")
            #expect(overview.threadScrollRequest?.nonce != previous)
        }
        if let request = overview.threadScrollRequest {
            overview.consumeThreadScrollRequest(UUID())
            #expect(overview.threadScrollRequest == request)
            overview.consumeThreadScrollRequest(request.nonce)
            #expect(overview.threadScrollRequest == nil)
        }
        overview.openThread("a", messageID: "tool:m")
        overview.collapse()
        #expect(overview.threadScrollRequest == nil)
        overview.openThread("a", messageID: "tool:m")
        overview.threadID = "b"
        #expect(overview.threadScrollRequest == nil)
    }

    @Test func collapsePlainOpenAndWorkerRemovalClearStalePinsAndScrolls() {
        let dir = FileManager.default.temporaryDirectory.path
        let session = ComposerSession(directory: dir, resumeSessionID: nil,
                                           launchHostID: "deadbeef", existingHostID: "deadbeef")
        defer { session.stop() }
        let pane = SessionPane(composer: session, directory: dir, sessionID: "pin-clear")
        let store = pane.agentsStore
        let overview = store.overview
        pane.applyInspectorEvent(.turnStarted(prompt: "Run", isSide: false, runID: "1"))
        pane.applyInspectorEvent(delegate("active"))
        pane.applyInspectorEvent(delegate("done"))
        store.updateWorkerState(callID: "done", status: .completed)

        // Inspecting a finished worker unfolds it; inspecting an active one leaves auto-fold intact.
        pane.showAgentOverview(callID: "done")
        #expect(overview.pinnedID == "done")
        #expect(overview.scrollRequest?.id == "done")
        #expect(overview.folded(store.agent(for: "done")!) == false)

        pane.showAgentOverview(callID: "active")
        #expect(overview.pinnedID == "active")
        #expect(overview.folded(store.agent(for: "active")!) == nil)
        store.updateWorkerState(callID: "active", status: .completed)
        #expect(overview.folded(store.agent(for: "active")!) == true)

        // Collapse clears pin and pending scroll so a plain reopen does not replay an old jump.
        overview.collapse()
        #expect(overview.pinnedID == nil)
        #expect(overview.scrollRequest == nil)
        overview.open(callID: "done")
        #expect(overview.scrollRequest?.id == "done")
        overview.open()
        #expect(overview.pinnedID == nil)
        #expect(overview.scrollRequest == nil)

        // Removing the targeted worker drops its pending scroll request too.
        overview.open(callID: "ghost")
        #expect(overview.scrollRequest?.id == "ghost")
        overview.workersChanged(store.agents)
        #expect(overview.pinnedID == nil)
        #expect(overview.scrollRequest == nil)

        // Threads defaults to a waiting worker ahead of any pinned worker.
        let pinned = InspectorAgentItem(id: "pinned", role: "Done", status: .completed, createdSequence: 1)
        let waiting = InspectorAgentItem(id: "waiting", role: "Ask", status: .waiting,
                                              pendingQuestion: "Proceed?", createdSequence: 2)
        #expect(AgentOverviewState.defaultThreadID(
            cards: [pinned, waiting], waiting: [waiting], pinnedID: "pinned") == "waiting")
        #expect(AgentOverviewState.defaultThreadID(
            cards: [pinned], waiting: [], pinnedID: "pinned") == "pinned")
    }
}
