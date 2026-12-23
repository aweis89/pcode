import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Pcode

@Suite(.serialized)
struct PCodeMotionTests {
    @Test func exitsAreFasterThanEntersForTransientChrome() {
        #expect(PCodeMotion.overlayExitDuration < PCodeMotion.overlayEnterDuration)
        #expect(PCodeMotion.popoverExitDuration < PCodeMotion.popoverEnterDuration)
        #expect(PCodeMotion.toastExitDuration < PCodeMotion.toastEnterDuration)
        #expect(PCodeMotion.peekExitDuration < PCodeMotion.peekEnterDuration)
        #expect(PCodeMotion.peekExpandDuration >= PCodeMotion.peekEnterDuration)
    }

    @Test func reduceMotionDisablesOptionalMotionFactories() {
        #expect(PCodeMotion.micro(reduceMotion: false) != nil)
        #expect(PCodeMotion.micro(reduceMotion: true) == nil)

        #expect(PCodeMotion.disclosure(reduceMotion: false) != nil)
        #expect(PCodeMotion.disclosure(reduceMotion: true) == nil)

        #expect(PCodeMotion.scroll(reduceMotion: false) != nil)
        #expect(PCodeMotion.scroll(reduceMotion: true) == nil)

        #expect(PCodeMotion.panel(reduceMotion: false) != nil)
        #expect(PCodeMotion.panel(reduceMotion: true) == nil)

        #expect(PCodeMotion.popoverResize(reduceMotion: false) != nil)
        #expect(PCodeMotion.popoverResize(reduceMotion: true) == nil)

        #expect(PCodeMotion.selectionGlide(reduceMotion: false) != nil)
        #expect(PCodeMotion.selectionGlide(reduceMotion: true) == nil)

        #expect(PCodeMotion.promptQueue(reduceMotion: false) != nil)
        #expect(PCodeMotion.promptQueue(reduceMotion: true) == nil)

        #expect(PCodeMotion.listReorder(reduceMotion: false) != nil)
        #expect(PCodeMotion.listReorder(reduceMotion: true) == nil)
    }

    @Test func speedScaleScalesDurationsAndClampsNegativeValues() {
        let original = PCodeMotion.speedScale
        defer { PCodeMotion.speedScale = original }

        PCodeMotion.speedScale = 2.0
        #expect(abs(PCodeMotion.scaled(0.20) - 0.40) < 0.0001)

        PCodeMotion.speedScale = -1.0
        #expect(PCodeMotion.scaled(0.20) == 0)
    }

    @Test func peekRevealClipShapeInterpolatesFromCardToFullBounds() {
        let rect = CGRect(x: 0, y: 0, width: 1000, height: 700)
        let insets = EdgeInsets(top: 14, leading: 8, bottom: 14, trailing: 212)

        let startBounds = PCodePeekRevealClipShape(
            progress: 0, startInsets: insets, startCornerRadius: 12
        ).path(in: rect).boundingRect
        #expect(abs(startBounds.minX - 8) < 0.01)
        #expect(abs(startBounds.minY - 14) < 0.01)
        #expect(abs(startBounds.width - 780) < 0.01)
        #expect(abs(startBounds.height - 672) < 0.01)

        let midBounds = PCodePeekRevealClipShape(
            progress: 0.5, startInsets: insets, startCornerRadius: 12
        ).path(in: rect).boundingRect
        #expect(abs(midBounds.minX - 4) < 0.01)
        #expect(abs(midBounds.width - 890) < 0.01)

        let endBounds = PCodePeekRevealClipShape(
            progress: 1.0, startInsets: insets, startCornerRadius: 12
        ).path(in: rect).boundingRect
        #expect(abs(endBounds.minX) < 0.01)
        #expect(abs(endBounds.minY) < 0.01)
        #expect(abs(endBounds.width - 1000) < 0.01)
        #expect(abs(endBounds.height - 700) < 0.01)
    }

