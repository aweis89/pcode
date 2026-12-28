import AppKit
import Combine
import SwiftUI

// A transcript embedded in other chrome (an inspector card, a popup) that draws a live
// event stream exactly as a session pane does: settled Markdown blocks revealed at the
// `paced_scrollback` pace, tool rows, thinking cards and the smooth-scroll conveyor.

/// What changes an embedded transcript's feed: one more event, or "draw it all again".
enum TranscriptFeedUpdate {
    case event(HostEvent)
    /// The source's history was replaced (a reconnect replayed it): reload from `history`.
    case reload
}

/// What an embedded transcript shows: the events so far, then each new one as it happens.
struct TranscriptEventFeed {
    /// Identity: a different id reloads the transcript from `history`.
    let id: String
    let history: () -> [HostEvent]
    let updates: AnyPublisher<TranscriptFeedUpdate, Never>

    /// `events` split where the trailing text or thinking still streams. Loading a history
    /// re-lays every row at once and drops the streaming message's unsettled tail, so that
    /// tail is applied after the load, where later deltas extend it.
    ///
    /// The open part runs back from the end to the last event that closes a block, so
    /// updates to rows already shown (live output, a call settling) that came after the
    /// deltas go with them; applying those again is harmless. With no delta there, nothing
    /// streams and it all loads at once.
    static func splitOpenTail(_ events: [HostEvent]) -> (settled: [HostEvent], open: [HostEvent]) {
        var start = events.endIndex
        var streams = false
        scan: while start > events.startIndex {
            switch events[events.index(before: start)] {
            case .message, .thinking, .turnEnded, .turnStarted, .user, .history, .conversationReset:
                break scan
            case .textDelta, .thinkingDelta:
                streams = true
            default:
                break
            }
            start = events.index(before: start)
        }
        guard streams else { return (events, []) }
        return (Array(events[..<start]), Array(events[start...]))
    }
}

/// The AppKit side of `EventTranscriptView`: drives a transcript from a feed.
@MainActor
final class EventTranscriptDriver {
    private(set) var feedID: String?
    private var reducer: TranscriptEventReducer?
    private var cancellable: AnyCancellable?
    private weak var document: TranscriptDocumentView?

    func attach(_ feed: TranscriptEventFeed, to document: TranscriptDocumentView) {
        cancellable = nil
        feedID = feed.id
        self.document = document
        let reducer = TranscriptEventReducer(documentView: document)
        self.reducer = reducer
        load(feed.history(), into: document, with: reducer)
        document.landOnLatestAnswer()
        cancellable = feed.updates.sink { [weak self] update in
            guard let self, let document = self.document, let reducer = self.reducer else { return }
            switch update {
            case .event(let event):
                reducer.apply(event, reveal: true)
            case .reload:
                // Someone following past the answer, or reading elsewhere, isn't taken back to it.
                let wasHolding = document.following.isHoldingAnswer
                self.load(feed.history(), into: document, with: reducer)
                if wasHolding { document.landOnLatestAnswer() }
            }
        }
    }

    func detach() {
        cancellable = nil
        reducer = nil
        feedID = nil
    }

    private func load(
        _ events: [HostEvent],
        into document: TranscriptDocumentView,
        with reducer: TranscriptEventReducer
    ) {
        reducer.reset()
        let (settled, open) = TranscriptEventFeed.splitOpenTail(events)
        // Not `reducer.loadHistory`: that settles calls still running, and these may be live.
        document.reloadHistory {
            for event in settled {
                reducer.apply(event, reveal: false, isLive: false)
            }
        }
        for event in open {
            reducer.apply(event, reveal: false, isLive: false)
        }
    }
}

/// Fills itself with a transcript that sits in other chrome (a side thread, a worker's card).
/// It follows its answer the way a session pane does: down to the answer's first line, no
/// further, so streaming never scrolls an unread answer out of sight.
class EmbeddedTranscriptHostView: NSView {
    let scrollView: TranscriptScrollView

    init(
        typography: Typography,
        theme: TranscriptTheme,
        typographyTransform: ((TypographySnapshot) -> TypographySnapshot)?
    ) {
        scrollView = TranscriptScrollView(
            typography: typography,
            theme: theme,
            allowsNoteDemotion: false,
            typographyTransform: typographyTransform)
        super.init(frame: .zero)
        scrollView.transcriptDocumentView.following.holdsAtAnswers = true
        scrollView.autoresizingMask = [.width, .height]
        addSubview(scrollView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        scrollView.frame = bounds
    }
}

/// Holds an embedded transcript, its driver and its height reports.
final class EventTranscriptHostView: EmbeddedTranscriptHostView {
    let driver = EventTranscriptDriver()

