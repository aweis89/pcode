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
        tab.downloads.chooseDestination = { panel, _ in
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
        if scenario == .cancel {
            #expect(!FileManager.default.fileExists(atPath: target.path))
        } else {
            let contents = try String(contentsOf: target, encoding: .utf8)
            #expect(contents == (scenario == .collision ? "original" : payload))
        }
    }
}
