import Foundation
import Testing
@testable import Pcode

struct PathMemoTests {
    /// A temp dir holding `real/` and `link -> real`, removed by the caller.
    private func makeSymlinkFixture() throws -> (root: URL, real: URL, link: URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-path-memo-\(UUID().uuidString)", isDirectory: true)
        let real = root.appendingPathComponent("real", isDirectory: true)
        let link = root.appendingPathComponent("link", isDirectory: true)
        try FileManager.default.createDirectory(at: real.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        return (root, real, link)
    }

    private func representativePaths(_ fixture: (root: URL, real: URL, link: URL)) -> [String] {
        let link = fixture.link.path
        let real = fixture.real.path
        let suffix = fixture.root.lastPathComponent
        return [
            link, link + "/", link + "/sub", link + "/sub/", link + "/./sub/../sub",
            real, real + "/", real + "/sub",
            "/tmp", "/tmp/", "/private/tmp", "/private/tmp/",
            "/tmp/\(suffix)-missing", "/private/tmp/\(suffix)-missing/",
            "~", "~/", "~/\(suffix)-missing", NSHomeDirectory(), NSHomeDirectory() + "/",
            "/", "relative/dir", "",
        ]
    }

    @Test func memoizedWorkspaceNormalizationMatchesUncached() throws {
        let fixture = try makeSymlinkFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        for path in representativePaths(fixture) {
            let expected = Paths.uncachedNormalize(path)
            // Twice: a miss, then (barring a concurrent flush) a hit; both must match.
            #expect(Paths.normalize(path) == expected, "\(path)")
            #expect(Paths.normalize(path) == expected, "\(path)")
        }
        #expect(Paths.normalize("/private/tmp/") == Paths.uncachedNormalize("/tmp"))
    }

    @Test func memoizedProfileNormalizationMatchesUncached() throws {
        let fixture = try makeSymlinkFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        for path in representativePaths(fixture) {
            let expected = ProfilesConfig.uncachedNormalizedPath(path)
            #expect(ProfilesConfig.normalizedPath(path) == expected, "\(path)")
            #expect(ProfilesConfig.normalizedPath(path) == expected, "\(path)")
            #expect(PathMemos.profileComponents(expected) == ProfilesConfig.uncachedPathComponents(expected))
        }
        // The symlink still resolves to the same folder rule.
        #expect(ProfilesConfig.normalizedPath(fixture.link.path + "/sub")
            == ProfilesConfig.normalizedPath(fixture.real.path + "/sub"))
    }

    @Test func memoServesRepeatsUntilInvalidated() {
        let calls = Counter()
        let memo = PathMemo<String> { calls.increment(); return $0.uppercased() }
        #expect(memo("a") == "A")
        #expect(memo("a") == "A")
        #expect(calls.value == 1)
        let generation = memo.generation
        memo.invalidate()
        #expect(memo.count == 0)
        #expect(memo.generation == generation + 1)
        #expect(memo("a") == "A")
        #expect(calls.value == 2)
    }

    @Test func memoFlushesAfterTTLAndAtCapacity() {
        let clock = Counter()
        let calls = Counter()
        let memo = PathMemo<String>(
            ttl: 60, capacity: 2,
            now: { Date(timeIntervalSince1970: TimeInterval(clock.value)) },
            compute: { calls.increment(); return $0 }
        )
        _ = memo("a")
        clock.set(59)
        _ = memo("a")
        #expect(calls.value == 1)
        clock.set(60)
        _ = memo("a")
        #expect(calls.value == 2)
        _ = memo("b")
        #expect(memo.count == 2)
        _ = memo("c")
        #expect(memo.count == 1)
    }

    @Test func flushDuringComputeDoesNotStoreStaleValue() {
        let calls = Counter()
        let holder = MemoHolder()
        let memo = PathMemo<String> { key in
            calls.increment()
            if calls.value == 1 { holder.memo?.invalidate() }
            return key
        }
        holder.memo = memo
        #expect(memo("a") == "a")
        #expect(memo.count == 0)
        #expect(memo("a") == "a")
        #expect(memo.count == 1)
        #expect(calls.value == 2)
    }

    @Test func invalidateAllPicksUpRetargetedSymlink() throws {
        let fixture = try makeSymlinkFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let other = fixture.root.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let before = ProfilesConfig.normalizedPath(fixture.link.path)
        #expect(before == ProfilesConfig.uncachedNormalizedPath(fixture.real.path))

        try FileManager.default.removeItem(at: fixture.link)
        try FileManager.default.createSymbolicLink(at: fixture.link, withDestinationURL: other)
        PathMemos.invalidateAll()
        #expect(ProfilesConfig.normalizedPath(fixture.link.path)
            == ProfilesConfig.uncachedNormalizedPath(other.path))
    }

    @MainActor
    @Test func profileStoreResolveCacheTracksConfigChanges() throws {
        let fixture = try makeSymlinkFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = ProfileStore(fileURL: nil, configDirURL: fixture.root, onDelete: { _ in })
        let project = fixture.link.path + "/sub"
        #expect(store.profile(forProject: project).isDefault)
        #expect(store.tag(forProject: project) == nil)

        let work = store.addProfile(name: "Work")
        store.addDirectory(fixture.real.path, to: work.id)
        #expect(store.profile(forProject: project).id == work.id)
        #expect(store.resolvedProfile(forProject: project) == store.config.resolve(forPath: project))
        #expect(store.tag(forProject: project) == "Work")

        store.setProjectOverride(Profile.defaultID, forProject: project)
        #expect(store.resolvedProfile(forProject: project).source == .override)
        #expect(store.tag(forProject: project) == nil)
    }
}

private final class MemoHolder: @unchecked Sendable {
    var memo: PathMemo<String>?
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var current = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return current }
    func increment() { lock.lock(); current += 1; lock.unlock() }
    func set(_ newValue: Int) { lock.lock(); current = newValue; lock.unlock() }
}
