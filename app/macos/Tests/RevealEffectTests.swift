import AppKit
import CoreGraphics
import Foundation
import Testing
@testable import Pcode

@Suite
struct RevealEffectTests {
    /// Inline-code pills (drawn by the same TextKit 2 fragment) hug the glyphs on both sides,
    /// mid-line and at the end of a line, where TextKit drops the trailing kern.
    @Test func inlineCodeGlyphSpanMatchesTheGlyphsWhereverTheRunEnds() throws {
        let code = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let outset = TextLayoutFragment.inlineCodePillOutset
        let cases: [(String, NSRange)] = [
            ("run abc then", NSRange(location: 4, length: 3)),
            ("run the tool abc", NSRange(location: 13, length: 3)),
            ("run abc\nnext", NSRange(location: 4, length: 3)),
        ]
        for (text, codeRange) in cases {
            let string = NSMutableAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 13)])
            string.addAttribute(.font, value: code, range: codeRange)
            // As `visitInlineCode` spaces the pill from its neighbours.
            string.addAttribute(.kern, value: outset, range: NSRange(location: codeRange.location - 1, length: 1))
            string.addAttribute(.kern, value: outset, range: NSRange(location: NSMaxRange(codeRange) - 1, length: 1))
            let storage = NSTextContentStorage()
            let layout = NSTextLayoutManager()
            layout.textContainer = NSTextContainer(size: NSSize(width: 500, height: 0))
            storage.addTextLayoutManager(layout)
            storage.attributedString = string
            layout.ensureLayout(for: layout.documentRange)
            var checked = false
            layout.enumerateTextLayoutFragments(from: layout.documentRange.location, options: [.ensuresLayout]) { fragment in
                guard !checked, let paragraph = (fragment.textElement as? NSTextParagraph)?.attributedString,
                      let line = fragment.textLineFragments.first else { return true }
                let span = TextLayoutFragment.inlineCodeGlyphSpan(
                    in: paragraph, run: codeRange, line: line.characterRange,
                    startCaret: line.locationForCharacter(at: codeRange.location).x,
                    endCaret: line.locationForCharacter(at: NSMaxRange(codeRange)).x)
                // Carets inside the run sit on glyph edges; each character is one advance wide.
                let advance = ("a" as NSString).size(withAttributes: [.font: code]).width
                let firstEnd = line.locationForCharacter(at: codeRange.location + 1).x
                let lastStart = line.locationForCharacter(at: NSMaxRange(codeRange) - 1).x
                #expect(abs(span.minX - (firstEnd - advance)) < 0.01, "\(text)")
                #expect(abs(span.maxX - (lastStart + advance)) < 0.01, "\(text)")
                checked = true
                return false
            }
            #expect(checked)
        }
    }

    @Test func settingsTogglesMapToEffects() {
        #expect(RevealEffect.from(blurRise: false, edgeTint: false) == .feather)
        #expect(RevealEffect.from(blurRise: true, edgeTint: false) == .blurRise)
        #expect(RevealEffect.from(blurRise: false, edgeTint: true) == .edgeTint)
        #expect(RevealEffect.from(blurRise: true, edgeTint: true) == .blurRiseTint)
    }

    @Test func combinedEffectTakesTintSettleAndBlurOverdraw() {
        let params = RevealEffectParams()
        #expect(RevealEffectRenderer.settleWidth(.blurRiseTint, params)
            == RevealEffectRenderer.settleWidth(.edgeTint, params))
        #expect(RevealEffectRenderer.overdrawMargin(.blurRiseTint, params)
            == RevealEffectRenderer.overdrawMargin(.blurRise, params))
    }

    @Test func revealTogglesPersistAndDefaultOff() {
        let defaults = UserDefaults(suiteName: "pcode-reveal-prefs-\(UUID().uuidString)")!
        let prefs = TranscriptPreferences(defaults: defaults)
        #expect(prefs.revealEffect == .feather)
        prefs.revealBlurRise = true
        prefs.revealEdgeTint = true
        let reloaded = TranscriptPreferences(defaults: defaults)
        #expect(reloaded.revealEffect == .blurRiseTint)
        #expect(reloaded.revealEffectOnBlocks == false)
    }

    @Test func revealSlidersPersistOnlyChangedValues() {
        let suite = "pcode-reveal-params-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let prefs = TranscriptPreferences(defaults: defaults)
        #expect(prefs.revealParams == RevealEffectParams())
        prefs.revealParams.blurRadius = 6
        prefs.revealParams.tintStrength = 0.4
        let reloaded = TranscriptPreferences(defaults: defaults)
        #expect(reloaded.revealParams.blurRadius == 6)
        #expect(abs(reloaded.revealParams.tintStrength - 0.4) < 0.0001)
        #expect(reloaded.revealParams.featherWidth == RevealEffectParams().featherWidth)
        // Untouched sliders aren't stored, so a new built-in default still reaches them.
        #expect(defaults.object(forKey: "PCodeTranscriptRevealBand") == nil)
        reloaded.revealParams = RevealEffectParams()
        #expect(defaults.object(forKey: "PCodeTranscriptRevealBlur") == nil)
    }

    @Test func snappedTintIsNotEqualToDefaultWithoutTheSettingsGuard() {
        // Why the Settings slider setter swaps in the default when within 0.001.
        let snapped = (CGFloat(0.85) / 0.05).rounded() * 0.05
        #expect(snapped != RevealEffectParams().tintStrength)
        #expect(abs(snapped - RevealEffectParams().tintStrength) < 0.001)
    }

    @Test func plainFeatherIgnoresTunedSliders() {
        var tuned = RevealEffectParams()
        tuned.featherWidth = 120
        #expect(RevealEffectParams.effective(for: .feather, tuned: tuned) == RevealEffectParams())
        #expect(RevealEffectParams.effective(for: .blurRise, tuned: tuned) == tuned)
    }

    @Test @MainActor func curtainEdgeAddsDecorationsPerEffectAndClearsThem() {
        let view = NSView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
        view.wantsLayer = true
        let layer = view.layer!
        func names() -> Set<String> { Set(CurtainEdge.layers(in: layer).compactMap(\.name)) }
        let params = RevealEffectParams()

        CurtainEdge.update(in: view, layer: layer, effect: .feather, params: params, solidEndY: 50, leadY: 80)
        #expect(names().isEmpty)
        CurtainEdge.update(in: view, layer: layer, effect: .blurRiseTint, params: params, solidEndY: 50, leadY: 80)
        #expect(names() == [CurtainEdge.blurName, CurtainEdge.tintName])
        // The decorations stop at the curtain's leading edge.
        for edge in CurtainEdge.layers(in: layer) { #expect(edge.frame.maxY <= 80.5) }
        #expect(view.layerUsesCoreImageFilters)
        CurtainEdge.update(in: view, layer: layer, effect: .edgeTint, params: params, solidEndY: 60, leadY: 90)
        #expect(names() == [CurtainEdge.tintName])
        // Dropping the blur hands the row back to out-of-process compositing.
        #expect(!view.layerUsesCoreImageFilters)
        CurtainEdge.removeAll(in: view, layer: layer)
        #expect(names().isEmpty)
    }

    @Test @MainActor func oneLineRowsRevealWithoutTintOrBlur() {
        let view = NSView(frame: CGRect(x: 0, y: 0, width: 300, height: ToolRowHeader.height))
        view.wantsLayer = true
        let layer = view.layer!
        for effect in RevealEffect.allCases {
            CurtainEdge.update(
                in: view, layer: layer, effect: effect, params: RevealEffectParams(), solidEndY: 8, leadY: 20)
            #expect(CurtainEdge.layers(in: layer).isEmpty)
        }
        #expect(!view.layerUsesCoreImageFilters)
    }

    @Test @MainActor func curtainDecorationsFadeOutBeforeTheRevealEnds() {
        let row = ToolCardView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
        row.wantsLayer = true
        let layer = row.layer!
        func opacities(at progress: CGFloat) -> [Float] {
            row.setCurtainRevealProgress(progress, effect: .blurRiseTint, params: RevealEffectParams())
            return CurtainEdge.layers(in: layer).map(\.opacity)
        }
        #expect(opacities(at: 0.5) == [1, 1])
        #expect(opacities(at: 0.95).allSatisfy { $0 > 0 && $0 < 1 })
        #expect(opacities(at: 0.999).allSatisfy { $0 < 0.05 })
        #expect(opacities(at: 1).isEmpty)
    }

    @Test @MainActor func curtainDecorationsFollowTheRowsHeight() {
        let view = NSView(frame: CGRect(x: 0, y: 0, width: 300, height: 40))
        view.wantsLayer = true
        let layer = view.layer!
        func opacities(height: CGFloat) -> [Float] {
            view.setFrameSize(CGSize(width: 300, height: height))
            CurtainEdge.update(
                in: view, layer: layer, effect: .blurRiseTint, params: RevealEffectParams(),
                solidEndY: 10, leadY: 30)
            return CurtainEdge.layers(in: layer).map(\.opacity)
        }
        #expect(opacities(height: CurtainEdge.minimumDecoratedHeight).isEmpty)
        #expect(opacities(height: 90) == [0.5, 0.5])
        #expect(opacities(height: 120) == [1, 1])
        // Shrunk back to a short row, it drops them and the blur's in-process compositing.
        #expect(opacities(height: 40).isEmpty)
        #expect(!view.layerUsesCoreImageFilters)
    }

    @Test func settleWidthRespectsMinimumAndExtendsForEdgeTint() {
        var params = RevealEffectParams()
        params.featherWidth = 48
        #expect(RevealEffectRenderer.settleWidth(.feather, params) == 48)
        #expect(RevealEffectRenderer.settleWidth(.blurRise, params) == 48)
        #expect(RevealEffectRenderer.settleWidth(.wordFade, params) == 48)
        #expect(RevealEffectRenderer.settleWidth(.edgeTint, params) == 108)

        params.featherWidth = 2
        #expect(RevealEffectRenderer.settleWidth(.feather, params) == 8)
        #expect(RevealEffectRenderer.settleWidth(.blurRise, params) == 8)
        #expect(RevealEffectRenderer.settleWidth(.wordFade, params) == 8)
        #expect(RevealEffectRenderer.settleWidth(.edgeTint, params) == 18)
    }

    @Test func overdrawMarginIsEffectAwareAndSymmetricInRise() {
        var positive = RevealEffectParams()
        positive.blurRadius = 3.5
        positive.rise = 4

        var negative = positive
        negative.rise = -4

        // Live default `.feather` and `.edgeTint` stay inside lineRect with zero overdraw.
        #expect(RevealEffectRenderer.overdrawMargin(.feather, positive) == 0)
        #expect(RevealEffectRenderer.overdrawMargin(.edgeTint, positive) == 0)

        // `.wordFade` only needs vertical rise room, ignoring blurRadius.
        #expect(RevealEffectRenderer.overdrawMargin(.wordFade, positive) == 6)
        #expect(RevealEffectRenderer.overdrawMargin(.wordFade, negative) == 6)

        // `.blurRise` accounts for both blur halo and rise symmetrically, clamping negative blur.
        #expect(RevealEffectRenderer.overdrawMargin(.blurRise, positive) == 13)
        #expect(RevealEffectRenderer.overdrawMargin(.blurRise, negative) == 13)
        var negBlur = positive
        negBlur.blurRadius = -5
        #expect(RevealEffectRenderer.overdrawMargin(.blurRise, negBlur) == 6)
    }

    @Test func revealQueueUpdateFeatherMarginExtendsQueuedInkSweepOnly() {
        var queue = RevealQueue()
        queue.enqueue(itemID: "prose", style: .inkSweep, targetExtent: 100, featherMargin: 48)
        queue.enqueue(itemID: "code", style: .curtain, targetExtent: 100, featherMargin: 0)

        queue.updateFeatherMargin(108)
        #expect(queue.entries.first(where: { $0.itemID == "prose" })?.featherMargin == 108)
        #expect(queue.entries.first(where: { $0.itemID == "code" })?.featherMargin == 0)
    }

    @Test @MainActor
    func playgroundTokenizerPreservesExactText() {
        for sample in RevealPlaygroundSamples.all {
            let tokens = RevealPlaygroundModel.tokenize(sample.markdown)
            #expect(!tokens.isEmpty)
            #expect(tokens.joined() == sample.markdown)
        }
        let longWord = RevealPlaygroundModel.tokenize("abcdefghijklmnop")
        #expect(longWord.count > 1)
        #expect(longWord.joined() == "abcdefghijklmnop")
    }

    @Test @MainActor
    func allEffectsRespectFrontierClipAndRenderSettledText() throws {
        let font = NSFont.systemFont(ofSize: 14)
        let text = NSAttributedString(
            string: "Short words on the first line wrap cleanly onto a second line with https://example.com/long/path inside.",
            attributes: [.font: font, .foregroundColor: NSColor.white])

        let width: CGFloat = 280
        let view = TextKit2BlockView(frame: CGRect(x: 0, y: 0, width: width, height: 120))
        let height = view.configure(attributedText: text, width: width)
        view.frame = CGRect(x: 0, y: 0, width: width, height: ceil(height) + 16)
        let (lines, _) = view.lineFrames(limit: 4)
        #expect(lines.count >= 2)
        let firstLine = try #require(lines.first)

        for effect in RevealEffect.allCases {
            view.revealEffect = effect
            var params = RevealEffectParams()
            params.featherWidth = 48
            params.blurRadius = 3.5
            params.rise = 3
            params.tintColor = .systemBlue
            params.tintStrength = 0.85
            view.revealEffectParams = params

            // 1. At frontier = 0, nothing should be painted.
            view.inkSweepFrontier = 0
            let zeroPixels = try renderAlphaMap(view: view, scale: 2)
            #expect(maxAlpha(in: zeroPixels, minX: 0, maxX: zeroPixels.width) == 0,
                    "Expected no pixels at frontier=0 for \(effect)")

            // 2. Mid first line: nothing may show past revealX, and some ink must appear left of it.
            let frontier = min(firstLine.width * 0.65, 160)
            view.inkSweepFrontier = frontier
            let midPixels = try renderAlphaMap(view: view, scale: 2)
            let revealPx = Int(ceil((firstLine.minX + frontier) * 2)) + 2
            #expect(maxAlpha(in: midPixels, minX: 0, maxX: revealPx) > 0,
                    "Expected visible ink left of frontier for \(effect)")
            #expect(maxAlpha(in: midPixels, minX: revealPx, maxX: midPixels.width) == 0,
                    "Effect \(effect) painted past revealX")

            // 3. Negative rise must also stay within the frontier and not crash.
            params.rise = -4
            view.revealEffectParams = params
            let negPixels = try renderAlphaMap(view: view, scale: 2)
            #expect(maxAlpha(in: negPixels, minX: revealPx, maxX: negPixels.width) == 0,
                    "Effect \(effect) with negative rise painted past revealX")

            // 4. Across line wrap and at full settle, drawing succeeds cleanly.
            view.inkSweepFrontier = ceil(firstLine.width) + 20
            _ = try renderAlphaMap(view: view, scale: 2)

            view.inkSweepFrontier = view.totalInkSweepLength + RevealEffectRenderer.settleWidth(effect, params)
            let settledPixels = try renderAlphaMap(view: view, scale: 2)
            #expect(maxAlpha(in: settledPixels, minX: 0, maxX: settledPixels.width) > 0)
        }
    }

    /// While a quote paragraph is mid-reveal, its left bar must already be one unbroken stroke
    /// down to the revealed line, not cut at each line gap by the per-line reveal clips.
    @Test @MainActor
    func quoteBarStaysContinuousWhileParagraphReveals() throws {
        let style = NSMutableParagraphStyle()
        style.firstLineHeadIndent = 14
        style.headIndent = 14
        style.lineSpacing = 8
        let text = NSAttributedString(
            string: String(repeating: "Quoted words wrap across several lines here. ", count: 6),
            attributes: [
                .font: NSFont.systemFont(ofSize: 14),
                .foregroundColor: NSColor.white,
                .paragraphStyle: style,
                .pcodeBlockquoteDepth: 1,
            ])

        let width: CGFloat = 240
        let view = TextKit2BlockView(frame: CGRect(x: 0, y: 0, width: width, height: 200))
        let height = view.configure(attributedText: text, width: width)
        view.frame = CGRect(x: 0, y: 0, width: width, height: ceil(height) + 16)
        let (lines, _) = view.lineFrames(limit: 4)
        // A fourth line keeps the third (the frontier line) from being the fragment's last.
        try #require(lines.count >= 4)
        let first = lines[0]
        let second = lines[1]
        let third = lines[2]

        for effect in RevealEffect.allCases {
            view.revealEffect = effect
            // Partway into the third line, so the fragment is still a partial reveal.
            view.inkSweepFrontier = ceil(first.width) + ceil(second.width) + 30
            let pixels = try renderAlphaMap(view: view, scale: 2)
            let scale: CGFloat = 2
            for y in Int(ceil(first.minY * scale))..<Int(floor(second.maxY * scale)) {
                let a = pixels.data[y * pixels.bytesPerRow + 3 * 4 + 3]
                #expect(a > 0, "Quote bar broken at row \(y) for \(effect)")
                if a == 0 { break }
            }
            // ...and must not run on beside lines that haven't started revealing.
            for y in Int(ceil(third.maxY * scale)) + 2..<pixels.height {
                let a = pixels.data[y * pixels.bytesPerRow + 3 * 4 + 3]
                #expect(a == 0, "Quote bar painted past the frontier at row \(y) for \(effect)")
                if a != 0 { break }
            }
        }
    }

    private struct AlphaMap {
        let width: Int
        let height: Int
        let bytesPerRow: Int
        let data: [UInt8]
    }

    @MainActor
    private func renderAlphaMap(view: NSView, scale: Int) throws -> AlphaMap {
        let w = max(1, Int(ceil(view.bounds.width)) * scale)
        let h = max(1, Int(ceil(view.bounds.height)) * scale)
        let bytesPerRow = w * 4
        var buffer = [UInt8](repeating: 0, count: bytesPerRow * h)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        try buffer.withUnsafeMutableBytes { raw in
            let ctx = try #require(CGContext(
                data: raw.baseAddress,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            // Flip to match `isFlipped == true`.
            ctx.translateBy(x: 0, y: CGFloat(h))
            ctx.scaleBy(x: CGFloat(scale), y: -CGFloat(scale))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
            view.draw(view.bounds)
            NSGraphicsContext.restoreGraphicsState()
        }
        return AlphaMap(width: w, height: h, bytesPerRow: bytesPerRow, data: buffer)
    }

    private func maxAlpha(in map: AlphaMap, minX: Int, maxX: Int) -> UInt8 {
        let lo = max(0, minX)
        let hi = min(map.width, maxX)
        guard lo < hi else { return 0 }
        var best: UInt8 = 0
        for y in 0..<map.height {
            let row = y * map.bytesPerRow
            for x in lo..<hi {
                let a = map.data[row + x * 4 + 3]
                if a > best { best = a }
            }
        }
        return best
    }
}
