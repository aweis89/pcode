import AppKit
import Foundation
import Testing

@testable import Pcode

@MainActor
@Suite struct ReferenceLinkTests {
    private let typography = TypographySnapshot(
        style: .sansAndMono, size: 14, weight: .medium, codeFamilyAvailable: false)
    private let theme = TranscriptTheme.make(background: .black, foreground: .white)

    // MARK: Commit hashes

    @Test func hashShapedWordsAreMarked() throws {
        let text = "Fixed in 4a47e98 and a280dc75b, not 20261224, defaced, src/4a47e98/x or v4a47e98."
        let ns = text as NSString
        #expect(CommitLink.hashRanges(in: text).map { ns.substring(with: $0.range) } == ["4a47e98", "a280dc75b"])
        let marker = try #require(CommitLink.markerURL(forText: "4a47e98"))
        #expect(CommitLink.hash(from: marker) == "4a47e98")
        #expect(CommitLink.markerURL(forText: "4A47E98") == nil)
        #expect(CommitLink.markerURL(forText: "4a47e9") == nil)
    }

    @Test func taskWinsOverCommitAndEitherNeedsToExist() throws {
        final class Resolver: NSView, TaskLinkResolving, CommitLinkResolving {
            func hasTaskLink(id: String) -> Bool { id == "3552b884" }
            func hasCommitLink(hash: String) -> Bool { ["3552b884", "4a47e980", "4a47e98"].contains(hash) }
        }
        let resolver = Resolver()
        let child = NSView()
        resolver.addSubview(child)
        func resolved(_ hash: String) throws -> URL? {
            let marker = try #require(TaskLink.markerURL(forText: hash) ?? CommitLink.markerURL(forText: hash))
            return ReferenceLink.resolvedLinkURL(marker, in: child)
        }
        #expect(try resolved("3552b884")?.scheme == TaskLink.scheme)
        #expect(try resolved("4a47e980") == CommitLink.markerURL(forText: "4a47e980"))
        #expect(try resolved("4a47e98") == CommitLink.markerURL(forText: "4a47e98"))
        #expect(try resolved("abcdef12") == nil)
    }

    @Test func lookupAsksOncePerHashAndRetriesMisses() async {
        actor Git {
            var asked: [[String]] = []
            func find(_ hashes: [String]) -> Set<String> {
                asked.append(hashes)
                return Set(hashes).intersection(["4a47e98"])
            }
        }
        let git = Git()
        let lookup = CommitLookup { hashes, _ in await git.find(hashes) }
        let now = Date()
        #expect(await lookup.check(["4a47e98", "b0b0b0b"], in: "/repo", now: now) == ["4a47e98"])
        #expect(await lookup.check(["4a47e98", "b0b0b0b"], in: "/repo", now: now) == ["4a47e98"])
        #expect(await git.asked == [["4a47e98", "b0b0b0b"]])
        _ = await lookup.check(["4a47e98", "b0b0b0b"], in: "/repo", now: now + CommitLookup.missLifetime)
        #expect(await git.asked.last == ["b0b0b0b"])
        #expect(!lookup.isKnown("4a47e98", in: "/other"))
    }

    /// Holds its answers back until told to give them.
    private actor Gate {
        private(set) var calls = 0
        private var waiting: [CheckedContinuation<Void, Never>] = []
        private var isOpen = false
        func pass() async {
            calls += 1
            if !isOpen { await withCheckedContinuation { waiting.append($0) } }
        }
        func open() {
            isOpen = true
            waiting.forEach { $0.resume() }
            waiting = []
        }
    }

    @Test func aSecondAskerWaitsForTheLookupUnderWay() async {
        let gate = Gate()
        let lookup = CommitLookup { hashes, _ in
            await gate.pass()
            return Set(hashes)
        }
        async let first = lookup.check(["4a47e98"], in: "/repo")
        async let second = lookup.check(["4a47e98"], in: "/repo")
        while await gate.calls == 0 { await Task.yield() }
        await gate.open()
        #expect(await first == ["4a47e98"])
        #expect(await second == ["4a47e98"])
        #expect(await gate.calls == 1)
    }

