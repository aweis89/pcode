import Foundation
import Testing
@testable import PcodeMobile

/// When an open session counts as read, and when its failure leaves Needs You. The messages
/// of a Mac go straight to the gateway: with no socket, what it sends goes nowhere, and a
/// change stays pending until `disconnect`.
@MainActor
struct ReadingTests {
    private static let transcript = ServerMessage.transcript(session: "s1", rows: [], truncated: false)

    private func session(
        _ group: String, id: String = "s1", state: String = "idle", mark: String = "2:complete"
    ) -> Session {
        Session(
            id: id, title: id, project: "pcode", model: "", state: state, unseen: group == "unread",
            updated: 100, host: nil, group: group, mark: mark)
    }

    private func failed(_ mark: String = "1:failed:100") -> Session { session("needs", state: "failed", mark: mark) }

    private func gateway(listing sessions: [Session], syncsRead: Bool = true) throws -> Gateway {
        let suite = "test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        let gateway = Gateway(machines: Machines(defaults: defaults), defaults: defaults, phoneKey: { nil })
        gateway.receive(.hello(version: Gateway.version, readSync: syncsRead))
        gateway.receive(.sessions(sessions))
        return gateway
    }

    private func show(on gateway: Gateway) {
        gateway.open("s1")
        gateway.receive(Self.transcript)
    }

    /// Well within the dwell, and well past it.
    private func glance() async throws { try await Task.sleep(for: .seconds(Gateway.readDwell * 0.3)) }
    private func dwell() async throws { try await Task.sleep(for: .seconds(Gateway.readDwell * 1.6)) }
    /// What the dwell leads to, however late: other suites can hold up the main actor.
    private func becomes(_ isSo: () -> Bool) async throws {
        for _ in 0..<500 where !isSo() { try await Task.sleep(for: .milliseconds(20)) }
        #expect(isSo())
    }

    @Test(arguments: [true, false]) func aSessionIsReadOnceItWasOnScreenForAWhile(syncsRead: Bool) async throws {
        let unread = session("unread")
        let gateway = try gateway(listing: [unread], syncsRead: syncsRead)
        defer { gateway.disconnect() }
        show(on: gateway)
        try await glance()
        #expect(gateway.isUnread(unread))
        try await becomes { !gateway.isUnread(unread) }
    }

    @Test func passingASessionDoesNotReadIt() async throws {
        let unread = session("unread")
        let gateway = try gateway(listing: [unread, session("read", id: "s2")])
        defer { gateway.disconnect() }
        show(on: gateway)
        try await glance()
        // Beside the list, the next one opens before the screen of this one goes away.
        gateway.open("s2")
        gateway.close("s1")
        try await dwell()
        #expect(gateway.isUnread(unread))
    }

    @Test func aSessionStillLoadingIsNotRead() async throws {
        let unread = session("unread")
        let gateway = try gateway(listing: [unread])
        defer { gateway.disconnect() }
        gateway.open("s1")
        try await dwell()
        #expect(gateway.isUnread(unread))
    }

    @Test func theWaitStartsOverWhenTheAppIsInFrontAgain() async throws {
        let unread = session("unread")
        let gateway = try gateway(listing: [unread])
        defer { gateway.disconnect() }
        show(on: gateway)
        gateway.isActive = false
        try await dwell()
        #expect(gateway.isUnread(unread))
        gateway.isActive = true
        #expect(gateway.isUnread(unread))
        try await becomes { !gateway.isUnread(unread) }
    }

    @Test func aDroppedConnectionStopsTheWait() async throws {
        let unread = session("unread")
        let gateway = try gateway(listing: [unread])
        defer { gateway.disconnect() }
        show(on: gateway)
        gateway.disconnect()
        try await dwell()
        #expect(gateway.isUnread(unread))
        // Back, but the conversation isn't yet.
        gateway.receive(.hello(version: Gateway.version, readSync: true))
        gateway.receive(.sessions([unread]))
        try await dwell()
        #expect(gateway.isUnread(unread))
        gateway.receive(Self.transcript)
        try await becomes { !gateway.isUnread(unread) }
    }