    @Test func peekRevealStartInsetsStayWithinMainPaneWhenInspectorIsOpen() {
        // Wide window with inspector split open: detail = 1575, main pane = 913, card = 780.
        let wideWithInspector = PCodePeekRevealOverlay.startInsets(
            containerWidth: 913,
            detailWidth: 1575
        )
        #expect(abs(wideWithInspector.leading - 397.5) < 0.01)
        #expect(abs(wideWithInspector.trailing - 0) < 0.01)
        #expect(abs(wideWithInspector.top - 14) < 0.01)
        #expect(abs(wideWithInspector.bottom - 14) < 0.01)

        // Medium window where the 780pt card overlaps the split divider:
        // trailing clamps to 0 so the reveal never crosses into the inspector.
        let mediumWithInspector = PCodePeekRevealOverlay.startInsets(
            containerWidth: 782,
            detailWidth: 1350
        )
        #expect(abs(mediumWithInspector.leading - 285) < 0.01)
        #expect(abs(mediumWithInspector.trailing - 0) < 0.01)

        // Narrow window where the main pane is smaller than cardMaxWidth.
        let narrowWithInspector = PCodePeekRevealOverlay.startInsets(
            containerWidth: 550,
            detailWidth: 950
        )
        #expect(abs(narrowWithInspector.leading - 85) < 0.01)
        #expect(abs(narrowWithInspector.trailing - 0) < 0.01)

        // Even a narrow detail area leaves room to dismiss on either side.
        let narrowNoInspector = PCodePeekRevealOverlay.startInsets(
            containerWidth: 760,
            detailWidth: 760
        )
        #expect(abs(narrowNoInspector.leading - 56) < 0.01)
        #expect(abs(narrowNoInspector.trailing - 56) < 0.01)

        // Zero/degenerate width never produces negative insets.
        let empty = PCodePeekRevealOverlay.startInsets(
            containerWidth: 0,
            detailWidth: 0
        )
        #expect(empty.leading == 0)
        #expect(empty.trailing == 0)

        // Fallback to containerWidth when detailWidth is not yet measured, and leading clamp on tiny widths.
        let unmeasuredDetail = PCodePeekRevealOverlay.startInsets(
            containerWidth: 900,
            detailWidth: 0
        )
        #expect(abs(unmeasuredDetail.leading - 60) < 0.01)
        #expect(abs(unmeasuredDetail.trailing - 60) < 0.01)

        let tiny = PCodePeekRevealOverlay.startInsets(
            containerWidth: 4,
            detailWidth: 4
        )
        #expect(abs(tiny.leading - 4) < 0.01)
        #expect(abs(tiny.trailing - 0) < 0.01)
    }