    override init(
        typography: Typography,
        theme: TranscriptTheme,
        typographyTransform: ((TypographySnapshot) -> TypographySnapshot)?
    ) {
        super.init(typography: typography, theme: theme, typographyTransform: typographyTransform)
        scrollView.forwardsEdgeScrollToOuter = true
        // The card around it already has its own key handling and focus.
        scrollView.transcriptDocumentView.focusesOnClick = false
    }
}

/// A live event stream drawn as a session transcript, sized for embedding: it reports its
/// content height so the caller can grow it up to a cap, and scrolls the outer view once
/// it reaches its own top or bottom.
struct EventTranscriptView: FillingRepresentable {
    let feed: TranscriptEventFeed
    let theme: TranscriptTheme
    var typography: Typography = .shared
    var typographyTransform: ((TypographySnapshot) -> TypographySnapshot)? = nil
    var onContentHeightChange: ((CGFloat) -> Void)? = nil
    var onInspectFile: ((_ path: String, _ startLine: Int?, _ endLine: Int?) -> Void)? = nil

    var workerReadingPosition: ActiveAgentsUIState.ReadingPosition? = nil

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> EventTranscriptHostView {
        let view = EventTranscriptHostView(
            typography: typography, theme: theme, typographyTransform: typographyTransform)
        context.coordinator.lastThemeKey = Self.themeKey(theme)
        wire(view)
        view.driver.attach(feed, to: view.scrollView.transcriptDocumentView)
        context.coordinator.position = workerReadingPosition
        if let offset = workerReadingPosition?.offset {
            DispatchQueue.main.async { [weak view] in
                guard let view, view.driver.feedID != nil else { return }
                view.layoutSubtreeIfNeeded()
                let doc = view.scrollView.transcriptDocumentView
                doc.unpinFromBottom()
                doc.scroll(NSPoint(x: 0, y: offset))
            }
        } else if let passed = workerReadingPosition?.passedAnswerID {
            DispatchQueue.main.async { [weak view] in
                guard let view, view.driver.feedID != nil else { return }
                view.layoutSubtreeIfNeeded()
                view.scrollView.transcriptDocumentView.returnToBottom(passing: passed)
            }
        }
        return view
    }

    func updateNSView(_ view: EventTranscriptHostView, context: Context) {
        wire(view)
        // By components: a theme rebuilt from SwiftUI colors each render needn't compare
        // equal as NSColors, and every appearance update relays the whole transcript.
        let key = Self.themeKey(theme)
        if context.coordinator.lastThemeKey != key {
            context.coordinator.lastThemeKey = key
            let snapshot = typographyTransform?(typography.snapshot) ?? typography.snapshot
            view.scrollView.transcriptDocumentView.updateAppearance(typography: snapshot, theme: theme)
            view.scrollView.applyTheme(theme)
        }
        if view.driver.feedID != feed.id {
            view.driver.attach(feed, to: view.scrollView.transcriptDocumentView)
        }
    }

    static func dismantleNSView(_ view: EventTranscriptHostView, coordinator: Coordinator) {
        let scroll = view.scrollView
        let following = scroll.transcriptDocumentView.following
        // Stopped at an answer by itself, it lands on the latest one when shown again.
        coordinator.position?.offset = following.followsBottom || following.isHoldingAnswer
            ? nil : scroll.contentView.bounds.minY
        coordinator.position?.passedAnswerID = scroll.transcriptDocumentView.answerPassedAtBottom
        view.driver.detach()
    }

    private func wire(_ view: EventTranscriptHostView) {
        let doc = view.scrollView.transcriptDocumentView
        doc.onInspectFile = onInspectFile
        if let onContentHeightChange {
            // Reported from inside AppKit layout: hand it to SwiftUI on the next turn.
            doc.onContentHeightChange = { height in
                DispatchQueue.main.async { onContentHeightChange(height) }
            }
        } else {
            doc.onContentHeightChange = nil
        }
    }

    struct ThemeKey: Equatable {
        let colors: [CGFloat]
        let isDark: Bool
        let palette: AppPalette
    }

    static func themeKey(_ theme: TranscriptTheme) -> ThemeKey {
        let colors = [theme.background, theme.foreground, theme.prose].flatMap { color -> [CGFloat] in
            guard let rgb = color.usingColorSpace(.sRGB) else { return [-1] }
            return [rgb.redComponent, rgb.greenComponent, rgb.blueComponent, rgb.alphaComponent]
        }
        return ThemeKey(colors: colors, isDark: theme.isDark, palette: theme.palette)
    }

    final class Coordinator {
        var lastThemeKey: ThemeKey?
        var position: ActiveAgentsUIState.ReadingPosition?
    }
}

/// `EventTranscriptView` that grows with its content between `minHeight` and
/// `maxHeight`, then scrolls (pinned to its newest row while that is in view).
struct FittedEventTranscript: View {
    let feed: TranscriptEventFeed
    let theme: TranscriptTheme
    var typographyTransform: ((TypographySnapshot) -> TypographySnapshot)? = nil
    var minHeight: CGFloat = 28
    var maxHeight: CGFloat = 320
    var onInspectFile: ((_ path: String, _ startLine: Int?, _ endLine: Int?) -> Void)? = nil

    @State private var contentHeight: CGFloat = 0

    var body: some View {
        EventTranscriptView(
            feed: feed,
            theme: theme,
            typographyTransform: typographyTransform,
            onContentHeightChange: { height in
                if abs(height - contentHeight) > 0.5 { contentHeight = height }
            },
            onInspectFile: onInspectFile)
            .frame(height: min(maxHeight, max(minHeight, ceil(contentHeight))))
    }
}