    @Test func comingBackToAPullRequestWaitsForTheFirstAnswer() async throws {
        let release = DispatchSemaphore(value: 0)
        let store = CreatedPRStore(run: { _, _ in
            release.wait()
            return (0, #"{"repo":"org/repo","number":12,"title":"Fix","state":"OPEN","isDraft":false,"createdAt":"","checks":"NONE","reviews":"NONE"}"#)
        }, trusted: { _ in true })
        let asked = CreatedPullRequest(
            repo: "org/repo", number: 12, url: try #require(URL(string: "https://github.com/org/repo/pull/12")),
            isConfirmed: true, startedAt: .distantPast)
        let left = Task { await store.refreshIfDue([asked], project: "/repo") }
        await Task.yield()
        left.cancel()
        let back = Task { await store.refreshIfDue([asked], project: "/repo") }
        await Task.yield()
        // One answer is enough for both, or this never ends.
        release.signal()
        await back.value
        #expect(store.shown([asked], project: "/repo").first?.title == "Fix")
    }

    @Test func gitReadsCommitsAndMerges() async throws {
        let repo = FileManager.default.temporaryDirectory.appendingPathComponent("commit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: repo) }
        @discardableResult func git(_ arguments: String...) throws -> String {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = ["-c", "user.name=Ada", "-c", "user.email=ada@example.com", "-c", "commit.gpgsign=false"] + arguments
            process.currentDirectoryURL = repo
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            try process.run()
            let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            return output.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func commit(_ file: String, _ text: String, _ subject: String) throws -> String {
            try text.write(to: repo.appendingPathComponent(file), atomically: true, encoding: .utf8)
            try git("add", ".")
            try git("commit", "-m", subject)
            return try git("rev-parse", "HEAD")
        }
        try git("init", "-b", "main")
        let first = try commit("a.txt", "one\n", "first")
        try git("checkout", "-b", "side")
        _ = try commit("b.txt", "two\nthree\n", "side work")
        try git("checkout", "main")
        try git("merge", "--no-ff", "-m", "merge side", "side")
        let merge = try git("rev-parse", "HEAD")

        let provider = GitDiffProvider()
        let short = String(first.prefix(12))
        if CommitLink.isHash(short) {
            #expect(await provider.existingCommits([short, "deadbeef0"], in: repo.path) == [short])
        }
        let summary = try #require(await provider.commitSummary(merge, in: repo.path))
        #expect(summary.subject == "merge side")
        #expect(summary.author == "Ada")
        #expect(summary.files == [.init(path: "b.txt", added: 2, removed: 0)])
        #expect(await provider.fetchCommit(merge, in: repo.path).files.map(\.path) == ["b.txt"])
        // In path order wherever the inspector lists them, whichever was written last.
        #expect(await provider.fetchCommit(first, in: repo.path).files.allSatisfy { $0.lastModifiedAt == .distantPast })
        #expect(await provider.fetchCommit(first, in: repo.path).files.map(\.added) == [1])
        #expect(await provider.commitSummary("deadbeef0", in: repo.path) == nil)
    }

    // MARK: Which references are real

    @Test func referencesAreAskedAboutOnceUntilTheirDirectoryChanges() throws {
        let references = TranscriptReferences()
        let marker = try #require(PathLink.markerURL(forPathText: "src/a.py"))
        let now = Date()
        #expect(references.due([marker], directories: ["/one"], now: now) == [marker])
        #expect(references.due([marker], directories: ["/one"], now: now).isEmpty)
        #expect(references.confirm([marker], directories: ["/one"]))
        #expect(!references.confirm([marker], directories: ["/one"]))
        #expect(references.due([marker], directories: ["/two"], now: now) == [marker])
        #expect(references.confirmed.isEmpty)
        // An answer about the directory it has since left.
        #expect(!references.confirm([marker], directories: ["/one"]))
    }

    @Test func confirmingAReferenceDoesNotMoveText() throws {
        let marker = try #require(PathLink.markerURL(forPathText: "src/a.py"))
        let text = TranscriptMarkdown.attributedString(
            forProse: "See `src/a.py` and src/b.py for the rest of it.", typography: typography, theme: theme)
        #expect(ReferenceLink.markers(in: text).contains(marker))
        let view = TextKit2BlockView()
        let height = view.configure(attributedText: text, width: 160)
        view.confirmedReferences = [marker]
        #expect(view.configure(attributedText: text, width: 160) == height)
    }

    // MARK: Tables

    private func table(_ markdown: String) throws -> MarkdownTable {
        for case .table(let table) in TranscriptMarkdown.parseBlocks(markdown) { return table }
        throw CocoaError(.coderValueNotFound)
    }

    @Test func tableCopiesAsMarkdownAndCSV() throws {
        let source = """
        | Name | `a \\| b` | Note |
        | --- | ---: | :---: |
        | **One** | 1 | x, y |
        | Two | 2 | [site](https://example.com) |
        """
        let parsed = try table(source)
        #expect(parsed.csv == "Name,a | b,Note\nOne,1,\"x, y\"\nTwo,2,site")
        let quoted = MarkdownTable(
            headers: [], alignments: [.left], rows: [[MarkdownTableCell(markdown: "", plainText: "5\" disk")]])
        #expect(quoted.csv == "\"5\"\" disk\"")
        // Read back, it is the same table.
        #expect(try table(parsed.markdown) == parsed)
    }

    @Test func tableHeaderStaysInSightUntilTheLastRow() throws {
        let rows = (1...20).map { "| row \($0) | \($0) |" }.joined(separator: "\n")
        let parsed = try table("| [Head](https://example.com) | N |\n| --- | --- |\n\(rows)")
        let view = TableBlockView(frame: .zero)
        let height = view.configure(
            table: parsed, width: 400, metrics: nil, typography: typography, theme: theme,
            documentView: nil, selectedRange: nil)
        view.frame = CGRect(x: 0, y: 0, width: 400, height: height)
        let header = try #require(view.subviews.last)
        let inHeader = CGPoint(x: 10, y: 6)
        let headerLink = view.linkURL(at: inHeader)
        let rowOffset = view.selectionOffset(at: CGPoint(x: 10, y: 106))
        #expect(headerLink != nil)

        view.pinHeader(toVisibleTop: -5)
        #expect(header.isHidden)
        view.pinHeader(toVisibleTop: 100)
        #expect(!header.isHidden)
        #expect(header.frame.minY == 100)
        // Its links are the header's, but a drag across it selects the row behind it.
        #expect(view.linkURL(at: CGPoint(x: 10, y: 106)) == headerLink)
        #expect(view.selectionOffset(at: CGPoint(x: 10, y: 106)) == rowOffset)
        #expect(header.hitTest(CGPoint(x: 10, y: 106)) == nil)
        view.pinHeader(toVisibleTop: height - 10)
        #expect(header.frame.maxY < height)
        view.pinHeader(toVisibleTop: height + 10)
        #expect(header.isHidden)
    }

    // MARK: Hover cards

    @Test func linksWithSomethingToShow() throws {
        func content(_ string: String) throws -> LinkPeekTarget.Content? {
            LinkPeekTarget.Content(try #require(URL(string: string)))
        }
        let pr = try #require(URL(string: "https://github.com/org/repo.js/pull/12"))
        #expect(try content("https://github.com/org/repo.js/pull/12") == .pullRequest(repo: "org/repo.js", number: 12, url: pr))
        #expect(try content("https://github.com/org/repo.js/pull/12/files#diff") == .pullRequest(repo: "org/repo.js", number: 12, url: pr))
        #expect(try content("https://github.com/org/repo/issues/12") == nil)
        #expect(try content("https://github.com.evil.test/org/repo/pull/12") == nil)
        #expect(try content("file:///tmp/a.py#L4-L9") == .file(path: "/tmp/a.py", startLine: 4, endLine: 9))
        #expect(try content("file:///tmp/a.py") == .file(path: "/tmp/a.py", startLine: nil, endLine: nil))
        #expect(try content("pcode-commit:4a47e98") == .commit(hash: "4a47e98"))
        #expect(try content("https://example.com") == nil)
        // A task's own ID, though it is shaped like a hash.
        #expect(try content("pcode-task:3552b884") == nil)
    }

    @Test func excerptKeepsTheNamedLinesInView() {
        let text = (1...40).map { "line \($0)" }.joined(separator: "\n") + "\n"
        let middle = LinkPeekContent.Excerpt(text: text, startLine: 20, endLine: 22)
        #expect(middle.firstLine == 18)
        #expect(middle.lines.count == LinkPeekContent.Excerpt.lineCount)
        #expect(middle.named == 20...22)
        let end = LinkPeekContent.Excerpt(text: text, startLine: 40, endLine: nil)
        #expect(end.lines.last == "line 40")
        #expect(end.lines.count == LinkPeekContent.Excerpt.lineCount)
        let past = LinkPeekContent.Excerpt(text: text, startLine: 99, endLine: nil)
        #expect(past.firstLine == 1 && past.named == nil)
        let windows = LinkPeekContent.Excerpt(text: "a\r\nb\r\nc\r\n", startLine: 2, endLine: nil)
        #expect(windows.lines == ["a", "b", "c"] && windows.named == 2...2)
        #expect(LinkPeekContent.Excerpt(text: "", startLine: 1, endLine: nil).lines.isEmpty)
    }

    @Test func pullRequestCardSaysWhatGitHubSaid() throws {
        let asked = CreatedPullRequest(
            repo: "org/repo", number: 12, url: try #require(URL(string: "https://github.com/org/repo/pull/12")),
            isConfirmed: true, startedAt: .distantPast)
        func card(_ status: CreatedPRStore.Status?, isAsking: Bool = false) -> String {
            LinkPeekContent.pullRequest(
                .init(asked, status: status), isAsking: isAsking, typography: typography, theme: theme).string
        }
        func status(_ state: BranchPR.State, isDraft: Bool) -> CreatedPRStore.Status {
            .init(
                repo: "org/repo", number: 12, title: "Fix totals", state: state, isDraft: isDraft,
                createdAt: "", checks: "NONE", reviews: "NONE")
        }
        #expect(card(nil, isAsking: true) == "org/repo #12\nAsking GitHub…")
        #expect(card(nil) == "org/repo #12\nCouldn't get its status from GitHub")
        #expect(card(status(.open, isDraft: true)) == "Fix totals\norg/repo #12 · Draft")
        #expect(card(status(.merged, isDraft: true)) == "Fix totals\norg/repo #12 · Merged")
    }

    @Test func aLineInAnAnswerIsTheOneItsCardShows() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("card-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try (1...40).map { "line \($0)" }.joined(separator: "\n")
            .write(to: directory.appendingPathComponent("a.py"), atomically: true, encoding: .utf8)
        let marker = try #require(PathLink.markerURL(forPathText: "a.py:12"))
        let url = try #require(PathLink.resolve(marker, baseDirectories: [directory.path]))
        guard case let .file(path, start, end) = LinkPeekTarget.Content(url) else {
            Issue.record("not a file: \(url)")
            return
        }
        #expect(start == 12)
        #expect(LinkPeekContent.Excerpt(path: path, startLine: start, endLine: end)?.named == 12...12)
    }

    @Test func tableLinksAreMarkedByTheAppNotByTextKit() throws {
        let marker = try #require(PathLink.markerURL(forPathText: "src/a.py"))
        let text = TranscriptMarkdown.attributedString(forInlineCell: "`src/a.py`", typography: typography, theme: theme)
        let cell = TableGridView.CellText(text, width: 200, plainStart: 0, plainLength: text.length)
        // TextKit 1 would paint `.link` blue and underlined, file or no file.
        #expect(cell.storage.attribute(.link, at: 0, effectiveRange: nil) == nil)
        #expect(cell.markers == [marker])
        #expect(cell.underlines(of: []).isEmpty)
        #expect(cell.underlines(of: [marker]).count == 1)
        #expect(cell.linkURL(at: CGPoint(x: 5, y: 8)) == marker)
    }

    @Test func fileCardPrefersTheSessionsChange() {
        let excerpt = LinkPeekContent.Excerpt(text: "source\n", startLine: nil, endLine: nil)
        let diff = FileDiff(
            path: "a.py", added: 1, removed: 0,
            rawPatch: "diff --git a/a.py b/a.py\n--- a/a.py\n+++ b/a.py\n@@ -0,0 +1 @@\n+source")
        func card(_ diff: FileDiff?) -> String {
            LinkPeekContent.file(excerpt, name: "a.py", diff: diff, typography: typography, theme: theme).string
        }
        #expect(card(nil) == "a.py\n1  source")
        #expect(card(diff) == "a.py  +1 −0 in this session\n@@ -0,0 +1 @@\n+source")
    }
}
