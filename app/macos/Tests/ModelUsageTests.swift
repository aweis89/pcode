import Foundation
import Testing
@testable import Pcode

struct ModelUsageTests {
    private typealias Entry = ModelUsage.Entry
    private let now: TimeInterval = 1_800_000_000

    @Test func theMostUsedLeadAndTheLastUsedIsAlwaysThere() {
        var entries = Dictionary(uniqueKeysWithValues: (0..<6).map {
            ("m:\($0)", Entry(score: now + 1_000_000 - Double($0), last: now - 100 - Double($0)))
        })
        entries["m:new"] = Entry(score: now, last: now)
        entries["m:gone"] = Entry(score: now + 2_000_000, last: now)
        entries["m:old"] = Entry(score: now - ModelUsage.forgetAfter, last: now - ModelUsage.forgetAfter)
        let offered = entries.keys.filter { $0 != "m:gone" } + ["m:unused"]
        #expect(ModelUsage.frequent(among: offered, entries: entries, now: now) == ["m:0", "m:1", "m:2", "m:3", "m:new"])
    }

    @Test func aMissingOrDamagedFileOnlyLosesTheOrder() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        #expect(ModelUsage.frequent(among: ["a:one"], file: file.path) == [])
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("not json".utf8).write(to: file)
        #expect(ModelUsage.frequent(among: ["a:one"], file: file.path) == [])
        let time = Date().timeIntervalSince1970
        try Data(#"{"a:one": {"score": \#(time), "last": \#(time)}}"#.utf8).write(to: file)
        #expect(ModelUsage.frequent(among: ["a:one", "a:two"], file: file.path) == ["a:one"])
    }

    @Test func frequentModelsLeadTheListUnderAHeadingAndLeadASearch() {
        let list = NativeCommands.modelList(
            ["a:large", "a:small", "b:large", "b:small"], providers: ["a", "b"], current: "a:large",
            frequent: ["b:small", "a:large"])
        let picker = TerminalPicker(preferModelsFrom: "a:large")
        picker.showLocal(list) { _, _ in }
        defer { picker.cancel() }
        #expect(picker.rows.map(\.id) == ["b:small", "a:large", "a:small", "b:large"])
        #expect(picker.rows.indices.map { NativePickerView.heading(at: $0, in: picker.rows, query: "") }
            == ["Frequent", nil, "All models", nil])
        // Ahead of the current provider's own match.
        picker.query = "small"
        #expect(picker.rows.map(\.id) == ["b:small", "a:small"])
        #expect(NativePickerView.heading(at: 0, in: picker.rows, query: picker.query) == nil)
    }

    @Test func listsWithoutFrequentRowsHaveNoHeadings() {
        let picker = TerminalPicker()
        picker.showLocal(NativeCommands.modelList(["a:one", "a:two"], providers: ["a"], current: nil, frequent: [])) { _, _ in }
        defer { picker.cancel() }
        #expect(picker.rows.indices.allSatisfy {
            NativePickerView.heading(at: $0, in: picker.rows, query: "") == nil
        })
    }

    @Test @MainActor func usagePopoverAllowsTwoLinesForProviderErrorsOnly() {
        #expect(UsagePopoverView.captionLineLimit(isError: true) == 2)
        #expect(UsagePopoverView.captionLineLimit(isError: false) == 1)
    }
}
