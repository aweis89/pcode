import AppKit
import Combine
import Foundation
import SwiftUI
import Testing
@testable import Pcode

/// Session state from the host's `observe_transcript` stream (`state`, `session_changed`).
struct HostStateTests {
    @Test func decodesStateDeltaOfTrackedFields() {
        let event = HostEventDecoder.decodeRPCCall(
            method: "state",
            args: [["busy": true, "prompt_state": "running", "turn_outcome": "", "queued": 2]],
            kwargs: [:])
        #expect(event == .sessionState(HostSessionDelta(busy: true, promptState: "running", turnOutcome: "")))
    }

    @Test func decodesPartialStateDelta() {
        let event = HostEventDecoder.decodeRPCCall(
            method: "state", args: [["turn_outcome": "failed"]], kwargs: [:])
        #expect(event == .sessionState(HostSessionDelta(turnOutcome: "failed")))
    }

    @Test func dropsStateDeltaOfOnlyUntrackedFields() {
        let event = HostEventDecoder.decodeRPCCall(
            method: "state", args: [["queued": 1, "notice": "hi", "notice_expires": 3.5]], kwargs: [:])
        #expect(event == nil)
        #expect(HostEventDecoder.decodeRPCCall(method: "state", args: [], kwargs: [:]) == nil)
    }

    @Test func decodesStateDeltaFromJSONWire() throws {
        // Booleans arrive as NSNumber from JSONSerialization, as on the socket.
        let line = #"{"type":"notify","method":"state","args":[{"busy":false,"prompt_state":"done"}],"kwargs":{}}"#
        let obj = try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        let event = HostEventDecoder.decodeRPCCall(
            method: obj["method"] as! String, args: obj["args"] as! [Any], kwargs: obj["kwargs"] as! [String: Any])
        #expect(event == .sessionState(HostSessionDelta(busy: false, promptState: "done")))
    }

    @Test func decodesSessionChanged() {
        #expect(HostEventDecoder.decodeRPCCall(method: "session_changed", args: [], kwargs: [:]) == .sessionChanged(""))
        #expect(HostEventDecoder.decodeRPCCall(method: "session_changed", args: ["s2"], kwargs: [:]) == .sessionChanged("s2"))
    }

    @Test func decodesNotesWarningsAndErrors() {
        #expect(HostEventDecoder.decodeRPCCall(method: "note", args: ["loaded"], kwargs: [:]) == .note("loaded"))
        #expect(HostEventDecoder.decodeRPCCall(method: "retained_note", args: ["context"], kwargs: [:]) == .note("context"))
        #expect(HostEventDecoder.decodeRPCCall(method: "warning", args: ["heads up"], kwargs: [:]) == .warning("heads up"))
        #expect(HostEventDecoder.decodeRPCCall(method: "error", args: ["boom"], kwargs: [:]) == .error("boom"))
        // Nothing to show: no event.
        #expect(HostEventDecoder.decodeRPCCall(method: "note", args: [""], kwargs: [:]) == nil)
        #expect(HostEventDecoder.decodeRPCCall(method: "warning", args: [""], kwargs: [:]) == nil)
        #expect(HostEventDecoder.decodeRPCCall(method: "error", args: [""], kwargs: [:]) == nil)
        #expect(HostEventDecoder.decodeRPCCall(method: "error", args: [], kwargs: [:]) == nil)
        #expect(HostEventDecoder.decodeRPCCall(method: "retained_note", args: [], kwargs: [:]) == nil)
    }

