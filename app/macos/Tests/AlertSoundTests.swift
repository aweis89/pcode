import AppKit
import Testing
@testable import Pcode

@MainActor struct AlertSoundTests {
    private final class Taker: NSResponder {
        var taken: [String] = []
        @objc func takeThis(_ sender: Any?) { taken.append("command") }
        override func insertText(_ insertString: Any) { taken.append("\(insertString)") }
    }

    @Test func onlyAppsNobodyIsUsingAreMuted() {
        #expect(AlertSound.isUnattended(["PCODE_BACKGROUND_LAUNCH": "1"]))
        #expect(AlertSound.isUnattended(["XCTestConfigurationFilePath": "/tmp/x"]))
        #expect(!AlertSound.isUnattended(["GHOSTTY_DEBUG_SOCKET": "/tmp/x.sock"]))
        #expect(!AlertSound.isUnattended([:]))
    }

    /// The tests' own host is muted at launch; what a responder further up takes must still reach it.
    @Test func aMutedAppStillPassesCommandsUpTheChain() {
        #expect(AlertSound.isUnattended)
        let first = NSResponder(), last = Taker()
        first.nextResponder = last
        first.doCommand(by: #selector(Taker.takeThis(_:)))
        first.insertText("a")
        #expect(last.taken == ["command", "a"])
    }
}
