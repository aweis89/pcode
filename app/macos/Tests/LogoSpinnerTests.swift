import AppKit
import SwiftUI
import Testing
@testable import Pcode

/// The model pill's logo as a sign of a running turn.
@MainActor
struct LogoSpinnerTests {
    private static let providers = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().appendingPathComponent("../App/Assets.xcassets/Providers")

    /// The moving mark is the bundled one: replacing an SVG must replace its outline too.
    @Test(arguments: [(ProviderLogo.claude, LogoArt.claude), (.openai, LogoArt.openAI)])
    func outlinesMatchTheBundledArtwork(_ logo: ProviderLogo, _ outline: String) throws {
        let file = Self.providers.appendingPathComponent("\(logo.rawValue).imageset/\(logo.rawValue).svg")
        #expect(try String(contentsOf: file, encoding: .utf8).contains(" d=\"\(outline)\""))
    }

    /// One frame of `logo`, after running for a second in `state` at the live clock's size.
    private func frame(_ logo: ProviderLogo, _ state: ActivityState, after seconds: Double) throws -> Data {
        let colors = logo.spinColors(isLight: false)
        var weights = [0.0, 0.0, 0.0, 0.0]
        weights[state.rawValue] = 1
        let step = 1.0 / 30
        let view = Canvas { gc, size in
            let scratch = SpinScratch()
            for tick in 0...Int((1 + seconds) / step) {
                var pass = gc
                pass.opacity = 0
                let last = tick == Int((1 + seconds) / step)
                let frame = SpinFrame(
                    size: size, t: 800_000_000 + Double(tick) * step, dt: step, w: weights,
                    c1: colors.0, c2: colors.1, isLight: false)
                if last { logo.spin(&gc, frame, scratch) } else { logo.spin(&pass, frame, scratch) }
            }
        }
        .frame(width: 13, height: 13)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        let image = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
        var visible = false
        for x in 0..<image.pixelsWide {
            for y in 0..<image.pixelsHigh where (image.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.2 { visible = true }
        }
        #expect(visible, "\(logo) draws nothing while \(state)")
        return try #require(image.tiffRepresentation)
    }

    @Test(arguments: ProviderLogo.allCases)
    func everyLogoMovesInEveryState(_ logo: ProviderLogo) throws {
        for state in ActivityState.allCases {
            let frames = try [0, 0.2, 0.4].map { try frame(logo, state, after: $0) }
            #expect(Set(frames).count > 1, "\(logo) stands still while \(state)")
        }
    }

    /// Tinting flattens a picture that has its own colours, so only attention may.
    @Test func aColourLogoKeepsItsColoursUntilItNeedsAttention() throws {
        func colorfulness(attention: Double) throws -> Set<Int> {
            let amber = ActivityState.attentionColors(isLight: false)
            let view = Canvas { gc, size in
                let frame = SpinFrame(
                    size: size, t: 800_000_000, dt: 0, w: [0, 1, 0, 0], c1: amber.primary, c2: amber.secondary,
                    isLight: false, attention: attention)
                ProviderLogo.antigravity.spin(&gc, frame, SpinScratch())
            }
            .frame(width: 26, height: 26)
            let image = NSBitmapImageRep(cgImage: try #require(ImageRenderer(content: view).cgImage))
            var hues: Set<Int> = []
            for x in 0..<image.pixelsWide {
                for y in 0..<image.pixelsHigh {
                    guard let color = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                          color.alphaComponent > 0.35, color.saturationComponent > 0.2 else { continue }
                    hues.insert(Int(color.hueComponent * 12))
                }
            }
            return hues
        }
        #expect(try colorfulness(attention: 0).count > 2)
        #expect(try colorfulness(attention: 1).count <= 2)
    }

    /// Calm beside the transcript's own spinner, except that a wait for the reader stays amber.
    @Test func itActsOutThePhaseOnlyWhileTheHeadingIsOutOfView() {
        #expect(ActivityState.classify(ModelLogoActivity.shownPhase("Running command", headingInView: true)) == .waiting)
        #expect(ModelLogoActivity.shownPhase("Running command", headingInView: false) == "Running command")
        #expect(ActivityState.isAttention(ModelLogoActivity.shownPhase("Retrying", headingInView: true)))
    }

    @Test func thePaneKnowsWhetherItsHeadingIsInView() async throws {
        let scroll = TranscriptScrollView(
            typography: .shared, theme: .make(background: .black, foreground: .white))
        scroll.frame = CGRect(x: 0, y: 0, width: 720, height: 300)
        let window = NSWindow(
            contentRect: scroll.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = scroll
        let pane = SessionPane(
            composer: ComposerSession(directory: "/tmp", resumeSessionID: nil, launchHostID: "cafe1234"),
            directory: "/tmp", sessionID: "sight")
        pane.transcriptScrollView = scroll
        scroll.followTurn(in: pane)
        let doc = scroll.transcriptDocumentView
        func settle() async throws {
            for _ in 0..<4 {
                window.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        doc.setItems((0..<40).map {
            TranscriptItem(
                id: "row-\($0)",
                payload: .prose(markdown: "Paragraph \($0).", referenceDefinitions: "", copyMarkdown: nil),
                spacingAfter: 10)
        }, pinToBottom: true)
        try await settle()
        #expect(!pane.headingSight.isInView)

        doc.setTurnLive(true) { _ in NSView() }
        try await settle()
        #expect(pane.headingSight.isInView)

        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settle()
        #expect(!pane.headingSight.isInView)

        doc.scrollToBottomAndPin()
        try await settle()
        #expect(pane.headingSight.isInView)

        // Scrolled up a little, then something grows over the heading: nothing scrolls.
        scroll.contentView.scroll(to: CGPoint(x: 0, y: scroll.contentView.bounds.minY - 20))
        scroll.reflectScrolledClipView(scroll.contentView)
        doc.handleWillStartLiveScroll()
        doc.handleDidEndLiveScroll()
        try await settle()
        try #require(pane.headingSight.isInView && !doc.following.followsBottom)
        scroll.bottomContentInset = 100
        try await settle()
        #expect(!pane.headingSight.isInView)
        scroll.bottomContentInset = 0
        try await settle()
        #expect(pane.headingSight.isInView)

        scroll.isContentVisible = false
        try await settle()
        #expect(!pane.headingSight.isInView)
    }
}
