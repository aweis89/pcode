import Foundation
import Testing
@testable import Ghostty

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

    @Test func reduceMotionCommitsImmediatelyWithoutDwell() {
        var engine = PCodeActivityMorphEngine()
        engine.step(rawTarget: .thinking, attention: false, at: 1.0, reduceMotion: true)
        engine.step(rawTarget: .executing, attention: false, at: 1.033, reduceMotion: true)
        #expect(engine.settledTarget == .executing)
        #expect(engine.weight(for: .executing) > 0.1)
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
}
