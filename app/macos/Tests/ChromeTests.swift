import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Pcode

struct ChromeTests {
    @Test func destinationsOnlyReserveTitleBarSpaceWhenCollapsed() {
        typealias Layout = DestinationLayout
        for autoHide in [false, true] {
            for revealed in [false, true] {
                let visible = Layout.sidebarVisible(autoHide: autoHide, revealed: revealed)
                let collapsed = autoHide && !revealed
                #expect(visible != collapsed)
                for count in 1...3 {
                    let width = Layout.compactWidth(sidebarVisible: visible, tabCount: count)
                    let buttons = Layout.toggleWidth * CGFloat(count)
                    // Sessions alone has nothing to switch to, so its tab isn't drawn.
                    #expect(width == (collapsed && count > 1 ? buttons + Layout.dividerWidth : 0))
                }
            }
        }
    }

    @Test func extensionsMakesWayForConductorOverANarrowSidebar() {
        // Beside the traffic lights, as `WindowTitleBar.windowInset` places them.
        let windowed = WindowTitleBarMetrics.leadingClearance(windowInset: 74, sidebarVisible: true, tabCount: 1)
        #expect(WindowTitleBarMetrics.showsExtensions(
            leadingClearance: windowed, sidebarWidth: SidebarLayout.defaultWidth))
        #expect(!WindowTitleBarMetrics.showsExtensions(
            leadingClearance: windowed, sidebarWidth: SidebarLayout.minWidth))
        // Conductor always shows, and stays clear of Forward even beside wider traffic lights.
        for inset in [74, 79] as [CGFloat] {
            let clearance = WindowTitleBarMetrics.leadingClearance(windowInset: inset, sidebarVisible: true, tabCount: 1)
            let trailing = WindowTitleBarMetrics.sidebarToolsTrailing(
                leadingClearance: clearance, sidebarWidth: SidebarLayout.minWidth)
            let conductorMinX = SidebarLayout.minWidth - trailing - WindowTitleBarMetrics.toggleWidth
            #expect(conductorMinX >= clearance - 8)
        }
        #expect(WindowTitleBarMetrics.sidebarToolsTrailing(
            leadingClearance: windowed, sidebarWidth: SidebarLayout.defaultWidth) == WindowTitleBarMetrics.sidebarToolsInset)
        // Full screen has no traffic lights to clear.
        let fullScreen = WindowTitleBarMetrics.leadingClearance(windowInset: 12, sidebarVisible: true, tabCount: 1)
        #expect(WindowTitleBarMetrics.showsExtensions(
            leadingClearance: fullScreen, sidebarWidth: SidebarLayout.minWidth))
    }

    @Test func sidebarLabelsFitTheAvailableSegmentWidth() {
        typealias Layout = DestinationLayout
        // Sidebar header has 10 pt padding on either side.
        let narrow = SidebarLayout.minWidth - 20
        #expect(!Layout.showsSidebarLabels(width: narrow, count: 4))
        #expect(Layout.showsSidebarLabels(width: narrow, count: 3))
        #expect(Layout.showsSidebarLabels(width: SidebarLayout.defaultWidth - 20, count: 4))
    }

    @Test func dividerKeysMoveTheBoundaryRatherThanAlwaysGrowingTheSamePane() {
        typealias Growth = DividerControls.Growth
        #expect(Growth.left.step(for: .leftArrow) == 20)
        #expect(Growth.left.step(for: .rightArrow) == -20)
        #expect(Growth.right.step(for: .leftArrow) == -20)
        #expect(Growth.right.step(for: .rightArrow) == 20)
        #expect(Growth.right.step(for: .upArrow) == nil)
        #expect(Growth.down.step(for: .upArrow) == -20)
        #expect(Growth.down.step(for: .downArrow) == 20)
        #expect(Growth.down.step(for: .rightArrow) == nil)
        #expect(Growth.left.step(for: .tab) == nil)
    }

    @Test @MainActor func workspaceGripTracksHoverAndDoubleClickWithoutStartingADrag() throws {
        let handle = ResizeHandle.HandleView()
        var transitions: [String] = []
        handle.onHover = { transitions.append($0 ? "enter" : "exit") }
        handle.onDoubleClick = { transitions.append("equalize") }
        handle.onDragStart = { transitions.append("drag") }
        let event = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 0, clickCount: 2, pressure: 1))
        defer { NSCursor.arrow.set() }
        handle.mouseEntered(with: event)
        handle.mouseDown(with: event)
        handle.mouseExited(with: event)
        #expect(transitions == ["enter", "equalize", "exit"])
    }

    @Test @MainActor func titleBarDragAreaMovesWindowAndFollowsDoubleClickSetting() {
        let view = WindowDragArea.DragView()
        #expect(view.mouseDownCanMoveWindow)
        #expect(view.acceptsFirstMouse(for: nil))
        typealias Area = WindowDragArea
        #expect(Area.doubleClickAction(nil) == .zoom)
        #expect(Area.doubleClickAction("Maximize") == .zoom)
        #expect(Area.doubleClickAction("Fill") == .zoom)
        #expect(Area.doubleClickAction("Minimize") == .minimize)
        #expect(Area.doubleClickAction("None") == .ignore)
    }

    @Test func usageMeterSplitsOnlyWarningExcess() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func meter(_ percent: Int) -> UsageMeter {
            let window = UsageWindow(key: "5h", label: "5h", usedPercent: percent,
                                          resetAt: now.timeIntervalSince1970 + 9000)
            return UsageMeter(window, now: now)
        }
        #expect(meter(54).pace == .onTrack)
        #expect(meter(55).pace == .over)
        #expect(meter(65).pace == .wellOver)
        #expect(meter(100).pace == .wellOver)
        #expect(meter(54).warningColor == .clear)
        #expect(meter(55).warningColor == .orange)
        #expect(meter(65).warningColor == .red)
        #expect(meter(100).warningColor == .red)
        #expect(meter(35).tick == 0.5)
        #expect(meter(35).warningStart == 0.35)
        #expect(meter(54).warningStart == 0.54)
        #expect(meter(55).warningStart == 0.5)
        #expect(meter(82).used == 0.82)
        #expect(meter(82).warningStart == 0.5)
        #expect(meter(100).warningStart == 0)
    }

    @Test func usageWarningInkTracksPaceAndClearsAfterReset() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        for scheme in [ColorScheme.light, .dark] {
            func ink(_ percent: Int, remaining: Double = 9000) -> Color? {
                let window = UsageWindow(key: "5h", label: "5h", usedPercent: percent,
                                              resetAt: now.timeIntervalSince1970 + remaining)
                return UsageStyle.warningInk(for: window, now: now, scheme: scheme)
            }
            #expect(ink(54) == nil)
            #expect(ink(55) != nil)
            #expect(ink(65) != ink(55))
            #expect(ink(65) == ink(100))
            #expect(ink(100, remaining: 0) == nil)
        }
    }

    @Test func usageMeterRowDistinguishesWindowFromTimeLeft() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let weekly = UsageWindow(key: "weekly", label: "7d", usedPercent: 42,
                                      resetAt: now.timeIntervalSince1970 + 84 * 3600)
        #expect(weekly.meterLabel == "Wk")
        #expect(weekly.meterTimeLeft(now: now) == "3d12h")
        // Long spans drop their smallest unit to keep the row at the panel width.
        #expect(weekly.meterTimeLeft(now: now.addingTimeInterval(60 * 3600)) == "1d")
        #expect(weekly.meterTimeLeft(now: now.addingTimeInterval(62 * 3600 + 54 * 60)) == "21h")
        #expect(weekly.meterTimeLeft(now: now.addingTimeInterval(80 * 3600 - 14 * 60)) == "4h14m")
        #expect(weekly.meterTimeLeft(now: now.addingTimeInterval(83 * 3600)) == "1h")
        #expect(weekly.meterTimeLeft(now: now.addingTimeInterval(84 * 3600)) == nil)
        // The tooltip carries what the slim row leaves out.
        let tooltip = weekly.meterTooltip(now: now)
        #expect(tooltip.hasPrefix("Weekly: 42% used\nResets in 3d 12h"))
        #expect(tooltip.contains("even pace"))
        #expect(tooltip.contains("left"))
        let session = makeWindow(key: "5h", label: "5h", usedPercent: 20)
        #expect(session.meterLabel == "5h")
        #expect(session.meterTimeLeft(now: now) == nil)
        #expect(session.meterTooltip(now: now) == "Session (5h): 20% used\n80% left")
        #expect(session.meterTooltip(now: now, stale: true) == "Session (5h): 20% used\nStale usage")
    }

    @Test func compactUsageSkipsExpiredWindow() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let expired = UsageWindow(key: "5h", label: "5h", usedPercent: 100, resetAt: now.timeIntervalSince1970)
        let live = makeWindow(key: "weekly", label: "wk", usedPercent: 20)
        let entry = TitleBarUsageEntry(provider: "test", shortName: "Test", windows: [expired, live],
                                           isActive: true, isStale: false)
        #expect(TitleBarCompactSummary.make(entries: [entry], now: now)?.window == live)
    }

    private func makeWindow(key: String, label: String, usedPercent: Int) -> UsageWindow {
        UsageWindow(
            key: key,
            label: label,
            usedPercent: usedPercent,
            resetAt: nil,
            usedAmount: nil,
            limitAmount: nil,
            currency: nil
        )
    }

    @Test func outerFrameLiftsDarkAndDarkensLightBackgrounds() throws {
        let darkBase = NSColor(srgbRed: 0.05, green: 0.06, blue: 0.08, alpha: 1)
        let darkFrame = try #require(
            ChromeStyle.frameNSColor(for: darkBase).usingColorSpace(.sRGB)
        )
        #expect(darkFrame.redComponent > darkBase.redComponent)
        #expect(darkFrame.greenComponent > darkBase.greenComponent)
        #expect(darkFrame.blueComponent > darkBase.blueComponent)

        let lightBase = NSColor(srgbRed: 0.96, green: 0.96, blue: 0.97, alpha: 1)
        let lightFrame = try #require(
            ChromeStyle.frameNSColor(for: lightBase).usingColorSpace(.sRGB)
        )
        #expect(lightFrame.redComponent < lightBase.redComponent)
        #expect(lightFrame.greenComponent < lightBase.greenComponent)
        #expect(lightFrame.blueComponent < lightBase.blueComponent)
    }

    @Test func panelGeometryTokensStayWithinAntigravityBounds() {
        #expect(ChromeStyle.panelCornerRadius >= 10 && ChromeStyle.panelCornerRadius <= 12)
        #expect(ChromeStyle.panelChannelWidth >= 6 && ChromeStyle.panelChannelWidth <= 12)
        #expect(ChromeStyle.panelOuterInset >= 6 && ChromeStyle.panelOuterInset <= 12)
        #expect(NativeSessionPaneContent.cornerRadius >= 14 && NativeSessionPaneContent.cornerRadius <= 16)
    }

    @Test @MainActor func composerCardGrowsWithAWidenedProseColumn() {
        func snap(_ proseWidth: Double, size: Double = 15, style: Typography.Style = .sansAndMono)
            -> TypographySnapshot
        {
            TypographySnapshot(
                style: style, size: size, weight: .medium, codeFamilyAvailable: false, proseWidth: proseWidth)
        }
        // A narrow column keeps a card the toolbar fits; past that the card follows it,
        // whether the setting, the font size or the style widened it.
        #expect(NativeSessionPaneContent.cardWidth(for: snap(60)) == NativeSessionPaneContent.minFullCardWidth)
        let defaultWidth = Typography.defaultProseWidth
        for wide in [snap(Typography.maxProseWidth), snap(defaultWidth, size: 22), snap(defaultWidth, style: .mono)] {
            #expect(NativeSessionPaneContent.cardWidth(for: wide)
                == max(NativeSessionPaneContent.minFullCardWidth,
                       TranscriptDocumentView.readingMeasures(for: wide).prose + 28))
        }
    }

    @Test func compactUsageSummaryPrefersActiveProviderAndHighestSeverityWindow() throws {
        let now = Date()
        let inactive = TitleBarUsageEntry(
            provider: "openai-codex",
            shortName: "Codex",
            windows: [makeWindow(key: "w1", label: "5h", usedPercent: 12)],
            isActive: false,
            isStale: false
        )
        let active = TitleBarUsageEntry(
            provider: "claude",
            shortName: "Claude",
            windows: [
                makeWindow(key: "five_hour", label: "5h", usedPercent: 34),
                makeWindow(key: "seven_day", label: "7d", usedPercent: 92),
            ],
            isActive: true,
            isStale: true
        )

        let summary = try #require(TitleBarCompactSummary.make(entries: [inactive, active], now: now))
        #expect(summary.providerShortName == "Claude")
        #expect(summary.valueText == "92%")
        #expect(summary.pace == .wellOver)
        #expect(summary.isStale == true)

        let fallback = try #require(TitleBarCompactSummary.make(entries: [inactive], now: now))
        #expect(fallback.providerShortName == "Codex")
        #expect(fallback.valueText == "12%")
        #expect(fallback.pace == .onTrack)
        #expect(fallback.isStale == false)

        #expect(TitleBarCompactSummary.make(entries: [], now: now) == nil)
    }
}
