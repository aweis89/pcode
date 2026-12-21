import AppKit
import SwiftUI
import Testing
@testable import Pcode

/// The row above the editor gives up detail instead of pushing past the composer card.
struct PCodeComposerStripFitTests {
    typealias Density = PCodeComposerStripDensity

    @Test func detailLeavesInOrderAndWhatNeedsAttentionStays() {
        #expect(Density.allCases == Density.allCases.sorted())
        #expect(Density.allCases.filter(\.showsLabels) == [.full])
        #expect(Density.allCases.filter(\.showsThinking) == [.full, .compact])
        // Agents and jobs outlast the settings-like pills, then leave unless they need the user.
        for density in Density.allCases {
            #expect(density.showsJobs(failed: true) && density.showsAgents(waiting: true))
            #expect(density.showsMCP(needsAttention: true) && density.showsSide(active: true))
            #expect(density.showsContext(fill: 0.8))
        }
        #expect(!Density.minimal.showsJobs(failed: false) && !Density.minimal.showsAgents(waiting: false))
        #expect(!Density.minimal.showsContext(fill: nil) && Density.tight.showsContext(fill: 0.1))
        // Anything that can leave the row does so only where there is a menu to hold it.
        let withoutMCP = Density.allCases.filter { !$0.showsMCP(needsAttention: false) }
        #expect(withoutMCP == Density.allCases.filter(\.hasOverflow))
        #expect(PCodeNativeSessionPaneContent.compactContextLabel("112.1k/?") == "112.1k")
        #expect(PCodeNativeSessionPaneContent.compactContextLabel("42k/200k") == "42k")
    }

    private final class Probe {
        var width: CGFloat = 0
        var density: Density?
    }

    /// Lays out the busy strip from a running Peek (model, effort, jobs, plan, MCP, Side,
    /// context, Thinking, Stop) in `width` points.
    @MainActor private func layOut(
        _ width: CGFloat, model: String = "claude:claude-opus-5-6", cacheNote: String = "", queued: Int = 0
    ) -> (probe: Probe, anchors: Int) {
        let dir = FileManager.default.temporaryDirectory.path
        let session = PCodeComposerSession(
            directory: dir, resumeSessionID: nil, launchHostID: "deadbeef", existingHostID: "deadbeef")
        defer { session.stop() }
        let pane = PCodeSessionPane(composer: session, directory: dir, sessionID: "strip-fit")
        let status = PCodeComposerStatus(
            busy: true, phase: "Waiting on command", sendMode: "steering", sendModeOnce: false, starting: false,
            steeringPending: 0, queued: queued, jobs: 2, btwRunning: 0, btwReady: 0, cacheNote: cacheNote)
        let tasks = (1...5).map {
            PCodePlanItem(id: "\($0)", content: "Step", status: $0 < 5 ? "completed" : "in_progress", activeForm: "", size: nil)
        }
        let mcp = PCodeMCPState(servers: ["docs", "mail"].map { PCodeMCPServerState(name: $0, enabled: true) })
        let probe = Probe()
        let strip = PCodeComposerStripFit {
            HStack(spacing: 4) {
                PCodeModelEffortRow(
                    session: session, model: model, team: nil, effort: "medium", worker: nil,
                    rateLimitFallbackFrom: "", servedModel: "", interactive: true, aboveEditor: true)
                    .layoutPriority(1)
                PCodeNativeActivityStrip(
                    pane: pane, hasTitleControls: false, status: status, tasks: tasks, mcp: mcp,
                    mcpPopoverShown: .constant(false), planPopoverShown: .constant(false),
                    session: session, btwDrawer: session.btwDrawer, commandsStore: pane.commandsStore,
                    agentsStore: pane.agentsStore, showsThinking: true, colorScheme: .dark,
                    showsCompactStop: true, onTogglePlan: {}, onOpenJobsPill: {}, context: "112.1k/?")
            }
            .background(DensityProbe(probe: probe))
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { probe.width = $0 }
        .frame(width: width)
        let host = NSHostingView(rootView: strip)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 40),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        for _ in 0..<4 {
            window.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        func anchors(_ view: NSView) -> Int {
            (view is PCodeFloatingAnchorView ? 1 : 0) + view.subviews.map(anchors).reduce(0, +)
        }
        return (probe, anchors(host))
    }

    private struct DensityProbe: View {
        let probe: Probe
        @Environment(\.pcodeStripDensity) private var density

        var body: some View {
            Color.clear.onAppear { probe.density = density }
        }
    }

    @Test @MainActor func busyStripFitsEveryCardWidth() throws {
        var previous = Density.minimal
        // The composer card's row in the narrowest Peek (400pt) up to the stock card.
        for width in stride(from: 340 as CGFloat, through: 720, by: 20) {
            let (probe, _) = layOut(width)
            #expect(probe.width > 0 && probe.width <= width + 0.5, "\(probe.width) in \(width)")
            let density = try #require(probe.density)
            #expect(density <= previous, "\(density) at \(width) is tighter than at a narrower width")
            previous = density
        }
        #expect(previous < .tight)
        #expect(layOut(1000).probe.density == .full)
    }

    @Test @MainActor func longNamesTruncateBeforeTheRowOverflows() {
        for width in [340, 420, 600] as [CGFloat] {
            let probe = layOut(
                width, model: "google-cloud:gemini-4-carbon-extended-thinking-preview-latest",
                cacheNote: "Prompt cache expired, the next turn re-reads everything", queued: 2).probe
            #expect(probe.width <= width + 0.5, "\(probe.width) in \(width)")
        }
    }

    /// Each popover hangs from one anchor. A second one, from a density that isn't on
    /// screen, would open the same card twice.
    @Test @MainActor func onlyTheChosenDensityMountsPopoverAnchors() {
        let full = layOut(1000).anchors
        #expect(full > 0 && full <= 4)
        #expect((1...4).contains(layOut(360).anchors))
    }
}
