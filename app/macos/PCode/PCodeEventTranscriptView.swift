import AppKit
import Combine
import SwiftUI

// A transcript embedded in other chrome (an inspector card, a popup) that draws a live
// event stream exactly as a session pane does: settled Markdown blocks revealed at the
// `paced_scrollback` pace, tool rows, thinking cards and the smooth-scroll conveyor.

/// What changes an embedded transcript's feed: one more event, or "draw it all again".
enum PCodeTranscriptFeedUpdate {
    case event(PCodeHostEvent)
    /// The source's history was replaced (a reconnect replayed it): reload from `history`.
    case reload
}

/// What an embedded transcript shows: the events so far, then each new one as it happens.
struct PCodeTranscriptEventFeed {
    /// Identity: a different id reloads the transcript from `history`.
    let id: String
    let history: () -> [PCodeHostEvent]
    let updates: AnyPublisher<PCodeTranscriptFeedUpdate, Never>

    /// `events` split where the trailing text or thinking still streams. Loading a history
    /// re-lays every row at once and drops the streaming message's unsettled tail, so that
    /// tail is applied after the load, where later deltas extend it.
    ///
    /// The open part runs back from the end to the last event that closes a block, so
    /// updates to rows already shown (live output, a call settling) that came after the
    /// deltas go with them; applying those again is harmless. With no delta there, nothing
    /// streams and it all loads at once.
    static func splitOpenTail(_ events: [PCodeHostEvent]) -> (settled: [PCodeHostEvent], open: [PCodeHostEvent]) {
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

/// The AppKit side of `PCodeEventTranscriptView`: drives a transcript from a feed.
@MainActor
final class PCodeEventTranscriptDriver {
    private(set) var feedID: String?
    private var reducer: PCodeTranscriptEventReducer?
    private var cancellable: AnyCancellable?
    private weak var document: PCodeTranscriptDocumentView?

    func attach(_ feed: PCodeTranscriptEventFeed, to document: PCodeTranscriptDocumentView) {
        cancellable = nil
        feedID = feed.id
        self.document = document
        let reducer = PCodeTranscriptEventReducer(documentView: document)
        self.reducer = reducer
        load(feed.history(), into: document, with: reducer)
        cancellable = feed.updates.sink { [weak self] update in
            guard let self, let document = self.document, let reducer = self.reducer else { return }
            switch update {
            case .event(let event):
                reducer.apply(event, reveal: true)
            case .reload:
                self.load(feed.history(), into: document, with: reducer)
            }
        }
    }

    func detach() {
        cancellable = nil
        reducer = nil
        feedID = nil
    }

    private func load(
        _ events: [PCodeHostEvent],
        into document: PCodeTranscriptDocumentView,
        with reducer: PCodeTranscriptEventReducer
    ) {
        reducer.reset()
        let (settled, open) = PCodeTranscriptEventFeed.splitOpenTail(events)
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

/// Holds an embedded transcript, its driver and its height reports.
final class PCodeEventTranscriptHostView: NSView {
    let scrollView: PCodeTranscriptScrollView
    let driver = PCodeEventTranscriptDriver()

    init(
        typography: PCodeTypography,
        theme: PCodeTranscriptTheme,
        typographyTransform: ((PCodeTypographySnapshot) -> PCodeTypographySnapshot)?
    ) {
        scrollView = PCodeTranscriptScrollView(
            typography: typography,
            theme: theme,
            allowsNoteDemotion: false,
            typographyTransform: typographyTransform)
        super.init(frame: .zero)
        scrollView.forwardsEdgeScrollToOuter = true
        scrollView.autoresizingMask = [.width, .height]
        // The card around it already has its own key handling and focus.
        scrollView.transcriptDocumentView.focusesOnClick = false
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

/// A live event stream drawn as a session transcript, sized for embedding: it reports its
/// content height so the caller can grow it up to a cap, and scrolls the outer view once
/// it reaches its own top or bottom.
struct PCodeEventTranscriptView: NSViewRepresentable {
    @Environment(\.pcodeWebLinks) private var webLinks
    let feed: PCodeTranscriptEventFeed
    let theme: PCodeTranscriptTheme
    var typography: PCodeTypography = .shared
    var typographyTransform: ((PCodeTypographySnapshot) -> PCodeTypographySnapshot)? = nil
    var onContentHeightChange: ((CGFloat) -> Void)? = nil
    var onInspectFile: ((_ path: String, _ startLine: Int?, _ endLine: Int?) -> Void)? = nil

    var workerReadingPosition: PCodeActiveAgentsUIState.ReadingPosition? = nil

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> PCodeEventTranscriptHostView {
        let view = PCodeEventTranscriptHostView(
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
        }
        return view
    }

    func updateNSView(_ view: PCodeEventTranscriptHostView, context: Context) {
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

    static func dismantleNSView(_ view: PCodeEventTranscriptHostView, coordinator: Coordinator) {
        let scroll = view.scrollView
        coordinator.position?.offset = scroll.transcriptDocumentView.stickyBottom.shouldProgrammaticallyPin
            ? nil : scroll.contentView.bounds.minY
        view.driver.detach()
    }

    private func wire(_ view: PCodeEventTranscriptHostView) {
        let doc = view.scrollView.transcriptDocumentView
        doc.webLinks = webLinks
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

    static func themeKey(_ theme: PCodeTranscriptTheme) -> [CGFloat] {
        [theme.background, theme.foreground].flatMap { color -> [CGFloat] in
            guard let rgb = color.usingColorSpace(.sRGB) else { return [-1] }
            return [rgb.redComponent, rgb.greenComponent, rgb.blueComponent, rgb.alphaComponent]
        } + [theme.isDark ? 1 : 0]
    }

    final class Coordinator {
        var lastThemeKey: [CGFloat] = []
        var position: PCodeActiveAgentsUIState.ReadingPosition?
    }
}

/// `PCodeEventTranscriptView` that grows with its content between `minHeight` and
/// `maxHeight`, then scrolls (pinned to its newest row while that is in view).
struct PCodeFittedEventTranscript: View {
    let feed: PCodeTranscriptEventFeed
    let theme: PCodeTranscriptTheme
    var typographyTransform: ((PCodeTypographySnapshot) -> PCodeTypographySnapshot)? = nil
    var minHeight: CGFloat = 28
    var maxHeight: CGFloat = 320
    var onInspectFile: ((_ path: String, _ startLine: Int?, _ endLine: Int?) -> Void)? = nil

    @State private var contentHeight: CGFloat = 0

    var body: some View {
        PCodeEventTranscriptView(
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
