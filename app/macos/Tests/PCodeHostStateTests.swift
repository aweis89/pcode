import Foundation
import Testing
@testable import Ghostty

/// Session state from the host's `observe_transcript` stream (`state`, `session_changed`).
struct PCodeHostStateTests {
    @Test func decodesStateDeltaOfTrackedFields() {
        let event = PCodeHostEventDecoder.decodeRPCCall(
            method: "state",
            args: [["busy": true, "prompt_state": "running", "turn_outcome": "", "queued": 2]],
            kwargs: [:])
        #expect(event == .sessionState(PCodeHostSessionDelta(busy: true, promptState: "running", turnOutcome: "")))
    }

    @Test func decodesPartialStateDelta() {
        let event = PCodeHostEventDecoder.decodeRPCCall(
            method: "state", args: [["turn_outcome": "failed"]], kwargs: [:])
        #expect(event == .sessionState(PCodeHostSessionDelta(turnOutcome: "failed")))
    }

    @Test func dropsStateDeltaOfOnlyUntrackedFields() {
        let event = PCodeHostEventDecoder.decodeRPCCall(
            method: "state", args: [["queued": 1, "notice": "hi", "notice_expires": 3.5]], kwargs: [:])
        #expect(event == nil)
        #expect(PCodeHostEventDecoder.decodeRPCCall(method: "state", args: [], kwargs: [:]) == nil)
    }

    @Test func decodesStateDeltaFromJSONWire() throws {
        // Booleans arrive as NSNumber from JSONSerialization, as on the socket.
        let line = #"{"type":"notify","method":"state","args":[{"busy":false,"prompt_state":"done"}],"kwargs":{}}"#
        let obj = try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        let event = PCodeHostEventDecoder.decodeRPCCall(
            method: obj["method"] as! String, args: obj["args"] as! [Any], kwargs: obj["kwargs"] as! [String: Any])
        #expect(event == .sessionState(PCodeHostSessionDelta(busy: false, promptState: "done")))
    }

    @Test func decodesSessionChanged() {
        #expect(PCodeHostEventDecoder.decodeRPCCall(method: "session_changed", args: [], kwargs: [:]) == .sessionChanged(""))
        #expect(PCodeHostEventDecoder.decodeRPCCall(method: "session_changed", args: ["s2"], kwargs: [:]) == .sessionChanged("s2"))
    }

    @Test func decodesNotesWarningsAndErrors() {
        #expect(PCodeHostEventDecoder.decodeRPCCall(method: "note", args: ["loaded"], kwargs: [:]) == .note("loaded"))
        #expect(PCodeHostEventDecoder.decodeRPCCall(method: "retained_note", args: ["context"], kwargs: [:]) == .note("context"))
        #expect(PCodeHostEventDecoder.decodeRPCCall(method: "warning", args: ["heads up"], kwargs: [:]) == .warning("heads up"))
        #expect(PCodeHostEventDecoder.decodeRPCCall(method: "error", args: ["boom"], kwargs: [:]) == .error("boom"))
        // Nothing to show: no event.
        #expect(PCodeHostEventDecoder.decodeRPCCall(method: "note", args: [""], kwargs: [:]) == nil)
        #expect(PCodeHostEventDecoder.decodeRPCCall(method: "warning", args: [""], kwargs: [:]) == nil)
        #expect(PCodeHostEventDecoder.decodeRPCCall(method: "error", args: [""], kwargs: [:]) == nil)
        #expect(PCodeHostEventDecoder.decodeRPCCall(method: "error", args: [], kwargs: [:]) == nil)
        #expect(PCodeHostEventDecoder.decodeRPCCall(method: "retained_note", args: [], kwargs: [:]) == nil)
    }

