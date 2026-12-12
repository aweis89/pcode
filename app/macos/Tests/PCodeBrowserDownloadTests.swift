import AppKit
import Testing
import WebKit
@testable import Ghostty

@MainActor
struct PCodeBrowserDownloadTests {
    @Test
    func savePanelRejectsExistingPathsAndDetachedPrompts() async {
        let downloads = PCodeBrowserDownloads()
        let panel = NSSavePanel()
        #expect(throws: CocoaError.self) {
            try downloads.panel(panel, validate: FileManager.default.temporaryDirectory)
        }
        let choice = await downloads.chooseDestination(panel, nil)
        #expect(choice == nil)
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

    enum Scenario: CaseIterable { case blob, attachment, popup, cancel, collision }

    @Test(arguments: Scenario.allCases)
    func download(_ scenario: Scenario) async throws {
        let payload = #"{"fixture":true}"#
        let server = try await LocalHTTPServer(pages: ["/": "<title>Fixture</title><a href='/file'>Save</a>"])
        defer { server.stop() }
        // A renderable response must still download when marked as an attachment.
        server.setPage("/file", payload, headers: "Content-Disposition: attachment; filename=fixture.json")
        let tab = PCodeBrowserTab(dataStore: .nonPersistent())
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer {
            tab.teardown()
            try? FileManager.default.removeItem(at: folder)
        }
        let target = folder.appendingPathComponent("chosen.json")
        if scenario == .collision { try Data("original".utf8).write(to: target) }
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
        let script = scenario == .attachment ? "document.querySelector('a').click()" : """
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
        _ = try await view.callAsyncJavaScript(script, contentWorld: .page)
        for _ in 0..<100 where suggestions.isEmpty || tab.downloads.isActive {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(suggestions.count == 1)
        #expect(suggestions.first?.hasPrefix("fixture.json") == true)
        #expect(view.url == url)
        #expect(!tab.downloads.isActive)
        #expect(errors.count == (scenario == .collision ? 1 : 0))
        let status = await tab.transferAction("downloads", params: [:])
        let expected = scenario == .collision ? "failed" : scenario == .cancel ? "cancelled" : "completed"
        #expect(status["completed"] as? Int == (expected == "completed" ? 1 : 0))
        let message = try #require(status["message"] as? String)
        #expect(message.contains(expected))
        #expect(!message.contains("fixture") && !message.contains("chosen") && !message.contains(folder.path))
        #expect(PCodeBrowserDownloads().status()["completed"] as? Int == 0)
        if scenario == .cancel {
            #expect(!FileManager.default.fileExists(atPath: target.path))
        } else {
            let contents = try String(contentsOf: target, encoding: .utf8)
            #expect(contents == (scenario == .collision ? "original" : payload))
        }
    }
}
