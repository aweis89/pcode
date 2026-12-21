import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Ghostty

private final class DrawCount {
    var count = 0
}

struct PCodeActivitySpinnerTests {
    @Test func classifiesPhasesIntoFourStates() {
        #expect(PCodeActivityState.classify("Waiting for model") == .waiting)
        #expect(PCodeActivityState.classify("Starting") == .waiting)
        #expect(PCodeActivityState.classify("Resuming session") == .waiting)
        #expect(PCodeActivityState.classify("Signing out of MCP 'github'") == .waiting)
        #expect(PCodeActivityState.classify("Waiting for 3 agents") == .waiting)
        #expect(PCodeActivityState.classify("Retrying · rate limit") == .waiting)
        #expect(PCodeActivityState.classify("Reconnecting") == .waiting)
        #expect(PCodeActivityState.classify("Waiting for trust") == .waiting)

        #expect(PCodeActivityState.classify("Thinking") == .thinking)
        #expect(PCodeActivityState.classify("Planning") == .thinking)
        #expect(PCodeActivityState.classify("Compacting context") == .thinking)
        #expect(PCodeActivityState.classify("") == .thinking)
        #expect(PCodeActivityState.classify("Analyzing diff") == .thinking)

        #expect(PCodeActivityState.classify("Starting command") == .executing)
        #expect(PCodeActivityState.classify("Waiting on command") == .executing)
        #expect(PCodeActivityState.classify("Waiting for command") == .executing)
        #expect(PCodeActivityState.classify("Checking command") == .executing)
        #expect(PCodeActivityState.classify("Stopping command") == .executing)
        #expect(PCodeActivityState.classify("Delegating") == .executing)
        #expect(PCodeActivityState.classify("Checking usage") == .executing)
        #expect(PCodeActivityState.classify("Cleaning worktrees") == .executing)
        #expect(PCodeActivityState.classify("Merging worktree") == .executing)
        #expect(PCodeActivityState.classify("Removing worktree") == .executing)
        #expect(PCodeActivityState.classify("Finishing worktree") == .executing)
        #expect(PCodeActivityState.classify("Running command") == .executing)
        #expect(PCodeActivityState.classify("Running 2 tools") == .executing)
        #expect(PCodeActivityState.classify("Reading") == .executing)
        #expect(PCodeActivityState.classify("Editing") == .executing)
        #expect(PCodeActivityState.classify("Writing") == .executing)
        #expect(PCodeActivityState.classify("Searching") == .executing)
        #expect(PCodeActivityState.classify("Finding files") == .executing)
        #expect(PCodeActivityState.classify("Working") == .executing)

        #expect(PCodeActivityState.classify("Responding") == .responding)
        #expect(PCodeActivityState.classify("Streaming response") == .responding)
    }

    @Test func distinguishesParallelWorkAndInputFromModelWait() {
        #expect(PCodeActivityState.classify("Working with 1 agent") == .executing)
        #expect(PCodeActivityState.classify("Working with 2 agents") == .executing)
        #expect(PCodeActivityState.isParallel("Working with 1 agent"))
        #expect(PCodeActivityState.isParallel("Working with 2 agents"))
        #expect(PCodeActivityState.isParallel("Running 3 tools"))
        #expect(!PCodeActivityState.isParallel("Working"))

        #expect(PCodeActivityState.isDelegating("Working with 1 agent"))
        #expect(PCodeActivityState.isDelegating("Working with 2 agents"))
        #expect(PCodeActivityState.isDelegating("Delegating"))
        #expect(!PCodeActivityState.isDelegating("Running command"))
        #expect(!PCodeActivityState.isDelegating("Waiting on command"))
        #expect(!PCodeActivityState.isDelegating("Running 3 tools"))
        #expect(!PCodeActivityState.isDelegating("Waiting for model"))
        #expect(!PCodeActivityState.isDelegating("Working"))

        // Glyphs draws its own branching fork for sub-agents instead of the two-dot badge.
        #expect(!PCodeStripActivityIndicator.showsParallelOverlay(style: .glyphs, phase: "Working with 1 agent"))
        #expect(!PCodeStripActivityIndicator.showsParallelOverlay(style: .glyphs, phase: "Working with 2 agents"))
        #expect(!PCodeStripActivityIndicator.showsParallelOverlay(style: .glyphs, phase: "Delegating"))
        #expect(PCodeStripActivityIndicator.showsParallelOverlay(style: .glyphs, phase: "Running 3 tools"))
        #expect(PCodeStripActivityIndicator.showsParallelOverlay(style: .nebula, phase: "Working with 1 agent"))
        #expect(PCodeStripActivityIndicator.showsParallelOverlay(style: .adaptive, phase: "Working with 2 agents"))
        #expect(!PCodeStripActivityIndicator.showsParallelOverlay(style: .shimmerArc, phase: "Working with 1 agent"))

        #expect(!PCodeActivityState.needsInput("Waiting for model"))
        #expect(PCodeActivityState.needsInput("Waiting for approval"))
        #expect(PCodeStatusPhaseStabilizer.isImmediate("Waiting for approval"))
    }

