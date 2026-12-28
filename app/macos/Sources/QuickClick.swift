import AppKit
import SwiftUI

// Click by letter (`⌃ f`): each thing in the window a click would act on gets a letter, and
// pressing it does what the click would. `QuickKeys` feeds it keys. Transcript rows are plain
// AppKit views that come and go as it scrolls, so theirs are read from the document; the rest
// is `QuickControl`s.

/// Something a click acts on.
struct QuickClickTarget {
    /// The same thing after the transcript moved, for a letter to stay on.
    let key: String
    /// In the window.
    let frame: CGRect
    let title: String
    let open: () -> Void
}

/// One letter, drawn at `frame` (in the window, from the top left).
struct QuickClickTag: Equatable, Identifiable {
    let label: String
    let frame: CGRect
    var id: String { label }
}

@MainActor
struct QuickClick {
    private var targets: [(label: String, target: QuickClickTarget)] = []
    private(set) var tags: [QuickClickTag] = []
    /// The first letter of a two-letter label.
    private(set) var typed = ""
    private weak var content: NSView?
    /// Found once: walking the window's controls again for every step of a stream is too slow.
    private var controls: [String: QuickControl] = [:]

    init() {}

    init(in window: NSWindow?) {
        guard let content = window?.contentView else { return }
        self.content = content
        let foundControls = QuickControl.inSight(in: content)
        controls = Dictionary(foundControls.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        // The conversation's first, which gives them the shortest labels.
        let found = TranscriptDocumentView.reachable(in: content).flatMap { $0.clickTargets() }
            + foundControls.compactMap { $0.target(in: content) }
        targets = zip(QuickJump.labels(found.count), found).map { ($0, $1) }
        draw()
    }

    var isEmpty: Bool { targets.isEmpty }

    /// Keep each letter on its own thing as a streaming answer moves it, and drop those that
    /// left. New ones wait: a letter must not change hands while someone reaches for it.
    mutating func follow() {
        guard let content else { return }
        var now: [String: QuickClickTarget] = [:]
        var needsTranscript = false
        for entry in targets {
            if let control = controls[entry.target.key] {
                if let live = control.target(in: content) {
                    now[live.key] = live
                } else {
                    controls.removeValue(forKey: entry.target.key)
                }
            } else {
                needsTranscript = true
            }
        }
        if needsTranscript {
            for target in TranscriptDocumentView.reachable(in: content).flatMap({ $0.clickTargets() })
            where now[target.key] == nil {
                now[target.key] = target
            }
        }
        targets = targets.compactMap { entry in now[entry.target.key].map { (entry.label, $0) } }
        draw()
    }

    mutating func press(_ character: Character) -> QuickJump.Outcome {
        let keys = typed + character.lowercased()
        if let hit = targets.first(where: { $0.label == keys }) { return .open(hit.target.open) }
        guard targets.contains(where: { $0.label.hasPrefix(keys) }) else { return .miss }
        typed = keys
        draw()
        return .waiting
    }

    /// Take back the first letter of two. False if there is none.
    mutating func delete() -> Bool {
        guard !typed.isEmpty else { return false }
        typed = ""
        draw()
        return true
    }

    /// Focus never moves here, so VoiceOver has to be told the letters.
    func announce(in window: NSWindow?) {
        guard NSWorkspace.shared.isVoiceOverEnabled, let window else { return }
        NSAccessibility.post(element: window, notification: .announcementRequested, userInfo: [
            .announcement: targets.map { "\($0.label), \($0.target.title)" }.joined(separator: "; "),
            .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }

    private mutating func draw() {
        guard let content else { return }
        let next = targets.filter { $0.label.hasPrefix(typed) }.map { entry in
            var frame = entry.target.frame
            frame.origin.y = content.frame.maxY - frame.maxY
            return QuickClickTag(label: entry.label, frame: frame)
        }
        if next != tags { tags = next }
    }
}

/// The letters over the window, each at the start of its thing.
struct QuickClickTags: View {
    let tags: [QuickClickTag]
    let typed: String

    var body: some View {
        GeometryReader { proxy in
            let origin = proxy.frame(in: .global).origin
            ForEach(tags) { tag in
                let rest = String(tag.label.dropFirst(typed.count))
                // Two letters share a key: toolbar buttons are too close together for two.
                QuickKeycap(key: rest.count > 1 ? rest.uppercased() : rest, size: .small, highlighted: true)
                    .fixedSize()
                    // Mostly before the text, so what it says can still be read.
                    .alignmentGuide(.leading) { size in
                        -max(2, tag.frame.minX - origin.x + 3.5 - size.width)
                    }
                    .alignmentGuide(.top) { size in
                        -max(1, tag.frame.minY - origin.y + min(9, tag.frame.height / 2) - size.height / 2)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Over the whole window, title bar included, which `QuickKeysOverlay` lies under.
@MainActor
struct QuickClickOverlay: View {
    let workspace: Workspace
    @ObservedObject private var keys = QuickKeys.shared

    var body: some View {
        if keys.workspace === workspace, keys.state?.clicking == true {
            QuickClickTags(tags: keys.click.tags, typed: keys.click.typed)
        }
    }
}

// MARK: - The transcript's side

extension TranscriptDocumentView {
    /// The transcripts in `content` a click could reach, in reading order: not one under a
    /// worker's stream, a sheet or a preview.
    static func reachable(in content: NSView) -> [TranscriptDocumentView] {
        var found: [TranscriptDocumentView] = []
        func collect(_ view: NSView) {
            guard !view.isHidden, view.alphaValue > 0.05, (view.layer?.opacity ?? 1) > 0.05 else { return }
            guard let document = view as? TranscriptDocumentView else { return view.subviews.forEach(collect) }
            let shown = document.convert(document.unobstructedRect, to: nil)
            guard shown.width > 40, shown.height > 40 else { return }
            let middle = NSPoint(x: shown.midX, y: shown.midY)
            // From the window's frame view, which holds a `WorkspacePreview` over the content.
            guard let hit = content.superview?.hitTest(middle) ?? content.hitTest(middle),
                  let scroll = document.enclosingScrollView, hit.isDescendant(of: scroll) else { return }
            found.append(document)
        }
        collect(content)
        return found.sorted { $0.convert($0.bounds, to: nil).minX < $1.convert($1.bounds, to: nil).minX }
    }

    /// What the reader sees, without what the title bar and composer lie over.
    var unobstructedRect: CGRect {
        guard let insets = enclosingScrollView?.contentInsets else { return visibleRect }
        var rect = pcodeClipViewportRect
        rect.origin.y += insets.top
        rect.size.height = max(0, rect.height - insets.top - insets.bottom)
        return rect
    }

    /// Everything in view that a click acts on, top to bottom: rows that open and close, links,
    /// references and questions, pictures and other buttons.
    func clickTargets() -> [QuickClickTarget] {
        let view = unobstructedRect
        return layoutEngine.visibleRange(in: view).filter(items.indices.contains).flatMap { index -> [QuickClickTarget] in
            let item = items[index]
            let entry = layoutEngine.entries[index], span = rowSpan(at: index)
            let row = CGRect(x: span.x, y: entry.yOffset, width: span.width, height: entry.height).intersection(view)
            guard !row.isNull, row.height >= 8 else { return [] }
            let (_, _, label, opens) = accessibilityMetadata(for: item)
            if opens {
                return [QuickClickTarget(key: item.id, frame: convert(row, to: nil), title: label) { [weak self] in
                    self?.toggleExpansionForAccessibility(id: item.id)
                }]
            }
            return linkTargets(at: index, in: view) + questionTargets(at: index, in: view)
                + buttonTargets(in: item.id, view: view)
        }
    }

    private func linkTargets(at index: Int, in view: CGRect) -> [QuickClickTarget] {
        let id = items[index].id
        guard let text = mountedViews[id]?.primaryTextView?.textContentStorage.attributedString else { return [] }
        var found: [QuickClickTarget] = []
        text.enumerateAttribute(.link, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            guard value != nil, let line = characterRects(forItemAt: index, localRange: range).first,
                  view.contains(CGPoint(x: line.midX, y: line.midY)),
                  // As a click there would: a path that names nothing is not a link.
                  let url = linkURL(at: CGPoint(x: line.midX, y: line.midY)) else { return }
            found.append(QuickClickTarget(
                key: "\(id)#\(range.location)", frame: convert(line, to: nil),
                title: (text.string as NSString).substring(with: range)) { [weak self] in self?.openLink(url) })
        }
        return found
    }

    private func questionTargets(at index: Int, in view: CGRect) -> [QuickClickTarget] {
        answerQuestions(at: index).compactMap { question in
            guard let line = characterRects(forItemAt: index, localRange: question.range).first,
                  view.contains(CGPoint(x: line.midX, y: line.midY)),
                  let text = question.textView.textContentStorage.attributedString else { return nil }
            return QuickClickTarget(
                key: "\(question.itemID)?\(question.range.location)", frame: convert(line, to: nil),
                title: text.attributedSubstring(from: question.range).string) { [weak self] in self?.ask(about: question) }
        }
    }

    private func buttonTargets(in id: String, view: CGRect) -> [QuickClickTarget] {
        guard let row = mountedViews[id] else { return [] }
        var found: [QuickClickTarget] = []
        func collect(_ child: NSView) {
            // Copy buttons fade in under the pointer; until then there is nothing to put a letter on.
            guard !child.isHidden, child.alphaValue > 0.5, (child.layer?.opacity ?? 1) > 0.5 else { return }
            guard let button = child as? NSButton else { return child.subviews.forEach(collect) }
            let frame = convert(button.bounds, from: button).intersection(view)
            guard button.isEnabled, !frame.isNull, frame.width >= 8, frame.height >= 8 else { return }
            found.append(QuickClickTarget(
                key: "\(id)!\(ObjectIdentifier(button).hashValue)", frame: convert(frame, to: nil),
                title: button.accessibilityLabel() ?? button.title) { [weak button] in button?.performClick(nil) })
        }
        collect(row)
        return found
    }

    // MARK: Moving through it

    /// To the prompt before or after what is at the top of the view; past the last one, to the
    /// end. False when there is nowhere further to go.
    func stepPrompt(_ offset: Int) -> Bool {
        guard let scroll = enclosingScrollView else { return false }
        let viewport = TranscriptViewport(scroll)
        // Where `land(onPrompt:)` puts one.
        let top = viewport.originY + viewport.topInset + Self.promptMargin
        let prompts = TranscriptMark.marks(in: items).compactMap { mark -> (id: String, y: CGFloat)? in
            guard mark.kind == .prompt, let y = rowTop(mark.rowID) else { return nil }
            return (mark.rowID, y)
        }
        if offset < 0 {
            guard let previous = prompts.last(where: { $0.y < top - 4 }) else { return false }
            land(onPrompt: previous.id)
            return true
        }
        let end = endOriginY(viewport)
        guard viewport.originY < end - 1 || !following.followsBottom else { return false }
        // One too near the end to reach the top is shown by going there, and following it.
        if let next = prompts.first(where: { $0.y > top + 4 }), next.y - Self.promptMargin - viewport.topInset < end - 1 {
            land(onPrompt: next.id)
        } else {
            scrollToBottomAndPin(byReader: true)
        }
        return true
    }

    private func endOriginY(_ viewport: TranscriptViewport) -> CGFloat {
        viewport.bottomOriginY(documentHeight: max(frame.height, layoutEngine.totalHeight))
    }

    private static let promptMargin: CGFloat = 12

    private func rowTop(_ id: String) -> CGFloat? {
        indexOfItem(id: id).flatMap { layoutEngine.entries.indices.contains($0) ? layoutEngine.entries[$0].yOffset : nil }
    }

    private func land(onPrompt id: String) {
        unpinFromBottom()
        // An explicit jump outranks a scroll to unread rows still waiting on layout.
        places.dropNewLanding()
        // Twice: mounting the rows there replaces their estimated heights.
        for _ in 0..<2 {
            guard let scroll = enclosingScrollView, let y = rowTop(id) else { return }
            let viewport = TranscriptViewport(scroll)
            shiftScrollOrigin(by: y - Self.promptMargin - viewport.topInset - viewport.originY)
            reconcileVirtualizedViewport()
        }
        refreshJumpToBottomVisibility()
    }

    /// Scroll most of a page. False at either end.
    func page(down: Bool) -> Bool {
        guard let scroll = enclosingScrollView else { return false }
        let viewport = TranscriptViewport(scroll)
        let step = unobstructedRect.height * 0.8
        if down {
            let end = endOriginY(viewport)
            guard viewport.originY < end - 1 else { return false }
            // At the end is following it, as it is for the wheel.
            if viewport.originY + step >= end - 1 {
                scrollToBottomAndPin(byReader: true)
                return true
            }
        } else if viewport.originY <= 1 - viewport.topInset {
            return false
        }
        unpinFromBottom()
        shiftScrollOrigin(by: down ? step : -step)
        reconcileVirtualizedViewport()
        return true
    }

    /// Close the tool groups of the turn in the middle of the view if any is open, else open
    /// them. False when it has none.
    func toggleWorkInView() -> Bool {
        let view = unobstructedRect
        guard let middle = layoutEngine.itemIndex(atY: view.midY), items.indices.contains(middle) else { return false }
        func startsTurn(_ index: Int) -> Bool {
            if case .prompt = items[index].payload { return items[index].promptSource.isEmpty }
            return false
        }
        let start = items[...middle].indices.last(where: startsTurn) ?? 0
        let end = items[(middle + 1)...].indices.first(where: startsTurn) ?? items.count
        let groups = items[start..<end].compactMap { item -> (id: String, open: Bool)? in
            guard case .toolGroup(let group) = item.payload, !group.isLiveHeading else { return nil }
            return (item.id, group.isExpanded)
        }
        guard !groups.isEmpty else { return false }
        let closing = groups.contains(where: \.open)
        // From the bottom, so opening one doesn't move those still to do.
        for group in groups.reversed() where group.open == closing { toggleExpansionForAccessibility(id: group.id) }
        return true
    }
}
