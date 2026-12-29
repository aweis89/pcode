import Foundation
import Testing
@testable import Pcode

struct ContextLimitTests {
    private let large = ContextLimitState(limit: 400_000, minimum: 50_000, maximum: 1_000_000, defaultLimit: 400_000)

    @Test func decodesWhatTheHostSendsAndNothingFromAnOlderOne() {
        let raw: [String: Any] = [
            "limit": 250_000, "minimum": 50_000, "maximum": 1_000_000, "own": true,
            "saved_default": ["autocompact": "on"], "project_default": true, "default_limit": 400_000,
        ]
        #expect(ContextLimitState.decode(raw) == ContextLimitState(
            limit: 250_000, minimum: 50_000, maximum: 1_000_000, own: true,
            savedDefault: ["autocompact": "on"], projectDefault: true, defaultLimit: 400_000))
        #expect(ContextLimitState.decode(nil) == nil)
        #expect(ContextLimitState.decode(["limit": 1, "minimum": 50_000, "maximum": 50_000]) == nil)
    }

    @Test func anOpenCardKeepsItsLimitWhileTheHostRestarts() {
        var state = HostClientState()
        state.applySession(["context_limit": ["limit": 250_000, "minimum": 50_000, "maximum": 1_000_000]])
        #expect(state.contextLimit?.limit == 250_000)
        state.applySession(["startup_pending": true, "context_limit": NSNull()])
        #expect(state.contextLimit?.limit == 250_000)
        state.applySession(["context_limit": NSNull()])
        #expect(state.contextLimit == nil)
    }

    @Test func theSliderStopsAtRoundNumbersAndTheExactMaximum() {
        #expect(large.snapped(223_456) == 220_000)
        #expect(large.snapped(50_000) == 50_000)
        #expect(large.snapped(0) == 50_000)
        let odd = ContextLimitState(limit: 1, minimum: 50_000, maximum: 1_048_576, defaultLimit: 1)
        #expect(odd.snapped(1_046_000) == 1_048_576)
        #expect(odd.snapped(1_040_000) == 1_040_000)
    }

    @Test func typedLimitsReadTheWayPeopleWriteThem() {
        for text in ["300k", "300K", " 300,000 ", "300000", "300", "0.3m"] {
            #expect(large.parse(text) == 300_000, "\(text)")
        }
        #expect(large.parse("max") == 1_000_000)
        #expect(large.parse("5m") == 1_000_000)
        #expect(large.parse("10k") == 50_000)
        for text in ["", "lots", "0", "-5k"] { #expect(large.parse(text) == nil, "\(text)") }
    }

    @Test func labelsMatchThePill() {
        #expect([50_000, 272_000, 1_000_000, 1_048_576, 1_500_000].map(ContextLimitState.label)
            == ["50k", "272k", "1m", "1.05m", "1.5m"])
        #expect(SessionMetadataDisplay.contextTokensUsed("~42k/200k") == 42_000)
        #expect(SessionMetadataDisplay.contextTokensUsed("") == nil)
    }

    @Test func presetsLeaveOutWhatIsNearOrPastTheMaximum() {
        #expect(large.presets == [200_000, 400_000, 700_000, 1_000_000])
        let small = ContextLimitState(limit: 1, minimum: 50_000, maximum: 272_000, defaultLimit: 1)
        #expect(small.presets == [200_000, 272_000])
    }
}
