import AppKit
import ObjectiveC
import SwiftUI
import Testing
@testable import Pcode

/// An AppKit view with SwiftUI inside it, like the sidebar's host or a transcript with a
/// result footer. The nested hosting view is what makes SwiftUI measure it on every layout.
private final class NestingView: NSView {
    init() {
        super.init(frame: .zero)
        let nested = NSHostingView(rootView: Text("Nested"))
        nested.sizingOptions = []
        addSubview(nested)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

private struct PlainProbe: NSViewRepresentable {
    func makeNSView(context: Context) -> NestingView { NestingView() }
    func updateNSView(_ view: NestingView, context: Context) {}
}

private struct FillingProbe: FillingRepresentable {
    func makeNSView(context: Context) -> NestingView { NestingView() }
    func updateNSView(_ view: NestingView, context: Context) {}
}

@Suite
@MainActor
struct FillingRepresentableTests {
    /// Resizes `content` laid out as in the detail pane. Returns how many times SwiftUI asked
    /// for the fitting size of the view it wraps `content` in, and the size `content` ends at.
    private func resize(_ content: some View) throws -> (measured: Int, size: CGSize) {
        let root = GeometryReader { _ in
            HStack(spacing: 0) {
                ZStack(alignment: .bottom) {
                    content.frame(maxWidth: .infinity, maxHeight: .infinity)
                    Color.clear.frame(height: 10)
                }
                Color.clear.frame(width: 100)
            }
        }
        let hosting = NSHostingView(rootView: root)
        hosting.sizingOptions = []
        hosting.frame = NSRect(x: 0, y: 0, width: 300, height: 300)
        hosting.layoutSubtreeIfNeeded()

        func nesting(in view: NSView) -> NSView? {
            view is NestingView ? view : view.subviews.lazy.compactMap(nesting).first
        }
        let view = try #require(nesting(in: hosting))
        let wrapper = try #require(view.superview)
        let selector = #selector(getter: NSView.fittingSize)
        let method = try #require(class_getInstanceMethod(type(of: wrapper), selector))
        let original = method_getImplementation(method)
        typealias Getter = @convention(c) (NSView, Selector) -> NSSize
        let fittingSize = unsafeBitCast(original, to: Getter.self)
        var measured = 0
        let counting: @convention(block) (NSView) -> NSSize = { asked in
            if asked === wrapper { measured += 1 }
            return fittingSize(asked, selector)
        }
        method_setImplementation(method, imp_implementationWithBlock(counting))
        defer { method_setImplementation(method, original) }

        for width in stride(from: 400.0, through: 600, by: 50) {
            hosting.frame.size.width = width
            hosting.layoutSubtreeIfNeeded()
        }
        return (measured, view.frame.size)
    }

    @Test func fillsItsFrameWithoutBeingMeasured() throws {
        let plain = try resize(PlainProbe())
        let filling = try resize(FillingProbe())

        #expect(plain.size == CGSize(width: 500, height: 300))
        #expect(filling.size == plain.size)
        // The plain probe shows that the count sees SwiftUI's measuring at all.
        #expect(plain.measured > 0)
        #expect(filling.measured == 0)
    }
}
