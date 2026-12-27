import AppKit
import CoreImage
import os
import Testing
@testable import Pcode

@MainActor
struct PhoneAccessTests {
    private nonisolated static func output(_ text: String, status: Int32 = 0) -> CLIOutput {
        CLIOutput(stdout: text, stderr: "", status: status)
    }

    @Test func readsWhatPcodeSaysBelowALoginShellsNoise() async {
        let store = PhoneAccessStore { arguments in
            #expect(arguments == ["mobile", "status"])
            return Self.output("""
                Welcome!
                {"enabled": true, "running": true, "network": "Tailscale", "error": "", "reach": \
                {"ready": false, "url": "", "detail": "Tailscale is off.", "fix_title": "Open Tailscale", \
                "fix_target": "/Applications/Tailscale.app"}}
                """)
        }
        await store.refresh()
        #expect(store.access?.enabled == true && store.access?.reach.ready == false)
        #expect(store.access?.reach.fixTitle == "Open Tailscale")
        #expect(store.failure == nil && store.running == nil)
    }

    @Test func aFailureIsShownAndNoCodeIsLeftUp() async {
        let store = PhoneAccessStore { arguments in
            arguments.last == "link"
                ? Self.output(#"{"link": "pcode://connect?token=t", "error": ""}"#)
                : Self.output("", status: 1)
        }
        await store.showCode()
        #expect(store.link == "pcode://connect?token=t")
        await store.reset()
        #expect(store.link == nil && store.failure != nil)
    }

    @Test func theCodeReadsBackAsTheLink() throws {
        let link = "pcode://connect?name=Mac&url=ws%3A%2F%2Fa.example.ts.net%3A8790&token="
            + String(repeating: "x", count: 43)
        let image = try #require(PhoneSettingsPane.code(for: link))
        let large = NSImage(size: NSSize(width: 440, height: 440), flipped: false) { rect in
            NSGraphicsContext.current?.imageInterpolation = .none
            NSColor.white.setFill()
            rect.fill()
            image.draw(in: rect.insetBy(dx: 40, dy: 40))
            return true
        }
        let data = try #require(large.tiffRepresentation)
        let detector = try #require(CIDetector(ofType: CIDetectorTypeQRCode, context: nil))
        let found = detector.features(in: try #require(CIImage(data: data)))
        #expect((found.first as? CIQRCodeFeature)?.messageString == link)
    }

    @Test func saysWhetherAPhoneIsConnectedAndElseWhenOneWas() throws {
        func detail(_ json: String) throws -> String {
            try JSONDecoder().decode(PhoneAccess.self, from: Data("""
                {"enabled": true, "running": true, "network": "N", "error": "", "reach": \
                {"ready": true, "detail": "", "fix_title": "", "fix_target": ""}\(json)}
                """.utf8)).phonesDetail(now: Date(timeIntervalSince1970: 10_000))
        }
        #expect(try detail(#", "phones": 1, "phone_last_seen": 9990"#) == "1 connected now")
        #expect(try detail(#", "phones": 0, "phone_last_seen": 9990"#) == "Last seen just now")
        #expect(try detail(#", "phones": 0, "phone_last_seen": 2800"#) == "Last seen 2 hours ago")
        #expect(try detail(#", "phones": 0, "phone_last_seen": 0"#) == "None has connected yet")
    }

    @Test func lookingAgainKeepsWhatAnActionSaidWentWrong() async {
        func state(_ detail: String, ready: Bool = false, error: String = "") -> CLIOutput {
            Self.output("""
                {"enabled": true, "running": true, "network": "N", "error": "\(error)", "phones": 0, "reach": \
                {"ready": \(ready), "detail": "\(detail)", "fix_title": "", "fix_target": ""}}
                """)
        }
        let failed = state("The port is taken.", error: "It did not start.")
        let vague = state("Not open yet."), fine = state("Connected.", ready: true)
        let isFixed = OSAllocatedUnfairLock(initialState: false)
        let store = PhoneAccessStore { arguments in
            if arguments.last == "on" { return failed }
            return isFixed.withLock { $0 } ? fine : vague
        }
        await store.setEnabled(true)
        await store.poll()
        #expect(store.failure == "It did not start." && store.access?.reach.detail == "The port is taken.")
        isFixed.withLock { $0 = true }
        await store.poll()
        #expect(store.access?.reach.ready == true)
    }

    @Test func aFixIsAnAppOrAPage() {
        #expect(PhoneSettingsPane.target("/Applications/X.app")?.isFileURL == true)
        #expect(PhoneSettingsPane.target("https://example.com")?.scheme == "https")
        #expect(PhoneSettingsPane.target("") == nil)
    }
}
