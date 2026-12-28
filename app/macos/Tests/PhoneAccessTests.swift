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

    private nonisolated static func state(codes: [String], devices: String = "") -> CLIOutput {
        output("""
            {"enabled": true, "running": true, "network": "N", "error": "", "phones": 0, "reach": \
            {"ready": true, "detail": "", "fix_title": "", "fix_target": ""}, \
            "codes": \(codes), "devices": [\(devices)]}
            """)
    }

    @Test func aCodeGoesOnceAPhoneUsedItAndIsReplacedBeforeItExpires() async {
        struct Mac { var codes: [String] = [], devices = "", made = 0, lifetime = 600.0 }
        let mac = OSAllocatedUnfairLock(initialState: Mac())
        let store = PhoneAccessStore { arguments in
            mac.withLock { mac in
                guard arguments.last == "link" else { return Self.state(codes: mac.codes, devices: mac.devices) }
                mac.made += 1
                mac.codes = ["c\(mac.made)"]
                let expires = Date.now.timeIntervalSince1970 + mac.lifetime
                return Self.output(
                    #"{"link": "pcode://\#(mac.made)", "code": "c\#(mac.made)", "expires": \#(expires), "error": ""}"#)
            }
        }
        mac.withLock { $0.lifetime = 10 }
        await store.showCode()
        mac.withLock { $0.lifetime = 600 }
        await store.poll()
        #expect(store.link == "pcode://2" && !store.didConnect)
        await store.poll()
        #expect(store.link == "pcode://2")
        // Gone, and no new phone: it was reset, say.
        mac.withLock { $0.codes = [] }
        await store.poll()
        #expect(store.link == nil && !store.didConnect)
        await store.showCode()
        #expect(store.link == "pcode://3")
        mac.withLock {
            $0.codes = []
            $0.devices = #"{"id": "a", "name": "iPhone", "added": 1, "last_seen": 1, "connected": true}"#
        }
        await store.poll()
        #expect(store.link == nil && store.didConnect)
        await store.showCode()
        #expect(store.link == "pcode://4" && !store.didConnect)
    }

    @Test func eachPhoneIsListedAndRemovedByItsID() async throws {
        let ran = OSAllocatedUnfairLock(initialState: [[String]]())
        let store = PhoneAccessStore { arguments in
            ran.withLock { $0.append(arguments) }
            return Self.state(codes: [], devices: """
                {"id": "old", "name": "", "added": 0, "last_seen": 0, "connected": false}, \
                {"id": "a1", "name": "iPhone", "added": 5000, "last_seen": 2800, "connected": false}, \
                {"id": "b2", "name": "iPhone 2", "added": 5000, "last_seen": 9000, "connected": true}
                """)
        }
        await store.refresh()
        let devices = try #require(store.access?.devices)
        let now = Date(timeIntervalSince1970: 10_000)
        #expect(devices.map(\.title) == ["Phones connected before this update", "iPhone", "iPhone 2"])
        #expect(devices[0].detail(now: now).hasPrefix("Not connected yet"))
        #expect(devices[1].detail(now: now).hasPrefix("Last seen 2 hours ago · Added "))
        #expect(devices[2].detail(now: now).hasPrefix("Connected now · Added "))
        await store.remove(devices[1])
        #expect(ran.withLock { $0.last } == ["mobile", "remove", "a1"])
    }
}