    @Test func detectsAttentionPhases() {
        #expect(PCodeActivityState.isAttention("Retrying · 429"))
        #expect(PCodeActivityState.isAttention("Waiting for trust"))
        #expect(PCodeActivityState.isAttention("Session host failed"))
        #expect(!PCodeActivityState.isAttention("Waiting for model"))
        #expect(!PCodeActivityState.isAttention("Thinking"))
        #expect(!PCodeActivityState.isAttention("Running command"))
        #expect(!PCodeActivityState.isAttention("Responding"))
    }

    @Test func morphEngineSnapsOnFirstFrame() {
        var engine = PCodeActivityMorphEngine()
        engine.step(rawTarget: .executing, attention: false, at: 100.0)
        #expect(engine.settledTarget == .executing)
        #expect(engine.weight(for: .executing) == 1.0)
        #expect(engine.weight(for: .thinking) == 0.0)
        #expect(engine.morphEnergy == 0.0)
    }

    @Test func morphEngineDebouncesBriefFlicker() {
        var engine = PCodeActivityMorphEngine()
        engine.step(rawTarget: .thinking, attention: false, at: 10.0)

        // Flicker to executing for 0.12s (< 0.20s dwell), then back to thinking.
        engine.step(rawTarget: .executing, attention: false, at: 10.04)
        engine.step(rawTarget: .executing, attention: false, at: 10.12)
        #expect(engine.settledTarget == .thinking)
        #expect(engine.weight(for: .thinking) == 1.0)

        engine.step(rawTarget: .thinking, attention: false, at: 10.16)
        #expect(engine.pendingTarget == nil)
        #expect(engine.settledTarget == .thinking)
    }

    @Test func morphEngineSmoothlyConvergesAfterDwellAndSumsToOne() {
        var engine = PCodeActivityMorphEngine()
        engine.step(rawTarget: .thinking, attention: false, at: 0.0)

        var t = 0.0
        var sawMidMorph = false
        for _ in 0..<45 {
            t += 1.0 / 30.0
            engine.step(rawTarget: .executing, attention: false, at: t)
            let total = engine.weights.reduce(0, +)
            #expect(abs(total - 1.0) < 1e-6)
            if engine.morphEnergy > 0.25 {
                sawMidMorph = true
            }
        }

        #expect(sawMidMorph)
        #expect(engine.settledTarget == .executing)
        #expect(engine.weight(for: .executing) > 0.98)
        #expect(engine.weight(for: .thinking) < 0.02)
    }

    @Test func respondingAndAttentionCommitImmediately() {
        var engine = PCodeActivityMorphEngine()
        engine.step(rawTarget: .thinking, attention: false, at: 1.0)

        // Responding commits without waiting for dwell.
        engine.step(rawTarget: .responding, attention: false, at: 1.033)
        #expect(engine.settledTarget == .responding)

        // Attention commits immediately and warms attentionWeight.
        engine.step(rawTarget: .waiting, attention: true, at: 1.066)
        #expect(engine.settledTarget == .waiting)
        #expect(engine.attentionWeight > 0.0)
    }

    @Test func backwardClockJumpDoesNotStallDebounce() {
        var engine = PCodeActivityMorphEngine()
        engine.step(rawTarget: .thinking, attention: false, at: 100.0)
        engine.step(rawTarget: .executing, attention: false, at: 100.05)

        // Clock jumps backwards by 10 seconds.
        engine.step(rawTarget: .executing, attention: false, at: 90.0)
        engine.step(rawTarget: .executing, attention: false, at: 90.25)
        #expect(engine.settledTarget == .executing)
    }

    @Test func pausedOrLongResumeGapSnapsToCurrentTarget() {
        var engine = PCodeActivityMorphEngine()
        engine.step(rawTarget: .thinking, attention: false, at: 10.0)

        // While paused offscreen, phase changes snap immediately so reveal/snapshots aren't stale.
        engine.step(rawTarget: .executing, attention: false, at: 10.03, paused: true)
        #expect(engine.settledTarget == .executing)
        #expect(engine.weight(for: .executing) == 1.0)

        // After a long gap (e.g. window uncovered 5s later), snap cleanly.
        engine.step(rawTarget: .waiting, attention: true, at: 15.0)
        #expect(engine.settledTarget == .waiting)
        #expect(engine.weight(for: .waiting) == 1.0)
        #expect(engine.attentionWeight == 1.0)
    }

    @Test func midMorphReversalAttentionCooldownAndDuplicateTimestampStayValid() {
        var engine = PCodeActivityMorphEngine()
        engine.step(rawTarget: .thinking, attention: false, at: 0.0)

        // Duplicate timestamp (dt == 0) is a safe no-op on weights.
        engine.step(rawTarget: .thinking, attention: false, at: 0.0)
        #expect(engine.weight(for: .thinking) == 1.0)

        // Enter executing past dwell, then interrupt mid-morph with responding + attention cooldown.
        var t = 0.0
        for _ in 0..<12 {
            t += 1.0 / 30.0
            engine.step(rawTarget: .executing, attention: true, at: t)
        }
        #expect(engine.attentionWeight > 0.5)

        for _ in 0..<45 {
            t += 1.0 / 30.0
            engine.step(rawTarget: .responding, attention: false, at: t)
            for w in engine.weights {
                #expect(w.isFinite && w >= 0.0)
            }
            #expect(abs(engine.weights.reduce(0, +) - 1.0) < 1e-6)
        }
        #expect(engine.settledTarget == .responding)
        #expect(engine.weight(for: .responding) > 0.98)
        #expect(engine.attentionWeight < 0.02)
    }

