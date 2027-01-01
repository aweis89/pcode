import Foundation
import Testing

@testable import PcodeMobile

struct SideThreadTests {
    @Test func decodesHelloAsidesCapabilityAndSideMessages() throws {
        let helloData = Data(#"{"type":"hello","version":2,"asides":true}"#.utf8)
        let hello = try JSONDecoder().decode(ServerMessage.self, from: helloData)
        guard case .hello(let version, _, _, _, _, _, _, _, _, _, _, _, _, let asides, _) = hello else {
            Issue.record("Expected hello")
            return
        }
        #expect(version == 2)
        #expect(asides)

        let listJSON = #"""
        {"type":"asides","session":"s1","asides":[
          {"id":"a1","question":"Why?","model":"claude:claude-sonnet-5","effort":"high",
           "status":"answered","answer":"Because.","thread":"a1","read":false,"recorded":true,"elapsed":2.5}
        ]}
        """#
        let listMsg = try JSONDecoder().decode(ServerMessage.self, from: Data(listJSON.utf8))
        var transcript = Transcript(session: "s1")
        transcript.apply(listMsg)
        #expect(transcript.hasAsideSync)
        #expect(transcript.asides.count == 1)
        #expect(transcript.unreadSideCount == 1)
        #expect(transcript.runningSideCount == 0)

        let deltaJSON = #"{"type":"aside_appended","session":"s1","id":"a1","text":" More."}"#
        let deltaMsg = try JSONDecoder().decode(ServerMessage.self, from: Data(deltaJSON.utf8))
        transcript.apply(deltaMsg)
        #expect(transcript.asides[0].answer == "Because. More.")

        let doneJSON = #"{"type":"done","tag":"t1","error":"","thread":"a2"}"#
        let doneMsg = try JSONDecoder().decode(ServerMessage.self, from: Data(doneJSON.utf8))
        guard case .done(_, let error, _, _, _, _, _, _, _, _, _, _, _, let thread) = doneMsg else {
            Issue.record("Expected done")
            return
        }
        #expect(error.isEmpty)
        #expect(thread == "a2")
    }

    @Test func threadSummariesLatestAndCyclingMatchMacOrder() {
        let a1 = SideAside(id: "a1", question: "First", status: "answered", answer: "One", thread: "a1", read: true)
        let a2 = SideAside(id: "a2", question: "Second", status: "answered", answer: "Two", thread: "a2", read: false)
        let a3 = SideAside(id: "a3", question: "Follow-up", status: "running", answer: "", thread: "a1", read: false)
        let all = [a1, a2, a3]

        let summaries = SideAside.summaries(from: all)
        // Newest thread first: a2 started after a1.
        #expect(summaries.map(\.id) == ["a2", "a1"])
        #expect(summaries[0].hasUnread)
        #expect(summaries[1].isRunning)
        #expect(summaries[1].followUpCount == 1)

        // Latest prefers unread settled thread.
        #expect(SideAside.latestThread(from: all) == "a2")

        // Cycling wraps newest-first.
        #expect(SideAside.nextThread(after: "a2", in: all) == "a1")
        #expect(SideAside.nextThread(after: "a1", in: all) == "a2")
        #expect(SideAside.nextThread(after: "", in: all) == "a2")
    }

    @MainActor
    @Test func gatewayTracksSideReadyNoticeAndReadClearing() {
        let gateway = Gateway()
        gateway.receive(.hello(version: Gateway.version, asides: true))
        #expect(gateway.hasAsides)

        gateway.show("s1")
        gateway.receive(.transcript(session: "s1", rows: [], truncated: false))
        gateway.receive(.asides(session: "s1", [
            SideAside(id: "a1", question: "Q", status: "running", answer: "", thread: "a1", read: false)
        ]))
        #expect(gateway.sideReadyNotice == nil)

        gateway.receive(.asideChanged(session: "s1", SideAside(
            id: "a1", question: "Q", status: "answered", answer: "Done", thread: "a1", read: false
        )))
        #expect(gateway.sideReadyNotice?.thread == "a1")
        #expect(gateway.transcript?.unreadSideCount == 1)

        gateway.markSideThreadRead("a1", in: "s1")
        #expect(gateway.sideReadyNotice == nil)
        #expect(gateway.transcript?.unreadSideCount == 0)

        gateway.forget()
        #expect(!gateway.hasAsides)
        #expect(gateway.sideReadyNotice == nil)
    }

    @Test func cancelledAsideWithPartialTextIsNotSettledAnswer() {
        let stopped = SideAside(
            id: "a1", question: "Q", status: "cancelled", answer: "Partial text", thread: "a1", replied: false)
        #expect(!stopped.hasSettledAnswer)
        let answered = SideAside(
            id: "a2", question: "Q", status: "answered", answer: "Complete", thread: "a1", replied: true)
        #expect(answered.hasSettledAnswer)
    }
}
