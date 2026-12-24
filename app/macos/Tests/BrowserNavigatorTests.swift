import AppKit
import Foundation
import Testing
@testable import Pcode

struct BrowserNavigatorTests {
    @Test
    func switcherPrioritizesSessionThenProjectWithoutPromotingUnassignedTabs() {
        let session = UUID()
        let order = BrowserTabOrder(sessionID: session, projectPath: "/project")
        let sameSession = order.priority(sessionID: session, projectPath: nil)
        let sameProject = order.priority(sessionID: UUID(), projectPath: "/project")
        let other = order.priority(sessionID: UUID(), projectPath: "/elsewhere")
        #expect(sameSession < sameProject)
        #expect(sameProject < other)
        #expect(order.priority(sessionID: nil, projectPath: nil) == other)
    }

    @MainActor
    @Test
    func tabListOrdersLooseFoldersAndSessionsAndSkipsCollapsedGroups() {
        let store = InspectorBrowserStore(supportsAgent: false, settings: BrowserProfileTrustTests.makeSettings())
        defer { store.teardown() }
        let tab = store.activeTab
        func makeEntry(
            title: String,
            sessionID: UUID? = nil,
            sessionName: String? = nil,
            projectPath: String? = nil,
            folder: String? = nil,
            order: Int
        ) -> BrowserEntry {
            BrowserEntry(
                id: UUID(), tab: tab, store: store, title: title, url: "https://example.com",
                profileName: "Default", projectPath: projectPath, sessionID: sessionID,
                sessionName: sessionName, pinned: false, folder: folder, order: order)
        }

        let sessionA = UUID()
        let sessionB = UUID()
        let looseOld = makeEntry(title: "Old", order: 1)
        let looseNew = makeEntry(title: "New", order: 5)
        let folderB = makeEntry(title: "Beta", folder: "Beta", order: 2)
        let folderA = makeEntry(title: "Alpha", sessionID: sessionA, sessionName: "Research",
                                projectPath: "/repo", folder: "Alpha", order: 4)
        let sessionATab = makeEntry(title: "Session A", sessionID: sessionA, sessionName: "Research",
                                    projectPath: "/repo", order: 3)
        let sessionBTab = makeEntry(title: "Session B", sessionID: sessionB, sessionName: "Deploy",
                                    projectPath: "/ops", order: 6)

        let list = BrowserTabList([looseOld, folderB, sessionATab, folderA, looseNew, sessionBTab])
        #expect(list.loose.map(\.id) == [looseNew.id, looseOld.id])
        #expect(list.folders.map(\.name) == ["Alpha", "Beta"])
        #expect(list.folders[0].entries.map(\.id) == [folderA.id])
        #expect(list.folders[1].entries.map(\.id) == [folderB.id])
        #expect(list.sessions.map(\.name) == ["Deploy", "Research"])
        #expect(list.sessions[0].entries.map(\.id) == [sessionBTab.id])
        #expect(list.sessions[1].entries.map(\.id) == [sessionATab.id])

        #expect(BrowserTabList.key(for: looseNew) == nil)
        #expect(BrowserTabList.key(for: folderA) == "folder:Alpha")
        #expect(BrowserTabList.key(for: sessionATab) == "session:\(sessionA.uuidString)")
        #expect(list.groupKeys == [
            "folder:Alpha", "folder:Beta",
            "session:\(sessionB.uuidString)", "session:\(sessionA.uuidString)",
        ])

        #expect(list.visibleIDs(collapsed: []) == [
            looseNew.id, looseOld.id, folderA.id, folderB.id, sessionBTab.id, sessionATab.id,
        ])
        #expect(list.visibleIDs(collapsed: ["folder:Alpha", "session:\(sessionB.uuidString)"]) == [
            looseNew.id, looseOld.id, folderB.id, sessionATab.id,
        ])
    }

    @Test
    func faviconURLAndFallbackLetterHandleOriginsPortsAndHostlessURLs() {
        #expect(BrowserFavicons.cacheKey(for: "HTTPS://GitHub.com/org/repo?tab=1#top") == "https://github.com")
        #expect(BrowserFavicons.cacheKey(for: "https://github.com:443/org") == "https://github.com")
        #expect(BrowserFavicons.cacheKey(for: "http://example.com:80/page") == "http://example.com")
        #expect(
            BrowserFavicons.faviconURL(for: "https://user:pass@github.com:443/org/repo?x=1")
                == URL(string: "https://github.com/favicon.ico")
        )
        #expect(
            BrowserFavicons.faviconURL(for: "http://localhost:3000/dashboard")
                == URL(string: "http://localhost:3000/favicon.ico")
        )
        #expect(
            BrowserFavicons.faviconURL(for: "http://[::1]:8080/health")
                == URL(string: "http://[::1]:8080/favicon.ico")
        )
        for nonWeb in ["", "about:blank", "file:///tmp/page.html", "file://localhost/tmp/page.html",
                       "data:text/html,hi", "javascript:void(0)"] {
            #expect(BrowserFavicons.cacheKey(for: nonWeb) == nil)
            #expect(BrowserFavicons.faviconURL(for: nonWeb) == nil)
            #expect(BrowserFavicons.fallbackLetter(for: nonWeb) == nil)
        }
        #expect(BrowserFavicons.fallbackLetter(for: "https://www.github.com/org") == "G")
        #expect(BrowserFavicons.fallbackLetter(for: "http://localhost:3000") == "L")
        #expect(BrowserFavicons.fallbackLetter(for: "https://127.0.0.1:8000") == "1")
        #expect(BrowserFavicons.fallbackLetter(for: "http://[::1]:8080/health") == nil)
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
        let decoded = try #require(BrowserFavicons.decodeImage(from: png))
        #expect(decoded.size.width == CGFloat(BrowserFavicons.maxDecodedPixelSize))
        #expect(decoded.size.height == CGFloat(BrowserFavicons.maxDecodedPixelSize / 2))

        // Corrupt, empty, oversized, and PDF payloads are all rejected.
        #expect(BrowserFavicons.decodeImage(from: Data()) == nil)
        #expect(BrowserFavicons.decodeImage(from: Data("<html>not an image</html>".utf8)) == nil)
        #expect(BrowserFavicons.decodeImage(from: Data(repeating: 0, count: BrowserFavicons.maxImageBytes + 1)) == nil)
        let pdfData = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 32, height: 32)
        if let consumer = CGDataConsumer(data: pdfData), let ctx = CGContext(consumer: consumer, mediaBox: &box, nil) {
            ctx.beginPDFPage(nil)
            ctx.endPDFPage()
            ctx.closePDF()
        }
        #expect(!pdfData.isEmpty)
        #expect(BrowserFavicons.decodeImage(from: pdfData as Data) == nil)
    }

    /// A 32px icon: a centred disc of `ink` on transparency, or a full `ink` square when opaque.
    private func icon(_ ink: CGColor, opaque: Bool = false) throws -> CGImage {
        let context = try #require(CGContext(
            data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(ink)
        if opaque {
            context.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        } else {
            context.fillEllipse(in: CGRect(x: 4, y: 4, width: 24, height: 24))
        }
        return try #require(context.makeImage())
    }

    @Test
    func darkFaviconDetectionFlagsOnlyDarkInkOnTransparency() throws {
        // GitHub's black Octocat: dark ink on transparency vanishes on a dark sidebar.
        #expect(BrowserFavicons.isDarkIcon(try icon(CGColor(gray: 0.05, alpha: 1))))
        #expect(BrowserFavicons.isDarkIcon(try icon(CGColor(red: 0.1, green: 0.1, blue: 0.15, alpha: 1))))
        // Light or saturated ink stays visible without a backing.
        #expect(!BrowserFavicons.isDarkIcon(try icon(CGColor(gray: 1, alpha: 1))))
        #expect(!BrowserFavicons.isDarkIcon(try icon(CGColor(red: 0.2, green: 0.6, blue: 1, alpha: 1))))
        // An opaque dark tile shows its own edge, so it's left alone.
        #expect(!BrowserFavicons.isDarkIcon(try icon(CGColor(gray: 0.05, alpha: 1), opaque: true)))
    }

    @Test
    func foreignProfileOnlyFlagsTabsOutsideSpaceDefault() {
        let work = UUID()
        let staging = UUID()
        // A space with no explicit profile implies the built-in Default profile.
        #expect(!BrowserTabPresentation.isForeignProfile(BrowserProfile.defaultID, spaceProfileID: nil))
        #expect(BrowserTabPresentation.isForeignProfile(work, spaceProfileID: nil))
        // A space bound to a profile implies that profile and flags every other, including Default.
        #expect(!BrowserTabPresentation.isForeignProfile(work, spaceProfileID: work))
        #expect(BrowserTabPresentation.isForeignProfile(BrowserProfile.defaultID, spaceProfileID: work))
        #expect(BrowserTabPresentation.isForeignProfile(staging, spaceProfileID: work))
    }

    @Test
    func tabDetailOmitsImpliedProfileAndEmptyFields() {
        #expect(
            BrowserTabPresentation.detail(url: "https://github.com/org/repo", title: "", project: nil, foreignProfileName: nil)
                == "github.com"
        )
        #expect(
            BrowserTabPresentation.detail(url: "https://github.com/org/repo", title: "", project: "pcode", foreignProfileName: nil)
                == "github.com · pcode"
        )
        #expect(
            BrowserTabPresentation.detail(url: "https://github.com/org/repo", title: "", project: "pcode", foreignProfileName: "Work")
                == "github.com · pcode · Work"
        )
        #expect(
            BrowserTabPresentation.detail(url: "", title: "", project: nil, foreignProfileName: nil)
                == ""
        )
        #expect(
            BrowserTabPresentation.detail(url: "", title: "", project: nil, foreignProfileName: "Work")
                == "Work"
        )
        #expect(
            BrowserTabPresentation.dormantDetail(url: "https://linear.app/issues", title: "", foreignProfileName: nil)
                == "linear.app"
        )
        #expect(
            BrowserTabPresentation.dormantDetail(url: "https://linear.app/issues", title: "", foreignProfileName: "Work")
                == "linear.app · Work"
        )
        #expect(
            BrowserTabPresentation.dormantDetail(url: "", title: "", foreignProfileName: nil)
                == ""
        )
        #expect(
            BrowserTabPresentation.dormantDetail(url: "about:blank", title: "", foreignProfileName: "Work")
                == "about:blank · Work"
        )
        #expect(
            BrowserTabPresentation.archiveDetail(url: "https://www.github.com/org", foreignProfileName: nil, age: "2h ago")
                == "github.com · 2h ago"
        )
        #expect(
            BrowserTabPresentation.archiveDetail(url: "https://www.github.com/org", foreignProfileName: "Work", age: "2h ago")
                == "github.com · Work · 2h ago"
        )
    }

    @Test
    func tabDetailDropsSiteTheTitleAlreadyNames() {
        // A title that names the site, or is the bare host, leaves nothing to add.
        #expect(BrowserTabPresentation.detail(
            url: "https://www.youtube.com/", title: "YouTube", project: nil, foreignProfileName: nil) == "")
        #expect(BrowserTabPresentation.detail(
            url: "https://www.apple.com/", title: "www.apple.com", project: nil, foreignProfileName: nil) == "")
        #expect(BrowserTabPresentation.detail(
            url: "https://m.youtube.com/watch", title: "Song - YouTube", project: "pcode",
            foreignProfileName: "Work") == "pcode · Work")
        // Otherwise the site shows, without www.
        #expect(BrowserTabPresentation.detail(
            url: "https://www.github.com/org/repo", title: "org/repo: a thing", project: nil,
            foreignProfileName: nil) == "github.com")
        // A short registrable label ("co") never hides the site by accident.
        #expect(BrowserTabPresentation.detail(
            url: "https://www.bbc.co.uk/news", title: "Company news", project: nil,
            foreignProfileName: nil) == "bbc.co.uk")
        #expect(BrowserTabPresentation.dormantDetail(
            url: "https://linear.app/issues", title: "Linear", foreignProfileName: nil) == "")
        #expect(BrowserTabPresentation.dormantDetail(
            url: "https://linear.app/issues", title: "Issues", foreignProfileName: nil) == "linear.app")
    }

    @Test
    func siteStaysWhenTheTitleOnlyLooksLikeIt() {
        func site(_ url: String, _ title: String) -> String {
            BrowserTabPresentation.detail(url: url, title: title, project: nil, foreignProfileName: nil)
        }
        // Words inside other words don't count.
        #expect(site("https://box.com/files", "Inbox") == "box.com")
        #expect(site("https://linear.app/", "Nonlinear dynamics") == "linear.app")
        // Country second levels are not the site's name.
        #expect(site("https://shop.com.au/", "Welcome") == "shop.com.au")
        #expect(site("https://github.com.br/", "GitHub · Welcome") == "github.com.br")
        // A subdomain can be the useful part.
        #expect(site("https://myteam.slack.com/", "general | Slack") == "myteam.slack.com")
        #expect(site("https://foo.github.io/", "Docs · GitHub") == "foo.github.io")
        // The full host as a word still hides it, subdomain or not.
        #expect(site("https://myteam.slack.com/", "myteam.slack.com") == "")
    }
}
