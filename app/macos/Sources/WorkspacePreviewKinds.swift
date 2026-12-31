import AppKit
import SwiftUI

/// What the large view can hold besides one of an answer's files.
extension WorkspacePreview {
    /// A chart large, on the transcript's own background.
    static func showChart(_ spec: ChartSpec, theme: TranscriptTheme, from source: NSView) {
        let chart = NSHostingView(rootView: ChartFigure(spec: spec, theme: theme, isLarge: true)
            .padding(.horizontal, 48).padding(.vertical, 32)
            .frame(maxWidth: 1200, maxHeight: 760)
            .frame(maxWidth: .infinity, maxHeight: .infinity))
        chart.sizingOptions = []
        present(chart, from: source, focus: chart, background: theme.background)
    }

    /// Two or more pictures large, zoomed and panned as one.
    static func showComparison(
        _ spec: ComparisonSpec, sizes: [CGSize?], layout: ComparisonLayout, initialIndex: Int = 0,
        choose: @escaping (ComparisonLayout) -> Void, ask: ((ComposerQuote) -> Void)?, from source: NSView
    ) -> Bool {
        guard let root = source.window?.contentView?.superview else { return false }
        let stage = ComparisonStage(spec, sizes: sizes, layout: layout, initialIndex: initialIndex, choose: choose)
        show(MediaViewer(comparison: stage, ask: ask), in: root)
        return true
    }

    /// A session's collected assets in the large slideshow viewer, with filmstrip and reveal.
    static func showAssets(
        _ assets: [SessionAsset], at index: Int = 0, ask: ((ComposerQuote) -> Void)? = nil,
        reveal: ((String) -> Void)? = nil, from source: NSView
    ) -> Bool {
        guard let root = source.window?.contentView?.superview, !assets.isEmpty else { return false }
        let clamped = min(max(0, index), assets.count - 1)
        let viewer = MediaViewer(
            files: assets.map(\.file),
            index: clamped,
            player: nil,
            ask: ask,
            titles: assets.map(\.title),
            rowIDs: assets.map(\.rowID),
            onReveal: reveal)
        show(viewer, in: root)
        return true
    }

    /// Two clips large. `player` is the one already playing them in the answer, if any.
    static func showClips(
        _ spec: ComparisonSpec, sizes: [CGSize?], player: MediaPlayer?, ask: ((ComposerQuote) -> Void)?,
        from source: NSView
    ) {
        guard let root = source.window?.contentView?.superview,
              let shown = player ?? MediaPlayer(comparing: spec.files) else { return }
        show(MediaViewer(clips: spec, sizes: sizes, player: shown, ask: ask), in: root)
        if player == nil { shown.play() }
    }
}