    @Test @MainActor func sidebarPeekProtectsReadingWidthAndAccountsForOtherPanels() {
        let typography = PCodeTypography.shared.snapshot
        let active = max(
            PCodeTranscriptDocumentView.readingMeasures(for: typography).wide
                + 2 * PCodeTranscriptDocumentView.horizontalPadding,
            PCodeNativeSessionPaneContent.cardWidth(for: typography)
                + 2 * PCodeNativeSessionPaneContent.horizontalPadding)
        let minimum = active + PCodeChromeStyle.panelChannelWidth + PCodePeekOverlay.minimumCardWidth
        let session = PCodePeekTarget(sessionID: "saved", title: "Saved", subtitle: nil, directory: "/tmp",
                                      turnsHint: nil, updatedDate: nil, isOpen: false, paneID: nil, info: nil)
        func layout(_ target: PCodePeekTarget?, _ width: CGFloat, reserve: CGFloat = 0, allowed: Bool = true,
                    covers: Bool = false, shifts: Bool = true) -> PCodePeekPlacement {
            PCodePeekPlacement.sidebar(target: target, totalWidth: width, trailingReserve: reserve,
                                       canSplit: allowed, canCover: covers, canShiftWhenCovering: shifts,
                                       typography: typography)
        }
        #expect(layout(nil, minimum).leadingReserve == 0)
        #expect(layout(session, minimum - 1).drawerWidth == nil)
        #expect(layout(session, minimum).drawerWidth == PCodePeekOverlay.minimumCardWidth)
        #expect(layout(session, minimum + 300, reserve: 301).drawerWidth == nil)
        // The conversation keeps its reading width at every size, and stays the wider column.
        for extra in stride(from: 0 as CGFloat, through: 1600, by: 50) {
            let beside = layout(session, minimum + extra + 300, reserve: 300)
            let conversation = minimum + extra - beside.leadingReserve
            #expect(beside.trailingReserve == 300)
            #expect(conversation >= active)
            #expect(conversation > beside.leadingReserve)
        }
        #expect(layout(session, minimum + 1600).drawerWidth == PCodePeekOverlay.cardMaxWidth)
        #expect(layout(session, minimum, allowed: false).leadingReserve == 0)
        let task = PCodePeekTarget.task(PCodeTask(id: "taskaaaa", title: "Task", body: ""), projectPath: "/tmp")
        #expect(layout(task, minimum).drawerWidth == nil)
        #expect(layout(task, minimum - 1, covers: true).drawerWidth == nil)
        #expect(layout(session, minimum).isBeside)

        // Too narrow to sit beside: the drawer covers part of the conversation, which moves
        // over only as far as its line breaks allow.
        for width in stride(from: 300 as CGFloat, to: minimum, by: 25) {
            let over = layout(session, width + 300, reserve: 300, covers: true)
            let drawer = over.drawerWidth ?? 0
            #expect(!over.isBeside)
            #expect(drawer >= min(width, PCodePeekOverlay.minimumCardWidth))
            #expect(drawer <= width)
            if width >= PCodePeekOverlay.minimumCardWidth + PCodePeekOverlay.cardSideInset {
                #expect(width - drawer >= PCodePeekOverlay.cardSideInset)
            }
            #expect(over.leadingReserve == max(0, floor(width - active)))
            #expect(layout(session, width, covers: true, shifts: false).leadingReserve == 0)
        }
    }

    @Test func peekControllerPromotesMatchingLiveSessionAndExpands() {
        let controller = PCodePeekController()
        let paneID = UUID()
        let target = PCodePeekTarget(
            sessionID: "sess-live-1",
            title: "Live Session",
            subtitle: nil,
            directory: "/tmp/proj",
            turnsHint: 4,
            updatedDate: nil,
            isOpen: true,
            paneID: paneID,
            info: nil
        )

        controller.peekFromMenu(target)
        #expect(controller.isShowing)
        #expect(controller.lastDismissStyle == .fadeOut)

        controller.placement = PCodePeekPlacement(trailingReserve: 350, drawerWidth: 620)
        let promotion = controller.promoteToActive(paneID: paneID, sessionID: "sess-live-1")
        let insets = PCodePeekRevealOverlay.startInsets(
            containerWidth: 980, detailWidth: 1600, drawerWidth: promotion?.placement.drawerWidth)
        #expect(insets == EdgeInsets(top: 14, leading: 0, bottom: 14, trailing: 360))
        #expect(promotion != nil)
        #expect(promotion?.paneID == paneID)
        #expect(promotion?.sessionID == "sess-live-1")
        #expect(promotion?.wasLiveCard == true)
        #expect(!controller.isShowing)
        #expect(controller.lastDismissStyle == .expandIntoActive)
    }

