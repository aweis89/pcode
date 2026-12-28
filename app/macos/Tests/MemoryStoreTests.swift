import Foundation
import Testing
@testable import Pcode

/// The app reads the memory files `src/pcode/memory.py` writes, and never treats one it
/// does not understand as active.
@Suite
struct MemoryStoreTests {
    private static func entry(
        _ id: String, _ title: String, status: String = "active", scope: MemoryEntry.Scope = .shared
    ) -> MemoryEntry? {
        MemoryEntry(text: "---\nid: \(id)\ntitle: \(title)\nstatus: \(status)\n---\n", id: id, scope: scope)
    }

    @Test func readsAFileAsPythonWritesIt() throws {
        let text = """
        ---
        id: abcd1234
        title: pgrep: skips ancestors
        status: pending
        action: update
        target: ffff0000
        updated_at: 2026-12-26T10:00:00Z
        source_session: s1
        source_project: /work/repo
        ---

        Pass `-a`.

        """
        let entry = try #require(MemoryEntry(text: text, id: "abcd1234", scope: .shared))
        #expect(entry.title == "pgrep: skips ancestors")
        #expect(entry.body == "Pass `-a`.")
        #expect(entry.status == .pending)
        #expect(entry.action == .update)
        #expect(entry.target == "ffff0000")
        #expect(entry.sourceSession == "s1")
    }

    @Test func refusesWhatItDoesNotKnow() {
        #expect(Self.entry("a1", "Trap", status: "quarantined") == nil)
        #expect(Self.entry("a1", "") == nil)
        #expect(MemoryEntry(text: "no frontmatter", id: "a1", scope: .shared) == nil)
    }

    @Test func foldersSayWhereAnEntryApplies() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["global", "profile-abc", "project-repo-123", "other"] {
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        let project = root.appendingPathComponent("project-repo-123")
        try "/work/repo\n".write(to: project.appendingPathComponent(".project"), atomically: true, encoding: .utf8)
        try "---\ntitle: One\nupdated_at: 2026-01-01\n---\n"
            .write(to: project.appendingPathComponent("a1.md"), atomically: true, encoding: .utf8)
        try "---\ntitle: Two\nupdated_at: 2026-01-02\n---\n"
            .write(to: project.appendingPathComponent("b2.md"), atomically: true, encoding: .utf8)
        #expect(MemoryFiles.folders(in: root).count == 3)
        #expect(MemoryFiles.scope(of: root.appendingPathComponent("global")) == .shared)
        #expect(MemoryFiles.scope(of: root.appendingPathComponent("profile-abc")) == .profile("abc"))
        let found = MemoryFiles.list(in: project)
        #expect(found.map(\.title) == ["Two", "One"])
        #expect(found.first?.scope == .project("/work/repo"))
    }

