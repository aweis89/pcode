import Foundation
import Testing
@testable import Pcode

struct BranchSwitcherTests {
    private final class Repo {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("pcode-branches-\(UUID().uuidString)")
        let main: URL

        init() throws {
            main = root.appendingPathComponent("main")
            try FileManager.default.createDirectory(at: main, withIntermediateDirectories: true)
            try git("init", "-q", "-b", "master")
            try commit("a.txt", "one\n")
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        @discardableResult func git(_ arguments: String...) throws -> String {
            let process = Process()
            let output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = ["-c", "user.email=test@example.com", "-c", "user.name=Test"] + arguments
            process.currentDirectoryURL = main
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0, "git \(arguments.joined(separator: " "))")
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        func write(_ name: String, _ text: String) throws {
            try text.write(to: main.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }

        func commit(_ name: String, _ text: String) throws {
            try write(name, text)
            try git("add", ".")
            try git("commit", "-q", "-m", name)
        }
    }

    private let provider = GitDiffProvider()

    @Test func listsLocalBranchesThenThoseOnlyOnOrigin() async throws {
        let repo = try Repo()
        try repo.git("branch", "topic")
        try repo.git("update-ref", "refs/remotes/origin/master", "HEAD")
        try repo.git("update-ref", "refs/remotes/origin/feature/far", "HEAD")
        try repo.git("symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/master")
        let linked = repo.root.appendingPathComponent("linked").path
        try repo.git("worktree", "add", "-q", linked, "-b", "elsewhere")

        let branches = await provider.branches(in: repo.main.path)
        #expect(Set(branches.map(\.name)) == ["master", "topic", "elsewhere", "feature/far"])
        #expect(branches.last == GitBranch(name: "feature/far", isRemote: true))
        // Git gives the real path, under /private.
        #expect(branches.first { $0.name == "elsewhere" }?.worktree?.hasSuffix(linked) == true)
        #expect(branches.first { $0.name == "topic" }?.worktree == nil)
        #expect(GitHead.root(of: repo.main.path + "/src/deep") == repo.main.path)
        #expect(GitHead.root(of: linked) == linked)
    }

    @Test func switchingCarriesEditsAndNeverLosesThem() async throws {
        let repo = try Repo()
        try repo.git("checkout", "-q", "-b", "topic")
        try repo.commit("a.txt", "two\n")
        try repo.git("checkout", "-q", "master")

        try repo.write("a.txt", "mine\n")
        #expect(await provider.uncommittedCount(in: repo.main.path) == 1)
        await #expect(throws: BranchSwitchError.self) {
            try await provider.switchBranch(to: GitBranch(name: "topic"), in: repo.main.path)
        }
        #expect(GitHead.branch(in: repo.main.path) == "master")
        #expect(try String(contentsOf: repo.main.appendingPathComponent("a.txt"), encoding: .utf8) == "mine\n")

        try repo.git("checkout", "-q", "--", "a.txt")
        // Its exit status is the command's, though the switch is done.
        let hook = repo.main.appendingPathComponent(".git/hooks/post-checkout")
        try FileManager.default.createDirectory(
            at: hook.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "#!/bin/sh\nexit 1\n".write(to: hook, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
        try await provider.switchBranch(to: GitBranch(name: "topic"), in: repo.main.path)
        #expect(GitHead.branch(in: repo.main.path) == "topic")
        let head = try repo.git("rev-parse", "HEAD")
        #expect(await provider.branchCheckout(in: repo.main.path) == "refs/heads/topic \(head)")
        try FileManager.default.removeItem(at: hook)
        try repo.git("checkout", "-q", "--detach")
        #expect(await provider.branchCheckout(in: repo.main.path) == nil)
    }

    @Test func theChangesLeaveOutANumberTheLinkSays() throws {
        let pr = BranchPR(
            number: 12, title: "Ship it", url: "https://github.com/o/r/pull/12", state: .open, isDraft: false,
            branch: "topic", base: "master", checks: "SUCCESS", reviews: "")
        let work = SessionResults.work(
            review: nil, reviewCheckedAt: nil, reviewable: false, branchPR: pr, branchPRCheckedAt: Date(),
            head: nil, changes: [], mergeState: nil)
        let glance = try #require(WorkGlance(work: work))
        #expect(glance.status?.text == "#12 Checks")
        #expect(glance.omittingNumber(12).status?.text == "Checks")
        #expect(glance.omittingNumber(1).status?.text == "#12 Checks")
        #expect(glance.omittingNumber(nil) == glance)
        #expect(WorkGlance.status(of: pr, checkedAt: Date()).tone == .good)
    }

    /// Asked about one branch while another gets checked out.
    @Test @MainActor func anAnswerAboutAnotherBranchIsDropped() async throws {
        final class Reply: @unchecked Sendable { var text = "" }
        let reply = Reply()
        let store = BranchPRs(run: { _, _ in (0, reply.text) }, trusted: { _ in true })
        let checkout = "refs/heads/topic abc"
        reply.text = """
            {"number": 3, "title": "", "url": "", "state": "OPEN", "isDraft": false, "branch": "side", \
            "base": "main", "checks": "", "reviews": ""}
            """
        try await store.refresh(project: "/p", directory: "/w", checkout: checkout)
        #expect(store.entry(for: "/w", checkout: checkout) == nil)
        // Nobody to ask is not the same as none.
        reply.text = ""
        try await store.refresh(project: "/p", directory: "/w", checkout: checkout)
        #expect(store.entry(for: "/w", checkout: checkout)?.hasNone == false)
        reply.text = #"{"none": "refs/heads/topic abc"}"#
        try await store.refresh(project: "/p", directory: "/w", checkout: checkout)
        let entry = try #require(store.entry(for: "/w", checkout: checkout))
        #expect(entry.hasNone && entry.isAbout("topic") && !entry.isAbout("top") && !entry.isAbout(nil))
    }

    @Test func readsWhatPcodeSaysOfTheBranch() {
        let noise = "direnv: loading ~/.envrc\n"
        let standing: BranchStanding? = BranchStanding.decode(noise + """
            {"branch": "topic", "base": "main", "ahead": 2, "behind": 5, "dirty": false, "remote": true}
            """)
        #expect(standing == BranchStanding(branch: "topic", base: "main", ahead: 2, behind: 5, remote: true))
        #expect(BranchStanding.outcome(noise + #"{"message": "Updated from main"}"#) == .updated("Updated from main"))
        #expect(BranchStanding.outcome(#"{"error": "undone", "conflicts": ["a.py"]}"#) == .conflicts(["a.py"]))
        #expect(BranchStanding.outcome(#"{"error": "There are uncommitted changes."}"#)
            == .failed("There are uncommitted changes."))
        #expect(BranchStanding.outcome("pcode: not found") == .failed("Could not update the branch."))
    }

    /// The project starts at the card's edge, and gives that up before anything is shortened.
    @Test func theProjectLinesUpWithTheCardWhereThereIsRoom() {
        func offset(_ width: CGFloat, title: CGFloat = 200) -> CGFloat {
            TitleBarGeometry.leadingOffset(
                wanted: 80, availableWidth: width, leadingIdeal: 240, centerIdeal: title, trailingIdeal: 180)
        }
        // 240 + 200 + 180 + two 12pt gaps.
        #expect(offset(1200) == 80)
        #expect(offset(1200, title: 250) == 80)
        #expect(offset(724) == 80)
        #expect(offset(684) == 40)
        #expect(offset(600) == 0)
    }

    @Test func keyboardSelectionSkipsCurrentAndWorktreeBranches() {
        let pickable = [false, true, false, true, false]
        #expect(BranchCardSelection.nextFocusable(from: nil, step: 1, pickable: pickable) == 1)
        #expect(BranchCardSelection.nextFocusable(from: nil, step: -1, pickable: pickable) == 3)
        #expect(BranchCardSelection.nextFocusable(from: 1, step: 1, pickable: pickable) == 3)
        #expect(BranchCardSelection.nextFocusable(from: 3, step: 1, pickable: pickable) == 3)
        #expect(BranchCardSelection.nextFocusable(from: 3, step: -1, pickable: pickable) == 1)
        #expect(BranchCardSelection.nextFocusable(from: 1, step: -1, pickable: pickable) == 1)
        #expect(BranchCardSelection.nextFocusable(from: nil, step: 1, pickable: [false, false]) == nil)
        #expect(BranchCardSelection.nextFocusable(from: nil, step: 1, pickable: []) == nil)
    }
}
