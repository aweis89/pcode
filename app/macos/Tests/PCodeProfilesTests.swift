import Foundation
import Testing
@testable import Ghostty

@MainActor
struct PCodeProfilesTests {
    @Test func normalizeKeepsDefaultFirstAndPrunesDanglingOverrides() {
        let workID = UUID()
        let missingID = UUID()
        let config = PCodeProfilesConfig(
            profiles: [
                PCodeProfile(id: workID, name: "Work", directories: ["~/work"]),
                PCodeProfile(id: workID, name: "Duplicate"),
            ],
            projectOverrides: [
                "/tmp/a": workID,
                "/tmp/b": missingID,
            ]
        )
        #expect(config.profiles.first?.id == PCodeProfile.defaultID)
        #expect(config.profiles.map(\.id) == [PCodeProfile.defaultID, workID])
        #expect(config.projectOverrides == ["/tmp/a": workID])
    }

    @Test func directoryResolutionUsesDeepestMatchAndComponentBoundaries() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-profiles-test-\(UUID().uuidString)", isDirectory: true)
        let work = root.appendingPathComponent("work", isDirectory: true)
        let workOSS = work.appendingPathComponent("oss", isDirectory: true)
        let workshop = root.appendingPathComponent("workshop", isDirectory: true)
        let repoWork = work.appendingPathComponent("api", isDirectory: true)
        let repoOSS = workOSS.appendingPathComponent("tool", isDirectory: true)
        let repoOptOut = work.appendingPathComponent("personal", isDirectory: true)
        for dir in [repoWork, repoOSS, workshop, repoOptOut] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }

        let workID = UUID()
        let ossID = UUID()
        let config = PCodeProfilesConfig(
            profiles: [
                .defaultProfile,
                PCodeProfile(id: workID, name: "Work", directories: [work.path]),
                PCodeProfile(id: ossID, name: "OSS", directories: [workOSS.path]),
            ],
            projectOverrides: [repoOptOut.path: PCodeProfile.defaultID]
        )

        let rWork = config.resolve(forPath: repoWork.path)
        #expect(rWork.profile.id == workID)
        #expect(rWork.source == .directory(work.path))

        let rOSS = config.resolve(forPath: repoOSS.path)
        #expect(rOSS.profile.id == ossID)
        #expect(rOSS.source == .directory(workOSS.path))

        // Component boundary: `workshop` must NOT match `work`.
        let rWorkshop = config.resolve(forPath: workshop.path)
        #expect(rWorkshop.profile.isDefault)
        #expect(rWorkshop.source == .default)

        // Explicit override to Default beats parent `work` directory.
        let rOptOut = config.resolve(forPath: repoOptOut.path)
        #expect(rOptOut.profile.isDefault)
        #expect(rOptOut.source == .override)
        #expect(config.inheritedProfile(forPath: repoOptOut.path).profile.id == workID)
    }

    @Test func storePersistsAndGeneratesEnvironment() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-profile-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("profiles.json")
        var deleted: [UUID] = []
        let store = PCodeProfileStore(fileURL: fileURL, configDirURL: dir, onDelete: { deleted.append($0) })

        let work = store.addProfile(name: "Work")
        store.addDirectory(dir.appendingPathComponent("work").path, to: work.id)
        store.setAllowAgent(false, forProfile: work.id)

        let env = store.environment(for: work)
        #expect(env["PCODE_PROFILE_ID"] == work.id.uuidString)
        #expect(env["PCODE_PROFILE_NAME"] == "Work")
        #expect(env["CLAUDE_CONFIG_DIR"]?.hasSuffix("\(work.id.uuidString.lowercased())/claude") == true)
        #expect(env["PCODE_CODEX_CREDENTIALS_FILE"]?.hasSuffix("\(work.id.uuidString.lowercased())/codex-credentials.json") == true)
        #expect(env["CODEX_HOME"]?.hasSuffix("\(work.id.uuidString.lowercased())/codex") == true)
        #expect(env["PCODE_ANTIGRAVITY_APP_DATA_DIR"]?.hasSuffix("\(work.id.uuidString.lowercased())/antigravity") == true)

        let defaultEnv = store.environment(for: .defaultProfile)
        #expect(defaultEnv["CLAUDE_CONFIG_DIR"] == nil)
        #expect(defaultEnv["PCODE_CODEX_CREDENTIALS_FILE"] == nil)

        // Reload from disk and verify JSON round-trip.
        let reloaded = PCodeProfileStore(fileURL: fileURL, configDirURL: dir, onDelete: { _ in })
        #expect(reloaded.profile(id: work.id)?.name == "Work")
        #expect(reloaded.profile(id: work.id)?.allowAgent == false)
        #expect(reloaded.profile(id: work.id)?.directories.count == 1)

        // Deleting removes profile and triggers cleanup hook.
        store.deleteProfile(work.id)
        #expect(store.profile(id: work.id) == nil)
        #expect(deleted == [work.id])
    }

    @Test func browserSettingsUsesUnifiedProfileStoreForDirectoryDefaults() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-unified-browser-\(UUID().uuidString)", isDirectory: true)
        let workDir = root.appendingPathComponent("work", isDirectory: true)
        let repo = workDir.appendingPathComponent("service", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let profileStore = PCodeProfileStore(fileURL: nil, configDirURL: root, onDelete: { _ in })
        var browserDeleted: [UUID] = []
        let scratch = PCodeScratchDefaults("profiles")
        defer { scratch.remove() }
        let browserStore = PCodeBrowserSettingsStore(
            defaults: scratch.defaults,
            profileStore: profileStore,
            profileDeleted: { browserDeleted.append($0) }
        )

        let work = profileStore.addProfile(name: "Work")
        profileStore.addDirectory(workDir.path, to: work.id)

        // Browser defaults to the repo's unified profile automatically.
        #expect(browserStore.defaultProfile(forProject: repo.path).id == work.id)
        #expect(browserStore.profiles.contains { $0.id == work.id })

        var notifiedID: UUID?
        let token = NotificationCenter.default.addObserver(
            forName: PCodeBrowserSettingsStore.profileWillBeDeletedNotification,
            object: browserStore,
            queue: nil
        ) { note in
            notifiedID = note.userInfo?["profileID"] as? UUID
        }
        defer { NotificationCenter.default.removeObserver(token) }

        profileStore.deleteProfile(work.id)
        #expect(notifiedID == work.id)
        #expect(browserDeleted == [work.id])
        #expect(browserStore.defaultProfile(forProject: repo.path).isDefault)
    }
}
