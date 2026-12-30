import AppKit
import SwiftUI

/// One media asset or attachment that appeared in a session's transcript: a prompt image,
/// an inline picture/video/PDF/audio, a comparison side, or an inline SVG/Mermaid drawing.
struct SessionAsset: Equatable, Identifiable {
    let file: URL
    let title: String
    let rowID: String
    let kind: MarkdownImage.Kind
    /// Present for inline `svg`/`mermaid` drawings, materialized to a cached file when opened.
    let drawing: Drawing?

    var id: String { "\(rowID)|\(file.path)" }

    init(file: URL, title: String? = nil, rowID: String, drawing: Drawing? = nil) {
        self.file = file
        let cleanTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.title = (cleanTitle?.isEmpty == false) ? cleanTitle! : file.lastPathComponent
        self.rowID = rowID
        self.kind = drawing.map { $0.format == "SVG" ? .vector : .image } ?? MarkdownImage.Kind(file)
        self.drawing = drawing
    }

    /// Resolve inline drawings to temporary files before handing off to `MediaViewer`.
    func resolved(colors: [String: String]) async -> SessionAsset? {
        guard let drawing else { return self }
        guard let exported = await DrawingView.exportFile(for: drawing, colors: colors) else { return nil }
        return SessionAsset(file: exported, title: title, rowID: rowID, drawing: drawing)
    }
}

enum SessionAssets {
    static let checkQueue = DispatchQueue(label: "pcode.session-assets", qos: .utility)

    /// Collect candidate assets from `items` in chronological order, deduplicating repeated
    /// file paths while keeping richer labels (such as `compare` side titles).
    @MainActor
    static func candidates(
        in items: [TranscriptItem],
        baseDirectory: String?,
        proseAttributedString: (TranscriptItem) -> NSAttributedString?
    ) -> [SessionAsset] {
        var result: [SessionAsset] = []
        var indexByPath: [String: Int] = [:]

        func append(_ asset: SessionAsset, hasCustomLabel: Bool) {
            let key = asset.drawing != nil ? asset.id : asset.file.standardizedFileURL.path
            if let existingIndex = indexByPath[key] {
                if hasCustomLabel, result[existingIndex].title == result[existingIndex].file.lastPathComponent {
                    result[existingIndex] = SessionAsset(
                        file: result[existingIndex].file,
                        title: asset.title,
                        rowID: result[existingIndex].rowID,
                        drawing: result[existingIndex].drawing)
                }
                return
            }
            indexByPath[key] = result.count
            result.append(asset)
        }

        for item in items {
            switch item.payload {
            case .prompt(_, let text, _) where item.promptSource.isEmpty:
                for file in PromptImages.files(in: text) {
                    append(SessionAsset(file: file, title: nil, rowID: item.id), hasCustomLabel: false)
                }
            case .prose(let markdown, _, _, _, _, _) where markdown.contains("!["):
                guard let attr = proseAttributedString(item) else { continue }
                for file in MarkdownImage.files(in: attr, directory: baseDirectory) {
                    append(SessionAsset(file: file, title: nil, rowID: item.id), hasCustomLabel: false)
                }
            case .codeBlock:
                switch item.figure {
                case .comparison(let spec):
                    for side in spec.sides {
                        append(SessionAsset(file: side.file, title: side.label, rowID: item.id), hasCustomLabel: true)
                    }
                case .drawing(let drawing):
                    let placeholder = URL(fileURLWithPath: "/drawing-\(item.id).svg")
                    let title = drawing.title?.trimmingCharacters(in: .whitespacesAndNewlines)
                    append(
                        SessionAsset(
                            file: placeholder,
                            title: (title?.isEmpty == false) ? title! : "Drawing",
                            rowID: item.id,
                            drawing: drawing),
                        hasCustomLabel: true)
                default:
                    break
                }
            default:
                break
            }
        }
        return result
    }

    /// Filter candidates to readable local files on disk (inline drawings are always available).
    static func filterReadable(_ candidates: [SessionAsset]) -> [SessionAsset] {
        candidates.filter { asset in
            if asset.drawing != nil { return true }
            return MarkdownImage.isLocalFile(asset.file)
        }
    }
}

/// The pill after the session's changes, with how many attachments/assets live in the session.
/// Clicking opens them in the full-window slideshow viewer with a filmstrip and reveal-in-chat.
struct SessionAssetsButton: View {
    @ObservedObject var workspace: Workspace
    @ObservedObject var pane: SessionPane
    /// Off where the word would take its room from the session's name.
    var showsWords = true
    @State private var hovered = false
    @State private var isLit = false