    @Test func morphEngineDelegatingBlendAvoidsCommandFlashAndSpringsWithinExecuting() {
        // First-frame and paused snap respect delegating.
        var snapped = PCodeActivityMorphEngine()
        snapped.step(rawTarget: .executing, attention: false, delegating: true, at: 10.0)
        #expect(snapped.delegatingWeight == 1.0)
        snapped.step(rawTarget: .executing, attention: false, delegating: false, at: 10.03, paused: true)
        #expect(snapped.delegatingWeight == 0.0)

        var engine = PCodeActivityMorphEngine()
        engine.step(rawTarget: .thinking, attention: false, delegating: false, at: 0.0)
        #expect(engine.delegatingWeight == 0.0)

        // Thinking -> Working with 1 agent snaps delegatingWeight immediately before executing becomes visible.
        var t = 0.0
        for _ in 0..<25 {
            t += 1.0 / 30.0
            engine.step(rawTarget: .executing, attention: false, delegating: true, at: t, dwellSeconds: 0)
            #expect(engine.delegatingWeight == 1.0)
        }
        #expect(engine.weight(for: .executing) > 0.95)

        // Leaving executing under default non-zero dwell holds delegatingWeight == 1.0 (no `>_` flash).
        for _ in 0..<5 {
            t += 1.0 / 30.0
            engine.step(rawTarget: .thinking, attention: false, delegating: false, at: t)
            #expect(engine.settledTarget == .executing)
            #expect(engine.delegatingWeight == 1.0)
        }
        // Cancelling the flicker back to executing keeps delegatingWeight untouched.
        t += 1.0 / 30.0
        engine.step(rawTarget: .executing, attention: false, delegating: true, at: t)
        #expect(engine.delegatingWeight == 1.0)

        // Working with 1 agent -> Running command (still executing) springs delegatingWeight smoothly down.
        var sawDownMid = false
        for _ in 0..<45 {
            t += 1.0 / 30.0
            engine.step(rawTarget: .executing, attention: false, delegating: false, at: t, dwellSeconds: 0)
            if engine.delegatingWeight > 0.2 && engine.delegatingWeight < 0.8 {
                sawDownMid = true
            }
        }
        #expect(sawDownMid)
        #expect(engine.delegatingWeight < 0.02)

        // Running command -> Working with 1 agent (still executing) springs delegatingWeight smoothly up.
        var sawUpMid = false
        for _ in 0..<45 {
            t += 1.0 / 30.0
            engine.step(rawTarget: .executing, attention: false, delegating: true, at: t, dwellSeconds: 0)
            if engine.delegatingWeight > 0.2 && engine.delegatingWeight < 0.8 {
                sawUpMid = true
            }
        }
        #expect(sawUpMid)
        #expect(engine.delegatingWeight > 0.98)

        // Mid-spring exit clears delegatingVelocity so re-entering doesn't kick backwards.
        for _ in 0..<4 {
            t += 1.0 / 30.0
            engine.step(rawTarget: .executing, attention: false, delegating: false, at: t, dwellSeconds: 0)
        }
        let frozenWeight = engine.delegatingWeight
        #expect(frozenWeight > 0.1 && frozenWeight < 0.95)
        t += 1.0 / 30.0
        engine.step(rawTarget: .responding, attention: false, delegating: false, at: t, dwellSeconds: 0)
        #expect(engine.delegatingWeight == frozenWeight)
        // Re-enter executing toward delegating=true while weights[.executing] >= 0.01: weight must move up, not dip.
        t += 1.0 / 30.0
        engine.step(rawTarget: .executing, attention: false, delegating: true, at: t, dwellSeconds: 0)
        #expect(engine.delegatingWeight >= frozenWeight)

        // Snap back to delegating, settle into Thinking, then enter Running command: snaps delegatingWeight to 0.0 (no fork flash).
        t += 1.0
        engine.step(rawTarget: .executing, attention: false, delegating: true, at: t)
        #expect(engine.delegatingWeight == 1.0)
        for _ in 0..<45 {
            t += 1.0 / 30.0
            engine.step(rawTarget: .thinking, attention: false, delegating: false, at: t, dwellSeconds: 0)
            #expect(engine.delegatingWeight == 1.0)
        }
        #expect(engine.weight(for: .executing) < 0.01)
        t += 1.0 / 30.0
        engine.step(rawTarget: .executing, attention: false, delegating: false, at: t, dwellSeconds: 0)
        #expect(engine.delegatingWeight == 0.0)
    }

