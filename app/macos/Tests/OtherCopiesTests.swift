import Foundation
import Testing
@testable import Pcode

@MainActor struct OtherCopiesTests {
    @Test func theQuestionCountsTheCopies() {
        #expect(OtherCopies.question(count: 1).title == "Replace the Pcode that's already open?")
        #expect(OtherCopies.question(count: 3).title == "Replace the 3 copies of Pcode already open?")
        #expect(OtherCopies.question(count: 1).keep == "Keep Both")
        #expect(OtherCopies.question(count: 3).keep == "Keep All")
        #expect(OtherCopies.question(count: 3).details.contains("the other copies close"))
        #expect(OtherCopies.question(count: 1).details.contains("unsaved file edits there are lost"))
    }

    @Test func waitsForAProcessToExit() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        try process.run()
        let pid = process.processIdentifier
        #expect(!OtherCopies.waitUntil(0.1) { OtherCopies.hasExited(pid) })
        process.terminate()
        #expect(OtherCopies.waitUntil(10) { OtherCopies.hasExited(pid) })
    }
}
