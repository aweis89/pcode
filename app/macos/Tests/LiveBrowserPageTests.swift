import AppKit
import Testing

@testable import Pcode

private let chromePath = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"

/// The live browser's controls and clipboard in a real hidden Chrome, where there is one.
@MainActor
@Suite(.serialized, .enabled(if: FileManager.default.isExecutableFile(atPath: chromePath)))
struct LiveBrowserPageTests {
    private static let html = """
        <body style="margin:0;height:3000px"><style>* { position:absolute; margin:0 } iframe { border:5px solid }</style>
        <input id=text style="left:0;top:0;width:200px;height:30px">
        <input id=day type=date value=2026-03-04 min=2026-01-01 style="left:0;top:40px;width:200px;height:30px">
        <div id=host style="left:0;top:80px;width:100px;height:30px"></div>
        <iframe srcdoc="<select id=s style='position:absolute;left:0;top:0;width:90px;height:28px'><option>a<option>b</select>"
          style="left:300px;top:0;width:200px;height:100px"></iframe>
        <a id=link href="https://example.com/x" style="left:0;top:120px">a link</a>
        <button id=copy style="left:0;top:160px;width:90px;height:30px" onclick="navigator.clipboard.writeText('from button')">Copy</button>
        <script>
          window.log = [];
          host.attachShadow({ mode: 'closed' }).innerHTML =
            '<select style="width:90px;height:28px;position:absolute"><option>c<option>d</select>';
          addEventListener('paste', e => log.push([e.isTrusted, e.clipboardData.getData('text/plain'), e.clipboardData.files.length]));
          for (const type of ['input', 'change']) day.addEventListener(type, () => log.push([type, day.value]));
        </script>
        """

