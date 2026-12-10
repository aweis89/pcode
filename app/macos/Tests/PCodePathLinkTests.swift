import AppKit
import Foundation
import Testing
@testable import Ghostty

struct PCodePathLinkTests {
    private typealias Candidate = PCodePathLink.Candidate

    @Test func detectsPathsWithOptionalLineSuffixes() {
        #expect(PCodePathLink.candidate(in: "src/pcode/links.py") == Candidate(path: "src/pcode/links.py", startLine: nil, endLine: nil))
        #expect(PCodePathLink.candidate(in: "README.md") == Candidate(path: "README.md", startLine: nil, endLine: nil))
        #expect(PCodePathLink.candidate(in: "app.py:42") == Candidate(path: "app.py", startLine: 42, endLine: nil))
        #expect(PCodePathLink.candidate(in: "app.py:42:7") == Candidate(path: "app.py", startLine: 42, endLine: nil))
        #expect(PCodePathLink.candidate(in: "app.py:10-20") == Candidate(path: "app.py", startLine: 10, endLine: 20))
        #expect(PCodePathLink.candidate(in: "app.py#L10-L20") == Candidate(path: "app.py", startLine: 10, endLine: 20))
        #expect(PCodePathLink.candidate(in: "/Users/dev/a.swift:3") == Candidate(path: "/Users/dev/a.swift", startLine: 3, endLine: nil))
        #expect(PCodePathLink.candidate(in: "~/notes/todo.txt")?.path == "~/notes/todo.txt")
        #expect(PCodePathLink.candidate(in: "../lib/x.ts")?.path == "../lib/x.ts")
        #expect(PCodePathLink.candidate(in: ".gitignore")?.path == ".gitignore")
        #expect(PCodePathLink.candidate(in: "Makefile/") != nil) // a slash: left to the existence check
        #expect(PCodePathLink.candidate(in: "@src/a.py:7") == Candidate(path: "src/a.py", startLine: 7, endLine: nil))
        #expect(PCodePathLink.candidate(in: "app.py:0") == Candidate(path: "app.py", startLine: nil, endLine: nil))
        // A reversed range keeps only its start line.
        #expect(PCodePathLink.candidate(in: "app.py:20-10") == Candidate(path: "app.py", startLine: 20, endLine: nil))
    }

    @Test func rejectsTextThatIsNotAPath() {
        for text in [
            "", "make test", "foo()", "x = 1", "https://example.com/a.py", "1.2.3", "v1.2",
            "...", "--flag", "a//b.py", "@", "Makefile", "`", "a|b.py",
        ] {
            #expect(PCodePathLink.candidate(in: text) == nil, "\(text)")
        }
    }

