import AppKit
import SwiftUI
import Testing
@testable import Pcode

/// The row above the editor gives up detail instead of pushing past the composer card.
struct ComposerStripFitTests {
    typealias Density = ComposerStripDensity

    @Test func detailLeavesInOrderAndWhatNeedsAttentionStays() {
        #expect(Density.allCases == Density.allCases.sorted())
        #expect(Density.allCases.filter(\.showsLabels) == [.full])
        #expect(Density.allCases.filter(\.showsThinking) == [.full, .compact])
        // Jobs outlast the settings-like pills, then leave unless they need the user.
        for density in Density.allCases {
            #expect(density.showsJobs(failed: true))
            #expect(density.showsMCP(needsAttention: true) && density.showsSide(active: true))
            #expect(density.showsContext(fill: 0.8))
        }
        #expect(!Density.minimal.showsJobs(failed: false) && Density.snug.showsJobs(failed: false))
        #expect(!Density.snug.showsContext(fill: nil) && Density.tight.showsContext(fill: 0.1))
        #expect(!Density.snug.showsSide(active: false) && Density.tight.showsSide(active: false))
        #expect(!Density.snug.showsStopClock && Density.tight.showsStopClock && Density.snug.showsStopWord)
        // Anything that can leave the row does so only where there is a menu to hold it.
        let withoutMCP = Density.allCases.filter { !$0.showsMCP(needsAttention: false) }
        #expect(withoutMCP == Density.allCases.filter(\.hasOverflow))
        #expect(NativeSessionPaneContent.compactContextLabel("112.1k/?") == "112.1k")
        #expect(NativeSessionPaneContent.compactContextLabel("42k/200k") == "42k")
    }

    private final class Probe {
        var width: CGFloat = 0
        var density: Density?
    }

