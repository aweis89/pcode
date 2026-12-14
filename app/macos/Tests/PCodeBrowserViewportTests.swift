import Foundation
import Testing
@testable import Ghostty

struct PCodeBrowserViewportTests {
    private typealias Viewport = PCodeBrowserViewport

    @Test
    func presetsHaveTheDocumentedSizes() {
        #expect(Viewport.Preset.desktop.viewport == nil)
        #expect(Viewport.Preset.mobile.viewport == Viewport(width: 390, height: 844, mobileUserAgent: true))
        #expect(Viewport.Preset.tablet.viewport == Viewport(width: 820, height: 1180))
        #expect(Viewport.Preset.mobile.viewport?.preset == .mobile)
        #expect(Viewport(width: 500, height: 700).preset == nil)
    }

    @Test
    func labelsNameThePresetOrJustTheSize() {
        #expect(Viewport.Preset.mobile.viewport?.label == "Mobile 390×844")
        #expect(Viewport(width: 500, height: 700).label == "500×700")
        #expect(Viewport(width: 500, height: 700).sizeLabel == "500×700")
    }

    @Test
    func noViewportKeysLeaveTheTabAlone() {
        #expect(Viewport.parse([:]) == .unchanged)
        #expect(Viewport.parse(["tab_id": "x"]) == .unchanged)
        #expect(Viewport.parseScreenshotParam(nil) == .unchanged)
        #expect(Viewport.parseScreenshotParam(NSNull()) == .unchanged)
    }

    @Test
    func presetsParseCaseInsensitivelyAndResetClears() {
        #expect(Viewport.parse(["preset": "mobile"]) == .set(Viewport.Preset.mobile.viewport))
        #expect(Viewport.parse(["preset": " Tablet "]) == .set(Viewport.Preset.tablet.viewport))
        #expect(Viewport.parse(["preset": "desktop"]) == .set(nil))
        #expect(Viewport.parse(["preset": "reset"]) == .set(nil))
        #expect(Viewport.parse(["preset": "responsive"]) == .set(nil))
    }

    @Test
    func badPresetsAreRefused() {
        guard case .invalid(let message) = Viewport.parse(["preset": "watch"]) else {
            Issue.record("expected invalid")
            return
        }
        #expect(message.contains("watch"))
        #expect(isInvalid(Viewport.parse(["preset": 3])))
        #expect(isInvalid(Viewport.parse(["preset": "mobile", "width": 500, "height": 600])))
    }

    @Test
    func customSizesNeedBothSidesInRange() {
        #expect(Viewport.parse(["width": 500, "height": 700]) == .set(Viewport(width: 500, height: 700)))
        #expect(Viewport.parse(["width": 200.0, "height": 4000]) == .set(Viewport(width: 200, height: 4000)))
        #expect(isInvalid(Viewport.parse(["width": 500])))
        #expect(isInvalid(Viewport.parse(["height": 500])))
        #expect(isInvalid(Viewport.parse(["width": 199, "height": 500])))
        #expect(isInvalid(Viewport.parse(["width": 500, "height": 4001])))
        #expect(isInvalid(Viewport.parse(["width": 500.5, "height": 700])))
        #expect(isInvalid(Viewport.parse(["width": "500", "height": 700])))
        #expect(isInvalid(Viewport.parse(["width": true, "height": 700])))
        #expect(isInvalid(Viewport.parse(["width": Double.nan, "height": 700])))
    }

    @Test
    func aCustomSizeMatchingAPresetIsThatPreset() {
        #expect(Viewport.parse(["width": 390, "height": 844]) == .set(Viewport.Preset.mobile.viewport))
    }

    @Test
    func screenshotViewportTakesANameOrAnObject() {
        #expect(Viewport.parseScreenshotParam("mobile") == .set(Viewport.Preset.mobile.viewport))
        #expect(Viewport.parseScreenshotParam("reset") == .set(nil))
        #expect(Viewport.parseScreenshotParam(["width": 600, "height": 900]) == .set(Viewport(width: 600, height: 900)))
        #expect(Viewport.parseScreenshotParam(["preset": "tablet"]) == .set(Viewport.Preset.tablet.viewport))
        #expect(isInvalid(Viewport.parseScreenshotParam([String: Any]())))
        #expect(isInvalid(Viewport.parseScreenshotParam(42)))
        #expect(isInvalid(Viewport.parseScreenshotParam("phablet")))
    }

    @Test
    func resultFieldsDescribeTheOverride() {
        #expect(Viewport.resultFields(nil)["viewport"] as? String == "responsive")
        let mobile = Viewport.resultFields(Viewport.Preset.mobile.viewport)
        #expect(mobile["viewport"] as? String == "mobile")
        #expect(mobile["width"] as? Int == 390)
        #expect(mobile["height"] as? Int == 844)
        #expect(mobile["mobile_user_agent"] as? Bool == true)
        let custom = Viewport.resultFields(Viewport(width: 500, height: 700))
        #expect(custom["viewport"] as? String == "custom")
        #expect(custom["mobile_user_agent"] == nil)
    }

    @Test
    func bigViewportsAreCapturedScaledDown() {
        // The cap is in output pixels, so a 2x display halves the point width.
        #expect(PCodeBrowserTab.snapshotWidth(for: CGSize(width: 820, height: 1180), scale: 1) == nil)
        #expect(PCodeBrowserTab.snapshotWidth(for: CGSize(width: 820, height: 1000), scale: 2) == nil)
        #expect(PCodeBrowserTab.snapshotWidth(for: CGSize(width: 820, height: 1180), scale: 2) == 694)
        #expect(PCodeBrowserTab.snapshotWidth(for: CGSize(width: 4000, height: 2000), scale: 1) == 2000)
        #expect(PCodeBrowserTab.snapshotWidth(for: CGSize(width: 4000, height: 2000), scale: 2) == 1000)
        #expect(PCodeBrowserTab.snapshotWidth(for: CGSize(width: 1000, height: 4000), scale: 2) == 250)
        // No usable scale (no window): assume 2x.
        #expect(PCodeBrowserTab.snapshotWidth(for: CGSize(width: 4000, height: 2000), scale: 0) == 1000)
    }

    @Test
    func pageZoomGrowsTheFrameSoCSSSizeMatches() {
        let mobile = PCodeBrowserViewport.Preset.mobile.viewport!
        #expect(PCodeBrowserTab.viewportFrameSize(mobile, pageZoom: 1) == CGSize(width: 390, height: 844))
        #expect(PCodeBrowserTab.viewportFrameSize(mobile, pageZoom: 1.5) == CGSize(width: 585, height: 1266))
        #expect(PCodeBrowserTab.viewportFrameSize(mobile, pageZoom: 0) == CGSize(width: 390, height: 844))
        // 390 × 1.15 = 448.5: rounded up so the page is never narrower than 390 CSS px.
        #expect(PCodeBrowserTab.viewportFrameSize(mobile, pageZoom: 1.15) == CGSize(width: 449, height: 971))
    }

    @Test
    func theAssistantNeedsApprovalToResize() {
        #expect(PCodeInspectorBrowserStore.assistantActions.contains("resize_viewport"))
        #expect(PCodeBrowserAssistant.needsApproval("resize_viewport"))
    }

    private func isInvalid(_ request: Viewport.Request) -> Bool {
        if case .invalid = request { return true }
        return false
    }
}