    @Test @MainActor func peekControllerPromotesMatchingSavedSession() {
        let controller = PCodePeekController()
        let target = PCodePeekTarget(
            sessionID: "sess-saved-42",
            title: "Saved Session",
            subtitle: nil,
            directory: "/tmp/proj",
            turnsHint: 2,
            updatedDate: nil,
            isOpen: false,
            paneID: nil,
            info: nil
        )

        controller.peekFromMenu(target)
        let promotion = controller.promoteToActive(paneID: nil, sessionID: "sess-saved-42")
        #expect(promotion != nil)
        #expect(promotion?.sessionID == "sess-saved-42")
        #expect(promotion?.wasLiveCard == false)
        #expect(!controller.isShowing)
        #expect(controller.lastDismissStyle == .expandIntoActive)
    }

    @MainActor @Test func stoppedPickerDisablesFieldAndIgnoresFocus() {
        let picker = PCodePicker()
        let field = PCodePickField()
        field.picker = picker
        picker.field = field
        #expect(!picker.isStopped)

        picker.stop()
        #expect(picker.isStopped)
        #expect(!field.isEnabled)
        #expect(!field.isSelectable)
        #expect(field.refusesFirstResponder)
        #expect(field.hitTest(NSPoint(x: 4, y: 4)) == nil)
    }

    @Test func peekControllerFadesOutInsteadOfExpandingWhenDifferentSessionSelected() {
        let controller = PCodePeekController()
        let peekedPane = UUID()
        let otherPane = UUID()
        let target = PCodePeekTarget(
            sessionID: "sess-a",
            title: "Session A",
            subtitle: nil,
            directory: "/tmp/proj",
            turnsHint: 1,
            updatedDate: nil,
            isOpen: true,
            paneID: peekedPane,
            info: nil
        )

        controller.peekFromMenu(target)
        let promotion = controller.promoteToActive(paneID: otherPane, sessionID: "sess-b")
        #expect(promotion == nil)
        #expect(!controller.isShowing)
        #expect(controller.lastDismissStyle == .fadeOut)
    }

    @Test func peekControllerNeverPromotesTaskPeekIntoScrollback() {
        let controller = PCodePeekController()
        let task = PCodeTask(
            id: "task-1",
            title: "Ship motion"
        )
        let target = PCodePeekTarget.task(task, projectPath: "/tmp/proj")
        #expect(!target.matches(paneID: UUID(), sessionID: "sess-1"))

        controller.peekFromMenu(target)
        let promotion = controller.promoteToActive(paneID: UUID(), sessionID: "sess-1")
        #expect(promotion == nil)
        #expect(!controller.isShowing)
        #expect(controller.lastDismissStyle == .fadeOut)
    }

    @Test func peekRevealEvenOddPathsHaveMatchingSegmentTopologyForGPUInterpolation() {
        func elementTypes(of path: CGPath) -> [CGPathElementType] {
            var types: [CGPathElementType] = []
            path.applyWithBlock { element in
                types.append(element.pointee.type)
            }
            return types
        }

        let outer = CGRect(x: 0, y: 0, width: 1000, height: 700)
        let startInner = CGRect(x: 8, y: 14, width: 780, height: 672)

        let startPath = PCodePeekRevealOverlay.evenOddPath(
            outer: outer, inner: startInner, cornerRadius: 12
        )
        let endPath = PCodePeekRevealOverlay.evenOddPath(
            outer: outer, inner: outer, cornerRadius: 0.01
        )
        let startTypes = elementTypes(of: startPath)
        let endTypes = elementTypes(of: endPath)
        #expect(!startTypes.isEmpty)
        #expect(startTypes == endTypes)

        // Degenerate zero-radius/zero-size inner rects stay valid and match topology.
        let degeneratePath = PCodePeekRevealOverlay.evenOddPath(
            outer: outer, inner: CGRect(x: 0, y: 0, width: 0, height: 0), cornerRadius: 0
        )
        #expect(elementTypes(of: degeneratePath) == startTypes)
    }

