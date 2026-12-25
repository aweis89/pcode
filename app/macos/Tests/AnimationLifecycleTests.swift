import AppKit
import QuartzCore
import Testing
@testable import Pcode

struct AnimationLifecycleTests {
    @Test func windowActivityStateResolvesVisibilityAndFocus() {
        #expect(
            WindowActivityState.resolve(
                isVisible: true,
                isMiniaturized: false,
                isAppHidden: false,
                isAppActive: true,
                isKeyWindow: true,
                isMainWindow: true
            ) == .active
        )
        // Main window stays active while a sheet or popover is key in the same active app.
        #expect(
            WindowActivityState.resolve(
                isVisible: true,
                isMiniaturized: false,
                isAppHidden: false,
                isAppActive: true,
                isKeyWindow: false,
                isMainWindow: true
            ) == .active
        )
        // Background app whose window is still visible on screen steps down to inactiveVisible.
        #expect(
            WindowActivityState.resolve(
                isVisible: true,
                isMiniaturized: false,
                isAppHidden: false,
                isAppActive: false,
                isKeyWindow: false,
                isMainWindow: false
            ) == .inactiveVisible
        )
        // Non-key secondary window while another window in the app is active.
        #expect(
            WindowActivityState.resolve(
                isVisible: true,
                isMiniaturized: false,
                isAppHidden: false,
                isAppActive: true,
                isKeyWindow: false,
                isMainWindow: false
            ) == .inactiveVisible
        )
        // Occluded, miniaturized, or app-hidden windows are always hidden.
        #expect(
            WindowActivityState.resolve(
                isVisible: false,
                isMiniaturized: false,
                isAppHidden: false,
                isAppActive: true,
                isKeyWindow: true,
                isMainWindow: true
            ) == .hidden
        )
        #expect(
            WindowActivityState.resolve(
                isVisible: true,
                isMiniaturized: true,
                isAppHidden: false,
                isAppActive: true,
                isKeyWindow: true,
                isMainWindow: true
            ) == .hidden
        )
        #expect(
            WindowActivityState.resolve(
                isVisible: true,
                isMiniaturized: false,
                isAppHidden: true,
                isAppActive: true,
                isKeyWindow: true,
                isMainWindow: true
            ) == .hidden
        )
    }

    @Test func windowVisibilitySyncsOnScreenAndActivityState() {
        let visibility = WindowVisibility()
        #expect(visibility.onScreen)
        #expect(visibility.activityState == .active)

        visibility.update(activityState: .inactiveVisible)
        #expect(visibility.onScreen)
        #expect(visibility.activityState == .inactiveVisible)

        visibility.update(activityState: .hidden)
        #expect(!visibility.onScreen)
        #expect(visibility.activityState == .hidden)

        visibility.update(activityState: .active)
        #expect(visibility.onScreen)
        #expect(visibility.activityState == .active)
    }

    @MainActor @Test func repeatingAnimationControllerThrottlesAndPausesByWindowState() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let monitor = WindowActivityMonitor.forWindow(window)
        let layer = CALayer()
        let activeRange = CAFrameRateRange(minimum: 10, maximum: 30, preferred: 30)
        let inactiveRange = CAFrameRateRange(minimum: 5, maximum: 10, preferred: 10)
        var runningEvents: [Bool] = []

        let controller = RepeatingAnimationController(
            layer: layer,
            key: "test.spin",
            activeFrameRate: activeRange,
            inactiveFrameRate: inactiveRange,
            makeAnimation: { _ in
                let anim = CABasicAnimation(keyPath: "transform.rotation.z")
                anim.fromValue = 0
                anim.toValue = Double.pi * 2
                anim.duration = 1.0
                anim.repeatCount = .infinity
                return anim
            },
            onRunningChange: { runningEvents.append($0) }
        )

        // Detached from any window: never animates even when requested.
        controller.setRequested(true)
        #expect(!controller.isAnimating)
        #expect(layer.animation(forKey: "test.spin") == nil)

        // Active window: animates at activeRange.
        monitor.setStateForTesting(.active)
        controller.attach(to: window)
        #expect(controller.isAnimating)
        #expect(layer.animation(forKey: "test.spin")?.preferredFrameRateRange == activeRange)
        #expect(runningEvents == [true])

        // Background visible window: steps down to inactiveRange.
        monitor.setStateForTesting(.inactiveVisible)
        #expect(controller.isAnimating)
        #expect(layer.animation(forKey: "test.spin")?.preferredFrameRateRange == inactiveRange)

        // Hidden window: removes animation completely.
        monitor.setStateForTesting(.hidden)
        #expect(!controller.isAnimating)
        #expect(layer.animation(forKey: "test.spin") == nil)
        #expect(runningEvents == [true, false])

        // Active window but hidden enclosing container (e.g. auto-hidden sidebar): stays stopped.
        controller.setEnvironmentVisible(false)
        monitor.setStateForTesting(.active)
        #expect(!controller.isAnimating)
        #expect(layer.animation(forKey: "test.spin") == nil)

        // Container revealed again: resumes at activeRange.
        controller.setEnvironmentVisible(true)
        #expect(controller.isAnimating)
        #expect(layer.animation(forKey: "test.spin")?.preferredFrameRateRange == activeRange)

        controller.detach()
        monitor.setStateForTesting(nil)
    }

    @MainActor @Test func repeatingAnimationControllerPausesOnInactiveWhenConfiguredNil() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let monitor = WindowActivityMonitor.forWindow(window)
        let layer = CALayer()
        let activeRange = CAFrameRateRange(minimum: 10, maximum: 20, preferred: 15)

        let controller = RepeatingAnimationController(
            layer: layer,
            key: "test.pulse",
            activeFrameRate: activeRange,
            inactiveFrameRate: nil,
            makeAnimation: { _ in
                let anim = CABasicAnimation(keyPath: "opacity")
                anim.fromValue = 1.0
                anim.toValue = 0.35
                anim.duration = 0.9
                anim.autoreverses = true
                anim.repeatCount = .infinity
                return anim
            }
        )

        monitor.setStateForTesting(.active)
        controller.setRequested(true)
        controller.attach(to: window)
        #expect(controller.isAnimating)
        #expect(layer.animation(forKey: "test.pulse")?.preferredFrameRateRange == activeRange)

        // With inactiveFrameRate == nil, backgrounding pauses the pulse completely.
        monitor.setStateForTesting(.inactiveVisible)
        #expect(!controller.isAnimating)
        #expect(layer.animation(forKey: "test.pulse") == nil)

        controller.detach()
        monitor.setStateForTesting(nil)
    }

    @MainActor @Test func sharedFrameClockAdaptsModeAndStopsWhenIdle() {
        final class TokenOwner {}
        let clock = SharedFrameClock()
        let ownerA = TokenOwner()
        let ownerB = TokenOwner()

        #expect(clock.mode == .stopped)

        let idA = clock.subscribe(owner: ownerA, tier: .inactiveVisible) { _ in }
        #expect(clock.mode == .inactive8Hz)

        let idB = clock.subscribe(owner: ownerB, tier: .active) { _ in }
        #expect(clock.mode == .active30Hz)

        clock.updateTier(.hidden, for: idB)
        #expect(clock.mode == .inactive8Hz)

        clock.updateTier(.hidden, for: idA)
        #expect(clock.mode == .stopped)

        clock.unsubscribe(idA)
        clock.unsubscribe(idB)
        #expect(clock.mode == .stopped)
        #expect(clock.subscriberCount == 0)
    }

    @MainActor @Test func sharedSecondClockStartsAndStopsWithActiveSubscribers() {
        final class TokenOwner {}
        let clock = SharedSecondClock()
        let owner = TokenOwner()

        #expect(!clock.isRunning)
        let id = clock.subscribe(owner: owner, active: false) { _ in }
        #expect(!clock.isRunning)

        clock.setActive(true, for: id)
        #expect(clock.isRunning)

        clock.setActive(false, for: id)
        #expect(!clock.isRunning)

        clock.unsubscribe(id)
        #expect(!clock.isRunning)
    }

    @MainActor @Test func taperedArcImageCacheRendersAndReusesCachedBitmap() {
        TaperedArcImageCache.clearForTesting()
        let tail = TaperedArcImageCache.RGBA(r: 0.2, g: 0.6, b: 1.0, a: 0.0)
        let mid = TaperedArcImageCache.RGBA(r: 0.2, g: 0.6, b: 1.0, a: 0.5)
        let head = TaperedArcImageCache.RGBA(r: 0.2, g: 0.6, b: 1.0, a: 1.0)

        let img1 = TaperedArcImageCache.image(
            side: 12,
            scale: 2,
            inset: 0,
            lineWidth: 1.2,
            startFrac: 0,
            endFrac: 0.32,
            startColor: tail,
            midColor: mid,
            endColor: head
        )
        #expect(img1 != nil)
        #expect(img1?.width == 24)
        #expect(img1?.height == 24)
        #expect(TaperedArcImageCache.countForTesting == 1)

        // Identical request hits the cache without creating a second entry.
        let img2 = TaperedArcImageCache.image(
            side: 12,
            scale: 2,
            inset: 0,
            lineWidth: 1.2,
            startFrac: 0,
            endFrac: 0.32,
            startColor: tail,
            midColor: mid,
            endColor: head
        )
        #expect(img2 != nil)
        #expect(TaperedArcImageCache.countForTesting == 1)

        // Different sweep/scale produces a distinct cached image.
        let img3 = TaperedArcImageCache.image(
            side: 12,
            scale: 2,
            inset: 1.2,
            lineWidth: 1.6,
            startFrac: 0.08,
            endFrac: 0.82,
            startColor: tail,
            midColor: mid,
            endColor: head
        )
        #expect(img3 != nil)
        #expect(TaperedArcImageCache.countForTesting == 2)
    }

    @MainActor @Test func morphSpinnerLayerDrawsAllStatesIntoCGContext() {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        for state in ActivityState.allCases {
            for isLight in [false, true] {
                let layer = MorphSpinnerLayer()
                layer.isGeometryFlipped = true
                layer.bounds = CGRect(x: 0, y: 0, width: 28, height: 22)
                layer.rawTarget = state
                layer.isLight = isLight
                layer.renderTimestamp = 123.45

                var bytes = [UInt8](repeating: 0, count: 56 * 44 * 4)
                let ctx = CGContext(
                    data: &bytes,
                    width: 56,
                    height: 44,
                    bitsPerComponent: 8,
                    bytesPerRow: 56 * 4,
                    space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                )!
                ctx.translateBy(x: 0, y: 44)
                ctx.scaleBy(x: 2, y: -2)

                layer.draw(in: ctx)
                #expect(layer.hasDrawnOnce)
                let nonZeroAlpha = bytes.enumerated().contains { $0.offset % 4 == 3 && $0.element > 0 }
                #expect(nonZeroAlpha, "Expected drawn pixels for state \(state) light=\(isLight)")
            }
        }
    }

    @MainActor @Test func elapsedLabelViewSizesAndUpdatesWithoutCrash() {
        let view = ElapsedLabelNSView()
        let start = Date(timeIntervalSinceReferenceDate: 1000)
        view.update(
            startedAt: start,
            minWidth: 0,
            alignment: .left,
            isLightOverride: false,
            environmentOnScreen: true
        ) { elapsed in
            guard elapsed >= 1 else { return nil }
            return ElapsedLabelStyle(
                text: ComposerStatus.formatElapsed(elapsed),
                fontSize: 11,
                weight: .regular,
                color: .secondaryLabelColor
            )
        }

        // Below 1s: hidden (zero height).
        view.refreshText(at: start.addingTimeInterval(0.4))
        #expect(view.intrinsicContentSize.height == 0)

        // At 12s: measurable non-zero intrinsic size.
        view.refreshText(at: start.addingTimeInterval(12))
        let size12 = view.intrinsicContentSize
        #expect(size12.width > 10 && size12.height > 8)

        // At 13s: same digit count -> identical monospaced width.
        view.refreshText(at: start.addingTimeInterval(13))
        #expect(view.intrinsicContentSize == size12)

        view.teardown()
    }

    @MainActor @Test func elapsedLabelRefreshesBeforeDrawingWhileItsClockIsPaused() {
        // No window, so the shared clock never ticks it: a draw must still show the current time.
        let view = ElapsedLabelNSView()
        let start = Date().addingTimeInterval(-125.5)
        view.update(
            startedAt: start,
            minWidth: 0,
            alignment: .left,
            isLightOverride: false,
            environmentOnScreen: false
        ) { elapsed in
            ElapsedLabelStyle(
                text: ComposerStatus.formatElapsed(elapsed),
                fontSize: 11,
                weight: .regular,
                color: .secondaryLabelColor
            )
        }
        // Same width as the current "2m 5s" (monospaced digits): updated in place.
        view.refreshText(at: start.addingTimeInterval(121))
        #expect(view.displayedText == "2m 1s")
        view.viewWillDraw()
        #expect(view.displayedText?.hasPrefix("2m ") == true)
        #expect(view.displayedText != "2m 1s")

        // Wider ("5s" -> "2m 5s"): not resized from inside the draw pass.
        view.refreshText(at: start.addingTimeInterval(5))
        let narrow = view.intrinsicContentSize
        view.viewWillDraw()
        #expect(view.displayedText == "5s")
        #expect(view.intrinsicContentSize == narrow)
        view.teardown()
    }

    @MainActor @Test func morphSpinnerSublayerInheritsFlippedCoordinatesWithoutDoubleFlip() {
        let view = MorphSpinnerNSView(frame: NSRect(x: 0, y: 0, width: 28, height: 22))
        let sublayer = view.layer?.sublayers?.first
        #expect(sublayer != nil)
        #expect(sublayer?.contentsAreFlipped() == true)
        view.teardown()
    }

    @MainActor @Test func windowActivityMonitorDeliversSingleInitialCallbackOnRegistration() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let monitor = WindowActivityMonitor.forWindow(window)
        monitor.setStateForTesting(.active)
        final class Owner {}
        let owner = Owner()
        var received: [WindowActivityState] = []
        let token = monitor.addObserver(owner: owner) { state in
            received.append(state)
        }
        #expect(received == [.active])
        monitor.removeObserver(token)
        monitor.setStateForTesting(nil)
    }

    @MainActor @Test func shimmerLabelRecoversSweepWidthAfterTransientZeroWidthLayout() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 60),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let monitor = WindowActivityMonitor.forWindow(window)
        monitor.setStateForTesting(.active)

        let view = ShimmerLabelNSView(frame: NSRect(x: 0, y: 0, width: 120, height: 16))
        window.contentView?.addSubview(view)
        view.update(
            text: "Waiting for model",
            font: .systemFont(ofSize: 11.5, weight: .medium),
            baseColor: .secondaryLabelColor,
            highlightColor: .white,
            glintColor: .white,
            steadyColor: .labelColor,
            isLight: false,
            shimmerEnabled: true,
            environmentOnScreen: true
        )
        view.layout()

        // Transient zero-width layout pass must not leave the sweep pinned to 1pt once width returns.
        view.frame = NSRect(x: 0, y: 0, width: 0, height: 16)
        view.layout()
        view.frame = NSRect(x: 0, y: 0, width: 120, height: 16)
        view.layout()

        let gradientLayer = view.layer?.sublayers?.first?.sublayers?.first
        let anim = gradientLayer?.animation(forKey: "pcode.shimmer.sweep") as? CABasicAnimation
        #expect(anim != nil)
        let toVal = (anim?.toValue as? Double) ?? 0
        #expect(abs(toVal - 1.7 * 120.0) < 1.0)
        // The text is only drawn where the gradient is, so it covers it at both ends.
        let fromVal = (anim?.fromValue as? Double) ?? 0
        let half = Double(gradientLayer?.bounds.width ?? 0) / 2
        #expect(toVal - half <= 0)
        #expect(fromVal + half >= 120)

        view.teardown()
        monitor.setStateForTesting(nil)
    }
}