    @MainActor @Test func glyphsSpinnerRendersDistinctBranchingForkForSubAgents() throws {
        func pixels(_ image: CGImage) -> [UInt8] {
            var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
            bytes.withUnsafeMutableBytes { buf in
                let ctx = CGContext(
                    data: buf.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                    bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            }
            return bytes
        }
        func hasVisiblePixels(_ bytes: [UInt8]) -> Bool {
            stride(from: 3, to: bytes.count, by: 4).contains { bytes[$0] > 0 }
        }
        let c1 = PCodeGyroSpinner.RGB(r: 0.08, g: 0.54, b: 1.0)
        let c2 = PCodeGyroSpinner.RGB(r: 0.78, g: 0.36, b: 0.96)
        for isLight in [false, true] {
            var rendered: [[UInt8]] = []
            for del in [0.0, 0.5, 1.0] {
                let view = Canvas { gc, size in
                    let frame = PCodeSpinFrame(
                        size: size, t: 800_000_003.7, dt: 1.0 / 30.0,
                        w: [0, 0, 1, 0], c1: c1, c2: c2, isLight: isLight, delegating: del
                    )
                    PCodeGlyphsSpinner.draw(&gc, frame, PCodeSpinScratch())
                }
                .frame(width: 28, height: 22)
                let renderer = ImageRenderer(content: view)
                renderer.scale = 2
                let cg = try #require(renderer.cgImage)
                let bytes = pixels(cg)
                #expect(hasVisiblePixels(bytes))
                rendered.append(bytes)
            }
            #expect(rendered[0] != rendered[2])
            #expect(rendered[0] != rendered[1])
            #expect(rendered[1] != rendered[2])
        }

        // Fork animates across timestamps at delegating == 1.0.
        var frames: [[UInt8]] = []
        for t in [800_000_000.0, 800_000_000.45] {
            let view = Canvas { gc, size in
                let frame = PCodeSpinFrame(
                    size: size, t: t, dt: 1.0 / 30.0,
                    w: [0, 0, 1, 0], c1: c1, c2: c2, isLight: false, delegating: 1.0
                )
                PCodeGlyphsSpinner.draw(&gc, frame, PCodeSpinScratch())
            }
            .frame(width: 28, height: 22)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            frames.append(pixels(try #require(renderer.cgImage)))
        }
        #expect(frames[0] != frames[1])

        // Host view redraws immediately when only `delegating` flips within `.executing`.
        let host = PCodeCanvasSpinnerHostView(draw: PCodeGlyphsSpinner.draw)
        host.frame = NSRect(x: 0, y: 0, width: 28, height: 22)
        host.update(
            draw: PCodeGlyphsSpinner.draw, rawTarget: .executing, attention: false, delegating: false,
            baseC1: c1, baseC2: c2, isLight: false, phaseStabilized: true, environmentOnScreen: false
        )
        let cmdImage = try #require(host.contentsForTesting) as! CGImage
        host.update(
            draw: PCodeGlyphsSpinner.draw, rawTarget: .executing, attention: false, delegating: true,
            baseC1: c1, baseC2: c2, isLight: false, phaseStabilized: true, environmentOnScreen: false
        )
        let forkImage = try #require(host.contentsForTesting) as! CGImage
        #expect(pixels(cmdImage) != pixels(forkImage))
        host.teardown()
    }

    @Test func spinnerStyleCyclesThroughAdaptiveAndStandaloneStyles() {
        var seen: [PCodeActivitySpinnerStyle] = []
        var current = PCodeActivitySpinnerStyle.adaptive
        for _ in 0..<PCodeActivitySpinnerStyle.allCases.count {
            seen.append(current)
            current = current.next()
        }
        #expect(seen == PCodeActivitySpinnerStyle.allCases)
        #expect(current == .adaptive)
    }

    @Test func spinnerStylesAreTheMorphingSetPlusShimmerArc() {
        #expect(
            PCodeActivitySpinnerStyle.allCases == [
                .adaptive, .nebula, .filament, .mercury, .glyphs, .harmonicMatrix, .astrolabe, .shimmerArc,
            ]
        )
        #expect(PCodeActivitySpinnerStyle.allCases.filter { !$0.morphs } == [.shimmerArc])
        // Canvas-drawn styles are the six morphing canvas designs.
        #expect(
            PCodeActivitySpinnerStyle.allCases.filter { $0.canvasDraw != nil } == [
                .nebula, .filament, .mercury, .glyphs, .harmonicMatrix, .astrolabe,
            ]
        )
    }

    @Test func retiredSpinnerStylesResolveToTheDefault() {
        for raw in ["gyro", "helix", "shimmer+dot", ""] {
            #expect(PCodeActivitySpinnerStyle.resolve(raw) == .glyphs)
        }
        for style in PCodeActivitySpinnerStyle.allCases {
            #expect(PCodeActivitySpinnerStyle.resolve(style.rawValue) == style)
        }
    }

    /// Smoke test: runs every canvas design's drawing code at each settled state
    /// and half-way through each transition, in both appearances, still and
    /// moving. It catches a trap (a bad index, say), not a design that merely
    /// looks wrong.
    @MainActor @Test func canvasSpinnersDrawEveryStateAndTransition() {
        let c1 = PCodeGyroSpinner.RGB(r: 0.36, g: 0.80, b: 0.98)
        let c2 = PCodeGyroSpinner.RGB(r: 0.76, g: 0.56, b: 0.98)
        var mixes: [[Double]] = []
        for a in 0..<4 {
            var settled = [0.0, 0.0, 0.0, 0.0]
            settled[a] = 1.0
            mixes.append(settled)
            for b in (a + 1)..<4 {
                var half = [0.0, 0.0, 0.0, 0.0]
                half[a] = 0.5
                half[b] = 0.5
                mixes.append(half)
            }
        }
        for style in PCodeActivitySpinnerStyle.allCases {
            guard let draw = style.canvasDraw else { continue }
            for isLight in [false, true] {
                for (i, w) in mixes.enumerated() {
                    let t = 3.7 + Double(i) * 0.61
                    let drawn = DrawCount()
                    let view = Canvas { gc, size in
                        let frame = PCodeSpinFrame(
                            size: size, t: t, dt: 1.0 / 30.0, w: w, c1: c1, c2: c2,
                            isLight: isLight
                        )
                        draw(&gc, frame, PCodeSpinScratch())
                        drawn.count += 1
                    }
                    .frame(width: 28, height: 22)
                    #expect(ImageRenderer(content: view).cgImage != nil)
                    #expect(drawn.count > 0, "\(style.label) was never drawn at weights \(w)")
                }
            }
        }
    }

    /// Covers every settled state, realistic epoch timestamps, and degenerate zero-size frames.
    @MainActor @Test func canvasSpinnersHandleEpochTimestampsAndZeroSize() {
        let c1 = PCodeGyroSpinner.RGB(r: 0.36, g: 0.80, b: 0.98)
        let c2 = PCodeGyroSpinner.RGB(r: 0.76, g: 0.56, b: 0.98)
        let epochTime = 800_000_003.7

        for style in PCodeActivitySpinnerStyle.allCases {
            guard let draw = style.canvasDraw else { continue }
            for stateIdx in 0..<4 {
                var w = [0.0, 0.0, 0.0, 0.0]
                w[stateIdx] = 1.0
                let drawn = DrawCount()
                let view = Canvas { gc, size in
                    let frame = PCodeSpinFrame(
                        size: size, t: epochTime, dt: 1.0 / 30.0,
                        w: w, c1: c1, c2: c2, isLight: false
                    )
                    draw(&gc, frame, PCodeSpinScratch())
                    drawn.count += 1
                }
                .frame(width: 28, height: 22)
                #expect(ImageRenderer(content: view).cgImage != nil)
                #expect(drawn.count > 0)
            }

            // Degenerate zero/negative slot size (e.g. transient layout pass before bleed).
            let drawnZero = DrawCount()
            let zeroView = Canvas { gc, _ in
                let frame = PCodeSpinFrame(
                    size: .zero, t: epochTime, dt: 1.0 / 30.0,
                    w: [0.0, 1.0, 0.0, 0.0], c1: c1, c2: c2, isLight: false
                )
                draw(&gc, frame, PCodeSpinScratch())
                drawnZero.count += 1
            }
            .frame(width: 4, height: 4)
            #expect(ImageRenderer(content: zeroView).cgImage != nil)
            #expect(drawnZero.count > 0)
        }
    }

    /// The host view keeps one `ImageRenderer` for its lifetime, draws each tick exactly once,
    /// disables implicit layer actions so ticks don't force their own `CATransaction.commit()`,
    /// and puts a new bitmap on its layer every frame (including after a resize).
    @MainActor @Test func canvasHostReusesOneRendererAndDrawsOncePerTick() throws {
        let drawn = DrawCount()
        let draw: PCodeSpinDraw = { gc, f, _ in
            drawn.count += 1
            f.disc(&gc, f.pt(0, 0), 0.5 * f.s, .white)
        }
        let view = PCodeCanvasSpinnerHostView(draw: draw)
        let contentLayer = try #require(view.layer?.sublayers?.first)
        #expect(contentLayer.actions?["contents"] is NSNull)
        #expect(contentLayer.actions?["contentsScale"] is NSNull)
        #expect(contentLayer.action(forKey: "contents") == nil)
        #expect(contentLayer.action(forKey: "contentsScale") == nil)

        view.frame = NSRect(x: 0, y: 0, width: 28, height: 22)
        view.renderFrameForTesting(at: 10)
        let renderer = try #require(view.rendererForTesting)
        var previous = try #require(view.contentsForTesting) as AnyObject
        let initialWidth = (previous as! CGImage).width
        for tick in 1...5 {
            view.renderFrameForTesting(at: 10 + Double(tick) / 30)
            #expect(view.rendererForTesting === renderer)
            let contents = try #require(view.contentsForTesting) as AnyObject
            #expect(contents !== previous, "tick \(tick) left the previous bitmap on the layer")
            previous = contents
        }
        #expect(drawn.count == 6)

        // Identical timestamp still bumps the frame counter and redraws once.
        view.renderFrameForTesting(at: 10 + 5.0 / 30)
        #expect(view.rendererForTesting === renderer)
        #expect(drawn.count == 7)

        // Resizing reuses the same renderer and produces a bitmap at the new size.
        view.frame = NSRect(x: 0, y: 0, width: 40, height: 30)
        view.renderFrameForTesting(at: 10 + 6.0 / 30)
        #expect(view.rendererForTesting === renderer)
        let resized = try #require(view.contentsForTesting) as! CGImage
        #expect(resized.width > initialWidth)
        #expect(drawn.count == 8)

        view.teardown()
        #expect(view.rendererForTesting == nil)
    }

    /// A reused renderer's frames match what a fresh `ImageRenderer` per frame produces.
    @MainActor @Test func reusedSpinnerRendererMatchesFreshRendererPixels() throws {
        func pixels(_ image: CGImage) -> [UInt8] {
            var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
            bytes.withUnsafeMutableBytes { buf in
                let ctx = CGContext(
                    data: buf.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                    bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            }
            return bytes
        }
        let c1 = PCodeGyroSpinner.RGB(r: 0.36, g: 0.80, b: 0.98)
        let c2 = PCodeGyroSpinner.RGB(r: 0.76, g: 0.56, b: 0.98)
        let size = CGSize(width: 28, height: 22)
        for style in PCodeActivitySpinnerStyle.allCases {
            guard let draw = style.canvasDraw else { continue }
            var reused: ImageRenderer<PCodeSpinCanvas>?
            var previousPixels: [UInt8]?
            for i in 0..<4 {
                var w = [0.0, 0.0, 0.0, 0.0]
                w[i] = 1
                let frame = PCodeSpinFrame(
                    size: size, t: 3.7 + Double(i) / 30, dt: 1.0 / 30.0, w: w, c1: c1, c2: c2,
                    isLight: i % 2 == 0, bleed: 4)
                func canvas() -> PCodeSpinCanvas {
                    let scratch = PCodeSpinScratch()
                    scratch.v = [Double(i) * 0.4, Double(i) * 1.1]
                    return PCodeSpinCanvas(
                        frameNumber: UInt64(i), frame: frame, slotSize: size, bleed: 4, draw: draw, scratch: scratch)
                }
                if let reused { reused.content = canvas() } else { reused = ImageRenderer(content: canvas()) }
                reused?.scale = 2
                let fresh = ImageRenderer(content: canvas())
                fresh.scale = 2
                let a = try #require(reused?.cgImage)
                let b = try #require(fresh.cgImage)
                #expect(a.width == b.width && a.height == b.height)
                let pa = pixels(a)
                let pb = pixels(b)
                // Canvas blur filters on Metal can vary by 1-2 LSBs even between two fresh renders.
                let maxDiff = zip(pa, pb).reduce(0) { max($0, abs(Int($1.0) - Int($1.1))) }
                #expect(maxDiff <= 2, "\(style.label) frame \(i) max channel diff \(maxDiff)")
                if let prev = previousPixels {
                    #expect(pa != prev, "\(style.label) frame \(i) did not redraw")
                }
                previousPixels = pa
            }
        }
    }

    @Test func morphEngineZeroDwellCommitsImmediatelyForStabilizedPhase() {
        var engine = PCodeActivityMorphEngine()
        engine.step(rawTarget: .thinking, attention: false, at: 1.0)
        // Start a pending transition under normal dwell, then commit immediately with dwellSeconds: 0.
        engine.step(rawTarget: .executing, attention: false, at: 1.033)
        #expect(engine.settledTarget == .thinking)
        engine.step(rawTarget: .executing, attention: false, at: 1.066, dwellSeconds: 0)
        #expect(engine.settledTarget == .executing)
        #expect(engine.pendingTarget == nil)
    }

    @Test func phaseStabilizerCommitsTurnStartAndEndImmediately() {
        var stabilizer = PCodeStatusPhaseStabilizer()
        let t0 = Date(timeIntervalSinceReferenceDate: 1000.0)

        let startDelay = stabilizer.update(active: true, phase: "Thinking", at: t0)
        #expect(startDelay == nil)
        #expect(stabilizer.isActive)
        #expect(stabilizer.displayedPhase == "Thinking")
        #expect(stabilizer.phaseStartedAt == t0)

        let endDelay = stabilizer.update(active: false, phase: "", at: t0.addingTimeInterval(0.05))
        #expect(endDelay == nil)
        #expect(!stabilizer.isActive)
        #expect(stabilizer.displayedPhase == "")
        #expect(stabilizer.phaseStartedAt == nil)
    }

    @Test func phaseStabilizerSuppressesFastCommandFlashAndPreservesClock() {
        var stabilizer = PCodeStatusPhaseStabilizer()
        let t0 = Date(timeIntervalSinceReferenceDate: 1000.0)
        stabilizer.update(active: true, phase: "Thinking", at: t0)

        // Sub-debounce command starts and returns to Thinking: never flashes or resets clock.
        let delay = stabilizer.update(active: true, phase: "Running command", at: t0.addingTimeInterval(1.0))
        #expect(delay != nil && abs(delay! - PCodeStatusPhaseStabilizer.entryDebounceSeconds) < 1e-6)
        #expect(stabilizer.displayedPhase == "Thinking")
        #expect(stabilizer.phaseStartedAt == t0)

        let cancelled = stabilizer.update(active: true, phase: "Thinking", at: t0.addingTimeInterval(1.08))
        #expect(cancelled == nil)
        #expect(stabilizer.displayedPhase == "Thinking")
        #expect(stabilizer.phaseStartedAt == t0)

        // Fast command transitions Thinking -> Running command -> Waiting for model:
        // Running command never appears; Waiting for model commits after its own debounce.
        stabilizer.update(active: true, phase: "Running command", at: t0.addingTimeInterval(2.0))
        let waitDelay = stabilizer.update(active: true, phase: "Waiting for model", at: t0.addingTimeInterval(2.08))
        #expect(waitDelay != nil && abs(waitDelay! - PCodeStatusPhaseStabilizer.entryDebounceSeconds) < 1e-6)
        #expect(stabilizer.displayedPhase == "Thinking")

        let afterTick = stabilizer.tick(at: t0.addingTimeInterval(2.30))
        #expect(afterTick == nil)
        #expect(stabilizer.displayedPhase == "Waiting for model")
        #expect(stabilizer.phaseStartedAt == t0.addingTimeInterval(2.08))
    }

    @Test func phaseStabilizerHoldsCommittedPhaseForMinHold() {
        var stabilizer = PCodeStatusPhaseStabilizer()
        let t0 = Date(timeIntervalSinceReferenceDate: 1000.0)
        stabilizer.update(active: true, phase: "Thinking", at: t0)

        // Command lasts past debounce (0.22s) and commits at t=1.22 with phaseStartedAt=1.00.
        stabilizer.update(active: true, phase: "Running command", at: t0.addingTimeInterval(1.0))
        let commitResult = stabilizer.tick(at: t0.addingTimeInterval(1.22))
        #expect(commitResult == nil)
        #expect(stabilizer.displayedPhase == "Running command")
        #expect(stabilizer.phaseStartedAt == t0.addingTimeInterval(1.0))

        // Command finishes 40ms after appearing (t=1.26). Min hold keeps it visible until 1.22 + 0.50 = 1.72.
        let holdDelay = stabilizer.update(active: true, phase: "Waiting for model", at: t0.addingTimeInterval(1.26))
        #expect(holdDelay != nil && abs(holdDelay! - 0.46) < 1e-6)
        #expect(stabilizer.displayedPhase == "Running command")

        // Still held past entry debounce (t=1.55 < 1.72).
        let stillHeld = stabilizer.tick(at: t0.addingTimeInterval(1.55))
        #expect(stillHeld != nil && abs(stillHeld! - 0.17) < 1e-6)
        #expect(stabilizer.displayedPhase == "Running command")

        // Commits once min hold expires (t=1.72).
        let released = stabilizer.tick(at: t0.addingTimeInterval(1.72))
        #expect(released == nil)
        #expect(stabilizer.displayedPhase == "Waiting for model")
        #expect(stabilizer.phaseStartedAt == t0.addingTimeInterval(1.26))
    }

    @Test func phaseStabilizerImmediateBypassForRespondingAttentionAndLeavingStarting() {
        var stabilizer = PCodeStatusPhaseStabilizer()
        let t0 = Date(timeIntervalSinceReferenceDate: 1000.0)

        // Leaving "Starting" commits immediately without waiting for min hold or debounce.
        stabilizer.update(active: true, phase: PCodeComposerStatus.startupPhase, at: t0)
        #expect(stabilizer.displayedPhase == "Starting")
        let leaveStart = stabilizer.update(active: true, phase: "Thinking", at: t0.addingTimeInterval(0.05))
        #expect(leaveStart == nil)
        #expect(stabilizer.displayedPhase == "Thinking")

        // Commit Running command, then interrupt its min hold with Responding.
        stabilizer.update(active: true, phase: "Running command", at: t0.addingTimeInterval(1.0))
        stabilizer.tick(at: t0.addingTimeInterval(1.22))
        #expect(stabilizer.displayedPhase == "Running command")

        let respDelay = stabilizer.update(active: true, phase: "Responding", at: t0.addingTimeInterval(1.25))
        #expect(respDelay == nil)
        #expect(stabilizer.displayedPhase == "Responding")

        // Attention/retry also bypasses immediately.
        let retryDelay = stabilizer.update(active: true, phase: "Retrying · 429", at: t0.addingTimeInterval(1.28))
        #expect(retryDelay == nil)
        #expect(stabilizer.displayedPhase == "Retrying · 429")
    }

    @Test func phaseStabilizerHandlesBackwardClockJump() {
        var stabilizer = PCodeStatusPhaseStabilizer()
        let t0 = Date(timeIntervalSinceReferenceDate: 1000.0)
        stabilizer.update(active: true, phase: "Thinking", at: t0)
        stabilizer.update(active: true, phase: "Running command", at: t0.addingTimeInterval(1.0))

        // Wall clock jumps backwards by 10 seconds.
        let jumped = t0.addingTimeInterval(-9.0)
        let delay = stabilizer.update(active: true, phase: "Running command", at: jumped)
        #expect(delay != nil && abs(delay! - PCodeStatusPhaseStabilizer.minHoldSeconds) < 1e-6)

        let afterDelay = stabilizer.tick(at: jumped.addingTimeInterval(PCodeStatusPhaseStabilizer.minHoldSeconds))
        #expect(afterDelay == nil)
        #expect(stabilizer.displayedPhase == "Running command")
    }

    @Test func phaseStabilizerLeavesStartupAttentionAndEmptyImmediatelyButHoldsStartingCommand() {
        let t0 = Date(timeIntervalSinceReferenceDate: 1000.0)

        // Docked startup labels yield immediately to real work, whereas "Starting command" is executing.
        for label in ["Starting pcode", "Starting session", "Starting agent", "Resuming session"] {
            var s = PCodeStatusPhaseStabilizer()
            s.update(active: true, phase: label, at: t0)
            let delay = s.update(active: true, phase: "Thinking", at: t0.addingTimeInterval(0.05))
            #expect(delay == nil, "Expected \(label) to yield immediately")
            #expect(s.displayedPhase == "Thinking")
        }

        var exec = PCodeStatusPhaseStabilizer()
        exec.update(active: true, phase: "Starting command", at: t0)
        let holdExec = exec.update(active: true, phase: "Waiting for model", at: t0.addingTimeInterval(0.05))
        #expect(holdExec != nil)
        #expect(exec.displayedPhase == "Starting command")

        // Leaving attention states ("Waiting for trust", "Session host failed", "Retrying · ...") clears immediately.
        for attention in ["Waiting for trust", "Session host failed", "Retrying · 429"] {
            var s = PCodeStatusPhaseStabilizer()
            s.update(active: true, phase: attention, at: t0)
            let delay = s.update(active: true, phase: "Starting", at: t0.addingTimeInterval(0.05))
            #expect(delay == nil, "Expected \(attention) to clear immediately")
            #expect(s.displayedPhase == "Starting")
        }

        // Empty active phase recovers immediately.
        var empty = PCodeStatusPhaseStabilizer()
        empty.update(active: true, phase: "", at: t0)
        let recover = empty.update(active: true, phase: "Thinking", at: t0.addingTimeInterval(0.02))
        #expect(recover == nil)
        #expect(empty.displayedPhase == "Thinking")
    }
}

struct PCodeSpinnerColorCacheTests {
    private static func components(_ color: CGColor) -> [CGFloat] {
        color.converted(to: PCodeSpinnerColorCache.srgbSpace, intent: .defaultIntent, options: nil)?
            .components ?? []
    }

    @Test func cachedColorMatchesUncachedWithinQuantization() {
        let samples: [(PCodeGyroSpinner.RGB, Double)] = [
            (PCodeGyroSpinner.RGB(r: 0.35, g: 0.65, b: 0.95), 1.0),
            (PCodeGyroSpinner.RGB(r: 0.123, g: 0.456, b: 0.789), 0.3141),
            (PCodeGyroSpinner.RGB(r: 1, g: 1, b: 1), 0.0),
            (PCodeGyroSpinner.RGB(r: 0.98, g: 0.67, b: 0.18).lit(0.2, isLight: false), 0.77),
            (PCodeGyroSpinner.RGB(r: 0.5, g: 0.5, b: 0.5), 1.4),  // alpha clamps like the uncached path
        ]
        for (rgb, opacity) in samples {
            let exact = Self.components(rgb.cgColor(opacity: opacity))
            let cached = Self.components(rgb.cachedCGColor(opacity: opacity))
            #expect(exact.count == 4)
            #expect(cached.count == 4)
            for (a, b) in zip(exact, cached) {
                #expect(abs(a - b) <= 0.5 / 255.0 + 1e-9)
            }
            #expect(rgb.cachedCGColor(opacity: opacity).colorSpace?.name == CGColorSpace.sRGB)
        }
    }

    @Test func cachedColorIsReusedAcrossFrames() {
        let rgb = PCodeGyroSpinner.RGB(r: 0.2, g: 0.4, b: 0.6)
        let first = rgb.cachedCGColor(opacity: 0.5)
        // Within the same 8-bit step: same object, no new CGColor.
        let again = rgb.cachedCGColor(opacity: 0.5 + 0.1 / 255.0)
        #expect(first === again)
        #expect(rgb.cachedCGColor(opacity: 0.6) !== first)
    }

    @Test func colorCacheStaysBounded() {
        let cache = PCodeSpinnerColorCache()
        for i in 0..<(PCodeSpinnerColorCache.colorCapacity + 300) {
            _ = cache.color(r: Double(i % 256) / 255.0, g: Double(i / 256) / 255.0, b: 0, opacity: 1)
        }
        #expect(cache.cachedColorCount <= PCodeSpinnerColorCache.colorCapacity)
    }

    @Test func fadeGradientIsReused() {
        let rgb = PCodeGyroSpinner.RGB(r: 0.3, g: 0.6, b: 0.9)
        let grad = rgb.cachedFadeGradient(opacity: 0.25)
        #expect(grad != nil)
        #expect(grad === rgb.cachedFadeGradient(opacity: 0.25))
    }
}
