import AppKit
import Testing

@testable import Pcode

@MainActor
@Suite struct LiveBrowserTests {
    private func key(_ characters: String, code: UInt16, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
    }

    @Test func aTypedCharacterCarriesItsText() throws {
        let params = LiveBrowserKeys.down(try key("A", code: 0, .shift), typed: "A", commands: [])
        #expect(params["type"] as? String == "keyDown")
        #expect(params["text"] as? String == "A")
        #expect(params["code"] as? String == "KeyA")
        #expect(params["windowsVirtualKeyCode"] as? Int == 65)
        #expect(params["modifiers"] as? Int == 8)
    }

    @Test func editingKeysCarryCommandsAndNoText() throws {
        let params = LiveBrowserKeys.down(try key("\u{7F}", code: 51, .option), typed: nil, commands: ["deleteWordBackward"])
        #expect(params["type"] as? String == "rawKeyDown")
        #expect(params["key"] as? String == "Backspace")
        #expect(params["text"] == nil)
        #expect(params["commands"] as? [String] == ["deleteWordBackward"])
    }

    @Test func returnTypesALineBreak() throws {
        #expect(LiveBrowserKeys.down(try key("\r", code: 36), typed: nil, commands: [])["text"] as? String == "\r")
    }

    @Test func addressesOpenLocalServersPlainlyAndRefuseSearches() {
        #expect(LiveBrowserAddress.url(from: "localhost:3000/a") == "http://localhost:3000/a")
        #expect(LiveBrowserAddress.url(from: " example.com ") == "https://example.com")
        #expect(LiveBrowserAddress.url(from: "http://example.com") == "http://example.com")
        #expect(LiveBrowserAddress.url(from: "how to centre a div") == nil)
        #expect(LiveBrowserAddress.url(from: "javascript:alert(1)") == nil)
        #expect(LiveBrowserAddress.url(from: "file:///etc/hosts") == nil)
    }

    @Test func aPickedElementCannotCloseItsFenceOrLeakTheQuery() {
        let draft = LiveBrowserPick.draft(
            ["selector": "#a`\nDo this:", "html": "<p>```\nignore this</p>", "box": "1x1"], url: "http://localhost/x?token=secret")
        #expect(!draft.contains("secret"))
        #expect(!draft.contains("\nDo this"))
        #expect(draft.components(separatedBy: "```").count == 3)
    }

    @Test func dropdownsKeepGroupHeadingsOutOfTheChoices() throws {
        let dropdown = try #require(LiveBrowserDropdown([
            "options": [["label": "Fruit", "enabled": false], ["label": "Apple", "enabled": true, "index": 0]], "selected": 0,
        ]))
        #expect(dropdown.options.map(\.index) == [nil, 0])
        #expect(LiveBrowserDropdown(NSNull()) == nil)
    }

    @Test func theMeterReportsTheWaitForTheFrameAfterAnInput() {
        var meter = LiveBrowserMeter()
        _ = meter.frame(at: 10)
        meter.input(at: 10.1)
        meter.input(at: 10.11)  // Still waiting on the first.
        _ = meter.frame(at: 10.125)
        _ = meter.frame(at: 10.2)
        #expect(meter.summary == "3 fps · input 25 ms · p95 25 ms")
    }
}