    /// Lays out the busy strip from a running Peek (model, effort, jobs, plan, MCP, Side,
    /// context, Thinking, Stop) in `width` points.
    @MainActor private func layOut(
        _ width: CGFloat, model: String = "claude:claude-opus-5-6", cacheNote: String = "", queued: Int = 0,
        thenResizeTo resized: CGFloat? = nil
    ) -> (probe: Probe, anchors: [FloatingAnchorView], resizedAnchors: [FloatingAnchorView]) {
        let dir = FileManager.default.temporaryDirectory.path
        let session = ComposerSession(
            directory: dir, resumeSessionID: nil, launchHostID: "deadbeef", existingHostID: "deadbeef")
        defer { session.stop() }
        let pane = SessionPane(composer: session, directory: dir, sessionID: "strip-fit")
        for id in ["a", "b"] {
            pane.agentsStore.apply(.toolStarted(callID: id, parentCallID: "", name: "delegate_task",
                detail: "Review", command: "", purpose: "Review"))
        }
        let status = ComposerStatus(
            busy: true, phase: "Waiting on command", sendMode: "steering", sendModeOnce: false, starting: false,
            steeringPending: 0, queued: queued, jobs: 2, btwRunning: 0, btwReady: 0, cacheNote: cacheNote)
        let tasks = (1...5).map {
            PlanItem(id: "\($0)", content: "Step", status: $0 < 5 ? "completed" : "in_progress", activeForm: "", size: nil)
        }
        let mcp = MCPState(servers: ["docs", "mail"].map { MCPServerState(name: $0, enabled: true) })
        let probe = Probe()
        let strip = ComposerStripFit {
            HStack(spacing: 4) {
                ModelEffortRow(
                    session: session, heading: pane.headingSight, model: model, team: nil, effort: "medium", worker: nil,
                    rateLimitFallbackFrom: "", servedModel: "", auto: nil, interactive: true, aboveEditor: true)
                    .layoutPriority(1)
                ComposerAgentsButton(
                    pane: pane, session: session, agentsStore: pane.agentsStore, interactive: true,
                    canSwitchAgents: true, accent: .systemBlue, isDark: true, workspace: nil)
                NativeActivityStrip(
                    pane: pane, hasTitleControls: false, status: status, tasks: tasks, mcp: mcp,
                    mcpPopoverShown: .constant(false),
                    session: session, btwDrawer: session.btwDrawer, commandsStore: pane.commandsStore,
                    agentsStore: pane.agentsStore, showsThinking: true, colorScheme: .dark,
                    showsCompactStop: true, onTogglePlan: {}, onOpenJobsPill: {}, context: "112.1k/?")
            }
            .background(DensityProbe(probe: probe))
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { probe.width = $0 }
        let host = NSHostingView(rootView: strip)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 40),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        func settle() {
            for _ in 0..<4 {
                window.layoutIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
        }
        func anchors(_ view: NSView) -> [FloatingAnchorView] {
            (view as? FloatingAnchorView).map { [$0] } ?? view.subviews.flatMap(anchors)
        }
        settle()
        let first = anchors(host)
        guard let resized else { return (probe, first, []) }
        window.setContentSize(NSSize(width: resized, height: 40))
        settle()
        return (probe, first, anchors(host))
    }

    private struct DensityProbe: View {
        let probe: Probe
        @Environment(\.pcodeStripDensity) private var density

        var body: some View {
            // The hidden measuring copy settles on the same density.
            Color.clear.onChange(of: density, initial: true) { probe.density = density }
        }
    }

    @Test @MainActor func busyStripFitsEveryCardWidth() throws {
        var previous = Density.minimal
        // The composer card's row in the narrowest Peek (400pt) up to the stock card.
        for width in stride(from: 340 as CGFloat, through: 720, by: 20) {
            let probe = layOut(width).probe
            #expect(probe.width > 0 && probe.width <= width + 0.5, "\(probe.width) in \(width)")
            let density = try #require(probe.density)
            #expect(density <= previous, "\(density) at \(width) is tighter than at a narrower width")
            previous = density
        }
        #expect(previous < .minimal)
        #expect(layOut(1100).probe.density == .full)
    }

    @Test @MainActor func longNamesTruncateBeforeTheRowOverflows() {
        for width in [340, 420, 600] as [CGFloat] {
            let probe = layOut(
                width, model: "google-cloud:gemini-4-carbon-extended-thinking-preview-latest",
                cacheNote: "Prompt cache expired, the next turn re-reads everything", queued: 2).probe
            #expect(probe.width <= width + 0.5, "\(probe.width) in \(width)")
        }
    }

    /// The Stop button's clock is an AppKit view that widens by itself (`9s` to `24m 45s`),
    /// which doesn't make the row measure again. Its density must already allow for it.
    @Test @MainActor func rowStillFitsOnceTheClockGrows() {
        for width in stride(from: 150 as CGFloat, through: 300, by: 10) {
            let probe = Probe()
            let strip = ComposerStripFit {
                HStack(spacing: 4) {
                    StripDensityReader { Color.gray.frame(width: 140 - 30 * CGFloat($0.rawValue), height: 10) }
                    StripStopButton(help: "Stop", startedAt: Date()) {}
                }
                .fixedSize()
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { probe.width = $0 }
            let host = NSHostingView(rootView: strip)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 40),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = host
            func settle() {
                for _ in 0..<4 {
                    window.layoutIfNeeded()
                    RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                }
            }
            func clocks(_ view: NSView) -> [ElapsedLabelNSView] {
                (view as? ElapsedLabelNSView).map { [$0] } ?? view.subviews.flatMap(clocks)
            }
            settle()
            for clock in clocks(host) { clock.refreshText(at: Date().addingTimeInterval(24 * 60 + 45)) }
            settle()
            #expect(probe.width > 0 && probe.width <= width + 0.5, "\(probe.width) in \(width)")
        }
    }

    /// Each popover hangs from one anchor. A second one, from a density that isn't on
    /// screen, would open the same card twice.
    @Test @MainActor func onlyTheChosenDensityMountsPopoverAnchors() {
        #expect(layOut(1100).anchors.count == 2)  // model and effort, MCP
        #expect(layOut(360).anchors.count == 3)  // and the overflow menu's two: MCP, context limit
    }

    /// An open popover hangs from its anchor view: replacing it closes the card and loses
    /// whatever was typed there.
    @Test @MainActor func popoverAnchorsSurviveADensityChange() {
        let result = layOut(1100, thenResizeTo: 320)
        #expect(result.probe.density == .minimal)
        let kept = result.anchors.filter { anchor in result.resizedAnchors.contains { $0 === anchor } }
        #expect(kept.count == 1)  // model and effort; MCP's moves to the overflow menu
    }

    @Test @MainActor func draftBadgesAndSendModeCompactInNarrowSplits() {
        #expect(ComposerUnknownCommandBadge.label(excluded: false, density: .full) == "Unknown command")
        #expect(ComposerUnknownCommandBadge.label(excluded: true, density: .full) == "Not available here")
        #expect(ComposerUnknownCommandBadge.label(excluded: false, density: .compact) == "Unknown")
        #expect(ComposerUnknownCommandBadge.label(excluded: true, density: .tight) == "Unavailable")
        #expect(ComposerUnknownCommandBadge.label(excluded: false, density: .snug) == nil)
        #expect(ComposerUnknownCommandBadge.label(excluded: true, density: .minimal) == nil)

        #expect(NativeSessionPaneContent.sendModeLabel(mode: "interrupt", once: true, density: .full)
            == "interrupt (once)")
        #expect(NativeSessionPaneContent.sendModeLabel(mode: "interrupt", once: true, density: .compact)
            == "interrupt 1×")
        #expect(NativeSessionPaneContent.sendModeLabel(mode: "queue", once: false, density: .tight) == "queue")
        #expect(NativeSessionPaneContent.sendModeLabel(mode: "interrupt", once: true, density: .snug) == nil)
        #expect(NativeSessionPaneContent.sendModeLabel(mode: "queue", once: false, density: .minimal) == nil)