    @Test func foldsDeltasAndKeepsUnchangedFields() {
        var state = HostSessionState()
        state.sessionID = "abc"
        var changed = state.apply(.sessionState(HostSessionDelta(busy: true, promptState: "running")))
        #expect(changed)
        #expect(state.busy && state.promptState == "running" && state.turnOutcome == "")
        changed = state.apply(.sessionState(HostSessionDelta(busy: false, turnOutcome: "done")))
        #expect(changed)
        #expect(state == {
            var s = HostSessionState()
            s.sessionID = "abc"
            s.promptState = "running"
            s.turnOutcome = "done"
            return s
        }())
        // Repeating a value is not a change; transcript events leave the state alone.
        for event in [HostEvent.sessionState(HostSessionDelta(busy: false)), .textDelta("hi"), .sessionChanged(""), .sessionChanged("abc")] {
            changed = state.apply(event)
            #expect(!changed)
        }
        changed = state.apply(.sessionChanged("def"))
        #expect(changed)
        #expect(state.sessionID == "def")
    }

    @Test func conversationResetClearsSessionAndOutcome() {
        var state = HostSessionState()
        state.sessionID = "abc"
        state.turnOutcome = "failed"
        state.promptState = "failed"
        let changed = state.apply(.conversationReset)
        #expect(changed)
        #expect(state.sessionID == "" && state.turnOutcome == "")
        #expect(state.promptState == "failed")
    }

    @Test func welcomeSeedsSessionAndBusy() {
        let welcome = HostSocketClient.decodeWelcome([
            "type": "ready", "id": "h1", "session_id": "s1", "title": "t", "state": "working",
            "queued_prompts": ["steer me", "next turn", "wake"],
            "queued_modes": ["steering", "queue", "provider_wake"],
            "history": [], "calls": [["state", [["turn_outcome": "done"]], [:]]],
        ])
        #expect(welcome.hostState == "working")
        var state = HostSessionState(welcome: welcome)
        #expect(state.sessionID == "s1" && state.busy && state.promptState == "running")
        #expect(state.pendingPrompts.map(\.mode) == [.steering, .queued])
        #expect(state.pendingPrompts.map(\.text) == ["steer me", "next turn"])
        for event in welcome.catchUpCalls { state.apply(event) }
        #expect(state.turnOutcome == "done")
        let idle = HostSessionState(welcome: HostSocketClient.decodeWelcome(["state": "idle"]))
        #expect(!idle.busy && idle.promptState == "" && idle.pendingPrompts.isEmpty)
    }

    @Test func foldsQueuedPromptsAndClearsOnReset() {
        var state = HostSessionState()
        let deltaEvent = HostEventDecoder.decodeRPCCall(
            method: "state",
            args: [["queued_prompts": ["also fix docs", "then deploy"], "queued_modes": ["steering", "queue"]]],
            kwargs: [:])
        #expect(deltaEvent != nil)
        let applied = state.apply(deltaEvent!)
        #expect(applied)
        #expect(state.pendingPrompts.count == 2)
        #expect(state.pendingPrompts[0].mode == .steering && state.pendingPrompts[0].text == "also fix docs")
        #expect(state.pendingPrompts[1].mode == .queued && state.pendingPrompts[1].text == "then deploy")

        let reset = state.apply(.conversationReset)
        #expect(reset)
        #expect(state.pendingPrompts.isEmpty)
    }

    @Test func decodesSessionMetadataAndWelcomeFields() {
        let welcome = HostSocketClient.decodeWelcome([
            "type": "ready", "id": "h1", "session_id": "s1", "title": "t", "state": "idle",
            "model": "antigravity:gemini-4-neon",
            "rate_limit_fallback_from": "claude:claude-opus-4-6",
            "effort": "medium",
            "context": "42k/200k",
            "history": [], "calls": [],
        ])
        #expect(welcome.model == "antigravity:gemini-4-neon")
        #expect(welcome.rateLimitFallbackFrom == "claude:claude-opus-4-6")
        #expect(welcome.effort == "medium")
        #expect(welcome.context == "42k/200k")

        let legacyWelcome = HostSocketClient.decodeWelcome([
            "type": "ready", "id": "h1", "session_id": "s1", "title": "t", "state": "idle",
            "history": [], "calls": [],
        ])
        #expect(legacyWelcome.model == "")
        #expect(legacyWelcome.rateLimitFallbackFrom == "")
        #expect(legacyWelcome.effort == "")
        #expect(legacyWelcome.context == "")

        let event = HostEventDecoder.decodeRPCCall(
            method: "session_metadata",
            args: [[
                "model": "anthropic:claude-sonnet",
                "effort": "high",
                "context": "~12.5k/200k",
                "rate_limit_fallback_from": "openai-codex:gpt-5.4",
            ]],
            kwargs: [:])
        #expect(event == .sessionMetadata(
            model: "anthropic:claude-sonnet",
            effort: "high",
            context: "~12.5k/200k",
            rateLimitFallbackFrom: "openai-codex:gpt-5.4"))
        #expect(HostEventDecoder.decodeRPCCall(method: "session_metadata", args: [], kwargs: [:]) == nil)

        var clientState = HostClientState()
        clientState.applySession([
            "model": "antigravity:gemini-4-neon",
            "rate_limit_fallback_from": "claude:claude-opus-4-6",
        ])
        #expect(clientState.model == "antigravity:gemini-4-neon")
        #expect(clientState.rateLimitFallbackFrom == "claude:claude-opus-4-6")
        clientState.applySession(["model": "claude:claude-opus-4-6"])
        #expect(clientState.rateLimitFallbackFrom == "")
    }

    @Test func decodesTeamInWelcomeMetadataAndClientState() {
        let duo = ModelTeamInfo(
            name: "duo",
            lead: "claude:claude-opus-4-6",
            worker: "openai-codex:gpt-5.4"
        )
        let teamDict: [String: Any] = [
            "name": "duo",
            "lead": "claude:claude-opus-4-6",
            "worker": "openai-codex:gpt-5.4",
        ]

        let welcome = HostSocketClient.decodeWelcome([
            "type": "ready", "id": "h1", "session_id": "s1", "title": "t", "state": "idle",
            "model": "claude:claude-opus-4-6",
            "team": teamDict,
            "history": [], "calls": [],
        ])
        #expect(welcome.team == duo)

        let noTeamWelcome = HostSocketClient.decodeWelcome([
            "type": "ready", "id": "h1", "session_id": "s1", "title": "t", "state": "idle",
            "team": NSNull(),
            "history": [], "calls": [],
        ])
        #expect(noTeamWelcome.team == nil)

        let metaEvent = HostEventDecoder.decodeRPCCall(
            method: "session_metadata",
            args: [[
                "model": "claude:claude-opus-4-6",
                "effort": "high",
                "context": "12k/200k",
                "team": teamDict,
            ]],
            kwargs: [:])
        #expect(metaEvent == .sessionMetadata(
            model: "claude:claude-opus-4-6",
            effort: "high",
            context: "12k/200k",
            rateLimitFallbackFrom: "",
            team: duo))

        var clientState = HostClientState()
        clientState.applySession([
            "model": "claude:claude-opus-4-6",
            "team": teamDict,
            "teams": [teamDict, ["name": "bad"]],
        ])
        #expect(clientState.team == duo)
        #expect(clientState.teams == [duo])

        // Switching back to a plain model clears `team`.
        clientState.applySession([
            "model": "claude:claude-opus-4-6",
            "team": NSNull(),
            "teams": [teamDict],
        ])
        #expect(clientState.team == nil)
        #expect(clientState.teams == [duo])
    }

    @Test func formatsModelProviderEffortAndContextRatio() {
        let split = SessionMetadataDisplay.splitModel("antigravity:gemini-4-neon")
        #expect(split.provider == "antigravity")
        #expect(split.name == "gemini-4-neon")

        let multiColon = SessionMetadataDisplay.splitModel("ollama:llama3:8b")
        #expect(multiColon.provider == "ollama")
        #expect(multiColon.name == "llama3:8b")

        for edge in ["preview", ":foo", "foo:"] {
            let parsed = SessionMetadataDisplay.splitModel(edge)
            #expect(parsed.provider == nil)
            #expect(parsed.name == edge)
        }

        #expect(SessionMetadataDisplay.normalizedEffort("medium") == "medium")
        #expect(SessionMetadataDisplay.normalizedEffort("n/a") == nil)
        #expect(SessionMetadataDisplay.normalizedEffort("") == nil)

        #expect(abs((SessionMetadataDisplay.contextFillRatio("50k/200k") ?? -1) - 0.25) < 0.001)
        #expect(abs((SessionMetadataDisplay.contextFillRatio("~1.5m/2m") ?? -1) - 0.75) < 0.001)
        #expect(abs((SessionMetadataDisplay.contextFillRatio("250k/200k") ?? -1) - 1.0) < 0.001)
        #expect(SessionMetadataDisplay.contextFillRatio("0/200k") == 0.0)
        #expect(SessionMetadataDisplay.contextFillRatio("42k/?") == nil)
        #expect(SessionMetadataDisplay.contextFillRatio("inf/200k") == nil)
        #expect(SessionMetadataDisplay.contextFillRatio("") == nil)
    }

    @Test func decodesProviderUsageAndMatchesAntigravityGroups() throws {
        let json = """
        {
          "provider": "antigravity",
          "windows": [{"key": "5h", "label": "5h", "used_percent": 20}],
          "groups": [
            {
              "name": "Gemini Models",
              "windows": [
                {"key": "5h", "label": "5h", "used_percent": 20, "reset_at": 1007200},
                {"key": "weekly", "label": "wk", "used_percent": 6, "reset_at": 1536400}
              ]
            },
            {
              "name": "Claude and GPT models",
              "windows": [
                {"key": "5h", "label": "5h", "used_percent": 14}
              ]
            }
          ]
        }
        """
        let usage = try JSONDecoder().decode(ProviderUsage.self, from: Data(json.utf8))
        let geminiWindows = usage.windows(forModel: "antigravity:gemini-4-neon")
        #expect(geminiWindows.map(\.usedPercent) == [20, 6])
        #expect(geminiWindows.map(\.resetAt) == [1_007_200, 1_536_400])
        #expect(usage.windows(forModel: "antigravity:claude-sonnet-5-5").map(\.usedPercent) == [14])
        #expect(usage.windows(forModel: "antigravity:gpt-oss-120b").map(\.usedPercent) == [14])
        // Unrecognized Antigravity model falls back to the first non-empty group.
        #expect(usage.windows(forModel: "antigravity:other-model").map(\.usedPercent) == [20, 6])

        // Weekly window replaces static `wk` with compact remaining duration; `5h` stays `5h`.
        let now = Date(timeIntervalSince1970: 1_000_000)
        #expect(geminiWindows[0].displayLabel(now: now) == "5h")
        #expect(geminiWindows[1].displayLabel(now: now) == "6d5h")
        #expect(
            UsageWindow(key: "weekly", label: "wk", usedPercent: 6, resetAt: 1_000_000 + 6 * 86_400)
                .displayLabel(now: now) == "6d"
        )
        #expect(
            UsageWindow(key: "weekly", label: "wk", usedPercent: 6, resetAt: 1_000_000 + 5 * 3_600 + 30 * 60)
                .displayLabel(now: now) == "5h30m"
        )
        #expect(
            UsageWindow(key: "weekly", label: "wk", usedPercent: 6, resetAt: 1_000_000 + 5 * 3_600)
                .displayLabel(now: now) == "5h"
        )
        #expect(
            UsageWindow(key: "weekly", label: "wk", usedPercent: 6, resetAt: 1_000_000 + 45 * 60)
                .displayLabel(now: now) == "45m"
        )
        #expect(
            UsageWindow(key: "weekly", label: "wk", usedPercent: 6, resetAt: 1_000_000 + 15)
                .displayLabel(now: now) == "1m"
        )
        // Missing, already-elapsed, non-finite, or overflowing reset times fall back to `wk`.
        #expect(
            UsageWindow(key: "weekly", label: "wk", usedPercent: 6, resetAt: nil)
                .displayLabel(now: now) == "wk"
        )
        #expect(
            UsageWindow(key: "weekly", label: "wk", usedPercent: 6, resetAt: 1_000_000)
                .displayLabel(now: now) == "wk"
        )
        #expect(
            UsageWindow(key: "weekly", label: "wk", usedPercent: 6, resetAt: 999_000)
                .displayLabel(now: now) == "wk"
        )
        #expect(
            UsageWindow(key: "weekly", label: "wk", usedPercent: 6, resetAt: .nan)
                .displayLabel(now: now) == "wk"
        )
        #expect(
            UsageWindow(key: "weekly", label: "wk", usedPercent: 6, resetAt: .infinity)
                .displayLabel(now: now) == "wk"
        )
        #expect(
            UsageWindow(key: "weekly", label: "wk", usedPercent: 6, resetAt: 1e30)
                .displayLabel(now: now) == "wk"
        )
    }

    @Test @MainActor func usageStoreCachesAndHonorsCooldowns() {
        var fetches: [String] = []
        var nextResult: UsageStore.FetchResult = .success(ProviderUsage(
            provider: "claude",
            windows: [
                UsageWindow(key: "5h", label: "5h", usedPercent: 6),
                UsageWindow(key: "weekly", label: "wk", usedPercent: 9),
            ],
            groups: nil))
        var pendingCompletion: (@Sendable (UsageStore.FetchResult) -> Void)?
        var holdNext = false
        let store = UsageStore(
            ttl: 180,
            syncCooldown: 60,
            failureBackoff: 120,
            cacheDefaults: nil,
            fetcher: { provider, _, done in
                fetches.append(provider)
                if holdNext {
                    pendingCompletion = done
                } else {
                    done(nextResult)
                }
            })
        let t0 = Date(timeIntervalSince1970: 1_000)
        // Unsupported provider does not fetch.
        store.refreshIfNeeded(forModel: "anthropic:claude-sonnet", directory: "/tmp", now: t0)
        #expect(fetches.isEmpty)

        // First fetch populates cache.
        store.refreshIfNeeded(forModel: "claude:claude-sonnet", directory: "/tmp", now: t0)
        #expect(fetches == ["claude"])
        #expect(store.windows(forModel: "claude:claude-sonnet").map(\.label) == ["5h", "wk"])
        #expect(store.errorByProvider["claude"] == nil)

        // Within TTL, does not refetch, even after a turn: estimates cover turns between syncs.
        store.refreshIfNeeded(forModel: "claude:claude-sonnet", directory: "/tmp", now: t0.addingTimeInterval(30))
        store.refreshIfNeeded(forModel: "claude:claude-sonnet", directory: "/tmp", now: t0.addingTimeInterval(90))
        #expect(fetches.count == 1)

        // Past TTL, refetches; if it fails, enforces failureBackoff (120s).
        nextResult = .failure("Timed out")
        store.refreshIfNeeded(forModel: "claude:claude-sonnet", directory: "/tmp", now: t0.addingTimeInterval(190))
        #expect(fetches.count == 2)
        #expect(store.errorByProvider["claude"] == "Timed out")
        // Must back off for 120s after the failed refresh even though the prior success is past TTL.
        store.refreshIfNeeded(forModel: "claude:claude-sonnet", directory: "/tmp", now: t0.addingTimeInterval(250))
        #expect(fetches.count == 2)

        // Once failureBackoff elapses, refetches and deduplicates while in-flight.
        holdNext = true
        store.refreshIfNeeded(forModel: "claude:claude-sonnet", directory: "/tmp", now: t0.addingTimeInterval(320))
        store.refreshIfNeeded(forModel: "claude:claude-sonnet", directory: "/tmp", now: t0.addingTimeInterval(321))
        #expect(fetches.count == 3)
        #expect(store.loadingProviders.contains("claude"))
        pendingCompletion?(.failure(nil))
        #expect(!store.loadingProviders.contains("claude"))
    }

    @Test @MainActor func usageStorePersistsCacheAndTracksRecentProviders() throws {
        let scratch = ScratchDefaults("usageStore")
        defer { scratch.remove() }
        let defaults = scratch.defaults

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let store1 = UsageStore(
            ttl: 180,
            recentWindowDays: 7,
            cacheDefaults: defaults,
            cacheKey: "usage-cache",
            fetcher: { provider, _, done in
                switch provider {
                case "claude":
                    done(.success(ProviderUsage(
                        provider: "claude",
                        windows: [UsageWindow(key: "5h", label: "5h", usedPercent: 42)],
                        groups: nil)))
                case "antigravity":
                    done(.success(ProviderUsage(
                        provider: "antigravity",
                        windows: [],
                        groups: [
                            UsageGroup(name: "Gemini", windows: [UsageWindow(key: "5h", label: "5h", usedPercent: 10)]),
                            UsageGroup(name: "Claude / GPT", windows: [UsageWindow(key: "5h", label: "5h", usedPercent: 55)]),
                        ])))
                default:
                    done(.failure("Not logged in"))
                }
            })

        store1.refreshIfNeeded(forModel: "antigravity:claude-opus", directory: "/tmp", now: t0)
        store1.refreshIfNeeded(forModel: "claude:claude-sonnet", directory: "/tmp", now: t0.addingTimeInterval(120))
        #expect(store1.recentProviders(activeModel: "claude:claude-sonnet", now: t0.addingTimeInterval(120)) == ["claude", "antigravity"])

        // Fresh store loads persisted usage and last-used model immediately without fetching.
        var fetches: [String] = []
        let store2 = UsageStore(
            ttl: 180,
            recentWindowDays: 7,
            cacheDefaults: defaults,
            cacheKey: "usage-cache",
            fetcher: { provider, _, done in
                fetches.append(provider)
                done(.failure("unexpected"))
            })
        #expect(fetches.isEmpty)
        #expect(store2.windows(forProvider: "claude").map(\.usedPercent) == [42])
        // Remembers the last Antigravity model (Claude / GPT group = 55%) even when another provider is active.
        #expect(store2.windows(forProvider: "antigravity", activeModel: "claude:claude-sonnet").map(\.usedPercent) == [55])
        // After 8 days, Antigravity ages out of the 7-day recent window while active Claude remains.
        let eightDaysLater = t0.addingTimeInterval(8 * 86_400)
        #expect(store2.recentProviders(activeModel: "claude:claude-sonnet", now: eightDaysLater) == ["claude"])
        #expect(store2.isStale(provider: "claude", now: eightDaysLater))
    }

    @Test @MainActor func usageStoreRefreshAllAndForceBypassesBackoff() {
        var fetches: [String] = []
        var failClaude = true
        let store = UsageStore(
            ttl: 180,
            failureBackoff: 120,
            cacheDefaults: nil,
            fetcher: { provider, _, done in
                fetches.append(provider)
                if provider == "claude", failClaude {
                    done(.failure("Not logged in"))
                } else {
                    done(.success(ProviderUsage(
                        provider: provider,
                        windows: [UsageWindow(key: "5h", label: "5h", usedPercent: 20)],
                        groups: nil)))
                }
            })
        let t0 = Date(timeIntervalSince1970: 5_000)
        store.refreshAll(directory: "/tmp", force: false, now: t0)
        #expect(fetches == ["claude", "openai-codex", "antigravity", "grok"])
        #expect(store.errorByProvider["claude"] == "Not logged in")

        // Non-forced refresh within TTL/backoff does nothing.
        store.refreshAll(directory: "/tmp", force: false, now: t0.addingTimeInterval(10))
        #expect(fetches.count == 4)

        // Forced refresh refetches them all and clears the error once Claude succeeds.
        failClaude = false
        store.refreshAll(directory: "/tmp", force: true, now: t0.addingTimeInterval(10))
        #expect(fetches.count == 8)
        #expect(store.errorByProvider["claude"] == nil)
        #expect(store.windows(forProvider: "claude").map(\.usedPercent) == [20])

        let resetWindow = UsageWindow(key: "5h", label: "5h", usedPercent: 20, resetAt: t0.timeIntervalSince1970 + 2 * 3600 + 15 * 60)
        #expect(resetWindow.resetDescription(now: t0) == "resets in 2h 15m")
        #expect(UsageStyle.relativeUpdatedText(from: t0, now: t0.addingTimeInterval(10)) == "Updated just now")
        #expect(UsageStyle.relativeUpdatedText(from: t0, now: t0.addingTimeInterval(50)) == "Updated just now")
        #expect(UsageStyle.relativeUpdatedText(from: t0, now: t0.addingTimeInterval(180)) == "Updated 3m ago")
    }

    @Test func usageWindowPaceComparesUsageWithEvenSpending() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let day = 86_400.0
        func weekly(_ used: Int, daysLeft: Double?) -> UsageWindow {
            UsageWindow(
                key: "weekly", label: "wk", usedPercent: used,
                resetAt: daysLeft.map { now.timeIntervalSince1970 + $0 * day })
        }

        // 3.5 of 7 days left: even pace is 50%.
        #expect(weekly(40, daysLeft: 3.5).evenPacePercent(now: now) == 50)
        #expect(weekly(40, daysLeft: 3.5).pace(now: now) == .onTrack)
        #expect(weekly(40, daysLeft: 3.5).paceDescription(now: now) == "10 points under even pace")
        #expect(weekly(54, daysLeft: 3.5).pace(now: now) == .onTrack)
        #expect(weekly(55, daysLeft: 3.5).pace(now: now) == .over)
        #expect(weekly(65, daysLeft: 3.5).pace(now: now) == .wellOver)
        #expect(weekly(65, daysLeft: 3.5).paceDescription(now: now) == "15 points over even pace")
        #expect(weekly(51, daysLeft: 3.5).paceDescription(now: now) == "1 point over even pace")
        #expect(weekly(50, daysLeft: 3.5).paceDescription(now: now) == "On even pace")

        // High usage late in the week is on pace; a spent quota never is.
        #expect(weekly(88, daysLeft: 0.7).pace(now: now) == .onTrack)
        #expect(weekly(100, daysLeft: 0.01).pace(now: now) == .wellOver)
        #expect(weekly(100, daysLeft: 0.01).paceDescription(now: now) == "Limit reached")
        #expect(weekly(100, daysLeft: 6.9).pace(now: now) == .wellOver)

        // An early burst is too little to call: no warning below a quarter used.
        #expect(weekly(20, daysLeft: 6.9).pace(now: now) == .onTrack)
        #expect(weekly(25, daysLeft: 6.9).pace(now: now) == .wellOver)

        // The 5h window paces against five hours.
        let session = UsageWindow(
            key: "5h", label: "5h", usedPercent: 50, resetAt: now.timeIntervalSince1970 + 4 * 3_600)
        #expect(session.evenPacePercent(now: now).map { Int($0.rounded()) } == 20)
        #expect(session.pace(now: now) == .wellOver)

        // No pace without a usable reset: missing, past, further off than the window
        // is long, or a window of unknown length.
        #expect(weekly(40, daysLeft: nil).pace(now: now) == nil)
        #expect(weekly(40, daysLeft: -1).pace(now: now) == nil)
        #expect(weekly(40, daysLeft: 9).pace(now: now) == nil)
        #expect(weekly(40, daysLeft: 0).pace(now: now) == nil)
        for bad in [Double.nan, .infinity] {
            let window = UsageWindow(key: "weekly", label: "wk", usedPercent: 40, resetAt: bad)
            #expect(window.pace(now: now) == nil)
            #expect(!window.hasReset(now: now))
        }
        #expect(weekly(40, daysLeft: 7.05).evenPacePercent(now: now) == 0)
        #expect(
            UsageWindow(key: "custom", label: "custom", usedPercent: 40, resetAt: now.timeIntervalSince1970 + day)
                .pace(now: now) == nil)

        // The style colours by pace when known, else by how full the window is.
        #expect(UsageStyle.pace(for: weekly(88, daysLeft: 0.7), now: now) == .onTrack)
        #expect(UsageStyle.pace(for: weekly(30, daysLeft: 6.5), now: now) == .wellOver)
        #expect(UsageStyle.pace(for: weekly(74, daysLeft: nil), now: now) == .onTrack)
        #expect(UsageStyle.pace(for: weekly(80, daysLeft: nil), now: now) == .over)
        #expect(UsageStyle.pace(for: weekly(95, daysLeft: nil), now: now) == .wellOver)
        // Past its reset the percent is stale, not a warning.
        #expect(UsageStyle.pace(for: weekly(95, daysLeft: -0.1), now: now) == .onTrack)

        // Only the weekly window has a countdown, which compact pill entries keep.
        #expect(weekly(40, daysLeft: 3.5).countdownLabel(now: now) == "3d12h")
        #expect(weekly(40, daysLeft: nil).countdownLabel(now: now) == nil)
        #expect(session.countdownLabel(now: now) == nil)
    }

    @Test @MainActor func usageStoreEvictsOnLogoutAndHonorsHiddenProviders() throws {
        let scratch = ScratchDefaults("usageStoreHide")
        defer { scratch.remove() }
        let defaults = scratch.defaults

        var fetches: [String] = []
        var codexError: String?
        let store = UsageStore(
            ttl: 180,
            failureBackoff: 120,
            cacheDefaults: defaults,
            cacheKey: "usage-cache",
            fetcher: { provider, _, done in
                fetches.append(provider)
                if provider == "openai-codex", let codexError {
                    done(.failure(codexError))
                    return
                }
                done(.success(ProviderUsage(
                    provider: provider,
                    windows: [UsageWindow(key: "5h", label: "5h", usedPercent: 25)],
                    groups: nil)))
            })
        let t0 = Date(timeIntervalSince1970: 10_000)
        store.refreshIfNeeded(forModel: "openai-codex:gpt-5.4", directory: "/tmp", now: t0)
        store.refreshIfNeeded(forModel: "claude:claude-sonnet", directory: "/tmp", now: t0)
        #expect(store.recentProviders(activeModel: "claude:claude-sonnet", now: t0) == ["claude", "openai-codex"])
        // Order is canonical, not active-first, so pills don't jump when switching panes.
        #expect(store.recentProviders(activeModel: "openai-codex:gpt-5.4", now: t0) == ["claude", "openai-codex"])
        // A never-used active provider still shows, slotted into canonical order.
        #expect(store.recentProviders(activeModel: "antigravity:claude-opus", now: t0) == ["claude", "openai-codex", "antigravity"])

        // Transient timeout keeps cached usage intact.
        codexError = "Timed out"
        store.refreshRecentIfNeeded(activeModel: "claude:claude-sonnet", directory: "/tmp", now: t0.addingTimeInterval(200))
        #expect(store.windows(forProvider: "openai-codex").map(\.usedPercent) == [25])
        #expect(store.recentProviders(activeModel: "claude:claude-sonnet", now: t0.addingTimeInterval(200)) == ["claude", "openai-codex"])

        // Logged-out error evicts cached usage and recency so it leaves the titlebar immediately.
        codexError = "No Codex login; run /login openai-codex."
        store.refreshRecentIfNeeded(activeModel: "claude:claude-sonnet", directory: "/tmp", now: t0.addingTimeInterval(400))
        #expect(store.windows(forProvider: "openai-codex").isEmpty)
        #expect(store.recentProviders(activeModel: "claude:claude-sonnet", now: t0.addingTimeInterval(400)) == ["claude"])
        #expect(store.errorByProvider["openai-codex"] == codexError)
        // Claude is still signed in, so the title-bar gauge stays.
        #expect(store.hasSignedInPlan)
        let empty = UsageStore(cacheDefaults: nil, cacheKey: "none", fetcher: { _, _, done in
            done(.failure("No Codex login; run /login openai-codex."))
        })
        #expect(!empty.hasSignedInPlan)

        // Hiding a provider excludes it from titlebar and skips background polling, and persists.
        store.toggleHidden("claude")
        #expect(store.isHidden("claude"))
        #expect(store.recentProviders(activeModel: "claude:claude-sonnet", now: t0.addingTimeInterval(400)).isEmpty)
        let fetchCountBefore = fetches.count
        store.refreshRecentIfNeeded(activeModel: "claude:claude-sonnet", directory: "/tmp", now: t0.addingTimeInterval(700))
        #expect(fetches.count == fetchCountBefore)

        let reloaded = UsageStore(cacheDefaults: defaults, cacheKey: "usage-cache", fetcher: { _, _, done in
            done(.failure("unexpected"))
        })
        #expect(reloaded.isHidden("claude"))
        #expect(reloaded.windows(forProvider: "openai-codex").isEmpty)

        // Empty-limits success (e.g. Claude without a subscription login) also evicts cached usage.
        let emptyStore = UsageStore(ttl: 180, cacheDefaults: nil, fetcher: { provider, _, done in
            done(.success(ProviderUsage(provider: provider, windows: [], groups: nil)))
        })
        emptyStore.refreshIfNeeded(forModel: "claude:claude-sonnet", directory: "/tmp", now: t0)
        #expect(emptyStore.windows(forProvider: "claude").isEmpty)
        #expect(emptyStore.errorByProvider["claude"] == "No Claude Code subscription login.")
    }

    @Test @MainActor func usageStoreMovesHiddenProvidersToBottomInPopoverAndPersistsEmail() throws {
        let scratch = ScratchDefaults("usageStoreEmailOrder")
        defer { scratch.remove() }
        let defaults = scratch.defaults

        let withEmailJSON = """
        {"provider":"claude","windows":[{"key":"5h","label":"5h","used_percent":12}],"email":"  dev@example.com  "}
        """
        let decodedWithEmail = try JSONDecoder().decode(ProviderUsage.self, from: Data(withEmailJSON.utf8))
        #expect(decodedWithEmail.displayEmail == "dev@example.com")

        let blankEmailJSON = """
        {"provider":"openai-codex","windows":[{"key":"5h","label":"5h","used_percent":5}],"email":"   "}
        """
        let decodedBlankEmail = try JSONDecoder().decode(ProviderUsage.self, from: Data(blankEmailJSON.utf8))
        #expect(decodedBlankEmail.displayEmail == nil)

        let noEmailJSON = """
        {"provider":"antigravity","windows":[{"key":"5h","label":"5h","used_percent":8}]}
        """
        let decodedNoEmail = try JSONDecoder().decode(ProviderUsage.self, from: Data(noEmailJSON.utf8))
        #expect(decodedNoEmail.email == nil)
        #expect(decodedNoEmail.displayEmail == nil)

        let store = UsageStore(
            ttl: 180,
            cacheDefaults: defaults,
            cacheKey: "usage-cache",
            fetcher: { provider, _, done in
                let email = provider == "claude" ? "claude@example.com" : nil
                done(.success(ProviderUsage(
                    provider: provider,
                    windows: [UsageWindow(key: "5h", label: "5h", usedPercent: 15)],
                    groups: nil,
                    email: email)))
            })

        // Canonical order when nothing is hidden.
        #expect(store.popoverProviders == ["claude", "openai-codex", "antigravity", "grok"])

        // Hidden providers leave the panel; the rest keep canonical order.
        store.toggleHidden("claude")
        #expect(store.popoverProviders == ["openai-codex", "antigravity", "grok"])
        store.toggleHidden("openai-codex")
        #expect(store.popoverProviders == ["antigravity", "grok"])

        // Unhiding restores the provider to its canonical slot.
        store.toggleHidden("claude")
        #expect(store.popoverProviders == ["claude", "antigravity", "grok"])

        store.toggleHidden("claude")
        store.toggleHidden("antigravity")
        store.toggleHidden("grok")
        #expect(store.popoverProviders.isEmpty)

        // Email persists across store reloads.
        let t0 = Date(timeIntervalSince1970: 20_000)
        store.refreshAll(directory: "/tmp", force: true, now: t0)
        #expect(store.usageByProvider["claude"]?.displayEmail == "claude@example.com")
        #expect(store.usageByProvider["openai-codex"]?.displayEmail == nil)

        let reloaded = UsageStore(cacheDefaults: defaults, cacheKey: "usage-cache", fetcher: { _, _, done in
            done(.failure("unexpected"))
        })
        #expect(reloaded.usageByProvider["claude"]?.displayEmail == "claude@example.com")
        #expect(reloaded.usageByProvider["openai-codex"]?.displayEmail == nil)

        // Eviction on logout clears cached email both in memory and in persisted cache.
        var failClaudeLoggedOut = false
        let logoutStore = UsageStore(
            ttl: 180,
            cacheDefaults: defaults,
            cacheKey: "usage-cache",
            fetcher: { provider, _, done in
                if provider == "claude", failClaudeLoggedOut {
                    done(.failure("Not logged in"))
                } else {
                    done(.success(ProviderUsage(
                        provider: provider,
                        windows: [UsageWindow(key: "5h", label: "5h", usedPercent: 15)],
                        groups: nil,
                        email: provider == "claude" ? "claude@example.com" : nil)))
                }
            })
        #expect(logoutStore.usageByProvider["claude"]?.displayEmail == "claude@example.com")
        failClaudeLoggedOut = true
        logoutStore.refreshAll(directory: "/tmp", force: true, now: t0.addingTimeInterval(300))
        #expect(logoutStore.usageByProvider["claude"] == nil)
        #expect(logoutStore.email(forProvider: "claude") == nil)
        let afterLogout = UsageStore(cacheDefaults: defaults, cacheKey: "usage-cache", fetcher: { _, _, done in
            done(.failure("unexpected"))
        })
        #expect(afterLogout.usageByProvider["claude"] == nil)
        #expect(afterLogout.email(forProvider: "claude") == nil)

        // Enterprise / non-subscription login (empty windows + active email):
        // keeps email in memory & persisted cache while evicting stale limits.
        var claudeResult: UsageStore.FetchResult = .success(ProviderUsage(
            provider: "claude",
            windows: [],
            groups: nil,
            email: "enterprise@company.com"))
        let enterpriseStore = UsageStore(
            ttl: 180,
            cacheDefaults: defaults,
            cacheKey: "usage-cache-enterprise",
            fetcher: { provider, _, done in
                if provider == "claude" {
                    done(claudeResult)
                } else {
                    done(.failure("Not logged in"))
                }
            })
        enterpriseStore.refreshIfNeeded(forModel: "claude:claude-sonnet", directory: "/tmp", now: t0)
        #expect(enterpriseStore.windows(forProvider: "claude").isEmpty)
        #expect(enterpriseStore.email(forProvider: "claude") == "enterprise@company.com")
        #expect(enterpriseStore.errorByProvider["claude"] == "No limits reported for this login.")

        let reloadedEnterprise = UsageStore(
            cacheDefaults: defaults,
            cacheKey: "usage-cache-enterprise",
            fetcher: { _, _, done in
                done(.failure("unexpected"))
            })
        #expect(reloadedEnterprise.email(forProvider: "claude") == "enterprise@company.com")

        // Non-logged-out failure carrying an active email (e.g. plan error) also retains email.
        claudeResult = .failure(
            "Usage is only available for Claude Pro and Max plans.",
            email: "org-user@company.com"
        )
        enterpriseStore.refreshAll(directory: "/tmp", force: true, now: t0.addingTimeInterval(300))
        #expect(enterpriseStore.email(forProvider: "claude") == "org-user@company.com")
        #expect(enterpriseStore.errorByProvider["claude"] == "Usage is only available for Claude Pro and Max plans.")

        let reloadedAfterError = UsageStore(
            cacheDefaults: defaults,
            cacheKey: "usage-cache-enterprise",
            fetcher: { _, _, done in
                done(.failure("unexpected"))
            })
        #expect(reloadedAfterError.email(forProvider: "claude") == "org-user@company.com")

        // Switching to a logged-out empty-limits response clears the stored email and persists removal.
        claudeResult = .success(ProviderUsage(provider: "claude", windows: [], groups: nil, email: nil))
        enterpriseStore.refreshAll(directory: "/tmp", force: true, now: t0.addingTimeInterval(600))
        #expect(enterpriseStore.email(forProvider: "claude") == nil)
        #expect(enterpriseStore.errorByProvider["claude"] == "No Claude Code subscription login.")
        let reloadedCleared = UsageStore(
            cacheDefaults: defaults,
            cacheKey: "usage-cache-enterprise",
            fetcher: { _, _, done in
                done(.failure("unexpected"))
            })
        #expect(reloadedCleared.email(forProvider: "claude") == nil)

        // Switching from a Pro login (cached limits) to an Enterprise login (plan error with new email)
        // evicts stale Pro limits and updates the displayed email both in memory and in persisted cache.
        claudeResult = .success(ProviderUsage(
            provider: "claude",
            windows: [UsageWindow(key: "5h", label: "5h", usedPercent: 35)],
            groups: nil,
            email: "pro@personal.com"))
        enterpriseStore.refreshAll(directory: "/tmp", force: true, now: t0.addingTimeInterval(900))
        #expect(enterpriseStore.windows(forProvider: "claude").map(\.usedPercent) == [35])
        #expect(enterpriseStore.email(forProvider: "claude") == "pro@personal.com")

        claudeResult = .failure(
            "Usage is only available for Claude Pro and Max plans.",
            email: "enterprise@company.com"
        )
        enterpriseStore.refreshAll(directory: "/tmp", force: true, now: t0.addingTimeInterval(1200))
        #expect(enterpriseStore.windows(forProvider: "claude").isEmpty)
        #expect(enterpriseStore.email(forProvider: "claude") == "enterprise@company.com")
        let reloadedSwitched = UsageStore(
            cacheDefaults: defaults,
            cacheKey: "usage-cache-enterprise",
            fetcher: { _, _, done in
                done(.failure("unexpected"))
            })
        #expect(reloadedSwitched.windows(forProvider: "claude").isEmpty)
        #expect(reloadedSwitched.email(forProvider: "claude") == "enterprise@company.com")

        // Plan/scope errors mentioning "for this login" are not treated as logged-out,
        // and a confirmed login email survives even if /usage answers 401 or mentions /login.
        #expect(!UsageStore.isLoggedOutError("No limits reported for this login."))
        claudeResult = .failure("HTTP 401", email: "enterprise@company.com")
        enterpriseStore.refreshAll(directory: "/tmp", force: true, now: t0.addingTimeInterval(1500))
        #expect(enterpriseStore.windows(forProvider: "claude").isEmpty)
        #expect(enterpriseStore.email(forProvider: "claude") == "enterprise@company.com")
    }

    /// direnv writes its colored status before the CLI's error. Only the error counts, so a
    /// signed-out provider is recognized and left out of the usage popover.
    @Test @MainActor func cliErrorSkipsDirenvStatusLines() {
        func message(_ stderr: String) -> String? {
            CLIOutput(stdout: "", stderr: stderr, status: 1).errorMessage
        }
        let direnv = "\u{1B}[0mdirenv: loading ~/work/.envrc\u{1B}[0m\n\u{1B}[0mdirenv: export +TOKEN\u{1B}[0m\n"
        let signedOut = message(direnv + "No Codex login; run /login openai-codex.\n")
        #expect(signedOut == "No Codex login; run /login openai-codex.")
        #expect(UsageStore.isLoggedOutError(signedOut))
        #expect(message("\u{1B}[31mdirenv: error .envrc is blocked.\u{1B}[0m\n") == "direnv: error .envrc is blocked.")
        #expect(message("\u{1B}[0m\n") == nil)
        // Without the Grok CLI or its login, Grok stays out of the popover too.
        #expect(UsageStore.isLoggedOutError("No Grok login; run /login grok."))
        #expect(!UsageStore.isLoggedOutError("Usage limits are managed by your team."))
        #expect(UsageStore.isLoggedOutError(
            "Grok Build CLI (grok) is not installed: https://docs.grok.com/build Then run /login grok."))
    }

    @Test func monthlySpendWindowDecodesFormatsAndCalculatesPace() throws {
        // 2027-01-01T00:00:00Z (Dec 31 5:00pm in UTC-7).
        let jan1UTC = Date(timeIntervalSince1970: 1_798_761_600)
        // Dec 1 2026 21:00 UTC (30d 3h before reset).
        let dec1UTC = Date(timeIntervalSince1970: 1_796_158_800)
        // Dec 31 2026 12:00 UTC (12h before reset).
        let dec31NoonUTC = Date(timeIntervalSince1970: 1_798_718_400)
        // Dec 16 2026 12:00 UTC (exact midpoint of 31-day December).
        let decMidUTC = Date(timeIntervalSince1970: 1_797_422_400)

        let payload = """
        {"provider":"claude","windows":[{"key":"monthly","label":"mo","used_percent":1,"reset_at":1798761600.0,"used_amount":5.23,"limit_amount":800.0,"currency":"USD"}],"email":"user@company.example"}
        """
        let decoded = try JSONDecoder().decode(ProviderUsage.self, from: Data(payload.utf8))
        #expect(decoded.hasLimits)
        #expect(decoded.displayEmail == "user@company.example")
        let monthly = try #require(decoded.windows.first)
        #expect(monthly.isSpendLimit)
        #expect(monthly.popoverLabel == "Monthly limit")
        #expect(monthly.spendDescription == "$5.23 of $800.00")
        #expect(monthly.meterLabel == "Mo")
        #expect(monthly.meterTimeLeft(now: dec1UTC) == "30d")
        #expect(monthly.meterTooltip(now: dec1UTC).hasPrefix("Monthly limit: $5.23 of $800.00\nResets "))
        #expect(monthly.titleBarValue(verbose: true) == "$5.23/$800")
        #expect(monthly.titleBarValue(verbose: false) == "$5/$800")
        #expect(abs(monthly.fillRatio - (5.23 / 800.0)) < 1e-6)

        // Reset label shows local calendar date >24h out, and countdown within 24h.
        let phoenixTZ = try #require(TimeZone(secondsFromGMT: -7 * 3600))
        let utcTZ = try #require(TimeZone(secondsFromGMT: 0))
        #expect(monthly.resetDescription(now: dec1UTC, timeZone: phoenixTZ) == "resets Dec 31")
        #expect(monthly.resetDescription(now: dec1UTC, timeZone: utcTZ) == "resets Jan 1")
        #expect(monthly.resetDescription(now: dec31NoonUTC, timeZone: phoenixTZ) == "resets in 12h")

        // Month length is 31 days for December (Dec 1 -> Jan 1 UTC) so midpoint pace is 50%.
        let monthLength = try #require(monthly.length)
        #expect(abs(monthLength - (31.0 * 86_400.0)) < 1.0)
        let midPace = try #require(monthly.evenPacePercent(now: decMidUTC))
        #expect(abs(midPace - 50.0) < 0.01)
        #expect(monthly.pace(now: decMidUTC) == .onTrack)

        // Compact spend formatting edge cases: zero, sub-dollar, large, CAD, JPY.
        #expect(UsageWindow.formatSpendCompact(used: 0, limit: 800, currency: "USD", verbose: true) == "$0/$800")
        #expect(UsageWindow.formatSpendCompact(used: 0.5, limit: 800, currency: "USD", verbose: false) == "$0.50/$800")
        #expect(UsageWindow.formatSpendCompact(used: 125.4, limit: 800, currency: "USD", verbose: true) == "$125/$800")
        #expect(UsageWindow.formatSpendCompact(used: 5.23, limit: 800, currency: "CAD", verbose: true) == "5.23/800 CAD")
        #expect(UsageWindow.formatSpendCompact(used: 500, limit: 80_000, currency: "JPY", verbose: true) == "¥500/¥80,000")

        // Titlebar keeps enterprise monthly spend when it is the sole window, but omits
        // overage `extra_usage` when primary rate-limit windows are already shown.
        #expect(decoded.titleBarWindows(forModel: "claude:claude-opus").map(\.key) == ["monthly"])
        let subWithExtra = ProviderUsage(
            provider: "claude",
            windows: [
                UsageWindow(key: "5h", label: "5h", usedPercent: 10),
                UsageWindow(key: "weekly", label: "wk", usedPercent: 20),
                UsageWindow(
                    key: "extra_usage",
                    label: "extra",
                    usedPercent: 25,
                    resetAt: jan1UTC.timeIntervalSince1970,
                    usedAmount: 12.5,
                    limitAmount: 50,
                    currency: "USD"
                ),
            ],
            email: "pro@example.com"
        )
        #expect(subWithExtra.windows(forModel: "claude:claude-opus").map(\.key) == ["5h", "weekly", "extra_usage"])
        #expect(subWithExtra.titleBarWindows(forModel: "claude:claude-opus").map(\.key) == ["5h", "weekly"])
        #expect(subWithExtra.windows.last?.popoverLabel == "Extra usage")

        // February non-leap (2027) vs leap (2028) month length is exact (28d vs 29d).
        // 2027-03-01T00:00:00Z = 1_803_859_200; 2028-03-01T00:00:00Z = 1_835_481_600.
        let febNonLeap = UsageWindow(key: "monthly", label: "mo", usedPercent: 10, resetAt: 1_803_859_200)
        let febLeap = UsageWindow(key: "monthly", label: "mo", usedPercent: 10, resetAt: 1_835_481_600)
        #expect(abs((try #require(febNonLeap.length)) - 28.0 * 86_400.0) < 1.0)
        #expect(abs((try #require(febLeap.length)) - 29.0 * 86_400.0) < 1.0)

        // Near-100% spend ($797 / $800, rounded to 100%) on the last day of the month does not
        // falsely trigger "Limit reached" or `.wellOver`; actually reaching/exceeding the cap does.
        let nearCap = UsageWindow(
            key: "monthly",
            label: "mo",
            usedPercent: 100,
            resetAt: jan1UTC.timeIntervalSince1970,
            usedAmount: 797,
            limitAmount: 800,
            currency: "USD"
        )
        #expect(nearCap.pace(now: dec31NoonUTC) == .onTrack)
        #expect(nearCap.paceDescription(now: dec31NoonUTC) != "Limit reached")
        let overCap = UsageWindow(
            key: "monthly",
            label: "mo",
            usedPercent: 100,
            resetAt: jan1UTC.timeIntervalSince1970,
            usedAmount: 850,
            limitAmount: 800,
            currency: "USD"
        )
        #expect(overCap.fillRatio == 1.0)
        #expect(overCap.pace(now: dec31NoonUTC) == .wellOver)
        #expect(overCap.paceDescription(now: dec31NoonUTC) == "Limit reached")

        // Negative or zero-limit amounts are rejected by `isSpendLimit`.
        let invalidSpend = UsageWindow(
            key: "monthly", label: "mo", usedPercent: 0, usedAmount: -1, limitAmount: 800, currency: "USD"
        )
        #expect(!invalidSpend.isSpendLimit)
        #expect(invalidSpend.spendDescription == nil)

        // Legacy payloads with or without removed API-equivalent fields decode cleanly.
        let legacyJSON = """
        {"provider":"claude","windows":[
          {"key":"5h","label":"5h","used_percent":12,"api_equivalent_usd":8.4,"api_equivalent_partial":true}
        ]}
        """
        let legacy = try JSONDecoder().decode(ProviderUsage.self, from: Data(legacyJSON.utf8))
        #expect(legacy.windows.count == 1)
        #expect(legacy.windows[0].usedAmount == nil)
        #expect(!legacy.windows[0].isSpendLimit)
        #expect(!legacy.windows[0].meterTooltip(now: dec1UTC).contains("API"))
    }

    @Test @MainActor func legacyPersistedUsageCacheWithRemovedApiValueFieldsDecodesCleanly() {
        let scratch = ScratchDefaults("legacyUsageCache")
        defer { scratch.remove() }
        let cacheJSON = """
        {
          "usageByProvider": {
            "claude": {
              "provider": "claude",
              "email": "dev@example.com",
              "windows": [{"key":"5h","label":"5h","used_percent":25,"api_equivalent_usd":12.5,"api_equivalent_partial":true}]
            }
          },
          "lastUpdatedByProvider": {"claude": 800000000},
          "lastUsedByProvider": {"claude": 800000000},
          "lastModelByProvider": {"claude": "claude:claude-opus-5-5"},
          "hiddenProviders": ["claude", "openai-codex", "antigravity"],
          "totalUsage": {"api_equivalent_usd": 412.37, "since": 1790000000, "by_provider": {"claude": 412.37}}
        }
        """
        scratch.defaults.set(Data(cacheJSON.utf8), forKey: "legacy-cache")
        let restored = UsageStore(
            cacheDefaults: scratch.defaults,
            cacheKey: "legacy-cache",
            fetcher: { _, _, done in done(.failure("offline")) }
        )
        #expect(restored.usageByProvider["claude"]?.windows.first?.usedPercent == 25)
        #expect(restored.email(forProvider: "claude") == "dev@example.com")
        // Title-bar-only hiding from before the slim panel must not empty the panel.
        #expect(restored.popoverProviders == UsageStore.orderedProviders)

        // Panel hiding persists under its own key.
        restored.toggleHidden("openai-codex")
        let reloaded = UsageStore(
            cacheDefaults: scratch.defaults,
            cacheKey: "legacy-cache",
            fetcher: { _, _, done in done(.failure("offline")) }
        )
        #expect(reloaded.popoverProviders == ["claude", "antigravity", "grok"])
    }

    @Test func usageDrawerGrowsWithTheMargin() {
        typealias Layout = UsagePanelLayout
        let size = CGSize(width: 1600, height: 600)
        #expect(Layout.margin(columnWidth: 1100, proseWidth: 700) == 200)
        #expect(Layout.margin(columnWidth: 600, proseWidth: 700) == 0)

        let tight = Layout.resolve(detailSize: size, margin: 40)
        #expect(tight.width == Layout.minWidth)
        #expect(tight.scale == 1)
        #expect(tight.maxBodyHeight == 600 - Layout.edgeInset - Layout.bottomInset - Layout.chromeHeight)

        let roomy = Layout.resolve(detailSize: size, margin: 200)
        #expect(roomy.width == 170)
        #expect(roomy.scale > 1 && roomy.scale < Layout.maxScale)

        let wide = Layout.resolve(detailSize: size, margin: 900)
        #expect(wide.width == Layout.maxWidth)
        #expect(abs(wide.scale - Layout.maxScale) < 0.001)

        // Before the first layout, and in a tiny window or behind a wide Inspector reserve.
        #expect(Layout.resolve(detailSize: .zero, margin: 0).width == Layout.minWidth)
        let small = Layout.resolve(detailSize: CGSize(width: 80, height: 70), margin: 0)
        #expect(small.width == 80)
        #expect(small.scale == 1)
        #expect(small.maxBodyHeight == Layout.minBodyHeight)
        let reserved = Layout.resolve(detailSize: CGSize(width: 400, height: 600), margin: 200, trailingInset: 310)
        #expect(reserved.width == 90)
        #expect(reserved.scale == 1)
    }

    @Test @MainActor func usageDrawerRefreshesPinnedProfileWithoutSwitchingTitleBar() {
        let other = UUID()
        var requested: [UUID] = []
        let store = UsageStore(
            cacheDefaults: nil,
            profileResolver: { _ in Profile.defaultID },
            profileFetcher: { provider, _, id, done in
                requested.append(id)
                let used = id == other ? 80 : 20
                done(.success(ProviderUsage(
                    provider: provider,
                    windows: [UsageWindow(key: "5h", label: "5h", usedPercent: used)], groups: nil)))
            })
        store.refreshDrawer(profileID: Profile.defaultID, directory: "/tmp")
        requested.removeAll()
        store.refreshDrawer(profileID: other, directory: "/tmp")
        store.refreshDrawer(profileID: other, directory: "/tmp")
        #expect(requested == Array(repeating: other, count: UsageStore.orderedProviders.count))
        #expect(store.activeProfileID == Profile.defaultID)
        #expect(store.displayUsage(forProvider: "claude")?.windows.first?.usedPercent == 20)
        #expect(store.displayBucket(for: other).usageByProvider["claude"]?.windows.first?.usedPercent == 80)
        #expect(!store.isStale(provider: "claude", profileID: other))
        #expect(store.loadingProviders(for: other).isEmpty)
        store.refreshDrawer(profileID: other, directory: "/tmp", force: true)
        #expect(requested.count == 2 * UsageStore.orderedProviders.count)
    }

    @Test func formatsComposerStatusElapsed() {
        #expect(ComposerStatus.formatElapsed(5) == "5s")
        #expect(ComposerStatus.formatElapsed(60) == "1m")
        #expect(ComposerStatus.formatElapsed(125) == "2m 5s")
    }

    @Test func formatsTheLiveClock() {
        #expect(ComposerStatus.liveClock(-1) == "0s")
        #expect(ComposerStatus.liveClock(59) == "59s")
        #expect(ComposerStatus.liveClock(60) == "1m 00s")
        #expect(ComposerStatus.liveClock(3599) == "59m 59s")
        #expect(ComposerStatus.liveClock(3840) == "1h 04m")
    }

    @Test func aPhaseGetsItsOwnClockOnlyOnceItIsLong() {
        #expect(ComposerStatus.phaseClock(9.9) == nil)
        #expect(ComposerStatus.phaseClock(45) == "45s")
    }

    @Test func titleBarLabelsShowOnlyWithRoomToSpare() {
        func fits(_ width: CGFloat, title: CGFloat = 200, labels: CGFloat = 220) -> Bool {
            TitleBarGeometry.fitsLabels(
                availableWidth: width, leadingIdeal: 140, centerIdeal: title, trailingIdeal: 180, labelWidth: labels)
        }
        // 140 + 200 + (180 + 220) + two 12pt gaps.
        #expect(fits(764))
        #expect(!fits(763))
        // A very long title gives way instead of hiding the labels at every width.
        #expect(fits(864, title: 2000))
        // Nothing reported yet, or the controls are in the overflow menu.
        #expect(!fits(5000, labels: 0))
        #expect(PanelSegmentLabel.labelWidth(.files, count: 12) > PanelSegmentLabel.labelWidth(.files, count: 0))
    }

    /// The names come and go as the window resizes, settle rather than flap at the edge,
    /// and never push the controls past the room they have.
    @Test @MainActor func titleBarLabelsFollowTheWindowWidth() {
        final class Probe {
            var showsLabels = false
            var changes = 0
            var trailing: CGFloat = 0
        }
        struct Reader: View {
            let probe: Probe
            @Environment(\.pcodeTitleBarShowsLabels) private var showsLabels
            var body: some View {
                HStack(spacing: 0) {
                    PanelSegmentLabel(tab: .files, status: .init(count: 12, running: true))
                    PanelSegmentLabel(tab: .activity, status: .init(count: 3))
                    PanelSegmentLabel(tab: .live)
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { probe.trailing = $0 }
                .onChange(of: showsLabels, initial: true) {
                    probe.showsLabels = showsLabels
                    probe.changes += 1
                }
            }
        }
        let probe = Probe()
        let host = NSHostingView(rootView: LabellingTitleBar(leadingInset: 0, trailingInset: 0) {
            Color.clear.frame(width: 100, height: 10)
            Color.clear.frame(width: 100, height: 10)
            Reader(probe: probe)
        })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 40),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        func settle(_ width: CGFloat) {
            window.setContentSize(NSSize(width: width, height: 40))
            for _ in 0..<4 {
                window.layoutIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
        }
        settle(800)
        #expect(probe.showsLabels)
        let icons = 3 * PanelSegmentLabel.compactWidth
        #expect(probe.trailing > icons)
        let labels = PanelSegmentLabel.labelWidth(.files, count: 12) + PanelSegmentLabel.labelWidth(.activity, count: 3)
            + PanelSegmentLabel.labelWidth(.live, count: 0)
        #expect(probe.trailing <= icons + labels)

        var shown = true
        for width in stride(from: 560 as CGFloat, through: 320, by: -10) {
            let before = probe.changes
            settle(width)
            #expect(probe.changes - before <= 1, "labels flapped at \(width)")
            #expect(shown || !probe.showsLabels, "labels came back at \(width)")
            shown = probe.showsLabels
        }
        #expect(!shown && probe.trailing == icons)
        settle(800)
        #expect(probe.showsLabels)
    }

    @Test func resolvesThreeZoneTitleBarGeometry() {
        // Wide window (1200pt total = 76 leading + 1112 avail + 12 trailing):
        // title centers over the full window at x = 600 (524 in content coords).
        let wide = TitleBarGeometry.resolve(
            availableWidth: 1112,
            leadingInset: 76,
            trailingInset: 12,
            leadingIdeal: 140,
            centerIdeal: 200,
            trailingIdeal: 280,
            spacing: 12
        )
        #expect(wide.leadingWidth == 140)
        #expect(wide.centerWidth == 200)
        #expect(wide.trailingWidth == 280)
        #expect(abs((wide.centerX + wide.centerWidth / 2) - (1200 / 2 - 76)) < 0.001)
        #expect(wide.centerX >= wide.leadingWidth + 12)
        #expect(wide.centerX + wide.centerWidth <= wide.trailingX - 12)

        // Fullscreen (16 leading + 1172 avail + 12 trailing = 1200pt):
        // true window center shifts to 600 - 16 = 584 in content coords.
        // The change counts keep their room when the title and controls press on them.
        let squeezed = TitleBarGeometry.resolve(
            availableWidth: 500, leadingInset: 0, trailingInset: 0, leadingIdeal: 260, centerIdeal: 300,
            trailingIdeal: 260, trailingReserve: 260, leadingKeeps: 120)
        #expect(squeezed.leadingWidth == 120)
        #expect(squeezed.trailingWidth == 260)
        #expect(squeezed.centerWidth == 96)

        let fullscreen = TitleBarGeometry.resolve(
            availableWidth: 1172,
            leadingInset: 16,
            trailingInset: 12,
            leadingIdeal: 140,
            centerIdeal: 200,
            trailingIdeal: 280,
            spacing: 12
        )
        #expect(abs((fullscreen.centerX + fullscreen.centerWidth / 2) - (1200 / 2 - 16)) < 0.001)

        // Medium window where true window center (328 -> [228, 428]) would collide with wide
        // trailing pills ([400, 720]): title shifts left to end at rightEdge (388 -> [188, 388]).
        let medium = TitleBarGeometry.resolve(
            availableWidth: 720,
            leadingInset: 76,
            trailingInset: 12,
            leadingIdeal: 140,
            centerIdeal: 200,
            trailingIdeal: 320,
            spacing: 12
        )
        #expect(medium.leadingWidth == 140)
        #expect(medium.trailingWidth == 320)
        #expect(medium.centerWidth == 200)
        #expect(medium.centerX == 188)

        // Wide leading cluster pushes title right of true window center (328 -> [228, 428]).
        let wideLeading = TitleBarGeometry.resolve(
            availableWidth: 720,
            leadingInset: 76,
            trailingInset: 12,
            leadingIdeal: 260,
            centerIdeal: 200,
            trailingIdeal: 120,
            spacing: 12
        )
        #expect(wideLeading.leadingWidth == 260)
        #expect(wideLeading.centerWidth == 200)
        #expect(wideLeading.centerX == 272)

        // Narrow window: center retains up to 180pt before outer pills hoard width, and nothing overlaps.
        let narrow = TitleBarGeometry.resolve(
            availableWidth: 420,
            leadingInset: 76,
            trailingInset: 12,
            leadingIdeal: 160,
            centerIdeal: 260,
            trailingIdeal: 300,
            spacing: 12
        )
        #expect(narrow.leadingWidth >= 0)
        #expect(narrow.centerWidth >= 180)
        #expect(narrow.trailingWidth >= 0)
        #expect(narrow.centerX >= narrow.leadingWidth + 12)
        #expect(narrow.centerX + narrow.centerWidth <= narrow.trailingX - 12)

        // Trailing drops cleanly to 0 when budget falls below trailingMin (no 1pt sliver).
        let droppedTrailing = TitleBarGeometry.resolve(
            availableWidth: 300,
            leadingInset: 76,
            trailingInset: 12,
            leadingIdeal: 120,
            centerIdeal: 200,
            trailingIdeal: 150,
            leadingMin: 40,
            trailingMin: 60,
            spacing: 12
        )
        #expect(droppedTrailing.trailingWidth == 0)
        #expect(droppedTrailing.leadingWidth == 108)
        #expect(droppedTrailing.centerWidth == 180)
        #expect(droppedTrailing.centerX == 120)

        // Empty outer clusters: center gets full window centering with no wasted gaps.
        let centerOnly = TitleBarGeometry.resolve(
            availableWidth: 500,
            leadingInset: 76,
            trailingInset: 12,
            leadingIdeal: 0,
            centerIdeal: 200,
            trailingIdeal: 0,
            spacing: 12
        )
        #expect(centerOnly.leadingWidth == 0)
        #expect(centerOnly.trailingWidth == 0)
        #expect(centerOnly.centerWidth == 200)
        #expect(abs((centerOnly.centerX + centerOnly.centerWidth / 2) - ((500 + 76 + 12) / 2 - 76)) < 0.001)

        // Empty trailing cluster: no trailing gap reserved.
        let noTrailing = TitleBarGeometry.resolve(
            availableWidth: 400,
            leadingInset: 16,
            trailingInset: 12,
            leadingIdeal: 120,
            centerIdeal: 300,
            trailingIdeal: 0,
            spacing: 12
        )
        #expect(noTrailing.trailingWidth == 0)
        #expect(noTrailing.centerX == 132)
        #expect(noTrailing.centerWidth == 268)

        // Degenerate zero width never produces negative dimensions.
        let zero = TitleBarGeometry.resolve(
            availableWidth: 0,
            leadingInset: 76,
            trailingInset: 12,
            leadingIdeal: 120,
            centerIdeal: 200,
            trailingIdeal: 200,
            spacing: 12
        )
        #expect(zero.leadingWidth == 0)
        #expect(zero.centerWidth == 0)
        #expect(zero.trailingWidth == 0)

        // Canvas centering with sidebar open (2560pt total, 284pt sidebar, 8pt right outer inset):
        // title centers over [284, 2552] -> window x = 1418 instead of full-window x = 1280.
        let canvasWide = TitleBarGeometry.resolve(
            availableWidth: 2560 - 284 - 84,
            leadingInset: 284,
            trailingInset: 84,
            leadingIdeal: 180,
            centerIdeal: 240,
            trailingIdeal: 300,
            spacing: 12,
            canvasLeadingInset: 284,
            canvasTrailingInset: 8
        )
        #expect(abs((284 + canvasWide.centerX + canvasWide.centerWidth / 2) - 1418) < 0.001)

        // Sidebar closed (canvasLeadingInset == canvasTrailingInset == 8) matches full window center.
        let canvasCollapsed = TitleBarGeometry.resolve(
            availableWidth: 2560 - 120 - 84,
            leadingInset: 120,
            trailingInset: 84,
            leadingIdeal: 180,
            centerIdeal: 240,
            trailingIdeal: 300,
            spacing: 12,
            canvasLeadingInset: 8,
            canvasTrailingInset: 8
        )
        #expect(abs((120 + canvasCollapsed.centerX + canvasCollapsed.centerWidth / 2) - 1280) < 0.001)
    }

    @Test func sandboxStateDecodesFromSessionState() {
        var state = HostClientState()
        #expect(state.sandbox == nil)

        state.applySession([
            "model": "anthropic:claude-sonnet-4-6",
            "sandbox": [
                "enabled": true,
                "default_enabled": false,
                "locked": false,
                "backend": "seatbelt",
                "shell_sandbox": true,
                "writable": ["/tmp/repo", "/tmp/extra"],
                "session_grants": ["/tmp/extra"],
                "project_grants": ["/tmp/project-extra"],
                "global_grants": ["/tmp/global-extra"],
                "config_path": "/Users/test/.config/pcode/sandbox.json",
                "config_error": "",
            ] as [String: Any],
        ])

        #expect(state.sandbox == SandboxState(
            enabled: true,
            defaultEnabled: false,
            locked: false,
            backend: "seatbelt",
            shellSandbox: true,
            writable: ["/tmp/repo", "/tmp/extra"],
            sessionGrants: ["/tmp/extra"],
            projectGrants: ["/tmp/project-extra"],
            globalGrants: ["/tmp/global-extra"],
            configPath: "/Users/test/.config/pcode/sandbox.json",
            configError: ""))
    }

    @Test func sandboxFromPreferencesMatchesPythonFallback() {
        #expect(SandboxState.fromPreferences([:]).enabled == false)
        #expect(SandboxState.fromPreferences(["sandbox": "on"]).enabled == true)
        #expect(SandboxState.fromPreferences(["sandbox": "off", "extensions_on": "sandbox"]).enabled == false)
        #expect(SandboxState.fromPreferences(["extensions_on": "manager, sandbox"]).enabled == true)
        #expect(SandboxState.fromPreferences(["sandbox": "", "extensions_on": "sandbox"]).enabled == true)
    }

    @Test func mcpStateDecodesAndSummarizesStripPill() {
        var state = HostClientState()
        #expect(state.mcp == nil)

        state.applySession([
            "model": "anthropic:claude-sonnet-4-6",
            "mcp": [
                "available": true,
                "config_path": "/Users/test/.config/pcode/mcp.json",
                "config_error": "",
                "busy": false,
                "enabling_defaults": false,
                "status": "",
                "servers": [
                    [
                        "name": "atlassian",
                        "enabled": true,
                        "default_on": true,
                        "default_source": "global",
                        "transport": "http",
                        "url": "https://mcp.atlassian.com/v1/mcp",
                        "description": "Jira & Confluence",
                        "oauth": true,
                        "enabling": false,
                        "needs_sign_in": false,
                        "error": "",
                        "configured": true,
                    ],
                    [
                        "name": "datadog",
                        "enabled": true,
                        "default_on": true,
                        "default_source": "profile",
                        "transport": "http",
                        "url": "https://mcp.datadoghq.com/mcp",
                        "description": "",
                        "oauth": true,
                        "enabling": false,
                        "needs_sign_in": false,
                        "error": "",
                        "configured": true,
                    ],
                    [
                        "name": "local",
                        "enabled": false,
                        "default_on": false,
                        "default_source": "global",
                        "transport": "stdio",
                        "url": "",
                        "description": "",
                        "oauth": false,
                        "enabling": false,
                        "needs_sign_in": false,
                        "error": "",
                        "configured": true,
                    ],
                ],
            ] as [String: Any],
        ])

        let mcp = state.mcp
        #expect(mcp != nil)
        #expect(mcp?.shouldShowIndicator == true)
        #expect(mcp?.enabledCount == 2)
        #expect(mcp?.tone == .active)
        #expect(mcp?.pillLabel == "MCP 2")
        #expect(mcp?.tooltipText.contains("atlassian, datadog") == true)
        #expect(mcp?.servers[0].subtitle == "Jira & Confluence")
        #expect(mcp?.servers[1].subtitle == "mcp.datadoghq.com")
        #expect(mcp?.servers[2].subtitle == "stdio (local command)")

        // Needs sign-in elevates to warning tone and concise label.
        var warningMCP = mcp!
        warningMCP.servers[1].enabled = false
        warningMCP.servers[1].needsSignIn = true
        #expect(warningMCP.tone == .warning)
        #expect(warningMCP.pillLabel == "MCP 1 · 1 sign-in")

        // Server error elevates to error tone.
        var errorMCP = warningMCP
        errorMCP.servers[2].error = "Command not found"
        #expect(errorMCP.tone == .error)
        #expect(errorMCP.pillLabel == "MCP 1 · 2 issues")

        // Empty config hides the indicator entirely.
        let empty = MCPState()
        #expect(empty.shouldShowIndicator == false)

        // Broken mcp.json surfaces error tone even with no servers.
        let broken = MCPState.decode([
            "available": false,
            "locked": true,
            "can_edit_defaults": false,
            "config_path": "/Users/test/.config/pcode/mcp.json",
            "config_error": "Cannot read MCP configuration (expected JSON)",
            "busy": true,
            "enabling_defaults": false,
            "status": "Enabling…",
            "servers": [
                ["name": "a", "enabling": true, "needs_sign_in": true],
            ],
        ])!
        #expect(broken.shouldShowIndicator == true)
        #expect(broken.locked == true)
        #expect(broken.canEditDefaults == false)
        #expect(broken.tone == .error)
        #expect(broken.pillLabel == "MCP · error")
        // While a server is actively enabling, it does not double-count as needing sign-in.
        #expect(broken.needsSignInServers.isEmpty)

        // Disconnecting clears transient busy/enabling flags so the pill stops spinning.
        var disconnected = broken
        disconnected.clearTransientBusy()
        #expect(disconnected.busy == false)
        #expect(disconnected.status == "")
        #expect(disconnected.servers[0].enabling == false)
        #expect(disconnected.needsSignInServers.count == 1)
    }

    @Test func decodesDelegateToolStartedWorkerStatusMetadataChildTextAndChildPlan() {
        let delegateArgs = #"{"model":"claude:sonnet","workspace_mode":"isolated","plan_step":"s2","task":"Check tests"}"#
        let delegateEvent = HostEventDecoder.decodeRuntimeEvent(
            kind: "ToolStarted",
            fields: [
                "call_id": "d1",
                "parent_call_id": "",
                "name": "delegate_task",
                "detail": "reviewer · Check tests",
                "command": "",
                "purpose": "Checking tests",
                "arguments": delegateArgs,
                "agent": "reviewer",
                "task": "Check tests",
                "activity": "thinking",
            ]
        )
        #expect(delegateEvent == .toolStarted(
            callID: "d1",
            parentCallID: "",
            name: "delegate_task",
            detail: "reviewer · Check tests",
            command: "",
            purpose: "Checking tests",
            arguments: delegateArgs,
            agent: "reviewer",
            task: "Check tests",
            activity: "thinking"
        ))

        // Non-edit, non-delegate tools drop raw arguments to avoid retaining large payloads.
        let readEvent = HostEventDecoder.decodeRuntimeEvent(
            kind: "ToolStarted",
            fields: [
                "call_id": "r1",
                "name": "read_file",
                "detail": "README.md",
                "arguments": #"{"path":"README.md"}"#,
            ]
        )
        #expect(readEvent == .toolStarted(
            callID: "r1",
            parentCallID: "",
            name: "read_file",
            detail: "README.md",
            command: "",
            purpose: "",
            arguments: ""
        ))

        let workerEvent = HostEventDecoder.decodeRuntimeEvent(
            kind: "WorkerStatus",
            fields: [
                "call_id": "d1",
                "worker_id": "w4",
                "question": "Keep old API?",
                "status": "waiting",
                "fallback": "Preserve legacy path",
                "tokens": NSNumber(value: 14_200),
                "review": "ready to merge",
                "workspace": "isolated",
                "model": "antigravity:gemini-4-neon",
            ]
        )
        #expect(workerEvent == .workerStatus(
            callID: "d1",
            workerID: "w4",
            question: "Keep old API?",
            answered: nil,
            status: "waiting",
            fallback: "Preserve legacy path",
            tokens: 14_200,
            review: "ready to merge",
            workspace: "isolated",
            model: "antigravity:gemini-4-neon"
        ))

        let childText = HostEventDecoder.decodeRuntimeEvent(
            kind: "ChildText",
            fields: ["call_id": "d1", "text": "Inspecting parser", "thinking": true, "start": true]
        )
        #expect(childText == .childText(callID: "d1", text: "Inspecting parser", thinking: true, start: true))
        #expect(HostEventDecoder.decodeRuntimeEvent(kind: "ChildText", fields: ["text": "orphan"]) == nil)

        let childPlan = HostEventDecoder.decodeRuntimeEvent(
            kind: "ChildPlan",
            fields: [
                "call_id": "d1",
                "items": [
                    ["id": "1", "content": "Read tests", "status": "completed"],
                    ["id": "2", "content": "Add cases", "status": "in_progress", "active_form": "Adding cases"],
                ],
            ]
        )
        #expect(childPlan == .childPlan(callID: "d1", items: [
            PlanItem(id: "1", content: "Read tests", status: "completed", activeForm: "", size: nil),
            PlanItem(id: "2", content: "Add cases", status: "in_progress", activeForm: "Adding cases", size: nil),
        ]))
        #expect(HostEventDecoder.decodeRuntimeEvent(kind: "ChildPlan", fields: ["items": []]) == nil)
    }
}