    /// Runs `body` with the page above open in a Chrome of its own.
    private func withPage(_ body: (LiveBrowserSocket, LiveBrowserFrames, Heard) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("live-page-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("page.html")
        try Self.html.write(to: file, atomically: true, encoding: .utf8)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: chromePath)
        process.arguments = [
            "--headless=new", "--remote-debugging-port=0", "--user-data-dir=\(folder.path)/profile", "--no-first-run",
            "--no-default-browser-check", "--host-resolver-rules=MAP * ~NOTFOUND , EXCLUDE 127.0.0.1", "about:blank",
        ]
        (process.standardOutput, process.standardError) = (FileHandle.nullDevice, FileHandle.nullDevice)
        try process.run()
        defer {
            process.terminate()
            process.waitUntilExit()
            try? FileManager.default.removeItem(at: folder)
        }
        var port: String?
        for _ in 0..<150 where port == nil {
            try await Task.sleep(for: .milliseconds(100))
            port = (try? String(contentsOf: folder.appendingPathComponent("profile/DevToolsActivePort"), encoding: .utf8))?
                .split(separator: "\n").first.map(String.init)
        }
        let opened = try #require(port)
        let list = try #require(URL(string: "http://127.0.0.1:\(opened)/json/list"))
        let targets = try JSONSerialization.jsonObject(with: await URLSession.shared.data(from: list).0) as? [[String: Any]]
        let address = targets?.first { $0["type"] as? String == "page" }?["webSocketDebuggerUrl"] as? String
        let heard = Heard()
        var listen: (String?) -> Void = { _ in }
        let page = LiveBrowserSocket(url: try #require(URL(string: address ?? "")), label: "test") { message in
            if message["method"] as? String == "Runtime.bindingCalled" {
                heard.payloads.append((message["params"] as? [String: Any])?["payload"] as? String ?? "")
            }
            if message["method"] as? String == "Page.frameNavigated" {
                let session = message["sessionId"] as? String
                DispatchQueue.main.async { listen(session) }
            }
        } onClose: {}
        page.open()
        defer { page.close() }
        let frames = LiveBrowserFrames(page: page)
        frames.prepare()
        listen = { frames.listen($0) }
        _ = await page.ask("Emulation.setFocusEmulationEnabled", ["enabled": true])
        _ = await page.ask("Page.navigate", ["url": file.absoluteString], seconds: 10)
        for _ in 0..<100 {
            if await frames.evaluate("document.readyState === 'complete' && frames[0]?.document.querySelector('select') != null") as? Bool == true { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        try await body(page, frames, heard)
    }

    private final class Heard: @unchecked Sendable { var payloads: [String] = [] }

    private func click(_ page: LiveBrowserSocket, _ x: Int, _ y: Int, _ button: String = "left") async {
        for type in ["mousePressed", "mouseReleased"] {
            _ = await page.ask("Input.dispatchMouseEvent", ["type": type, "x": x, "y": y, "button": button, "clickCount": 1])
        }
    }

    @Test func dropdownsAreFoundAndSetInFramesAndWebComponentsWhereverThePageIsScrolled() async throws {
        try await withPage { _, frames, _ in
            for (scroll, y) in [(0, 20), (12, 8)] {
                _ = await frames.evaluate("scrollTo(0, \(scroll))")
                let inFrame = try #require(await frames.element(at: CGPoint(x: 330, y: y)))
                guard case .dropdown(let options) = LiveBrowserControl(await frames.run(LiveBrowserControl.find, on: inFrame)) else {
                    Issue.record("no dropdown in the frame, scrolled by \(scroll)")
                    return
                }
                #expect(options.options.map(\.label) == ["a", "b"])
                _ = await frames.run(LiveBrowserControl.choose, on: inFrame, [1])
                #expect(await frames.evaluate("frames[0].document.querySelector('select').value") as? String == "b")
            }
            _ = await frames.evaluate("scrollTo(0, 0)")
            let inShadow = try #require(await frames.element(at: CGPoint(x: 20, y: 95)))
            guard case .dropdown(let options) = LiveBrowserControl(await frames.run(LiveBrowserControl.find, on: inShadow)) else {
                Issue.record("no dropdown in the closed shadow root")
                return
            }
            #expect(options.options.map(\.label) == ["c", "d"])
        }
    }

    @Test func aDateOpensFromBesideItsTextAndThePageHearsWhatIsPicked() async throws {
        try await withPage { _, frames, _ in
            let text = try #require(await frames.element(at: CGPoint(x: 15, y: 55)))
            #expect(LiveBrowserControl(await frames.run(LiveBrowserControl.find, on: text)) == nil)
            let icon = try #require(await frames.element(at: CGPoint(x: 192, y: 55)))
            guard case .date(let date) = LiveBrowserControl(await frames.run(LiveBrowserControl.find, on: icon)) else {
                Issue.record("no date under the icon")
                return
            }
            #expect(date.text(date.value) == "2026-03-04")
            #expect(date.text(date.range.lowerBound) == "2026-01-01")
            _ = await frames.run(LiveBrowserControl.set, on: icon, ["2026-05-06"])
            #expect(await frames.evaluate("JSON.stringify(log)") as? String == #"[["input","2026-05-06"],["change","2026-05-06"]]"#)
        }
    }

    @Test func pastesAreRealAndLeaveNothingBehind() async throws {
        try await withPage { page, frames, _ in
            await click(page, 20, 15)
            let picture = try #require(Data(base64Encoded:
                "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="))
            for content in [LiveBrowserClipboard.Content.text("it's\n\"mine\" \u{2028}"), .png(picture), .text("")] {
                #expect(await frames.setClipboard(content) == true)
                await frames.edit(.paste)
            }
            #expect(await frames.evaluate("JSON.stringify(log)") as? String
                == "[[true,\"it's\\n\\\"mine\\\" \u{2028}\",0],[true,\"\",1],[true,\"\",0]]")
        }
    }

    @Test func theClipboardIsWipedEvenWhileThePageIsFrozen() async throws {
        try await withPage { page, frames, _ in
            await click(page, 20, 15)
            _ = await frames.evaluate("addEventListener('paste', () => alert('frozen'), { once: true })")
            #expect(await frames.setClipboard(.text("secret")) == true)
            await frames.edit(.paste)
            #expect(await LiveBrowserFrames.wipeClipboard(page))
            _ = await page.ask("Page.handleJavaScriptDialog", ["accept": true])
            _ = await frames.evaluate("log.length = 0")
            await frames.edit(.paste)
            #expect(await frames.evaluate("JSON.stringify(log)") as? String == #"[[true,"",0]]"#)
        }
    }

    @Test func aPageCanLieAboutItsScrollingWithoutHarm() async throws {
        #expect(LiveBrowserFrames.whole(-3.5) == -4)
        #expect(LiveBrowserFrames.whole(1e300) == nil)
        #expect(LiveBrowserFrames.whole(.nan) == nil)
        try await withPage { _, frames, _ in
            _ = await frames.evaluate("window.scrollX = 1e300")
            #expect(await frames.element(at: CGPoint(x: 20, y: 15)) == nil)
        }
    }

    @Test func whatIsCopiedInThePageIsHeard() async throws {
        try await withPage { page, frames, heard in
            await click(page, 20, 175)
            await click(page, 20, 15)
            _ = await frames.evaluate("text.value = 'typed'; text.select()")
            await frames.edit(.copy)
            _ = await frames.evaluate("""
                addEventListener('copy', e => { e.clipboardData.setData('text/plain', 'its own'); e.preventDefault(); e.stopPropagation(); }, true)
                """)
            await frames.edit(.copy)
            try await Task.sleep(for: .milliseconds(300))
            #expect(heard.payloads.compactMap(LiveBrowserClipboard.copied) == [.text("from button"), .text("typed"), .text("its own")])
            #expect(await frames.evaluate("typeof \(LiveBrowserClipboard.binding)") as? String == "undefined")
        }
    }

    @Test func aRightClickOffersTheLinkUnlessThePageHasItsOwnMenu() async throws {
        try await withPage { page, frames, _ in
            for own in [false, true] {
                if own { _ = await frames.evaluate("addEventListener('contextmenu', e => e.preventDefault())") }
                let element = try #require(await frames.element(at: CGPoint(x: 10, y: 130)))
                let asked = try #require(await frames.make(LiveBrowserControl.expectMenu, on: element))
                await click(page, 10, 130, "right")
                let menu = LiveBrowserMenu(await frames.run(LiveBrowserControl.menu, on: asked))
                #expect(menu?.link?.absoluteString == (own ? nil : "https://example.com/x"))
            }
        }
    }

    @Test func findingGoesRoundThePageAndSaysWhenThereIsNothing() async throws {
        try await withPage { _, frames, _ in
            let found = { text in await frames.evaluate(LiveBrowserFind.script(text, backwards: false, fromHere: true)) as? Bool }
            #expect(await found("a link") == true)
            #expect(await found("a link") == true)
            #expect(await found("nowhere") == false)
        }
    }
}