    @Test func markerRoundTripsPathAndLinesThroughResolution() throws {
        let marker = try #require(PCodePathLink.markerURL(forPathText: "src/my file.py:10-12".replacingOccurrences(of: " ", with: "_")))
        #expect(PCodePathLink.isMarker(marker))
        let resolved = try #require(PCodePathLink.resolve(
            marker, baseDirectories: ["/nope", "/repo"],
            isViewableFile: { $0 == "/repo/src/my_file.py" }))
        #expect(resolved.absoluteString == "file:///repo/src/my_file.py#L10-L12")
        let target = PCodeExternalEditor.inspectorFileTarget(for: resolved, fileExists: { _ in true })
        #expect(target == PCodeExternalEditor.InspectorFileLinkTarget(path: "/repo/src/my_file.py", startLine: 10, endLine: 12))
    }

    @Test func resolutionNeedsAnExistingFile() throws {
        let relative = try #require(PCodePathLink.markerURL(forPathText: "a/b.py"))
        #expect(PCodePathLink.resolve(relative, baseDirectories: [], isViewableFile: { _ in true }) == nil)
        #expect(PCodePathLink.resolve(relative, baseDirectories: ["/repo"], isViewableFile: { _ in false }) == nil)
        // Relative base directories are ignored rather than resolved against the app's cwd.
        #expect(PCodePathLink.resolve(relative, baseDirectories: ["repo"], isViewableFile: { _ in true }) == nil)

        let absolute = try #require(PCodePathLink.markerURL(forPathText: "/etc/../repo/x.py"))
        #expect(PCodePathLink.resolve(absolute, baseDirectories: [], isViewableFile: { $0 == "/repo/x.py" })?
            .absoluteString == "file:///repo/x.py")

        let home = try #require(PCodePathLink.markerURL(forPathText: "~/x.md"))
        let expected = NSHomeDirectory() + "/x.md"
        #expect(PCodePathLink.resolve(home, baseDirectories: [], isViewableFile: { $0 == expected }) != nil)

        #expect(PCodePathLink.resolve(URL(string: "https://example.com/a.py")!, baseDirectories: ["/"]) == nil)
    }

    @Test func proseWordsKeepBracketsAndPunctuationOutsideTheLink() {
        let text = "See (src/app.py:12), `x`, README.md. and/or 3.14 done"
        let ns = text as NSString
        let words = PCodePathLink.pathRanges(in: text).map { ns.substring(with: $0.range) }
        #expect(words == ["src/app.py:12", "README.md", "and/or"])
    }

    @Test func rendererMarksPathsInCodeAndProseWithoutLinkColour() {
        let snap = PCodeTypographySnapshot(style: .sansAndMono, size: 14, weight: .medium, codeFamilyAvailable: false)
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let md = "Edit `src/app.py:42` and docs/guide.md, not `make test` or [the link](https://example.com/x.py)."
        let attr = PCodeTranscriptMarkdown.attributedString(forProse: md, typography: snap, theme: theme)
        let str = attr.string as NSString
        func link(_ needle: String) -> URL? {
            attr.attribute(.link, at: str.range(of: needle).location, effectiveRange: nil) as? URL
        }
        func colour(_ needle: String) -> NSColor? {
            attr.attribute(.foregroundColor, at: str.range(of: needle).location, effectiveRange: nil) as? NSColor
        }
        #expect(link("src/app.py:42")?.absoluteString == "pcode-path:src/app.py#L42")
        #expect(link("docs/guide.md")?.absoluteString == "pcode-path:docs/guide.md")
        #expect(link("make test") == nil)
        #expect(link("the link")?.scheme == "https")
        #expect(colour("docs/guide.md") == colour("Edit"))
        #expect(colour("docs/guide.md") != theme.linkColor)

        let stripped = PCodePathLink.removingMarkers(from: attr)
        #expect(stripped.attribute(.link, at: str.range(of: "docs/guide.md").location, effectiveRange: nil) == nil)
        #expect(stripped.attribute(.link, at: str.range(of: "the link").location, effectiveRange: nil) != nil)
    }

    @Test func taskIDsInProseAreWholeHexWordsOnly() throws {
        let text = "Backlog task filed (3552b884). Also 0123456789ab, not deadbeef1, a/3552b884, 3552b884.md, x3552b884, 3552B884 or 1234567."
        let ns = text as NSString
        let words = PCodeTaskLink.idRanges(in: text).map { ns.substring(with: $0.range) }
        #expect(words == ["3552b884", "0123456789ab"])
        let marker = try #require(PCodeTaskLink.markerURL(forText: "3552b884"))
        #expect(marker.absoluteString == "pcode-task:3552b884")
        #expect(PCodeTaskLink.taskID(from: marker) == "3552b884")
        #expect(PCodeTaskLink.taskID(from: URL(string: "pcode-task:nothex!!")!) == nil)
        #expect(PCodeTaskLink.markerURL(forText: "make") == nil)
    }

    @MainActor @Test func taskMarkersResolveOnlyAgainstAKnownTask() {
        final class Resolver: NSView, PCodeTaskLinkResolving {
            func hasTaskLink(id: String) -> Bool { id == "3552b884" }
        }
        let resolver = Resolver()
        let child = NSView()
        resolver.addSubview(child)
        let known = URL(string: "pcode-task:3552b884")!
        #expect(PCodeTaskLink.resolvedLinkURL(known, in: child) == known)
        #expect(PCodeTaskLink.resolvedLinkURL(URL(string: "pcode-task:abcdef12")!, in: child) == nil)
        #expect(PCodeTaskLink.resolvedLinkURL(known, in: NSView()) == nil)
        let web = URL(string: "https://example.com")!
        #expect(PCodeTaskLink.resolvedLinkURL(web, in: NSView()) == web)
    }

    @Test func rendererMarksTaskIDsInCodeAndProse() {
        let snap = PCodeTypographySnapshot(style: .sansAndMono, size: 14, weight: .medium, codeFamilyAvailable: false)
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let md = "Filed (3552b884) and `abcdef12`, see src/app.py."
        let attr = PCodeTranscriptMarkdown.attributedString(forProse: md, typography: snap, theme: theme)
        let str = attr.string as NSString
        func link(_ needle: String) -> URL? {
            attr.attribute(.link, at: str.range(of: needle).location, effectiveRange: nil) as? URL
        }
        #expect(str.contains("Filed (3552b884) and"))
        #expect(link("3552b884")?.absoluteString == "pcode-task:3552b884")
        #expect(link("abcdef12")?.absoluteString == "pcode-task:abcdef12")
        #expect(link("src/app.py")?.absoluteString == "pcode-path:src/app.py")
        #expect(link("Filed") == nil)
        let stripped = PCodePathLink.removingMarkers(from: attr)
        #expect(stripped.attribute(.link, at: str.range(of: "3552b884").location, effectiveRange: nil) == nil)
    }

    @Test func markdownPreviewResolvesNextToTheFileThenTheSessionRoot() {
        #expect(PCodeSourceViewer.markdownPathBases(filePath: "/repo/docs/a.md", sessionDirectory: "/repo")
            == ["/repo/docs", "/repo"])
        #expect(PCodeSourceViewer.markdownPathBases(filePath: "README.md", sessionDirectory: "/repo") == ["/repo"])
    }
}