    @MainActor @Test func peekRevealHostViewIsFlippedClickThroughAndAnimatesImmediatelyOnLayout() {
        let view = PCodePeekRevealHostView(frame: .zero)
        view.allowsOffscreenAnimationForTesting = true
        #expect(view.isFlipped)
        #expect(view.hitTest(NSPoint(x: 10, y: 10)) == nil)

        var completedCount = 0
        let overlay = PCodePeekRevealOverlay(
            token: UUID(),
            detailWidth: 1200,
            surfaceBackground: .black,
            startCornerRadius: 12,
            reduceMotion: false,
            onComplete: { completedCount += 1 }
        )
        view.configure(with: overlay)
        view.frame = NSRect(x: 0, y: 0, width: 900, height: 650)
        view.layout()

        // Sublayers hold active Core Animation instances right after the first layout pass.
        let sublayers = view.layer?.sublayers ?? []
        let activeKeys = Set(sublayers.flatMap { $0.animationKeys() ?? [] })
        #expect(activeKeys.contains("peekVeilPath"))
        #expect(activeKeys.contains("peekVeilFade"))
        // The Peek card is borderless, so the reveal never animates a border frame.
        #expect(!activeKeys.contains { $0.hasPrefix("peekFrame") })

        // Canceling teardown removes all active layer animations and suppresses completion.
        view.cancelPending()
        let remainingKeys = Set(sublayers.flatMap { $0.animationKeys() ?? [] })
        #expect(remainingKeys.isEmpty)
        #expect(completedCount == 0)
    }

    @MainActor @Test func peekRevealHostViewSupportsReduceMotionSpeedZeroAndRapidTokenReplacement() {
        let originalScale = PCodeMotion.speedScale
        defer { PCodeMotion.speedScale = originalScale }

        // Reduce motion installs only the opacity fade, never geometry/path animations.
        let reduceView = PCodePeekRevealHostView(frame: NSRect(x: 0, y: 0, width: 900, height: 650))
        reduceView.allowsOffscreenAnimationForTesting = true
        reduceView.configure(with: PCodePeekRevealOverlay(
            token: UUID(),
            detailWidth: 1200,
            surfaceBackground: .black,
            startCornerRadius: 12,
            reduceMotion: true,
            onComplete: {}
        ))
        let reduceKeys = Set((reduceView.layer?.sublayers ?? []).flatMap { $0.animationKeys() ?? [] })
        #expect(reduceKeys == ["peekReduceFade"])

        // Rapid replacement with a new token tears down the previous token's animations immediately.
        let replaceView = PCodePeekRevealHostView(frame: NSRect(x: 0, y: 0, width: 900, height: 650))
        replaceView.allowsOffscreenAnimationForTesting = true
        var firstCompleted = false
        var secondCompleted = false
        replaceView.configure(with: PCodePeekRevealOverlay(
            token: UUID(),
            detailWidth: 1200,
            surfaceBackground: .black,
            startCornerRadius: 12,
            reduceMotion: false,
            onComplete: { firstCompleted = true }
        ))
        // Replacing while collapsed clears in-flight animations without invoking the next token's callback.
        replaceView.frame = .zero
        replaceView.configure(with: PCodePeekRevealOverlay(
            token: UUID(),
            detailWidth: 1200,
            surfaceBackground: .black,
            startCornerRadius: 12,
            reduceMotion: false,
            onComplete: { secondCompleted = true }
        ))
        let clearedKeys = Set((replaceView.layer?.sublayers ?? []).flatMap { $0.animationKeys() ?? [] })
        #expect(clearedKeys.isEmpty)
        #expect(!firstCompleted)
        #expect(!secondCompleted)

        // speedScale == 0 clears prior animations and skips installing new ones.
        PCodeMotion.speedScale = 0
        replaceView.frame = NSRect(x: 0, y: 0, width: 900, height: 650)
        replaceView.layout()
        let zeroKeys = Set((replaceView.layer?.sublayers ?? []).flatMap { $0.animationKeys() ?? [] })
        #expect(zeroKeys.isEmpty)
    }
}