    @Test @MainActor func requestsAlreadyWaitingAtLaunchShowAtOnce() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("global")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "---\ntitle: Trap\nstatus: pending\n---\n"
            .write(to: folder.appendingPathComponent("a1.md"), atomically: true, encoding: .utf8)
        let center = MemoryCenter(root: root)
        // The watcher's own poll is 20 seconds.
        for _ in 0..<100 where center.pending.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        #expect(center.pending.map(\.title) == ["Trap"])
    }

    @Test func pageGroupsByScopeAndTellsSameNamedProjectsApart() {
        let entries = [
            Self.entry("a1", "Zeta", scope: .project("/one/repo")),
            Self.entry("a2", "Beta", scope: .project("/two/repo")),
            Self.entry("a3", "Alpha"),
            Self.entry("a4", "Waiting", status: "pending"),
        ].compactMap { $0 }
        let groups = MemorySettingsPane.groups(entries, query: "") { _ in nil }
        #expect(groups.map { $0.entries.map(\.title) } == [["Alpha"], ["Zeta"], ["Beta"]])
        #expect(Set(groups.map(\.title)).count == 3)
        #expect(MemorySettingsPane.groups(entries, query: "zet") { _ in nil }.count == 1)
    }

    @Test func groupsNameTheProfilesThatReadThem() {
        let client = Profile(name: "Client")
        var own = Profile(name: "Own")
        own.ownMemory = true
        let all = [Profile.defaultProfile, client, own]
        func readers(_ scope: MemoryEntry.Scope, _ profiles: [Profile]) -> String? {
            MemorySettingsPane.readers(of: scope, profiles: profiles) { _ in client }
        }
        #expect(readers(.shared, all) == "Default and Client")
        #expect(readers(.project("/work/repo"), all) == "Client")
        // Its title already names the profile, and a folder that lost its path has none to look up.
        #expect(readers(.profile(own.id.uuidString.lowercased()), all) == nil)
        #expect(readers(.project("project-repo-123"), all) == nil)
        // With one profile there is nothing to tell apart.
        #expect(readers(.shared, [.defaultProfile]) == nil)
    }

    @Test func buttonSaysWhetherThisSessionIsAsking() {
        #expect(MemoryButton.help(count: 1, here: 0) == "1 memory request")
        #expect(MemoryButton.help(count: 2, here: 2) == "2 memory requests from this session")
        #expect(MemoryButton.help(count: 3, here: 1) == "3 memory requests, 1 from this session")
    }

    @Test func titleBarMakesRoomForTheButtonOnlyWhenItShows() {
        let without = WindowTitleBarMetrics.trailingClearance(sessionVisible: true)
        let with = WindowTitleBarMetrics.trailingClearance(sessionVisible: true, hasMemoryRequests: true)
        #expect(with - without == WindowTitleBarMetrics.toggleWidth)
    }

    @Test func profileKeepsItsMemorySettings() throws {
        let id = UUID()
        var profile = Profile(id: id, name: "Client")
        profile.ownMemory = true
        profile.memorySaving = .auto
        let data = try JSONEncoder().encode(profile)
        #expect(try JSONDecoder().decode(Profile.self, from: data) == profile)
        let newer = Data(#"{"id":"\#(id)","name":"Client","memory_saving":"telepathy"}"#.utf8)
        #expect(try JSONDecoder().decode(Profile.self, from: newer).memorySaving == .alwaysAsk)
        let plain = Data(#"{"id":"\#(id)","name":"Client"}"#.utf8)
        #expect(try JSONDecoder().decode(Profile.self, from: plain).memorySaving == .alwaysAsk)
        // Not the default, so it has to be written down to survive.
        profile.memorySaving = .askGlobal
        let looser = try JSONEncoder().encode(profile)
        #expect(try JSONDecoder().decode(Profile.self, from: looser).memorySaving == .askGlobal)
    }

    @Test func undoKnowsWhichChangeItTakesBack() {
        let output = "motd\n{\"id\": \"ab12\", \"title\": \"T\", \"revision\": 3}\n"
        #expect(MemoryCenter.outcome(output) == .init(id: "ab12", revision: 3))
        #expect(MemoryCenter.outcome("nothing") == nil)
    }

    @Test @MainActor func aLateDismissalLeavesTheOtherWindowsPopoverAlone() {
        let center = MemoryCenter(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let first = NSObject(), second = NSObject()
        center.setPresented(true, by: first)
        center.setPresented(true, by: second)
        center.setPresented(false, by: first)
        #expect(center.showsButton(in: second) && !center.showsButton(in: first))
        center.setPresented(false, by: second)
        #expect(!center.showsButton(in: second))
    }

    @Test func quoteSaysWhatWouldChangeAndWhetherItsSessionIsGone() throws {
        var old = try #require(Self.entry("aaaa1111", "Old title"))
        old.body = "Old body"
        var change = try #require(Self.entry("bbbb2222", "New title", status: "pending"))
        change.action = .update
        change.body = "New body"
        #expect(change.quote(replacing: old, scopeLabel: "pcode")?.text == """
            Before: Old title

            Old body

            After: New title

            New body

            Change to a memory, waiting for my approval, for pcode, id bbbb2222.
            """)
        let gone = try #require(old.quote(replacing: nil, scopeLabel: "pcode", sourceMissing: true))
        #expect(gone.text == "Old title\n\nOld body\n\n"
            + "Memory, saved, for pcode, id aaaa1111. The session that filed it can't be opened.")
        #expect(gone.label == "From memory")
        // Drawn as a quote once sent, like the transcript's.
        let parts = try #require(QuotedPrompt.parts(of: ComposerQuote.prompt("why?", about: [gone])))
        guard parts.count == 2, case .quote(let read) = parts[1] else { Issue.record("\(parts)"); return }
        #expect(read.origin == .memory && read.text == gone.text)
    }

    @Test func aMemoryWithoutItsSessionIsAskedAboutInItsProject() throws {
        var entry = try #require(Self.entry("aaaa1111", "Trap", scope: .project("/work/scope")))
        entry.sourceProject = "/work/source"
        #expect(entry.projectFolder { _ in true } == "/work/source")
        #expect(entry.projectFolder { $0 == "/work/scope" } == "/work/scope")
        #expect(entry.projectFolder { _ in false } == nil)
        entry.sourceProject = ""
        entry.scope = .shared
        #expect(entry.projectFolder { _ in true } == nil)
    }

    @Test func failureShowsOnlyTheReason() {
        #expect(MemoryCenter.reason("noise\npcode memory: No memory 'x'.\n") == "No memory 'x'.")
    }

    @Test func reviewPromptTellsConductorToClearStaleAndRecommendTheRest() {
        let prompt = Conductor.reviewMemoryRequestsPrompt()
        #expect(prompt.contains("list_memories(status='pending')"))
        #expect(prompt.contains("decline_memory"))
        #expect(prompt.contains("confirm"))
    }

    @Test func reviewProfileRoutingMatchesPendingEntriesAndPrefersActiveProfile() throws {
        var client = Profile(name: "Client")
        client.ownMemory = true
        let shared = Profile(name: "Shared")
        let all = [Profile.defaultProfile, shared, client]
        let projectProfile: (String) -> Profile = { path in
            path.hasPrefix("/client") ? client : path.hasPrefix("/shared") ? shared : .defaultProfile
        }

        let clientReq = try #require(Self.entry("a1", "Client trap", status: "pending", scope: .project("/client/app")))
        let sharedGlobal = try #require(Self.entry("a2", "Global trap", status: "pending", scope: .shared))
        let defaultReq = try #require(Self.entry("a3", "Default trap", status: "pending", scope: .project("/default/app")))

        // Pending entries only in Client route to Client even when Conductor is on Default.
        #expect(MemoryEntry.reviewProfileID(
            for: [clientReq], currentProfileID: Profile.defaultID, profiles: all, projectProfile: projectProfile
        ) == client.id)

        // Shared global entry counts for profiles that share global memory, not ownMemory profiles.
        let sharedBuckets = MemoryEntry.pendingCountsByProfile(
            [sharedGlobal], profiles: all, projectProfile: projectProfile)
        #expect(sharedBuckets.map(\.profile.id) == [Profile.defaultID, shared.id])

        // Multi-profile pending set prefers preferredProfileID, else currentProfileID.
        #expect(MemoryEntry.reviewProfileID(
            for: [defaultReq, clientReq],
            currentProfileID: Profile.defaultID,
            preferredProfileID: client.id,
            profiles: all,
            projectProfile: projectProfile
        ) == client.id)
        #expect(MemoryEntry.reviewProfileID(
            for: [defaultReq, clientReq],
            currentProfileID: Profile.defaultID,
            profiles: all,
            projectProfile: projectProfile
        ) == Profile.defaultID)
    }
}