        // Unknown command badge shrinks inside ComposerStripFit when a split is narrow.
        let draftCommand = ComposerDraftCommand()
        draftCommand.word = "/nonexistent"
        let catalog = CommandCatalog(snapshot: .init())
        let probe = Probe()
        let strip = ComposerStripFit {
            HStack(spacing: 4) {
                Color.clear.frame(width: 240, height: 14)
                ComposerUnknownCommandBadge(draft: draftCommand, catalog: catalog, isDark: true)
            }
            .background(DensityProbe(probe: probe))
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { probe.width = $0 }
        let host = NSHostingView(rootView: strip)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 40),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        for _ in 0..<4 {
            window.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        #expect(probe.width > 0 && probe.width <= 320.5)
        #expect(probe.density != .full)
    }

    @Test @MainActor func adaptiveActionRowStacksAndWrapsInNarrowSplits() {
        func measure(width: CGFloat) -> CGSize {
            let view = AdaptiveActionRowLayout(horizontalSpacing: 10, verticalSpacing: 8, minLeadingWidth: 160) {
                Text("Sign-in expired. Refresh credentials to continue from the last checkpoint.")
                    .font(.system(size: 12))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                ChipFlowLayout(spacing: 6) {
                    Button("Sign in & Continue") {}.buttonStyle(.bordered).controlSize(.small).fixedSize()
                    Button("Continue") {}.buttonStyle(.bordered).controlSize(.small).fixedSize()
                    Button("Dismiss") {}.buttonStyle(.bordered).controlSize(.small).fixedSize()
                }
            }
            .frame(width: width)
            let host = NSHostingView(rootView: view)
            return host.fittingSize
        }

        let wide = measure(width: 640)
        let narrow = measure(width: 240)
        #expect(wide.width <= 640.5)
        #expect(narrow.width <= 240.5)
        #expect(narrow.height > wide.height)
    }
}