    @Test func aListThatComesAgainDoesNotRestartTheWait() async throws {
        let unread = session("unread")
        let gateway = try gateway(listing: [unread])
        defer { gateway.disconnect() }
        show(on: gateway)
        for _ in 0..<8 {
            try await Task.sleep(for: .seconds(Gateway.readDwell * 0.2))
            gateway.receive(.sessions([unread]))
        }
        #expect(!gateway.isUnread(unread))
    }

    @Test func markedUnreadByHandStaysUnreadWhileOpen() async throws {
        let read = session("read"), unread = session("unread")
        let gateway = try gateway(listing: [read])
        defer { gateway.disconnect() }
        show(on: gateway)
        // On the Mac: the same turn, unread again.
        gateway.receive(.sessions([unread]))
        try await dwell()
        #expect(gateway.isUnread(unread))
        // Here.
        gateway.receive(.sessions([read]))
        gateway.markUnread(read)
        try await dwell()
        #expect(gateway.isUnread(read))
    }

    @Test func aTurnThatFinishesOnScreenIsReadAtOnce() throws {
        let gateway = try gateway(listing: [session("running", state: "working", mark: "1:running")])
        defer { gateway.disconnect() }
        show(on: gateway)
        // The Mac may list it as unread only a moment later.
        gateway.receive(.sessions([session("read")]))
        let unread = session("unread")
        gateway.receive(.sessions([unread]))
        #expect(!gateway.isUnread(unread))
    }

    @Test func aTurnThatFinishesOutOfSightWaitsToBeRead() async throws {
        let gateway = try gateway(listing: [session("running", state: "working", mark: "1:running")])
        defer { gateway.disconnect() }
        show(on: gateway)
        gateway.isActive = false
        let unread = session("unread")
        gateway.receive(.sessions([unread]))
        gateway.isActive = true
        #expect(gateway.isUnread(unread))
        try await becomes { !gateway.isUnread(unread) }
    }

    @Test func aFailureStaysInNeedsYouUntilItsReaderLeaves() async throws {
        let failed = failed()
        let gateway = try gateway(listing: [failed])
        defer { gateway.disconnect() }
        // A brief pass clears nothing.
        show(on: gateway)
        try await glance()
        gateway.close("s1")
        #expect(gateway.group(of: failed) == .needs)

        // Nothing says when the dwell is over, and other suites can hold that up.
        for _ in 0..<10 where !gateway.isFailureCleared(failed) {
            show(on: gateway)
            try await dwell()
            #expect(gateway.group(of: failed) == .needs && !gateway.isFailureCleared(failed))
            gateway.close("s1")
        }
        #expect(gateway.group(of: failed) == .read && gateway.isFailureCleared(failed))
        // Another failure is news again.
        #expect(gateway.group(of: self.failed("1:failed:200")) == .needs)
    }

    @Test func aFailureIsClearedAndRestoredByHand() async throws {
        let failed = failed()
        let gateway = try gateway(listing: [failed])
        defer { gateway.disconnect() }
        show(on: gateway)
        try await dwell()
        gateway.setFailureCleared(true, for: failed)
        #expect(gateway.group(of: failed) == .read)
        gateway.setFailureCleared(false, for: failed)
        #expect(gateway.group(of: failed) == .needs)
        // Put back by hand, it isn't cleared by leaving.
        gateway.close("s1")
        #expect(gateway.group(of: failed) == .needs)

        gateway.setFailureCleared(true, for: failed)
        gateway.markUnread(failed)
        #expect(gateway.group(of: failed) == .needs)

        // Only a failure can be cleared.
        let waiting = session("needs", state: "waiting", mark: "1:waiting")
        gateway.setFailureCleared(true, for: waiting)
        #expect(gateway.group(of: waiting) == .needs && !gateway.isFailureCleared(waiting))
    }
}