    @Test func foldsDeltasAndKeepsUnchangedFields() {
        var state = PCodeHostSessionState()
        state.sessionID = "abc"
        var changed = state.apply(.sessionState(PCodeHostSessionDelta(busy: true, promptState: "running")))
        #expect(changed)
        #expect(state.busy && state.promptState == "running" && state.turnOutcome == "")
        changed = state.apply(.sessionState(PCodeHostSessionDelta(busy: false, turnOutcome: "done")))
        #expect(changed)
        #expect(state == {
            var s = PCodeHostSessionState()
            s.sessionID = "abc"
            s.promptState = "running"
            s.turnOutcome = "done"
            return s
        }())
        // Repeating a value is not a change; transcript events leave the state alone.
        for event in [PCodeHostEvent.sessionState(PCodeHostSessionDelta(busy: false)), .textDelta("hi"), .sessionChanged(""), .sessionChanged("abc")] {
            changed = state.apply(event)
            #expect(!changed)
        }
        changed = state.apply(.sessionChanged("def"))
        #expect(changed)
        #expect(state.sessionID == "def")
    }

    @Test func conversationResetClearsSessionAndOutcome() {
        var state = PCodeHostSessionState()
        state.sessionID = "abc"
        state.turnOutcome = "failed"
        state.promptState = "failed"
        let changed = state.apply(.conversationReset)
        #expect(changed)
        #expect(state.sessionID == "" && state.turnOutcome == "")
        #expect(state.promptState == "failed")
    }

    @Test func welcomeSeedsSessionAndBusy() {
        let welcome = PCodeHostSocketClient.decodeWelcome([
            "type": "ready", "id": "h1", "session_id": "s1", "title": "t", "state": "working",
            "queued_prompts": ["steer me", "next turn", "wake"],
            "queued_modes": ["steering", "queue", "provider_wake"],
            "history": [], "calls": [["state", [["turn_outcome": "done"]], [:]]],
        ])
        #expect(welcome.hostState == "working")
        var state = PCodeHostSessionState(welcome: welcome)
        #expect(state.sessionID == "s1" && state.busy && state.promptState == "running")
        #expect(state.pendingPrompts.map(\.mode) == [.steering, .queued])
        #expect(state.pendingPrompts.map(\.text) == ["steer me", "next turn"])
        for event in welcome.catchUpCalls { state.apply(event) }
        #expect(state.turnOutcome == "done")
        let idle = PCodeHostSessionState(welcome: PCodeHostSocketClient.decodeWelcome(["state": "idle"]))
        #expect(!idle.busy && idle.promptState == "" && idle.pendingPrompts.isEmpty)
    }

    @Test func foldsQueuedPromptsAndClearsOnReset() {
        var state = PCodeHostSessionState()
        let deltaEvent = PCodeHostEventDecoder.decodeRPCCall(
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
        let welcome = PCodeHostSocketClient.decodeWelcome([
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

        let legacyWelcome = PCodeHostSocketClient.decodeWelcome([
            "type": "ready", "id": "h1", "session_id": "s1", "title": "t", "state": "idle",
            "history": [], "calls": [],
        ])
        #expect(legacyWelcome.model == "")
        #expect(legacyWelcome.rateLimitFallbackFrom == "")
        #expect(legacyWelcome.effort == "")
        #expect(legacyWelcome.context == "")

        let event = PCodeHostEventDecoder.decodeRPCCall(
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
        #expect(PCodeHostEventDecoder.decodeRPCCall(method: "session_metadata", args: [], kwargs: [:]) == nil)

        var clientState = PCodeHostClientState()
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
        let duo = PCodeModelTeamInfo(
            name: "duo",
            lead: "claude:claude-opus-4-6",
            worker: "openai-codex:gpt-5.4"
        )
        let teamDict: [String: Any] = [
            "name": "duo",
            "lead": "claude:claude-opus-4-6",
            "worker": "openai-codex:gpt-5.4",
        ]

        let welcome = PCodeHostSocketClient.decodeWelcome([
            "type": "ready", "id": "h1", "session_id": "s1", "title": "t", "state": "idle",
            "model": "claude:claude-opus-4-6",
            "team": teamDict,
            "history": [], "calls": [],
        ])
        #expect(welcome.team == duo)

        let noTeamWelcome = PCodeHostSocketClient.decodeWelcome([
            "type": "ready", "id": "h1", "session_id": "s1", "title": "t", "state": "idle",
            "team": NSNull(),
            "history": [], "calls": [],
        ])
        #expect(noTeamWelcome.team == nil)

        let metaEvent = PCodeHostEventDecoder.decodeRPCCall(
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

        var clientState = PCodeHostClientState()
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
        let split = PCodeSessionMetadataDisplay.splitModel("antigravity:gemini-4-neon")
        #expect(split.provider == "antigravity")
        #expect(split.name == "gemini-4-neon")

        let multiColon = PCodeSessionMetadataDisplay.splitModel("ollama:llama3:8b")
        #expect(multiColon.provider == "ollama")
        #expect(multiColon.name == "llama3:8b")

        for edge in ["preview", ":foo", "foo:"] {
            let parsed = PCodeSessionMetadataDisplay.splitModel(edge)
            #expect(parsed.provider == nil)
            #expect(parsed.name == edge)
        }

        #expect(PCodeSessionMetadataDisplay.normalizedEffort("medium") == "medium")
        #expect(PCodeSessionMetadataDisplay.normalizedEffort("n/a") == nil)
        #expect(PCodeSessionMetadataDisplay.normalizedEffort("") == nil)

        #expect(abs((PCodeSessionMetadataDisplay.contextFillRatio("50k/200k") ?? -1) - 0.25) < 0.001)
        #expect(abs((PCodeSessionMetadataDisplay.contextFillRatio("~1.5m/2m") ?? -1) - 0.75) < 0.001)
        #expect(abs((PCodeSessionMetadataDisplay.contextFillRatio("250k/200k") ?? -1) - 1.0) < 0.001)
        #expect(PCodeSessionMetadataDisplay.contextFillRatio("0/200k") == 0.0)
        #expect(PCodeSessionMetadataDisplay.contextFillRatio("42k/?") == nil)
        #expect(PCodeSessionMetadataDisplay.contextFillRatio("inf/200k") == nil)
        #expect(PCodeSessionMetadataDisplay.contextFillRatio("") == nil)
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
        let usage = try JSONDecoder().decode(PCodeProviderUsage.self, from: Data(json.utf8))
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
            PCodeUsageWindow(key: "weekly", label: "wk", usedPercent: 6, resetAt: 1_000_000 + 6 * 86_400)
                .displayLabel(now: now) == "6d"
        )
        #expect(
            PCodeUsageWindow(key: "weekly", label: "wk", usedPercent: 6, resetAt: 1_000_000 + 5 * 3_600 + 30 * 60)
                .displayLabel(now: now) == "5h30m"
        )
        #expect(
            PCodeUsageWindow(key: "weekly", label: "wk", usedPercent: 6, resetAt: 1_000_000 + 5 * 3_600)
                .displayLabel(now: now) == "5h"
        )
        #expect(
            PCodeUsageWindow(key: "weekly", label: "wk", usedPercent: 6, resetAt: 1_000_000 + 45 * 60)
                .displayLabel(now: now) == "45m"
        )
        #expect(
            PCodeUsageWindow(key: "weekly", label: "wk", usedPercent: 6, resetAt: 1_000_000 + 15)
                .displayLabel(now: now) == "1m"
        )
        // Missing, already-elapsed, non-finite, or overflowing reset times fall back to `wk`.
        #expect(
            PCodeUsageWindow(key: "weekly", label: "wk", usedPercent: 6, resetAt: nil)
                .displayLabel(now: now) == "wk"
        )
        #expect(
            PCodeUsageWindow(key: "weekly", label: "wk", usedPercent: 6, resetAt: 1_000_000)
                .displayLabel(now: now) == "wk"
        )
        #expect(
            PCodeUsageWindow(key: "weekly", label: "wk", usedPercent: 6, resetAt: 999_000)
                .displayLabel(now: now) == "wk"
        )
        #expect(
            PCodeUsageWindow(key: "weekly", label: "wk", usedPercent: 6, resetAt: .nan)
                .displayLabel(now: now) == "wk"
        )
        #expect(
            PCodeUsageWindow(key: "weekly", label: "wk", usedPercent: 6, resetAt: .infinity)
                .displayLabel(now: now) == "wk"
        )
        #expect(
            PCodeUsageWindow(key: "weekly", label: "wk", usedPercent: 6, resetAt: 1e30)
                .displayLabel(now: now) == "wk"
        )
    }

    @Test @MainActor func usageStoreCachesAndHonorsCooldowns() {
        var fetches: [String] = []
        var nextResult: PCodeUsageStore.FetchResult = .success(PCodeProviderUsage(
            provider: "claude",
            windows: [
                PCodeUsageWindow(key: "5h", label: "5h", usedPercent: 6),
                PCodeUsageWindow(key: "weekly", label: "wk", usedPercent: 9),
            ],
            groups: nil))
        var pendingCompletion: (@Sendable (PCodeUsageStore.FetchResult) -> Void)?
        var holdNext = false
        let store = PCodeUsageStore(
            ttl: 180,
            syncCooldown: 60,
            failureBackoff: 120,
            cacheDefaults: nil
        ) { provider, _, done in
            fetches.append(provider)
            if holdNext {
                pendingCompletion = done
            } else {
                done(nextResult)
            }
        }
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
        store.refreshIfNeeded(forModel: "claude:claude-sonnet", directory: "/tmp", afterTurn: true, now: t0.addingTimeInterval(90))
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
        let scratch = PCodeScratchDefaults("usageStore")
        defer { scratch.remove() }
        let defaults = scratch.defaults

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let store1 = PCodeUsageStore(
            ttl: 180,
            recentWindowDays: 7,
            cacheDefaults: defaults,
            cacheKey: "usage-cache"
        ) { provider, _, done in
            switch provider {
            case "claude":
                done(.success(PCodeProviderUsage(
                    provider: "claude",
                    windows: [PCodeUsageWindow(key: "5h", label: "5h", usedPercent: 42)],
                    groups: nil)))
            case "antigravity":
                done(.success(PCodeProviderUsage(
                    provider: "antigravity",
                    windows: [],
                    groups: [
                        PCodeUsageGroup(name: "Gemini", windows: [PCodeUsageWindow(key: "5h", label: "5h", usedPercent: 10)]),
                        PCodeUsageGroup(name: "Claude / GPT", windows: [PCodeUsageWindow(key: "5h", label: "5h", usedPercent: 55)]),
                    ])))
            default:
                done(.failure("Not logged in"))
            }
        }

        store1.refreshIfNeeded(forModel: "antigravity:claude-opus", directory: "/tmp", now: t0)
        store1.refreshIfNeeded(forModel: "claude:claude-sonnet", directory: "/tmp", now: t0.addingTimeInterval(120))
        #expect(store1.recentProviders(activeModel: "claude:claude-sonnet", now: t0.addingTimeInterval(120)) == ["claude", "antigravity"])

        // Fresh store loads persisted usage and last-used model immediately without fetching.
        var fetches: [String] = []
        let store2 = PCodeUsageStore(
            ttl: 180,
            recentWindowDays: 7,
            cacheDefaults: defaults,
            cacheKey: "usage-cache"
        ) { provider, _, done in
            fetches.append(provider)
            done(.failure("unexpected"))
        }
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
        let store = PCodeUsageStore(
            ttl: 180,
            failureBackoff: 120,
            cacheDefaults: nil
        ) { provider, _, done in
            fetches.append(provider)
            if provider == "claude", failClaude {
                done(.failure("Not logged in"))
            } else {
                done(.success(PCodeProviderUsage(
                    provider: provider,
                    windows: [PCodeUsageWindow(key: "5h", label: "5h", usedPercent: 20)],
                    groups: nil)))
            }
        }
        let t0 = Date(timeIntervalSince1970: 5_000)
        store.refreshAll(directory: "/tmp", force: false, now: t0)
        #expect(fetches == ["claude", "openai-codex", "antigravity"])
        #expect(store.errorByProvider["claude"] == "Not logged in")

        // Non-forced refresh within TTL/backoff does nothing.
        store.refreshAll(directory: "/tmp", force: false, now: t0.addingTimeInterval(10))
        #expect(fetches.count == 3)

        // Forced refresh refetches all three and clears the error once Claude succeeds.
        failClaude = false
        store.refreshAll(directory: "/tmp", force: true, now: t0.addingTimeInterval(10))
        #expect(fetches.count == 6)
        #expect(store.errorByProvider["claude"] == nil)
        #expect(store.windows(forProvider: "claude").map(\.usedPercent) == [20])

        let resetWindow = PCodeUsageWindow(key: "5h", label: "5h", usedPercent: 20, resetAt: t0.timeIntervalSince1970 + 2 * 3600 + 15 * 60)
        #expect(resetWindow.resetDescription(now: t0) == "resets in 2h 15m")
        #expect(PCodeUsageStyle.relativeUpdatedText(from: t0, now: t0.addingTimeInterval(10)) == "Updated just now")
        #expect(PCodeUsageStyle.relativeUpdatedText(from: t0, now: t0.addingTimeInterval(50)) == "Updated just now")
        #expect(PCodeUsageStyle.relativeUpdatedText(from: t0, now: t0.addingTimeInterval(180)) == "Updated 3m ago")
    }

    @Test func usageWindowPaceComparesUsageWithEvenSpending() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let day = 86_400.0
        func weekly(_ used: Int, daysLeft: Double?) -> PCodeUsageWindow {
            PCodeUsageWindow(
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
        let session = PCodeUsageWindow(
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
            let window = PCodeUsageWindow(key: "weekly", label: "wk", usedPercent: 40, resetAt: bad)
            #expect(window.pace(now: now) == nil)
            #expect(!window.hasReset(now: now))
        }
        #expect(weekly(40, daysLeft: 7.05).evenPacePercent(now: now) == 0)
        #expect(
            PCodeUsageWindow(key: "custom", label: "custom", usedPercent: 40, resetAt: now.timeIntervalSince1970 + day)
                .pace(now: now) == nil)

        // The style colours by pace when known, else by how full the window is.
        #expect(PCodeUsageStyle.pace(for: weekly(88, daysLeft: 0.7), now: now) == .onTrack)
        #expect(PCodeUsageStyle.pace(for: weekly(30, daysLeft: 6.5), now: now) == .wellOver)
        #expect(PCodeUsageStyle.pace(for: weekly(74, daysLeft: nil), now: now) == .onTrack)
        #expect(PCodeUsageStyle.pace(for: weekly(80, daysLeft: nil), now: now) == .over)
        #expect(PCodeUsageStyle.pace(for: weekly(95, daysLeft: nil), now: now) == .wellOver)
        // Past its reset the percent is stale, not a warning.
        #expect(PCodeUsageStyle.pace(for: weekly(95, daysLeft: -0.1), now: now) == .onTrack)

        // Only the weekly window has a countdown, which compact pill entries keep.
        #expect(weekly(40, daysLeft: 3.5).countdownLabel(now: now) == "3d12h")
        #expect(weekly(40, daysLeft: nil).countdownLabel(now: now) == nil)
        #expect(session.countdownLabel(now: now) == nil)
    }

    @Test @MainActor func usageStoreEvictsOnLogoutAndHonorsHiddenProviders() throws {
        let scratch = PCodeScratchDefaults("usageStoreHide")
        defer { scratch.remove() }
        let defaults = scratch.defaults

        var fetches: [String] = []
        var codexError: String?
        let store = PCodeUsageStore(
            ttl: 180,
            failureBackoff: 120,
            cacheDefaults: defaults,
            cacheKey: "usage-cache"
        ) { provider, _, done in
            fetches.append(provider)
            if provider == "openai-codex", let codexError {
                done(.failure(codexError))
                return
            }
            done(.success(PCodeProviderUsage(
                provider: provider,
                windows: [PCodeUsageWindow(key: "5h", label: "5h", usedPercent: 25)],
                groups: nil)))
        }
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

        // Hiding a provider excludes it from titlebar and skips background polling, and persists.
        store.toggleHidden("claude")
        #expect(store.isHidden("claude"))
        #expect(store.recentProviders(activeModel: "claude:claude-sonnet", now: t0.addingTimeInterval(400)).isEmpty)
        let fetchCountBefore = fetches.count
        store.refreshRecentIfNeeded(activeModel: "claude:claude-sonnet", directory: "/tmp", now: t0.addingTimeInterval(700))
        #expect(fetches.count == fetchCountBefore)

        let reloaded = PCodeUsageStore(cacheDefaults: defaults, cacheKey: "usage-cache") { _, _, done in
            done(.failure("unexpected"))
        }
        #expect(reloaded.isHidden("claude"))
        #expect(reloaded.windows(forProvider: "openai-codex").isEmpty)

        // Empty-limits success (e.g. Claude without a subscription login) also evicts cached usage.
        let emptyStore = PCodeUsageStore(ttl: 180, cacheDefaults: nil) { provider, _, done in
            done(.success(PCodeProviderUsage(provider: provider, windows: [], groups: nil)))
        }
        emptyStore.refreshIfNeeded(forModel: "claude:claude-sonnet", directory: "/tmp", now: t0)
        #expect(emptyStore.windows(forProvider: "claude").isEmpty)
        #expect(emptyStore.errorByProvider["claude"] == "No Claude Code subscription login.")
    }

    @Test @MainActor func usageStoreMovesHiddenProvidersToBottomInPopoverAndPersistsEmail() throws {
        let scratch = PCodeScratchDefaults("usageStoreEmailOrder")
        defer { scratch.remove() }
        let defaults = scratch.defaults

        let withEmailJSON = """
        {"provider":"claude","windows":[{"key":"5h","label":"5h","used_percent":12}],"email":"  dev@example.com  "}
        """
        let decodedWithEmail = try JSONDecoder().decode(PCodeProviderUsage.self, from: Data(withEmailJSON.utf8))
        #expect(decodedWithEmail.displayEmail == "dev@example.com")

        let blankEmailJSON = """
        {"provider":"openai-codex","windows":[{"key":"5h","label":"5h","used_percent":5}],"email":"   "}
        """
        let decodedBlankEmail = try JSONDecoder().decode(PCodeProviderUsage.self, from: Data(blankEmailJSON.utf8))
        #expect(decodedBlankEmail.displayEmail == nil)

        let noEmailJSON = """
        {"provider":"antigravity","windows":[{"key":"5h","label":"5h","used_percent":8}]}
        """
        let decodedNoEmail = try JSONDecoder().decode(PCodeProviderUsage.self, from: Data(noEmailJSON.utf8))
        #expect(decodedNoEmail.email == nil)
        #expect(decodedNoEmail.displayEmail == nil)

        let store = PCodeUsageStore(
            ttl: 180,
            cacheDefaults: defaults,
            cacheKey: "usage-cache"
        ) { provider, _, done in
            let email = provider == "claude" ? "claude@example.com" : nil
            done(.success(PCodeProviderUsage(
                provider: provider,
                windows: [PCodeUsageWindow(key: "5h", label: "5h", usedPercent: 15)],
                groups: nil,
                email: email)))
        }

        // Default canonical order when nothing is hidden.
        #expect(store.popoverProviders == ["claude", "openai-codex", "antigravity"])

        // Hiding a single provider moves it to the bottom; others keep canonical order.
        store.toggleHidden("claude")
        #expect(store.popoverProviders == ["openai-codex", "antigravity", "claude"])

        // Hiding a second provider keeps visible first, hidden at bottom in canonical order.
        store.toggleHidden("openai-codex")
        #expect(store.popoverProviders == ["antigravity", "claude", "openai-codex"])

        // Unhiding restores the provider to its canonical slot.
        store.toggleHidden("claude")
        #expect(store.popoverProviders == ["claude", "antigravity", "openai-codex"])

        // Hiding all providers preserves canonical order.
        store.toggleHidden("claude")
        store.toggleHidden("antigravity")
        #expect(store.popoverProviders == ["claude", "openai-codex", "antigravity"])

        // Email persists across store reloads.
        let t0 = Date(timeIntervalSince1970: 20_000)
        store.refreshAll(directory: "/tmp", force: true, now: t0)
        #expect(store.usageByProvider["claude"]?.displayEmail == "claude@example.com")
        #expect(store.usageByProvider["openai-codex"]?.displayEmail == nil)

        let reloaded = PCodeUsageStore(cacheDefaults: defaults, cacheKey: "usage-cache") { _, _, done in
            done(.failure("unexpected"))
        }
        #expect(reloaded.usageByProvider["claude"]?.displayEmail == "claude@example.com")
        #expect(reloaded.usageByProvider["openai-codex"]?.displayEmail == nil)

        // Eviction on logout clears cached email both in memory and in persisted cache.
        var failClaudeLoggedOut = false
        let logoutStore = PCodeUsageStore(
            ttl: 180,
            cacheDefaults: defaults,
            cacheKey: "usage-cache"
        ) { provider, _, done in
            if provider == "claude", failClaudeLoggedOut {
                done(.failure("Not logged in"))
            } else {
                done(.success(PCodeProviderUsage(
                    provider: provider,
                    windows: [PCodeUsageWindow(key: "5h", label: "5h", usedPercent: 15)],
                    groups: nil,
                    email: provider == "claude" ? "claude@example.com" : nil)))
            }
        }
        #expect(logoutStore.usageByProvider["claude"]?.displayEmail == "claude@example.com")
        failClaudeLoggedOut = true
        logoutStore.refreshAll(directory: "/tmp", force: true, now: t0.addingTimeInterval(300))
        #expect(logoutStore.usageByProvider["claude"] == nil)
        #expect(logoutStore.email(forProvider: "claude") == nil)
        let afterLogout = PCodeUsageStore(cacheDefaults: defaults, cacheKey: "usage-cache") { _, _, done in
            done(.failure("unexpected"))
        }
        #expect(afterLogout.usageByProvider["claude"] == nil)
        #expect(afterLogout.email(forProvider: "claude") == nil)

        // Enterprise / non-subscription login (empty windows + active email):
        // keeps email in memory & persisted cache while evicting stale limits.
        var claudeResult: PCodeUsageStore.FetchResult = .success(PCodeProviderUsage(
            provider: "claude",
            windows: [],
            groups: nil,
            email: "enterprise@company.com"))
        let enterpriseStore = PCodeUsageStore(
            ttl: 180,
            cacheDefaults: defaults,
            cacheKey: "usage-cache-enterprise"
        ) { provider, _, done in
            if provider == "claude" {
                done(claudeResult)
            } else {
                done(.failure("Not logged in"))
            }
        }
        enterpriseStore.refreshIfNeeded(forModel: "claude:claude-sonnet", directory: "/tmp", now: t0)
        #expect(enterpriseStore.windows(forProvider: "claude").isEmpty)
        #expect(enterpriseStore.email(forProvider: "claude") == "enterprise@company.com")
        #expect(enterpriseStore.errorByProvider["claude"] == "No limits reported for this login.")

        let reloadedEnterprise = PCodeUsageStore(
            cacheDefaults: defaults,
            cacheKey: "usage-cache-enterprise"
        ) { _, _, done in
            done(.failure("unexpected"))
        }
        #expect(reloadedEnterprise.email(forProvider: "claude") == "enterprise@company.com")

        // Non-logged-out failure carrying an active email (e.g. plan error) also retains email.
        claudeResult = .failure(
            "Usage is only available for Claude Pro and Max plans.",
            email: "org-user@company.com"
        )
        enterpriseStore.refreshAll(directory: "/tmp", force: true, now: t0.addingTimeInterval(300))
        #expect(enterpriseStore.email(forProvider: "claude") == "org-user@company.com")
        #expect(enterpriseStore.errorByProvider["claude"] == "Usage is only available for Claude Pro and Max plans.")

        let reloadedAfterError = PCodeUsageStore(
            cacheDefaults: defaults,
            cacheKey: "usage-cache-enterprise"
        ) { _, _, done in
            done(.failure("unexpected"))
        }
        #expect(reloadedAfterError.email(forProvider: "claude") == "org-user@company.com")

        // Switching to a logged-out empty-limits response clears the stored email and persists removal.
        claudeResult = .success(PCodeProviderUsage(provider: "claude", windows: [], groups: nil, email: nil))
        enterpriseStore.refreshAll(directory: "/tmp", force: true, now: t0.addingTimeInterval(600))
        #expect(enterpriseStore.email(forProvider: "claude") == nil)
        #expect(enterpriseStore.errorByProvider["claude"] == "No Claude Code subscription login.")
        let reloadedCleared = PCodeUsageStore(
            cacheDefaults: defaults,
            cacheKey: "usage-cache-enterprise"
        ) { _, _, done in
            done(.failure("unexpected"))
        }
        #expect(reloadedCleared.email(forProvider: "claude") == nil)

        // Switching from a Pro login (cached limits) to an Enterprise login (plan error with new email)
        // evicts stale Pro limits and updates the displayed email both in memory and in persisted cache.
        claudeResult = .success(PCodeProviderUsage(
            provider: "claude",
            windows: [PCodeUsageWindow(key: "5h", label: "5h", usedPercent: 35)],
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
        let reloadedSwitched = PCodeUsageStore(
            cacheDefaults: defaults,
            cacheKey: "usage-cache-enterprise"
        ) { _, _, done in
            done(.failure("unexpected"))
        }
        #expect(reloadedSwitched.windows(forProvider: "claude").isEmpty)
        #expect(reloadedSwitched.email(forProvider: "claude") == "enterprise@company.com")

        // Plan/scope errors mentioning "for this login" are not treated as logged-out,
        // and a confirmed login email survives even if /usage answers 401 or mentions /login.
        #expect(!PCodeUsageStore.isLoggedOutError("No limits reported for this login."))
        claudeResult = .failure("HTTP 401", email: "enterprise@company.com")
        enterpriseStore.refreshAll(directory: "/tmp", force: true, now: t0.addingTimeInterval(1500))
        #expect(enterpriseStore.windows(forProvider: "claude").isEmpty)
        #expect(enterpriseStore.email(forProvider: "claude") == "enterprise@company.com")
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
        let decoded = try JSONDecoder().decode(PCodeProviderUsage.self, from: Data(payload.utf8))
        #expect(decoded.hasLimits)
        #expect(decoded.displayEmail == "user@company.example")
        let monthly = try #require(decoded.windows.first)
        #expect(monthly.isSpendLimit)
        #expect(monthly.popoverLabel == "Monthly limit")
        #expect(monthly.spendDescription == "$5.23 of $800.00")
        #expect(monthly.titleBarLabel == nil)
        #expect(monthly.titleBarTimeLeft(now: dec1UTC) == nil)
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
        #expect(PCodeUsageWindow.formatSpendCompact(used: 0, limit: 800, currency: "USD", verbose: true) == "$0/$800")
        #expect(PCodeUsageWindow.formatSpendCompact(used: 0.5, limit: 800, currency: "USD", verbose: false) == "$0.50/$800")
        #expect(PCodeUsageWindow.formatSpendCompact(used: 125.4, limit: 800, currency: "USD", verbose: true) == "$125/$800")
        #expect(PCodeUsageWindow.formatSpendCompact(used: 5.23, limit: 800, currency: "CAD", verbose: true) == "5.23/800 CAD")
        #expect(PCodeUsageWindow.formatSpendCompact(used: 500, limit: 80_000, currency: "JPY", verbose: true) == "¥500/¥80,000")

        // Titlebar keeps enterprise monthly spend when it is the sole window, but omits
        // overage `extra_usage` when primary rate-limit windows are already shown.
        #expect(decoded.titleBarWindows(forModel: "claude:claude-opus").map(\.key) == ["monthly"])
        let subWithExtra = PCodeProviderUsage(
            provider: "claude",
            windows: [
                PCodeUsageWindow(key: "5h", label: "5h", usedPercent: 10),
                PCodeUsageWindow(key: "weekly", label: "wk", usedPercent: 20),
                PCodeUsageWindow(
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
        let febNonLeap = PCodeUsageWindow(key: "monthly", label: "mo", usedPercent: 10, resetAt: 1_803_859_200)
        let febLeap = PCodeUsageWindow(key: "monthly", label: "mo", usedPercent: 10, resetAt: 1_835_481_600)
        #expect(abs((try #require(febNonLeap.length)) - 28.0 * 86_400.0) < 1.0)
        #expect(abs((try #require(febLeap.length)) - 29.0 * 86_400.0) < 1.0)

        // Near-100% spend ($797 / $800, rounded to 100%) on the last day of the month does not
        // falsely trigger "Limit reached" or `.wellOver`; actually reaching/exceeding the cap does.
        let nearCap = PCodeUsageWindow(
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
        let overCap = PCodeUsageWindow(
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
        let invalidSpend = PCodeUsageWindow(
            key: "monthly", label: "mo", usedPercent: 0, usedAmount: -1, limitAmount: 800, currency: "USD"
        )
        #expect(!invalidSpend.isSpendLimit)
        #expect(invalidSpend.spendDescription == nil)

        // Legacy payload without spend fields still decodes cleanly.
        let legacyJSON = """
        {"provider":"claude","windows":[{"key":"5h","label":"5h","used_percent":12}]}
        """
        let legacy = try JSONDecoder().decode(PCodeProviderUsage.self, from: Data(legacyJSON.utf8))
        #expect(legacy.windows.count == 1)
        #expect(legacy.windows[0].usedAmount == nil)
        #expect(!legacy.windows[0].isSpendLimit)
        #expect(legacy.windows[0].apiEquivalentUSD == nil)
        #expect(legacy.windows[0].apiEquivalentDescription(now: dec1UTC) == nil)
    }

    @Test func decodesAndFormatsApiEquivalentValueOnSubscriptionWindows() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let reset5h = now.timeIntervalSince1970 + 2.5 * 3_600
        let resetWeekly = now.timeIntervalSince1970 + 3.5 * 86_400

        let payload = """
        {"provider":"claude","windows":[
          {"key":"5h","label":"5h","used_percent":20,"reset_at":\(reset5h),"api_equivalent_usd":8.4},
          {"key":"weekly","label":"wk","used_percent":40,"reset_at":\(resetWeekly),"api_equivalent_usd":142.3,"api_equivalent_partial":true}
        ]}
        """
        let decoded = try JSONDecoder().decode(PCodeProviderUsage.self, from: Data(payload.utf8))
        #expect(decoded.windows.count == 2)

        let w5h = decoded.windows[0]
        #expect(w5h.apiEquivalentDescription(now: now) == "Est. API value $8.40")
        #expect(w5h.titleBarValue(verbose: true) == "20%")
        #expect(w5h.rowTooltip(now: now).contains("Estimated standard API cost for pcode usage in this window"))
        #expect(!w5h.rowTooltip(now: now).contains("some models unpriced"))

        let wWk = decoded.windows[1]
        #expect(wWk.apiEquivalentDescription(now: now) == "Est. API value $142.30+")
        #expect(wWk.titleBarValue(verbose: true) == "40%")
        #expect(wWk.rowTooltip(now: now).contains("10 points under even pace"))
        #expect(wWk.rowTooltip(now: now).contains("some models unpriced"))

        // Sub-cent non-zero usage renders as <$0.01 rather than ~$0.00.
        let tiny = PCodeUsageWindow(
            key: "5h", label: "5h", usedPercent: 1, resetAt: reset5h, apiEquivalentUSD: 0.003
        )
        #expect(tiny.apiEquivalentDescription(now: now) == "Est. API value <$0.01")

        // Past reset hides stale previous-window API value.
        let expired = PCodeUsageWindow(
            key: "5h", label: "5h", usedPercent: 20, resetAt: now.timeIntervalSince1970 - 10, apiEquivalentUSD: 8.4
        )
        #expect(expired.apiEquivalentDescription(now: now) == nil)

        // Spend-limit windows keep spendDescription and never show API equivalent.
        let spendWin = PCodeUsageWindow(
            key: "monthly", label: "mo", usedPercent: 10, resetAt: resetWeekly,
            usedAmount: 50, limitAmount: 500, currency: "USD", apiEquivalentUSD: 50
        )
        #expect(spendWin.spendDescription == "$50.00 of $500.00")
        #expect(spendWin.apiEquivalentDescription(now: now) == nil)

        // Invalid or zero values are omitted.
        for bad in [0.0, -5.0, .nan, .infinity] {
            let w = PCodeUsageWindow(key: "5h", label: "5h", usedPercent: 5, resetAt: reset5h, apiEquivalentUSD: bad)
            #expect(w.apiEquivalentDescription(now: now) == nil)
        }
    }

    @Test func resolvesUsagePanelPlacementInRightMarginAndFallbacks() {
        // Wide session pane (14"/16" laptop with sidebar): generous right padding beside
        // the centered prose column docks the Usage panel inside the margin without overlap.
        let wide = PCodeUsagePanelLayout.resolve(
            detailSize: CGSize(width: 1212, height: 911),
            proseRightPadding: 301,
            hasRightSidePanel: false
        )
        #expect(wide.isDockedInMargin)
        #expect(wide.width == PCodeUsagePanelLayout.maxWidth)
        #expect(wide.topInset == PCodeUsagePanelLayout.defaultTopInset)
        #expect(wide.trailingInset == PCodeUsagePanelLayout.trailingInset)
        #expect(wide.width + wide.trailingInset + PCodeUsagePanelLayout.columnGap <= 301)

        // Medium pane: panel adapts width to fit cleanly inside the available right margin.
        let medium = PCodeUsagePanelLayout.resolve(
            detailSize: CGSize(width: 1150, height: 800),
            proseRightPadding: 270,
            hasRightSidePanel: false
        )
        #expect(medium.isDockedInMargin)
        #expect(medium.width == 270 - PCodeUsagePanelLayout.trailingInset - PCodeUsagePanelLayout.columnGap)

        // Narrow pane: insufficient right padding falls back to elevated floating card mode
        // at idealWidth, still hugging the trailing edge.
        let narrow = PCodeUsagePanelLayout.resolve(
            detailSize: CGSize(width: 900, height: 760),
            proseRightPadding: 145,
            hasRightSidePanel: false
        )
        #expect(!narrow.isDockedInMargin)
        #expect(narrow.width == PCodeUsagePanelLayout.idealWidth)
        #expect(narrow.topInset == PCodeUsagePanelLayout.defaultTopInset)

        // Right-side panel (Inspector / Conductor / Global Browser) open: floats below its
        // top header bar so close/expand/pop-out buttons stay clickable.
        let withInspector = PCodeUsagePanelLayout.resolve(
            detailSize: CGSize(width: 1212, height: 911),
            proseRightPadding: nil,
            hasRightSidePanel: true,
            hasRightPanelHeader: true
        )
        #expect(!withInspector.isDockedInMargin)
        #expect(withInspector.topInset == PCodeUsagePanelLayout.clearPanelHeaderTopInset)
        #expect(withInspector.width == PCodeUsagePanelLayout.idealWidth)

        // Legacy full-width terminal pane: floats near the top-right without shifting down.
        let terminalPane = PCodeUsagePanelLayout.resolve(
            detailSize: CGSize(width: 1212, height: 911),
            proseRightPadding: nil,
            hasRightSidePanel: false
        )
        #expect(!terminalPane.isDockedInMargin)
        #expect(terminalPane.topInset == PCodeUsagePanelLayout.defaultTopInset)

        // Very short window never shrinks body height below the usable floor.
        let short = PCodeUsagePanelLayout.resolve(
            detailSize: CGSize(width: 1212, height: 180),
            proseRightPadding: 301,
            hasRightSidePanel: false
        )
        #expect(short.maxBodyHeight == PCodeUsagePanelLayout.minBodyHeight)

        // Exact docking boundary: availableMargin == minWidth docks; 1pt narrower floats.
        let exactFit = PCodeUsagePanelLayout.resolve(
            detailSize: CGSize(width: 1212, height: 800),
            proseRightPadding: PCodeUsagePanelLayout.minWidth
                + PCodeUsagePanelLayout.trailingInset
                + PCodeUsagePanelLayout.columnGap,
            hasRightSidePanel: false
        )
        #expect(exactFit.isDockedInMargin)
        #expect(exactFit.width == PCodeUsagePanelLayout.minWidth)

        let onePointShort = PCodeUsagePanelLayout.resolve(
            detailSize: CGSize(width: 1212, height: 800),
            proseRightPadding: PCodeUsagePanelLayout.minWidth
                + PCodeUsagePanelLayout.trailingInset
                + PCodeUsagePanelLayout.columnGap - 1,
            hasRightSidePanel: false
        )
        #expect(!onePointShort.isDockedInMargin)
        #expect(onePointShort.width == PCodeUsagePanelLayout.idealWidth)

        // Degenerate / unmeasured sizes never squish below idealWidth or falsely dock.
        let zero = PCodeUsagePanelLayout.resolve(
            detailSize: .zero,
            proseRightPadding: 300,
            hasRightSidePanel: false
        )
        #expect(!zero.isDockedInMargin)
        #expect(zero.width == PCodeUsagePanelLayout.idealWidth)

        let negative = PCodeUsagePanelLayout.resolve(
            detailSize: CGSize(width: -100, height: -50),
            proseRightPadding: 300,
            hasRightSidePanel: false
        )
        #expect(!negative.isDockedInMargin)
        #expect(negative.width == PCodeUsagePanelLayout.idealWidth)

        // Very narrow window stays inside detailSize width without overflow and never docks
        // even if proseRightPadding exceeds detailSize.width.
        let tiny = PCodeUsagePanelLayout.resolve(
            detailSize: CGSize(width: 200, height: 600),
            proseRightPadding: 500,
            hasRightSidePanel: false
        )
        #expect(!tiny.isDockedInMargin)
        #expect(tiny.width == 200 - PCodeUsagePanelLayout.trailingInset * 2)
    }

    @Test @MainActor func decodesFormatsAndCachesAllTimeUsageTotal() throws {
        let scratch = PCodeScratchDefaults("usageTotal")
        defer { scratch.remove() }
        let defaults = scratch.defaults
        let utc = TimeZone(secondsFromGMT: 0)!
        let sep15 = DateComponents(
            calendar: Calendar(identifier: .gregorian),
            timeZone: utc,
            year: 2026,
            month: 9,
            day: 15,
            hour: 12
        ).date!.timeIntervalSince1970

        let payload = """
        {"api_equivalent_usd":1622.69,"api_equivalent_partial":true,"since":\(sep15),"by_provider":{"antigravity":557.18,"claude":901.62,"openai-codex":42.5}}
        """
        let decoded = try JSONDecoder().decode(PCodeUsageTotal.self, from: Data(payload.utf8))
        #expect(decoded.hasCost)
        #expect(decoded.formattedAmount == "~$1,622.69+")
        #expect(decoded.sinceDescription(timeZone: utc) == "Sep 15, 2026")
        #expect(decoded.providerBreakdownDescription == "Claude ~$902 · Codex ~$42.50 · AGY ~$557")
        #expect(decoded.subtitle(timeZone: utc) == "Claude ~$902 · Codex ~$42.50 · AGY ~$557")
        let tip = decoded.tooltip(timeZone: utc)
        #expect(tip.contains("since Sep 15, 2026"))
        #expect(tip.contains("some models unpriced"))
        #expect(tip.contains("Claude Code ~$901.62"))
        #expect(tip.contains("Codex ~$42.50"))
        #expect(tip.contains("Antigravity ~$557.18"))

        // Single-provider total falls back to `Since <date>` subtitle instead of repeating the total.
        let single = PCodeUsageTotal(
            apiEquivalentUSD: 12.34,
            since: sep15,
            byProvider: ["claude": 12.34]
        )
        #expect(single.formattedAmount == "~$12.34")
        #expect(single.providerBreakdownDescription == nil)
        #expect(single.subtitle(timeZone: utc) == "Since Sep 15, 2026")

        // Tiny sub-cent and zero/non-finite handling.
        #expect(PCodeUsageTotal(apiEquivalentUSD: 0.002).formattedAmount == "<$0.01")
        for bad in [0.0, -1.0, .nan, .infinity] {
            #expect(PCodeUsageTotal(apiEquivalentUSD: bad).formattedAmount == nil)
        }

        // Store fetches, cools down, persists, and reloads totalUsage across launches.
        var totalFetchCount = 0
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let store = PCodeUsageStore(
            cacheDefaults: defaults,
            cacheKey: "usage-total-cache",
            totalFetcher: { _, _, done in
                totalFetchCount += 1
                done(decoded)
            },
            fetcher: { _, _, done in done(.failure("offline")) }
        )
        store.refreshAll(directory: "/tmp", force: false, now: t0)
        #expect(totalFetchCount == 1)
        #expect(store.totalUsage == decoded)

        // Cooldown suppresses immediate re-fetch, force bypasses it.
        store.refreshAll(directory: "/tmp", force: false, now: t0.addingTimeInterval(5))
        #expect(totalFetchCount == 1)
        store.refreshAll(directory: "/tmp", force: true, now: t0.addingTimeInterval(5))
        #expect(totalFetchCount == 2)

        // Reloading from UserDefaults restores totalUsage immediately.
        let reloaded = PCodeUsageStore(
            cacheDefaults: defaults,
            cacheKey: "usage-total-cache",
            fetcher: { _, _, done in done(.failure("offline")) }
        )
        #expect(reloaded.totalUsage == decoded)
    }

    @Test @MainActor func usageTotalBucketsPerProfileAndHandlesInFlightSwitch() {
        let scratch = PCodeScratchDefaults("usageTotalProfiles")
        defer { scratch.remove() }
        let defaults = scratch.defaults
        let workID = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
        let defaultTotal = PCodeUsageTotal(apiEquivalentUSD: 250.0, byProvider: ["claude": 250.0])
        let workTotal = PCodeUsageTotal(apiEquivalentUSD: 40.0, byProvider: ["claude": 40.0])

        var pending: [UUID: @Sendable (PCodeUsageTotal?) -> Void] = [:]
        let store = PCodeUsageStore(
            cacheDefaults: defaults,
            cacheKey: "usage-total-profiles",
            profileResolver: { dir in dir.contains("work") ? workID : PCodeProfile.defaultID },
            totalFetcher: { _, profileID, done in
                pending[profileID] = done
            },
            fetcher: { _, _, done in done(.failure("offline")) }
        )
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)

        // Start fetching Default total, then switch to Work before it finishes.
        store.refreshAll(directory: "/tmp/personal", force: false, now: t0)
        #expect(store.isLoadingTotal)
        store.refreshAll(directory: "/tmp/work", force: false, now: t0)
        #expect(store.activeProfileID == workID)
        #expect(store.isLoadingTotal)
        #expect(store.totalUsage == nil)

        // Default completes while Work is active: must populate Default bucket & persist, not overwrite Work.
        pending[PCodeProfile.defaultID]?(defaultTotal)
        #expect(store.totalUsage == nil)
        #expect(store.isLoadingTotal)

        // Work completes.
        pending[workID]?(workTotal)
        #expect(store.totalUsage == workTotal)
        #expect(!store.isLoadingTotal)

        // Switching back to Default shows Default's total, and reloading cache restores Default (never Work).
        store.switchProfileIfNeeded(forDirectory: "/tmp/personal")
        #expect(store.totalUsage == defaultTotal)
        let reloaded = PCodeUsageStore(
            cacheDefaults: defaults,
            cacheKey: "usage-total-profiles",
            fetcher: { _, _, done in done(.failure("offline")) }
        )
        #expect(reloaded.totalUsage == defaultTotal)
    }

    @Test func decodesComposerStatusAPCAndFormatsElapsed() throws {
        let json = """
        {"busy":true,"phase":"Thinking","send_mode":"steering","send_mode_once":true,"starting":false,"steering_pending":1,"queued":2,"jobs":0,"btw_running":0,"btw_ready":1,"cache_note":""}
        """
        let b64 = Data(json.utf8).base64EncodedString()
        let decoded = try #require(PCodeComposerStatus.decode(base64: b64))
        #expect(decoded.busy == true)
        #expect(decoded.phase == "Thinking")
        #expect(decoded.sendMode == "steering")
        #expect(decoded.sendModeOnce == true)
        #expect(decoded.steeringPending == 1)
        #expect(decoded.queued == 2)
        #expect(decoded.btwReady == 1)
        #expect(PCodeComposerStatus.decode(base64: "not-valid-base64!") == nil)

        #expect(PCodeComposerStatus.formatElapsed(5) == "5s")
        #expect(PCodeComposerStatus.formatElapsed(60) == "1m")
        #expect(PCodeComposerStatus.formatElapsed(125) == "2m 5s")

        // Footprint and cardLayout account for the native status strip when shown.
        let baseFootprint = PCodeDock.footprint(rows: 3, cell: 18, statusStrip: false)
        let stripFootprint = PCodeDock.footprint(rows: 3, cell: 18, statusStrip: true)
        #expect(stripFootprint == baseFootprint + PCodeDock.statusStripHeight + PCodeDock.statusStripSpacing)

        let baseLayout = PCodeDock.cardLayout(in: CGSize(width: 800, height: 600), rows: 3, cell: 18, statusStrip: false)
        let stripLayout = PCodeDock.cardLayout(in: CGSize(width: 800, height: 600), rows: 3, cell: 18, statusStrip: true)
        #expect(stripLayout.cardTopFromBottom == baseLayout.cardTopFromBottom + PCodeDock.topMargin + PCodeDock.statusStripSpacing + PCodeDock.statusStripHeight)
    }

    @Test func resolvesThreeZoneTitleBarGeometry() {
        // Wide window (1200pt total = 76 leading + 1112 avail + 12 trailing):
        // title centers over the full window at x = 600 (524 in content coords).
        let wide = PCodeTitleBarGeometry.resolve(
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
        let fullscreen = PCodeTitleBarGeometry.resolve(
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
        let medium = PCodeTitleBarGeometry.resolve(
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
        let wideLeading = PCodeTitleBarGeometry.resolve(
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
        let narrow = PCodeTitleBarGeometry.resolve(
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
        let droppedTrailing = PCodeTitleBarGeometry.resolve(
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
        let centerOnly = PCodeTitleBarGeometry.resolve(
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
        let noTrailing = PCodeTitleBarGeometry.resolve(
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
        let zero = PCodeTitleBarGeometry.resolve(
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
    }

    @Test func sandboxStateDecodesFromSessionState() {
        var state = PCodeHostClientState()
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

        #expect(state.sandbox == PCodeSandboxState(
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
        #expect(PCodeSandboxState.fromPreferences([:]).enabled == false)
        #expect(PCodeSandboxState.fromPreferences(["sandbox": "on"]).enabled == true)
        #expect(PCodeSandboxState.fromPreferences(["sandbox": "off", "extensions_on": "sandbox"]).enabled == false)
        #expect(PCodeSandboxState.fromPreferences(["extensions_on": "manager, sandbox"]).enabled == true)
        #expect(PCodeSandboxState.fromPreferences(["sandbox": "", "extensions_on": "sandbox"]).enabled == true)
    }

    @Test func mcpStateDecodesAndSummarizesStripPill() {
        var state = PCodeHostClientState()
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
        let empty = PCodeMCPState()
        #expect(empty.shouldShowIndicator == false)

        // Broken mcp.json surfaces error tone even with no servers.
        let broken = PCodeMCPState.decode([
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
        let delegateEvent = PCodeHostEventDecoder.decodeRuntimeEvent(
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
        let readEvent = PCodeHostEventDecoder.decodeRuntimeEvent(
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

        let workerEvent = PCodeHostEventDecoder.decodeRuntimeEvent(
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

        let childText = PCodeHostEventDecoder.decodeRuntimeEvent(
            kind: "ChildText",
            fields: ["call_id": "d1", "text": "Inspecting parser", "thinking": true, "start": true]
        )
        #expect(childText == .childText(callID: "d1", text: "Inspecting parser", thinking: true, start: true))
        #expect(PCodeHostEventDecoder.decodeRuntimeEvent(kind: "ChildText", fields: ["text": "orphan"]) == nil)

        let childPlan = PCodeHostEventDecoder.decodeRuntimeEvent(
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
            PCodePlanItem(id: "1", content: "Read tests", status: "completed", activeForm: "", size: nil),
            PCodePlanItem(id: "2", content: "Add cases", status: "in_progress", activeForm: "Adding cases", size: nil),
        ]))
        #expect(PCodeHostEventDecoder.decodeRuntimeEvent(kind: "ChildPlan", fields: ["items": []]) == nil)
    }
}
