import AppKit
import Testing
import WebKit
@testable import Pcode

/// WebKit releases Secure Input (held for a focused password field) only when its view resigns
/// first responder while still in the window. These check that handover instead of the real
/// Secure Input state, which is system-wide and may be held by another app.
@MainActor
struct PCodeBrowserSecureInputTests {
    private final class RecordingWindow: NSWindow {
        weak var webView: NSView?
        var releasedWhileAttached = 0

        override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
            if responder == nil, firstResponder === webView, webView?.window === self {
                releasedWhileAttached += 1
            }
            return super.makeFirstResponder(responder)
        }
    }

    private func makeWindow() -> RecordingWindow {
        let window = RecordingWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        return window
    }

    private func focusedWebView(in window: RecordingWindow) throws -> (container: NSView, view: PCodeBrowserWebView) {
        let content = try #require(window.contentView)
        let container = NSView(frame: content.bounds)
        let view = PCodeBrowserWebView(frame: container.bounds, configuration: WKWebViewConfiguration())
        container.addSubview(view)
        content.addSubview(container)
        window.webView = view
        try #require(window.makeFirstResponder(view))
        try #require(window.firstResponder === view)
        return (container, view)
    }

    @Test func removingAFocusedPageResignsFocusFirst() throws {
        let window = makeWindow()
        let (_, view) = try focusedWebView(in: window)
        view.removeFromSuperview()
        #expect(window.releasedWhileAttached == 1)
        #expect(window.firstResponder !== view)
    }

    @Test func removingTheContainerResignsFocusFirst() throws {
        let window = makeWindow()
        let (container, _) = try focusedWebView(in: window)
        container.removeFromSuperview()
        #expect(window.releasedWhileAttached == 1)
    }

    @Test func movingToAnotherWindowResignsFocusFirst() throws {
        let window = makeWindow()
        let (_, view) = try focusedWebView(in: window)
        let other = makeWindow()
        other.contentView?.addSubview(view)
        #expect(window.releasedWhileAttached == 1)
        #expect(view.window === other)
    }

    @Test func removingAnUnfocusedPageLeavesFocusAlone() throws {
        let window = makeWindow()
        let (_, view) = try focusedWebView(in: window)
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 100, height: 24))
        window.contentView?.addSubview(field)
        try #require(window.makeFirstResponder(field))
        view.removeFromSuperview()
        #expect(window.releasedWhileAttached == 0)
        #expect(field.currentEditor() != nil)
    }
}
