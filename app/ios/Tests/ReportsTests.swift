import Foundation
import Testing

@testable import PcodeMobile

@MainActor struct ReportsTests {
    private func inFolder(_ check: (URL) throws -> Void) throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try check(folder)
    }

    @Test func aReportHasWhatTheAppDidInTheRunThatCrashed() throws {
        try inFolder { folder in
            Reports(folder: folder).trail.note("open a")
            // The next launch, as after a crash: nothing was closed.
            let reports = Reports(folder: folder)
            reports.trail.note("scene active")
            var news = 0
            reports.onNew = { news += 1 }
            reports.keep(Data(#"{"crashDiagnostics": []}"#.utf8), kind: "crash")
            let report = try #require(reports.pending().first)
            let said = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: report)) as? [String: Any])
            #expect((said["trail_before"] as? [String])?.first?.hasSuffix(" open a") == true)
            #expect((said["trail"] as? [String])?.first?.hasSuffix(" scene active") == true)
            #expect(said["diagnostics"] is [String: Any])
            #expect(report.lastPathComponent.contains("-crash-") && news == 1)
            // It waits through another launch, until a Mac has it.
            #expect(Reports(folder: folder).pending().map(\.lastPathComponent) == [report.lastPathComponent])
            reports.remove(report)
            #expect(reports.pending().isEmpty)
        }
    }

    @Test func onlyTheNewestAreKept() throws {
        try inFolder { folder in
            let reports = Reports(folder: folder)
            for _ in 0..<(Reports.limit + 3) { reports.keep(Data("{}".utf8), kind: "hang") }
            #expect(reports.pending().count == Reports.limit)
            reports.keep(Data("not JSON".utf8), kind: "hang")
            #expect(reports.pending().count == Reports.limit)
        }
    }

    @Test func aLongRunKeepsItsLatestEvents() throws {
        try inFolder { folder in
            let trail = Trail(folder: folder)
            for number in 0..<(Trail.limit * 2) { trail.note("\(number)") }
            #expect(trail.lines.count <= Trail.limit)
            let before = Trail(folder: folder).before
            #expect(before == trail.lines && before.last?.hasSuffix(" \(Trail.limit * 2 - 1)") == true)
        }
    }

    @Test func withNoFolderNothingIsWritten() {
        let reports = Reports()
        reports.trail.note("open a")
        reports.keep(Data("{}".utf8), kind: "crash")
        #expect(reports.trail.lines.count == 1 && reports.pending().isEmpty)
    }
}