    var body: some View {
        let count = pane.sessionAssets.count
        ZStack {
            if count > 0 { button(count) }
        }
        .background { OutputRiseWatcher(pane: pane, total: count, isLit: $isLit) }
    }

    private func button(_ count: Int) -> some View {
        Button {
            if pane.id != workspace.selected { workspace.focusSessionColumn(pane) }
            pane.openSessionAssets()
        } label: {
            SessionAssetsLabel(count: count, showsWords: showsWords, isLit: isLit, isActive: hovered)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hovered = $0 }
        .help("Open \(count) image\(count == 1 ? "" : "s") or attachment\(count == 1 ? "" : "s") from this session")
        .accessibilityLabel("Session attachments")
        .accessibilityValue(count == 1 ? "1 item" : "\(count) items")
    }
}

/// The total, with its word where that fits.
struct SessionAssetsLabel: View {
    let count: Int
    var showsWords = true
    var isLit = false
    var isActive = false

    var body: some View {
        ViewThatFits(in: .horizontal) {
            if showsWords { counter(noun: "attachment") }
            counter(noun: nil)
        }
    }

    private func counter(noun: String?) -> some View {
        // Mostly pictures the agent made, which a paperclip doesn't say.
        OutputCounter(symbol: "photo.on.rectangle", total: count, noun: noun, isLit: isLit)
            .modifier(SessionOutputPill(isActive: isActive, padding: .init()))
    }
}

/// Holds per-transcript asset tracking state so `TranscriptDocumentView` stays lean.
final class SessionAssetsState {
    var onChange: (([SessionAsset]) -> Void)?
    var assets: [SessionAsset] = []
    var lastCandidates: [SessionAsset] = []
    var hasChecked = false
    var refreshWork: DispatchWorkItem?
    var generation = 0

    deinit {
        refreshWork?.cancel()
    }
}

extension TranscriptDocumentView {
    var onSessionAssetsChange: (([SessionAsset]) -> Void)? {
        get { sessionAssetsState.onChange }
        set {
            sessionAssetsState.onChange = newValue
            if newValue != nil {
                scheduleSessionAssetsRefresh(immediate: false)
            } else {
                sessionAssetsState.refreshWork?.cancel()
                sessionAssetsState.refreshWork = nil
            }
        }
    }

    var sessionAssets: [SessionAsset] { sessionAssetsState.assets }

    func refreshSessionAssets() {
        scheduleSessionAssetsRefresh(immediate: true)
    }

    func scheduleSessionAssetsRefresh(immediate: Bool = false) {
        sessionAssetsState.refreshWork?.cancel()
        if immediate {
            performSessionAssetsRefresh()
            return
        }
        let work = DispatchWorkItem { [weak self] in
            self?.performSessionAssetsRefresh()
        }
        sessionAssetsState.refreshWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    private func performSessionAssetsRefresh() {
        let state = sessionAssetsState
        state.refreshWork = nil
        // They are still the session's while an edit folds them away; showing them again refreshes.
        guard !hidesRowsBelowEdit else { return }
        let candidates = SessionAssets.candidates(
            in: items,
            baseDirectory: pathLinkBaseDirectories.first
        ) { [weak self] item in
            guard let self,
                  case .prose(let markdown, let definitions, _, _, let indent, _) = item.payload else { return nil }
            return self.cachedProseAttributedString(
                for: item.id, markdown: markdown, referenceDefinitions: definitions, indent: indent)
        }
        if state.hasChecked, candidates == state.lastCandidates {
            return
        }
        state.hasChecked = true
        state.lastCandidates = candidates
        state.generation += 1
        let gen = state.generation
        if candidates.isEmpty {
            state.assets = []
            state.onChange?([])
            return
        }
        SessionAssets.checkQueue.async { [weak self] in
            let readable = SessionAssets.filterReadable(candidates)
            DispatchQueue.main.async {
                guard let self, self.sessionAssetsState.generation == gen else { return }
                guard self.sessionAssetsState.assets != readable else { return }
                self.sessionAssetsState.assets = readable
                self.sessionAssetsState.onChange?(readable)
            }
        }
    }

    /// Scroll the transcript to bring a specific row (e.g. from the Session Assets viewer) into view.
    func revealRow(id: String) {
        showRowsBelowEdit { $0.id == id }
        guard let index = indexOfItem(id: id) else { return }
        onWillJump?()
        places.dropNewLanding()
        scrollItemToVisible(at: index)
        refreshJumpToBottomVisibility()
    }
}
