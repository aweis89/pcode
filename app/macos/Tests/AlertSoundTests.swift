import AppKit
import Testing
@testable import Pcode

@MainActor struct AlertSoundTests {
    @Test func onlyAppsNobodyIsUsingAreMuted() {
        #expect(AlertSound.isUnattended(["PCODE_BACKGROUND_LAUNCH": "1"]))
        #expect(AlertSound.isUnattended(["XCTestConfigurationFilePath": "/tmp/x"]))
        #expect(!AlertSound.isUnattended(["GHOSTTY_DEBUG_SOCKET": "/tmp/x.sock"]))
        #expect(!AlertSound.isUnattended([:]))
    }

    /// The tests' own host is unattended, so its launch must have muted it.
    @Test func theTestHostIsMuted() {
        #expect(AlertSound.isMuted)
    }
}
