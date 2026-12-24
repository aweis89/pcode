import AppKit

/// What hovering a link in an answer shows, in the card collapsed rows peek with
/// (`RowPeek.swift`): a file's source or what the session changed in it, a commit's subject and
/// files, a pull request's state and checks.
///
/// Nothing is read or asked until the pointer has rested on the link, and GitHub only from a
/// trusted project.
struct LinkPeekSources {
    /// The session's change to the file at an absolute path.
    var sessionDiff: @MainActor (String) -> FileDiff? = { _ in nil }
    /// The project whose account GitHub is asked with.
    var project: @MainActor () -> String? = { nil }
}

/// A link under the pointer that has something to show.
struct LinkPeekTarget: Equatable {
    enum Content: Equatable {
        case file(path: String, startLine: Int?, endLine: Int?)
        case commit(hash: String)
        case pullRequest(repo: String, number: Int, url: URL)

        init?(_ url: URL) {
            // A resolved link: a task's marker here is a task, whatever else it could be.
            if CommitLink.isMarker(url), let hash = CommitLink.hash(from: url) {
                self = .commit(hash: hash)
            } else if url.isFileURL {
                let lines = (url.fragment ?? "").split(separator: "-").compactMap { Int($0.drop { $0 == "L" }) }
                self = .file(path: url.path, startLine: lines.first, endLine: lines.dropFirst().first)
            } else if let match = url.absoluteString.wholeMatch(
                of: /https:\/\/github\.com\/([A-Za-z0-9-]+\/[A-Za-z0-9_.-]+)\/pull\/([1-9][0-9]{0,8})(?:[\/?#].*)?/),
                let number = Int(match.2),
                let canonical = URL(string: "https://github.com/\(match.1)/pull/\(match.2)")
            {
                self = .pullRequest(repo: String(match.1), number: number, url: canonical)
            } else {
                return nil
            }
        }
    }

    let itemID: String
    let content: Content
    let url: URL
    /// Where the pointer first met it, in its row's coordinates.
    let point: CGPoint

    /// Told apart from a row's own peek, and the same wherever on the link the pointer is.
    var id: String { "link\u{0}\(itemID)\u{0}\(url.absoluteString)" }
}

extension TranscriptDocumentView {
    func linkPeekTarget(at point: CGPoint) -> LinkPeekTarget? {
        guard let url = linkURL(at: point), let content = LinkPeekTarget.Content(url),
              let (id, row) = mountedAnswerRow(at: point)
        else { return nil }
        if case .pullRequest = content {
            guard let project = linkPeekSources.project(), CreatedPRStore.shared.canAsk(from: project) else { return nil }
        }
        return LinkPeekTarget(itemID: id, content: content, url: url, point: row.convert(point, from: self))
    }

    func showLinkPeek(_ target: LinkPeekTarget) {
        linkPeekTask?.cancel()
        linkPeekTask = Task { [weak self] in await self?.loadLinkPeek(target) }
    }

    private func loadLinkPeek(_ target: LinkPeekTarget) async {
        switch target.content {
        case let .file(path, startLine, endLine):
            let diff = startLine == nil ? linkPeekSources.sessionDiff(path) : nil
            let excerpt = await Task.detached(priority: .userInitiated) {
                LinkPeekContent.Excerpt(path: path, startLine: startLine, endLine: endLine)
            }.value
            let base = pathLinkBaseDirectories.first
            show(excerpt.map {
                LinkPeekContent.file(
                    $0, name: PathNormalizer.normalize(rawPath: path, sessionDirectory: base).displayPath,
                    diff: diff, typography: typography, theme: theme)
            }, for: target)
        case let .commit(hash):
            guard let directory = pathLinkBaseDirectories.first else { return rowPeek.showFailed() }
            let summary = await GitDiffProvider().commitSummary(hash, in: directory)
            show(summary.map { LinkPeekContent.commit($0, typography: typography, theme: theme) }, for: target)
        case let .pullRequest(repo, number, url):
            guard let project = linkPeekSources.project() else { return rowPeek.showFailed() }
            let asked = CreatedPullRequest(
                repo: repo, number: number, url: url, isConfirmed: true, startedAt: .distantPast)
            func card(isAsking: Bool) -> NSAttributedString? {
                CreatedPRStore.shared.shown([asked], project: project).first.map {
                    LinkPeekContent.pullRequest($0, isAsking: isAsking, typography: typography, theme: theme)
                }
            }
            // GitHub takes a second or more: what is known first, then its answer in place.
            show(card(isAsking: true), for: target)
            await CreatedPRStore.shared.refreshIfDue([asked], project: project)
            show(card(isAsking: false), for: target, isUpdate: true)
        }
    }

    /// Put `text` in the card, unless the pointer has moved on meanwhile.
    private func show(_ text: NSAttributedString?, for target: LinkPeekTarget, isUpdate: Bool = false) {
        guard !Task.isCancelled, rowPeek.shownItemID == target.id else { return }
        guard let text, let item = item(withID: target.itemID), let row = mountedRow(forItemID: target.itemID) else {
            rowPeek.showFailed()
            return
        }
        // A table can't say where a link is, only that the pointer is on it.
        let link = row.linkRect(at: target.point)
            ?? CGRect(x: target.point.x, y: target.point.y - 10, width: 1, height: 20)
        let anchor = convert(link, from: row)
        presentPeek(text, on: item, row: row, anchorRect: anchor, textX: anchor.minX, isUpdate: isUpdate)
    }
}

/// The card's text. Pure, so it is shared by the view and tests.
enum LinkPeekContent {
    static let maxPatchLines = 14
    static let maxFiles = 8

    /// A few lines of a file, around the ones a link names or from its start.
    struct Excerpt: Equatable, Sendable {
        static let lineCount = 12
        static let maxBytes = 2 * 1024 * 1024

        let lines: [String]
        /// 1-based number of the first of `lines`.
        let firstLine: Int
        /// The lines the link names, if any of them exist.
        let named: ClosedRange<Int>?

        init?(path: String, startLine: Int?, endLine: Int?) {
            guard ExternalEditor.canOpenInInspectorFiles(atPath: path),
                  let size = try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int,
                  size <= Self.maxBytes, let data = FileManager.default.contents(atPath: path)
            else { return nil }
            self.init(text: String(decoding: data, as: UTF8.self), startLine: startLine, endLine: endLine)
        }

        init(text: String, startLine: Int?, endLine: Int?) {
            var all = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            if all.last == "" { all.removeLast() }
            let start = startLine.flatMap { $0 <= all.count ? $0 : nil }
            named = start.map { $0...max($0, min(endLine ?? $0, all.count)) }
            // Two lines of context above a named line, and the window kept full near the end.
            let latest = max(1, all.count - Self.lineCount + 1)
            firstLine = min(max(1, (start ?? 1) - 2), latest)
            lines = all.dropFirst(firstLine - 1).prefix(Self.lineCount)
                .map { String($0.prefix(200)).replacingOccurrences(of: "\t", with: "    ") }
        }
    }

    /// What the session changed in the file, else its source.
    static func file(
        _ excerpt: Excerpt, name: String, diff: FileDiff?, typography: TypographySnapshot, theme: TranscriptTheme
    ) -> NSAttributedString {
        let s = RowPeekContent.Styles(typography: typography, theme: theme)
        let out = NSMutableAttributedString()
        out.append(s.run(name, s.primary))
        if let diff, !diff.rawPatch.isEmpty {
            out.append(s.run("  +\(diff.added) −\(diff.removed) in this session\n", s.secondary, font: s.label))
            out.append(DiffCardView.attributedPatch(
                hunks(of: diff.rawPatch), maxLines: maxPatchLines, typography: typography, theme: theme))
            return out
        }
        let digits = "\(excerpt.firstLine + excerpt.lines.count)".count
        for (offset, line) in excerpt.lines.enumerated() {
            let number = excerpt.firstLine + offset
            let label = String(repeating: " ", count: digits - "\(number)".count) + "\(number)  "
            out.append(s.run("\n\(label)", s.dim, oneLine: true))
            let start = out.length
            out.append(s.run(line, s.primary, oneLine: true))
            if excerpt.named?.contains(number) == true {
                out.addAttribute(
                    .backgroundColor, value: theme.accent.withAlphaComponent(theme.isDark ? 0.30 : 0.18),
                    range: NSRange(location: start, length: out.length - start))
            }
        }
        return out
    }

    /// `patch` without Git's file header, which the card's first line already says.
    static func hunks(of patch: String) -> String {
        guard let start = patch.range(of: #"(?m)^@@"#, options: .regularExpression) else { return patch }
        return String(patch[start.lowerBound...])
    }

    static func commit(
        _ commit: CommitSummary, now: Date = Date(), typography: TypographySnapshot, theme: TranscriptTheme
    ) -> NSAttributedString {
        let s = RowPeekContent.Styles(typography: typography, theme: theme)
        let out = NSMutableAttributedString()
        out.append(s.run(commit.subject, s.primary, font: s.label))
        let age = TimeFormat.relative(commit.date, now: now).map { $0 == "now" ? "just now" : "\($0) ago" }
        let count = commit.files.count == 1 ? "1 file" : "\(commit.files.count) files"
        let facts = [commit.author, age, "\(count) +\(commit.added) −\(commit.removed)"].compactMap { $0 }
        out.append(s.run("\n\(facts.joined(separator: " · "))", s.secondary, font: s.label))
        for file in commit.files.prefix(maxFiles) {
            out.append(s.run("\n\(file.path)", s.secondary, oneLine: true))
            if let added = file.added, let removed = file.removed {
                out.append(s.run("  +\(added) −\(removed)", s.dim, oneLine: true, font: s.label))
            }
        }
        if commit.files.count > maxFiles {
            out.append(s.run("\n+\(commit.files.count - maxFiles) more", s.dim, oneLine: true, font: s.label))
        }
        return out
    }

    static func pullRequest(
        _ pr: SessionResults.CreatedPR, isAsking: Bool, typography: TypographySnapshot, theme: TranscriptTheme
    ) -> NSAttributedString {
        let s = RowPeekContent.Styles(typography: typography, theme: theme)
        let out = NSMutableAttributedString()
        let name = "\(pr.repo) #\(pr.number)"
        guard let state = pr.state else {
            out.append(s.run(name, s.primary, font: s.label))
            out.append(s.run(
                isAsking ? "\nAsking GitHub…" : "\nCouldn't get its status from GitHub", s.secondary, font: s.label))
            return out
        }
        out.append(s.run(pr.title, s.primary, font: s.label))
        let status = switch state {
        case .open: pr.isDraft ? "Draft" : "Open"
        case .merged: "Merged"
        case .closed: "Closed"
        }
        let facts = [name, status, pr.checksLabel, pr.reviewLabel].filter { !$0.isEmpty }
        out.append(s.run("\n\(facts.joined(separator: " · "))", s.secondary, font: s.label))
        return out
    }
}