/// `ComposerSession` publishes `state` only when something observers read changed.
extension HostStateTests {
    @MainActor private func makeSession(_ id: String) -> ComposerSession {
        let session = ComposerSession(
            directory: FileManager.default.temporaryDirectory.path,
            resumeSessionID: nil, launchHostID: id, existingHostID: id)
        session.attachForTesting()
        return session
    }

    @MainActor @Test func toolTargetDeltasDuringATurnPublishNothingAndFoldIntoTheNextPublish() {
        let session = makeSession("cafe1001")
        defer { session.stop() }
        let deltas: [[String: Any]] = [
            ["busy": true, "prompt_state": "running", "status": "Reading file · a.swift…"],
            ["status": "Reading file · b.swift…"],
            ["status": "Reading file · c.swift…"],
            ["status": "Running shell · make lint…"],
            ["status": "Reading file · d.swift…"],
        ]
        var expected = session.state
        session.receive("state", [deltas[0]], [:])
        expected.applyActivity(deltas[0])
        #expect(session.state == expected)
        let visible = session.composerStatus

        var statePublishes = 0
        let watch = session.$state.dropFirst().sink { _ in statePublishes += 1 }
        defer { watch.cancel() }
        for delta in deltas.dropFirst() {
            session.receive("state", [delta], [:])
            expected.applyActivity(delta)
        }
        #expect(statePublishes == 0)
        #expect(session.currentState == expected)
        // The strip shows its debounced phase until that commits on its own clock.
        #expect(session.composerStatus == visible)

        let end: [String: Any] = ["busy": false, "prompt_state": "", "turn_outcome": "done", "status": ""]
        session.receive("state", [end], [:])
        expected.applyActivity(end)
        #expect(statePublishes == 1)
        #expect(session.state == expected)
        #expect(session.currentState == expected)
    }

