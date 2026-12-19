import Foundation
import Testing
@testable import Ghostty

/// Under memory pressure the app-wide caches shrink on a warning and empty on a critical one
/// (`PCodeMemoryPressure`); the browser registry hears about it through the same listener.
extension PCodeTranscriptTests {
    private static func pressureTempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pcode-pressure-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func journalCacheKeepsTheNewestQuarterOnAWarningAndNothingWhenCritical() throws {
        let dir = try Self.pressureTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = PCodeJournalCache(maxBytes: 4000)
        for id in ["a", "b", "c", "d"] {
            let sessionDir = dir.appendingPathComponent(id)
            try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
            let path = sessionDir.appendingPathComponent("transcript.jsonl").path
            try String(repeating: "\n", count: 450).write(toFile: path, atomically: true, encoding: .utf8)
            _ = cache.loadSync(sessionID: id, path: path)
        }
        #expect(cache.cachedSessionIDsForTesting == ["a", "b", "c", "d"])
        cache.trim(for: .warning)
        #expect(cache.cachedSessionIDsForTesting == ["c", "d"])
        cache.trim(for: .critical)
        #expect(cache.cachedSessionIDsForTesting.isEmpty)
    }

    @Test func syntaxHighlighterKeepsOnlyItsNewestTokensWhenCritical() async {
        let highlighter = PCodePrismSyntaxHighlighter()
        let snippets = (0..<(PCodePrismSyntaxHighlighter.criticalPressureKeep + 8)).map { "let v\($0) = \($0)" }
        for code in snippets { _ = await highlighter.tokenize(code: code, language: "swift") }
        #expect(highlighter.cachedTokens(code: snippets[0], language: "swift") != nil)
        highlighter.trim(for: .critical)
        #expect(highlighter.cachedEntryCount == PCodePrismSyntaxHighlighter.criticalPressureKeep)
        #expect(highlighter.cachedTokens(code: snippets[0], language: "swift") == nil)
        #expect(highlighter.cachedTokens(code: snippets.last!, language: "swift") != nil, "newest kept")
    }

    @Test func fileIndexesStayWhileAComposerHoldsThem() async throws {
        let dir = try Self.pressureTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        var index: PCodeFileIndex? = PCodeFileIndex.shared(for: dir.path)
        PCodeFileIndex.releaseUnusedSharedIndexes()
        #expect(PCodeFileIndex.hasSharedIndex(for: dir.path), "held by a composer")
        #expect(PCodeFileIndex.shared(for: dir.path) === index)
        index = nil
        // Its first listing may still be running (and holding it) on the background queue.
        let deadline = Date().addingTimeInterval(10)
        while PCodeFileIndex.hasSharedIndex(for: dir.path), Date() < deadline {
            PCodeFileIndex.releaseUnusedSharedIndexes()
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!PCodeFileIndex.hasSharedIndex(for: dir.path))
    }

    @Test @MainActor func observersHearEachLevelUntilTheirOwnerGoes() {
        final class Owner {}
        var owner: Owner? = Owner()
        var heard: [PCodeMemoryPressure.Level] = []
        var trimmed: [PCodeMemoryPressure.Level] = []
        let pressure = PCodeMemoryPressure { trimmed.append($0) }
        pressure.addObserver(owner!) { heard.append($0) }
        pressure.handle(.warning)
        pressure.handle(.critical)
        #expect(heard == [.warning, .critical])
        #expect(trimmed == [.warning, .critical])
        owner = nil
        pressure.handle(.warning)
        #expect(heard == [.warning, .critical], "an observer goes with its owner")
        #expect(trimmed.count == 3)
    }
}
