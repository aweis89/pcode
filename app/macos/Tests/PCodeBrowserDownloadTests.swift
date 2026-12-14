import AppKit
import Testing
import WebKit
@testable import Ghostty

@MainActor
struct PCodeBrowserDownloadTests {
    @Test
    func savePanelAllowsExistingFilesRejectsDirectoriesAndDetachedPrompts() async throws {
        let downloads = PCodeBrowserDownloads()
        let panel = NSSavePanel()
        // Directories are rejected.
        #expect(throws: CocoaError.self) {
            try downloads.panel(panel, validate: FileManager.default.temporaryDirectory)
        }
        // Existing regular files are allowed (NSSavePanel already confirms replacement).
        let existing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        try Data("old".utf8).write(to: existing)
        defer { try? FileManager.default.removeItem(at: existing) }
        try downloads.panel(panel, validate: existing)

        let choice = await downloads.chooseDestination(panel, nil)
        #expect(choice == nil)
    }

    @Test
    func uniqueDestinationUsesFinderStyleNumberingAndSanitizesFilenames() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }

        #expect(PCodeBrowserDownloads.sanitizedFilename("../../etc/passwd") == "passwd")
        #expect(PCodeBrowserDownloads.sanitizedFilename(".env") == "Download")
        #expect(PCodeBrowserDownloads.sanitizedFilename("/") == "Download")
        #expect(PCodeBrowserDownloads.sanitizedFilename("..") == "Download")
        #expect(PCodeBrowserDownloads.sanitizedFilename("") == "Download")
        #expect(PCodeBrowserDownloads.sanitizedFilename("a:b\n\u{0000}.pdf") == "a-b.pdf")

        let first = PCodeBrowserDownloads.uniqueDestination(for: "file.pdf", in: folder)
        #expect(first.lastPathComponent == "file.pdf")
        try Data("0".utf8).write(to: first)

        let second = PCodeBrowserDownloads.uniqueDestination(for: "file.pdf", in: folder)
        #expect(second.lastPathComponent == "file (1).pdf")
        try Data("1".utf8).write(to: second)

        let third = PCodeBrowserDownloads.uniqueDestination(for: "file.pdf", in: folder)
        #expect(third.lastPathComponent == "file (2).pdf")

        // Reserved in-flight destinations are also skipped.
        let skipped = PCodeBrowserDownloads.uniqueDestination(
            for: "file.pdf",
            in: folder,
            excluding: [third.standardizedFileURL]
        )
        #expect(skipped.lastPathComponent == "file (3).pdf")

        // Extensionless files also get Finder-style numbering.
        let bare0 = PCodeBrowserDownloads.uniqueDestination(for: "README", in: folder)
        #expect(bare0.lastPathComponent == "README")
        try Data("r".utf8).write(to: bare0)
        let bare1 = PCodeBrowserDownloads.uniqueDestination(for: "README", in: folder)
        #expect(bare1.lastPathComponent == "README (1)")

        // Dangling symlinks are treated as occupied so auto-save never fails with EEXIST.
        let dangling = folder.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(atPath: dangling.path, withDestinationPath: "/nonexistent-target")
        let aroundSymlink = PCodeBrowserDownloads.uniqueDestination(for: "link.txt", in: folder)
        #expect(aroundSymlink.lastPathComponent == "link (1).txt")
    }

    @Test
    func uploadRequiresManualSelection() async throws {
        let server = try await LocalHTTPServer(pages: ["/": "<input type='file' multiple><button>Submit</button>"])
        defer { server.stop() }
        let tab = PCodeBrowserTab(dataStore: .nonPersistent())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { tab.teardown(); window.close() }
        window.contentView = tab.webView
        window.orderFrontRegardless()
        let url = try #require(URL(string: "http://127.0.0.1:\(server.port)/"))
        tab.webView.load(URLRequest(url: url))
        for _ in 0..<100 where tab.webView.isLoading || tab.webView.url == nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        _ = await tab.performAgentAction("snapshot", params: [:])
        let invalid = await tab.performAgentAction("upload", params: ["ref": "@e2"])
        #expect(invalid["ok"] as? Bool == false)
        let selection = Task { @MainActor in
            let result = await tab.performAgentAction("upload", params: [
                "ref": "@e1", "paths": ["/private/example-a.txt", "/private/example-b.txt"]
            ])
            return result["ok"] as? Bool
        }
        for _ in 0..<100 where window.attachedSheet == nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        let panel = try #require(window.attachedSheet as? NSOpenPanel)
        #expect(panel.allowsMultipleSelection)
        #expect(panel.message.contains("example-a.txt, example-b.txt"))
        #expect(!panel.message.contains("/private/"))
        panel.cancel(nil)
        #expect(await selection.value == false)
        let files = try await tab.webView.callAsyncJavaScript("return document.querySelector('input').files.length", contentWorld: .page)
        #expect(files as? Int == 0)
    }

    enum AutoSaveScenario: CaseIterable { case blob, attachment, popup, collision }

    @Test(arguments: AutoSaveScenario.allCases)
    func humanDownloadAutoSavesWithUniqueNaming(_ scenario: AutoSaveScenario) async throws {
        let payload = #"{"fixture":true}"#
        let server = try await LocalHTTPServer(pages: ["/": "<title>Fixture</title><a href='/file'>Save</a>"])
        defer { server.stop() }
        // A renderable response must still download when marked as an attachment.
        server.setPage("/file", payload, headers: "Content-Disposition: attachment; filename=fixture.json")
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        #expect(settings.autoSaveDownloads == true)
        let tab = PCodeBrowserTab(dataStore: .nonPersistent(), settings: settings)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer {
            tab.teardown()
            try? FileManager.default.removeItem(at: folder)
        }
        let existing = folder.appendingPathComponent("fixture.json")
        if scenario == .collision { try Data("original".utf8).write(to: existing) }

        let list = PCodeBrowserDownloadList()
        tab.downloads.list = list
        tab.downloads.downloadsDirectory = { folder }
        tab.humanInputTracker = PCodeBrowserHumanInputTracker()
        var panelPrompted = 0
        var errors: [String] = []
        tab.downloads.chooseDestination = { _, _ in
            panelPrompted += 1
            return nil
        }
        tab.downloads.reportFailure = { errors.append($0) }

        let url = try #require(URL(string: "http://127.0.0.1:\(server.port)/"))
        tab.webView.load(URLRequest(url: url))
        for _ in 0..<100 where tab.webView.isLoading || tab.webView.url == nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        let script = scenario == .attachment || scenario == .collision ? "document.querySelector('a').click()" : """
            const a = document.createElement('a');
            a.download = 'fixture.json';
            a.href = URL.createObjectURL(new Blob(['\(payload)'], {type:'application/json'}));
            a.click();
            """
        var view = tab.webView
        if scenario == .popup {
            _ = try await view.callAsyncJavaScript("window.open('/', 'fixture', 'width=500,height=500');", contentWorld: .page)
            for _ in 0..<100 where tab.openPopupCount == 0 {
                try await Task.sleep(for: .milliseconds(50))
            }
            view = try #require(tab.openPopupWindows.first).webView
            for _ in 0..<100 where view.isLoading || view.url != url {
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        tab.humanInputTracker.recordInput(for: view, at: tab.downloads.now())
        _ = try await view.callAsyncJavaScript(script, contentWorld: .page)
        for _ in 0..<100 where list.items.first?.state != .completed || tab.downloads.isActive {
            try await Task.sleep(for: .milliseconds(50))
        }

        #expect(panelPrompted == 0)
        #expect(errors.isEmpty)
        #expect(view.url == url)
        #expect(!tab.downloads.isActive)

        let savedItem = try #require(list.items.first)
        #expect(savedItem.state == .completed)
        #expect(savedItem.byteCount == Int64(payload.utf8.count))
        let savedURL = try #require(savedItem.destination)
        if scenario == .collision {
            #expect(savedURL.lastPathComponent == "fixture (1).json")
            #expect(try String(contentsOf: existing, encoding: .utf8) == "original")
            #expect(try String(contentsOf: savedURL, encoding: .utf8) == payload)
        } else {
            #expect(savedURL.lastPathComponent == "fixture.json")
            #expect(try String(contentsOf: savedURL, encoding: .utf8) == payload)
        }

        // Agent-facing status still leaks no filenames or paths.
        let status = await tab.transferAction("downloads", params: [:])
        #expect(status["completed"] as? Int == 1)
        let message = try #require(status["message"] as? String)
        #expect(message.contains("completed"))
        #expect(!message.contains("fixture") && !message.contains(folder.path))
        #expect(PCodeBrowserDownloads().status()["completed"] as? Int == 0)
    }

    enum SavePanelScenario: CaseIterable { case save, cancel, overwrite }

    @Test(arguments: SavePanelScenario.allCases)
    func savePanelAllowsOverwriteAndHandlesCancel(_ scenario: SavePanelScenario) async throws {
        let payload = #"{"fixture":true}"#
        let server = try await LocalHTTPServer(pages: ["/": "<title>Fixture</title><a href='/file'>Save</a>"])
        defer { server.stop() }
        server.setPage("/file", payload, headers: "Content-Disposition: attachment; filename=fixture.json")
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        settings.setAutoSaveDownloads(false)
        let tab = PCodeBrowserTab(dataStore: .nonPersistent(), settings: settings)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer {
            tab.teardown()
            try? FileManager.default.removeItem(at: folder)
        }
        let target = folder.appendingPathComponent("chosen.json")
        if scenario == .overwrite || scenario == .cancel {
            try Data("original".utf8).write(to: target)
        }
        let list = PCodeBrowserDownloadList()
        tab.downloads.list = list
        var suggestions: [String] = []
        var errors: [String] = []
        tab.downloads.chooseDestination = { [weak tab] panel, _ in
            #expect((tab?.downloads.status()["message"] as? String)?.contains("awaiting save approval") == true)
            suggestions.append(panel.nameFieldStringValue)
            return scenario == .cancel ? nil : target
        }
        tab.downloads.reportFailure = { errors.append($0) }

        let url = try #require(URL(string: "http://127.0.0.1:\(server.port)/"))
        tab.webView.load(URLRequest(url: url))
        for _ in 0..<100 where tab.webView.isLoading || tab.webView.url == nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        _ = try await tab.webView.callAsyncJavaScript("document.querySelector('a').click()", contentWorld: .page)
        for _ in 0..<100 where suggestions.isEmpty || tab.downloads.isActive {
            try await Task.sleep(for: .milliseconds(50))
        }

        #expect(suggestions == ["fixture.json"])
        #expect(errors.isEmpty)
        #expect(!tab.downloads.isActive)
        let status = await tab.transferAction("downloads", params: [:])
        let expected = scenario == .cancel ? "cancelled" : "completed"
        #expect(status["completed"] as? Int == (scenario == .cancel ? 0 : 1))
        let message = try #require(status["message"] as? String)
        #expect(message.contains(expected))
        #expect(!message.contains("fixture") && !message.contains("chosen") && !message.contains(folder.path))

        let contents = try String(contentsOf: target, encoding: .utf8)
        #expect(contents == (scenario == .cancel ? "original" : payload))
    }

    @Test
    func agentTriggeredDownloadRequiresSavePanelEvenWhenAutoSaveIsEnabled() async throws {
        let payload = #"{"agent":true}"#
        let server = try await LocalHTTPServer(pages: ["/": "<title>Fixture</title><a href='/file'>Save</a>"])
        defer { server.stop() }
        server.setPage("/file", payload, headers: "Content-Disposition: attachment; filename=fixture.json")

        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        #expect(settings.autoSaveDownloads == true)
        let store = PCodeInspectorBrowserStore(projectPath: "/tmp/demo", settings: settings)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer {
            store.teardown()
            try? FileManager.default.removeItem(at: folder)
        }

        let tab = store.activeTab
        let list = PCodeBrowserDownloadList()
        tab.downloads.list = list
        tab.downloads.downloadsDirectory = { folder }
        tab.humanInputTracker = PCodeBrowserHumanInputTracker()
        var clock = Date()
        tab.downloads.now = { clock }
        let approvedTarget = folder.appendingPathComponent("approved.json")
        var panelCount = 0
        var panelMessages: [String] = []
        tab.downloads.chooseDestination = { panel, _ in
            panelCount += 1
            panelMessages.append(panel.message ?? "")
            return approvedTarget
        }
        tab.downloads.reportFailure = { Issue.record("Unexpected download error: \($0)") }

        // Load the page via agent RPC and click the download link via agent RPC.
        let baseURL = "http://127.0.0.1:\(server.port)/"
        let nav = await store.performRPCAction("navigate", params: ["url": baseURL])
        #expect(nav["ok"] as? Bool == true)
        _ = await store.performRPCAction("snapshot", params: [:])
        let click = await store.performRPCAction("click", params: ["ref": "@e1"])
        #expect(click["ok"] as? Bool == true)
        for _ in 0..<100 where panelCount == 0 || tab.downloads.isActive {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(panelCount == 1)
        #expect(panelMessages.first?.contains("agent") == true)
        #expect(try String(contentsOf: approvedTarget, encoding: .utf8) == payload)

        // Direct agent navigate to an attachment URL also requires save-panel approval.
        _ = await store.performRPCAction("navigate", params: ["url": "http://127.0.0.1:\(server.port)/file"])
        for _ in 0..<100 where panelCount < 2 || tab.downloads.isActive {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(panelCount == 2)
        #expect(try String(contentsOf: approvedTarget, encoding: .utf8) == payload)

        // Right after the agent action finishes (within cooldown, and on an agent-committed page),
        // even with a human gesture recorded, downloads must still use the save panel (H1).
        clock = clock.addingTimeInterval(1.0)
        tab.humanInputTracker.recordInput(for: tab.webView, at: clock)
        _ = try await tab.webView.callAsyncJavaScript("document.querySelector('a').click()", contentWorld: .page)
        for _ in 0..<100 where panelCount < 3 || tab.downloads.isActive {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(panelCount == 3)

        // Once the user navigates themselves, the cooldown expires, and they perform a recent
        // human gesture, downloads auto-save without a save panel.
        clock = clock.addingTimeInterval(10.0)
        tab.open(try #require(URL(string: baseURL)))
        for _ in 0..<100 where tab.webView.isLoading || tab.committedPageByAgent {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(!tab.committedPageByAgent)
        tab.humanInputTracker.recordInput(for: tab.webView, at: clock)
        _ = try await tab.webView.callAsyncJavaScript("document.querySelector('a').click()", contentWorld: .page)
        for _ in 0..<100 where list.items.count < 4 || tab.downloads.isActive {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(panelCount == 3)
        let autoSaved = folder.appendingPathComponent("fixture.json")
        #expect(try String(contentsOf: autoSaved, encoding: .utf8) == payload)
    }

    @Test
    func downloadWithoutHumanGestureUsesSavePanelEvenWhenAutoSaveEnabled() async throws {
        let payload = #"{"nogesture":true}"#
        let server = try await LocalHTTPServer(pages: ["/": "<title>Fixture</title><a href='/file'>Save</a>"])
        defer { server.stop() }
        server.setPage("/file", payload, headers: "Content-Disposition: attachment; filename=auto.json")

        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        #expect(settings.autoSaveDownloads == true)
        let tab = PCodeBrowserTab(dataStore: .nonPersistent(), settings: settings)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer {
            tab.teardown()
            try? FileManager.default.removeItem(at: folder)
        }
        tab.downloads.list = PCodeBrowserDownloadList()
        tab.downloads.downloadsDirectory = { folder }
        tab.humanInputTracker = PCodeBrowserHumanInputTracker()
        let chosen = folder.appendingPathComponent("prompted.json")
        var panelCount = 0
        tab.downloads.chooseDestination = { _, _ in
            panelCount += 1
            return chosen
        }
        tab.downloads.reportFailure = { Issue.record("Unexpected download error: \($0)") }

        let url = try #require(URL(string: "http://127.0.0.1:\(server.port)/"))
        tab.open(url)
        for _ in 0..<100 where tab.webView.isLoading || tab.webView.url == nil {
            try await Task.sleep(for: .milliseconds(50))
        }

        // Scripted download with no real human gesture must prompt instead of auto-saving.
        _ = try await tab.webView.callAsyncJavaScript("document.querySelector('a').click()", contentWorld: .page)
        for _ in 0..<100 where panelCount == 0 || tab.downloads.isActive {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(panelCount == 1)
        #expect(try String(contentsOf: chosen, encoding: .utf8) == payload)
    }

    @Test
    func autoSaveRateLimitSwitchesToSavePanelAfterThreePerSite() async throws {
        let payload = #"{"burst":true}"#
        let server = try await LocalHTTPServer(pages: ["/": "<title>Burst</title><a href='/file'>Save</a>"])
        defer { server.stop() }
        server.setPage("/file", payload, headers: "Content-Disposition: attachment; filename=burst.json")

        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let tab = PCodeBrowserTab(dataStore: .nonPersistent(), settings: settings)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer {
            tab.teardown()
            try? FileManager.default.removeItem(at: folder)
        }
        let list = PCodeBrowserDownloadList()
        tab.downloads.list = list
        tab.downloads.downloadsDirectory = { folder }
        tab.humanInputTracker = PCodeBrowserHumanInputTracker()
        var clock = Date()
        tab.downloads.now = { clock }
        var panelCount = 0
        tab.downloads.chooseDestination = { _, _ in
            panelCount += 1
            return folder.appendingPathComponent("fourth.json")
        }
        tab.downloads.reportFailure = { Issue.record("Unexpected download error: \($0)") }

        let url = try #require(URL(string: "http://127.0.0.1:\(server.port)/"))
        tab.open(url)
        for _ in 0..<100 where tab.webView.isLoading || tab.webView.url == nil {
            try await Task.sleep(for: .milliseconds(50))
        }

        // First 3 downloads within 10s with real human gestures auto-save.
        for index in 1...3 {
            clock = clock.addingTimeInterval(0.5)
            tab.humanInputTracker.recordInput(for: tab.webView, at: clock)
            _ = try await tab.webView.callAsyncJavaScript("document.querySelector('a').click()", contentWorld: .page)
            for _ in 0..<100 where list.items.count < index || tab.downloads.isActive {
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        #expect(panelCount == 0)

        // 4th download from the same site within 10s exceeds rate limit -> save panel.
        clock = clock.addingTimeInterval(0.5)
        tab.humanInputTracker.recordInput(for: tab.webView, at: clock)
        _ = try await tab.webView.callAsyncJavaScript("document.querySelector('a').click()", contentWorld: .page)
        for _ in 0..<100 where panelCount == 0 || tab.downloads.isActive {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(panelCount == 1)
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("fourth.json").path))
    }

    @Test
    func downloadFailureRecordsNonModalErrorOnDownloadListRow() async throws {
        let payload = #"{"fail":true}"#
        let server = try await LocalHTTPServer(pages: ["/": "<title>Fail</title><a href='/file'>Save</a>"])
        defer { server.stop() }
        server.setPage("/file", payload, headers: "Content-Disposition: attachment; filename=fail.json")

        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let tab = PCodeBrowserTab(dataStore: .nonPersistent(), settings: settings)
        defer { tab.teardown() }

        let list = PCodeBrowserDownloadList()
        tab.downloads.list = list
        tab.downloads.downloadsDirectory = { nil }
        tab.humanInputTracker = PCodeBrowserHumanInputTracker()
        var reportedErrors: [String] = []
        tab.downloads.reportFailure = { reportedErrors.append($0) }

        let url = try #require(URL(string: "http://127.0.0.1:\(server.port)/"))
        tab.open(url)
        for _ in 0..<100 where tab.webView.isLoading || tab.webView.url == nil {
            try await Task.sleep(for: .milliseconds(50))
        }

        tab.humanInputTracker.recordInput(for: tab.webView, at: tab.downloads.now())
        _ = try await tab.webView.callAsyncJavaScript("document.querySelector('a').click()", contentWorld: .page)
        for _ in 0..<100 where list.items.first?.state != .failed || tab.downloads.isActive {
            try await Task.sleep(for: .milliseconds(50))
        }

        let item = try #require(list.items.first)
        #expect(item.state == .failed)
        #expect(item.name == "fail.json")
        #expect(item.errorMessage?.contains("Downloads folder") == true)
        #expect(reportedErrors.count == 1)
    }

    @Test
    func autoSaveRateLimiterUsesInitiatingPageHostAcrossSubdomainRotation() {
        let limiter = PCodeBrowserAutoSaveRateLimiter(maxCount: 3, window: 10)
        let pageURL = URL(string: "https://evil.example/landing")!
        let base = Date()
        for index in 1...3 {
            let key = PCodeBrowserAutoSaveRateLimiter.siteKey(
                responseURL: URL(string: "https://dl\(index).cdn.example/file.bin"),
                pageURL: pageURL
            )
            #expect(key == "evil.example")
            #expect(limiter.recordIfAllowed(site: key, now: base.addingTimeInterval(Double(index) * 0.1)))
        }
        let fourthKey = PCodeBrowserAutoSaveRateLimiter.siteKey(
            responseURL: URL(string: "https://dl4.cdn.example/file.bin"),
            pageURL: pageURL
        )
        #expect(fourthKey == "evil.example")
        #expect(!limiter.recordIfAllowed(site: fourthKey, now: base.addingTimeInterval(0.4)))
    }
}
