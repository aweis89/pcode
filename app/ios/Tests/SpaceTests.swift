import Foundation
import Testing
import UIKit

@testable import PcodeMobile

@MainActor
struct SpaceTests {
    private let work = Space(id: "W", name: "Work", color: "purple")
    private let home = Space(id: "H", name: "Home", icon: "house")

    private func session(_ id: String, in spaces: [String]?, path: String = "/code/app") -> Session {
        var session = Session(
            id: id, title: id, project: "app", model: "", state: "idle", unseen: false, updated: 100,
            host: nil, group: "read", mark: "1:complete")
        session.spaces = spaces
        session.projectPath = path
        return session
    }

    private func defaults() throws -> UserDefaults {
        let suite = "test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    private func server(_ name: String, _ address: String) throws -> Server {
        try #require(Server(name: name, address: address, access: Access(computer: name)))
    }

    private func gateway(_ defaults: UserDefaults) -> Gateway {
        Gateway(machines: Machines(defaults: defaults), defaults: defaults, phoneKey: { nil })
    }

    @Test func theMacSaysWhichSpacesASessionIsIn() throws {
        func decode(_ json: String) throws -> ServerMessage {
            try JSONDecoder().decode(ServerMessage.self, from: Data(json.utf8))
        }
        let row = #""id": "a", "title": "A", "project": "app", "model": "", "state": "idle", "unseen": false, "updated": 1"#
        guard case .sessions(let sessions, let spaces) = try decode("""
            {"type": "sessions", "sessions": [{\(row), "spaces": ["W"]}, {\(row)}],
             "spaces": [{"id": "W", "name": "Work", "icon": "", "color": "purple"}]}
            """) else { return #expect(Bool(false)) }
        #expect(spaces == [work])
        #expect(sessions.map(work.includes) == [true, true], "one whose project isn't known is in every Space")
        #expect(sessions.map(home.includes) == [false, true])
        // An older pcode has none.
        guard case .sessions(_, let none) = try decode(#"{"type": "sessions", "sessions": []}"#) else {
            return #expect(Bool(false))
        }
        #expect(none.isEmpty)
    }

    @Test func eachComputerKeepsTheSpaceChosenForIt() throws {
        let defaults = try defaults(), gateway = gateway(defaults)
        defer { gateway.disconnect() }
        let mac = try server("Mac", "ws://127.0.0.1:9")
        let other = try server("Other", "ws://127.0.0.1:10")
        gateway.connect(to: mac)
        gateway.receive(.sessions([], spaces: [work, home]))
        #expect(gateway.space == nil)
        gateway.space = work

        gateway.forget()
        gateway.connect(to: other)
        gateway.receive(.sessions([], spaces: [work, home]))
        #expect(gateway.space == nil)

        let reopened = self.gateway(defaults)
        defer { reopened.disconnect() }
        reopened.connect(to: mac)
        reopened.receive(.sessions([], spaces: [work, home]))
        #expect(reopened.space == work)
        // Deleted on the Mac: everything is listed, not nothing.
        reopened.receive(.sessions([], spaces: [home]))
        #expect(reopened.space == nil)
    }

    @Test func aNewSessionOffersTheSpacesProjectsFirst() throws {
        let gateway = gateway(try defaults())
        defer { gateway.disconnect() }
        gateway.connect(to: try server("Mac", "ws://127.0.0.1:9"))
        gateway.receive(.projects([
            Project(path: "/a", name: "a", spaces: ["H"]), Project(path: "/b", name: "b", spaces: ["W"]),
        ]))
        // Not saved yet, so it is listed in every Space. That says nothing of where its project belongs.
        gateway.receive(.sessions([session("1", in: nil, path: "/a")], spaces: [work, home]))
        #expect(gateway.projectsBySpace.map(\.path) == ["/a", "/b"])
        gateway.space = work
        #expect(gateway.projectsBySpace.map(\.path) == ["/b", "/a"])
    }

    @Test func aSpaceAlwaysHasAMark() {
        #expect(home.symbol() != nil && home.title == "Home")
        #expect(work.symbol(needsUser: true) != nil)
        #expect(Space(id: "x", name: "X", icon: "no.such.symbol").symbol() != nil)
        let emoji = Space(id: "e", name: "Garden", icon: "🌱")
        #expect(emoji.symbol(needsUser: true) == nil && emoji.title == "🌱 Garden")
    }

    @Test func aPinThatFailsSaysWhy() async throws {
        let gateway = gateway(try defaults())
        let row = session("1", in: nil)
        gateway.receive(.hello(version: Gateway.version, pinSync: true))
        gateway.receive(.sessions([row]))
        let sent = gateway.setPinned(true, for: row)
        #expect(gateway.isPinned(row))
        gateway.disconnect()
        #expect(await sent.value != nil)
        #expect(!gateway.isPinned(row))
    }
}
