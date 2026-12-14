import AppKit
import Foundation
import Testing
@testable import Ghostty

struct PCodeBrowserNavigatorTests {
    @Test
    func foldersUseSessionsOrderNamesAndInactiveTags() throws {
        let json = """
        {"id":"s","workspace":"/live","updated":"2026-01-01T00:00:00+00:00","title":"s","turns":1}
        """
        let info = try JSONDecoder().decode(PCodeSessionInfo.self, from: Data(json.utf8))
        let home = PCodeWorkspace.normalizePath(NSHomeDirectory())
        let groups = [
            PCodeProjectGroup(path: "/tagged", openPanes: [], recentSessions: []),
            PCodeProjectGroup(path: "/live", openPanes: [], dormantSessions: [info], recentSessions: []),
            PCodeProjectGroup(path: home, openPanes: [], recentSessions: []),
        ]
        let tree = PCodeBrowserProjectTree(groups: groups, assigned: ["/extra"], current: nil,
                                           populated: [], showAll: true, searching: false,
                                           tag: { $0 == "/tagged" ? "Work" : nil })
        #expect(tree.active == ["/live"])
        #expect(tree.inactive == [.init(tag: nil, paths: [home, "/extra"]), .init(tag: "Work", paths: ["/tagged"])])
        #expect(tree.targets == ["/live", home, "/extra", "/tagged"])
        #expect(tree.name(home) == "~")
        #expect(tree.name(nil) == "Unsorted")
    }

    @Test
    func currentSurvivesEmptyFilteringButSearchOnlyShowsMatches() {
        let empty = PCodeProjectGroup(path: "/empty", openPanes: [], recentSessions: [])
        func tree(searching: Bool) -> PCodeBrowserProjectTree {
            PCodeBrowserProjectTree(groups: [empty], assigned: ["/hit"], current: "/current",
                                    populated: ["/hit"], showAll: searching, searching: searching, tag: { _ in nil })
        }
        #expect(tree(searching: false).inactive.flatMap(\.paths) == ["/hit", "/current"])
        #expect(tree(searching: true).inactive.flatMap(\.paths) == ["/hit"])
        #expect(tree(searching: true).targets == ["/empty", "/hit", "/current"])
    }

    @Test
    func revealOpensOnlyTheSelectedBranchAndFollowsAnEmptyProjectOnRequest() {
        let tree = PCodeBrowserProjectTree(groups: [], assigned: ["/old"], current: "/current",
                                           populated: ["/old"], showAll: false, searching: false, tag: { _ in nil })
        var state = PCodeBrowserProjectTree.Disclosure(collapsed: [nil, "/old", "/current"], inactiveCollapsed: true)
        state.reveal(nil, in: tree)
        #expect(state.inactiveCollapsed)
        #expect(!state.collapsed.contains(nil))
        state.reveal("/current", in: tree)
        #expect(!state.inactiveCollapsed)
        #expect(state.collapsed == ["/old"])

        let old = PCodeBrowserProjectTree.Selection(id: UUID(), path: "/old", pinned: false, revealID: UUID())
        let follow = PCodeBrowserProjectTree.Selection(id: old.id, path: old.path, pinned: false, revealID: UUID())
        #expect(old.folderToFollow(from: old, current: "/current") == nil)
        #expect(follow.folderToFollow(from: old, current: "/current") == "/current")
        #expect(follow.folderToFollow(from: old, current: "/old") == nil)
    }

    @Test
    func switcherPrioritizesSessionThenProjectWithoutPromotingUnassignedTabs() {
        let session = UUID()
        let order = PCodeBrowserTabOrder(sessionID: session, projectPath: "/project")
        let sameSession = order.priority(sessionID: session, projectPath: nil)
        let sameProject = order.priority(sessionID: UUID(), projectPath: "/project")
        let other = order.priority(sessionID: UUID(), projectPath: "/elsewhere")
        #expect(sameSession < sameProject)
        #expect(sameProject < other)
        #expect(order.priority(sessionID: nil, projectPath: nil) == other)
    }

    @Test
    func projectTargetsKeepEmptyProjectsAndAppendUnknownAssignmentsOnce() {
        let paths = PCodeBrowserTabOrder.projects(["/empty", "/second"], including: ["/third", "/second", "/third"])
        #expect(paths == ["/empty", "/second", "/third"])
    }