    @MainActor @Test func heldStatusIsPublishedWithTheNextOtherChange() {
        let session = makeSession("cafe1002")
        defer { session.stop() }
        session.receive("state", [["busy": true, "prompt_state": "running", "status": "Thinking…"]], [:])
        session.receive("state", [["status": "Reading file · a.swift…"]], [:])
        #expect(session.state.status == "Thinking…")
        session.receive("state", [["job_count": 2]], [:])
        #expect(session.state.status == "Reading file · a.swift…")
        #expect(session.state.jobCount == 2)
        #expect(session.currentState == session.state)
    }

    @MainActor @Test func statusThatChangesADerivedFlagIsPublished() {
        let session = makeSession("cafe1003")
        defer { session.stop() }
        session.receive("state", [["busy": true]], [:])
        #expect(!session.state.isOnlyEnablingMCPDefaults)
        session.receive("state", [["status": "Enabling default MCP servers…"]], [:])
        #expect(session.state.isOnlyEnablingMCPDefaults)
        #expect(session.state.status == "Enabling default MCP servers…")
    }

    @MainActor @Test func otherFieldsStillPublishEachChange() {
        let session = makeSession("cafe1004")
        defer { session.stop() }
        var statePublishes = 0
        let watch = session.$state.dropFirst().sink { _ in statePublishes += 1 }
        defer { watch.cancel() }
        session.receive("state", [["busy": true, "prompt_state": "running"]], [:])
        session.receive("state", [["queued_prompts": ["next"], "queued_modes": ["queue"]]], [:])
        session.receive("state", [["job_count": 1]], [:])
        #expect(statePublishes == 3)
        #expect(session.state.queuedPrompts == ["next"])
    }

    @MainActor @Test func sandboxToggleSurvivesPendingHeldStatus() {
        let session = makeSession("cafe1005")
        defer { session.stop() }
        session.receive("state", [["busy": true, "prompt_state": "running", "status": "Thinking…"]], [:])
        // Hold a hidden status delta in `heldState` without publishing it.
        session.receive("state", [["status": "Reading file · a.swift…"]], [:])
        #expect(session.state.status == "Thinking…")
        #expect(session.currentState.status == "Reading file · a.swift…")

        // Optimistic sandbox toggles must fold into `setState(currentState)` so the next
        // unrelated delta cannot revert them from a stale `heldState`.
        session.setSandboxEnabled(true)
        #expect(session.state.sandbox?.enabled == true)
        #expect(session.currentState.sandbox?.enabled == true)
        session.receive("state", [["status": "Reading file · b.swift…"]], [:])
        session.setSandboxDefault(true)
        #expect(session.state.sandbox?.defaultEnabled == true)
        session.receive("state", [["job_count": 1]], [:])
        #expect(session.state.sandbox?.enabled == true)
        #expect(session.state.sandbox?.defaultEnabled == true)
        #expect(session.state.jobCount == 1)
        #expect(session.currentState == session.state)
    }
}