    @Test
    func faviconURLAndFallbackLetterHandleOriginsPortsAndHostlessURLs() {
        #expect(PCodeBrowserFavicons.cacheKey(for: "HTTPS://GitHub.com/org/repo?tab=1#top") == "https://github.com")
        #expect(PCodeBrowserFavicons.cacheKey(for: "https://github.com:443/org") == "https://github.com")
        #expect(PCodeBrowserFavicons.cacheKey(for: "http://example.com:80/page") == "http://example.com")
        #expect(
            PCodeBrowserFavicons.faviconURL(for: "https://user:pass@github.com:443/org/repo?x=1")
                == URL(string: "https://github.com/favicon.ico")
        )
        #expect(
            PCodeBrowserFavicons.faviconURL(for: "http://localhost:3000/dashboard")
                == URL(string: "http://localhost:3000/favicon.ico")
        )
        #expect(
            PCodeBrowserFavicons.faviconURL(for: "http://[::1]:8080/health")
                == URL(string: "http://[::1]:8080/favicon.ico")
        )
        for nonWeb in ["", "about:blank", "file:///tmp/page.html", "file://localhost/tmp/page.html",
                       "data:text/html,hi", "javascript:void(0)"] {
            #expect(PCodeBrowserFavicons.cacheKey(for: nonWeb) == nil)
            #expect(PCodeBrowserFavicons.faviconURL(for: nonWeb) == nil)
            #expect(PCodeBrowserFavicons.fallbackLetter(for: nonWeb) == nil)
        }
        #expect(PCodeBrowserFavicons.fallbackLetter(for: "https://www.github.com/org") == "G")
        #expect(PCodeBrowserFavicons.fallbackLetter(for: "http://localhost:3000") == "L")
        #expect(PCodeBrowserFavicons.fallbackLetter(for: "https://127.0.0.1:8000") == "1")
        #expect(PCodeBrowserFavicons.fallbackLetter(for: "http://[::1]:8080/health") == nil)
    }

    @Test
    func faviconDecodeCapsDimensionsAndRejectsNonRasterOrOversizedPayloads() throws {
        // Oversized raster PNG gets downscaled to <= maxDecodedPixelSize.
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 256, pixelsHigh: 128,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let png = try #require(rep.representation(using: .png, properties: [:]))
        let decoded = try #require(PCodeBrowserFavicons.decodeImage(from: png))
        #expect(decoded.size.width == CGFloat(PCodeBrowserFavicons.maxDecodedPixelSize))
        #expect(decoded.size.height == CGFloat(PCodeBrowserFavicons.maxDecodedPixelSize / 2))

        // Corrupt, empty, oversized, and PDF payloads are all rejected.
        #expect(PCodeBrowserFavicons.decodeImage(from: Data()) == nil)
        #expect(PCodeBrowserFavicons.decodeImage(from: Data("<html>not an image</html>".utf8)) == nil)
        #expect(PCodeBrowserFavicons.decodeImage(from: Data(repeating: 0, count: PCodeBrowserFavicons.maxImageBytes + 1)) == nil)
        let pdfData = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 32, height: 32)
        if let consumer = CGDataConsumer(data: pdfData), let ctx = CGContext(consumer: consumer, mediaBox: &box, nil) {
            ctx.beginPDFPage(nil)
            ctx.endPDFPage()
            ctx.closePDF()
        }
        #expect(!pdfData.isEmpty)
        #expect(PCodeBrowserFavicons.decodeImage(from: pdfData as Data) == nil)
    }

    @Test
    func foreignProfileOnlyFlagsTabsOutsideSpaceDefault() {
        let work = UUID()
        let staging = UUID()
        // A space with no explicit profile implies the built-in Default profile.
        #expect(!PCodeBrowserTabPresentation.isForeignProfile(PCodeBrowserProfile.defaultID, spaceProfileID: nil))
        #expect(PCodeBrowserTabPresentation.isForeignProfile(work, spaceProfileID: nil))
        // A space bound to a profile implies that profile and flags every other, including Default.
        #expect(!PCodeBrowserTabPresentation.isForeignProfile(work, spaceProfileID: work))
        #expect(PCodeBrowserTabPresentation.isForeignProfile(PCodeBrowserProfile.defaultID, spaceProfileID: work))
        #expect(PCodeBrowserTabPresentation.isForeignProfile(staging, spaceProfileID: work))
    }

    @Test
    func tabDetailOmitsImpliedProfileAndEmptyFields() {
        #expect(
            PCodeBrowserTabPresentation.detail(url: "https://github.com/org/repo", project: nil, foreignProfileName: nil)
                == "github.com"
        )
        #expect(
            PCodeBrowserTabPresentation.detail(url: "https://github.com/org/repo", project: "pcode", foreignProfileName: nil)
                == "github.com · pcode"
        )
        #expect(
            PCodeBrowserTabPresentation.detail(url: "https://github.com/org/repo", project: "pcode", foreignProfileName: "Work")
                == "github.com · pcode · Work"
        )
        #expect(
            PCodeBrowserTabPresentation.detail(url: "", project: nil, foreignProfileName: nil)
                == ""
        )
        #expect(
            PCodeBrowserTabPresentation.detail(url: "", project: nil, foreignProfileName: "Work")
                == "Work"
        )
        #expect(
            PCodeBrowserTabPresentation.dormantDetail(url: "https://linear.app/issues", foreignProfileName: nil)
                == "linear.app"
        )
        #expect(
            PCodeBrowserTabPresentation.dormantDetail(url: "https://linear.app/issues", foreignProfileName: "Work")
                == "linear.app · Work"
        )
        #expect(
            PCodeBrowserTabPresentation.dormantDetail(url: "", foreignProfileName: nil)
                == ""
        )
        #expect(
            PCodeBrowserTabPresentation.dormantDetail(url: "about:blank", foreignProfileName: "Work")
                == "about:blank · Work"
        )
        #expect(
            PCodeBrowserTabPresentation.archiveDetail(url: "https://www.github.com/org", foreignProfileName: nil, age: "2h ago")
                == "github.com · 2h ago"
        )
        #expect(
            PCodeBrowserTabPresentation.archiveDetail(url: "https://www.github.com/org", foreignProfileName: "Work", age: "2h ago")
                == "github.com · Work · 2h ago"
        )
    }
}
