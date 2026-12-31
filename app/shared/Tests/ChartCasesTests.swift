import Foundation
import Testing
#if os(iOS)
@testable import PcodeMobile
#else
@testable import Pcode
#endif

/// `tests/data/chart_cases.json`, which the terminal's parser (`chart_block.py`) is
/// tested against too. Both apps run this file.
struct ChartCasesTests {
    struct Expected: Decodable, Sendable {
        struct Series: Decodable, Sendable {
            let name: String
            let values: [Double?]
        }

        struct Mark: Decodable, Sendable { let at, text: String }

        let shape, title, unit, axis: String
        let labels: [String]
        let series: [Series]
        let marks: [Mark]?

        var spec: ChartSpec? {
            ChartSpec.Shape(rawValue: shape).map {
                ChartSpec(
                    shape: $0, title: title, unit: unit, axis: axis, labels: labels,
                    series: series.map { .init(name: $0.name, values: $0.values) },
                    marks: (marks ?? []).map { .init(at: $0.at, text: $0.text) })
            }
        }
    }

    struct Block: Decodable, Sendable, CustomTestStringConvertible {
        let name, code: String
        let chart: Expected?
        var testDescription: String { name }
    }

    struct Table: Decodable, Sendable, CustomTestStringConvertible {
        let name: String
        let headers: [String]
        let rows: [[String]]
        let chart: Expected?
        var testDescription: String { name }
    }

    struct Fixture: Decodable {
        let blocks: [Block]
        let tables: [Table]
    }

    private final class Anchor {}

    static let fixture: Fixture = {
        guard let url = Bundle(for: Anchor.self).url(forResource: "chart_cases", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let fixture = try? JSONDecoder().decode(Fixture.self, from: data)
        else { return Fixture(blocks: [], tables: []) }
        return fixture
    }()

    @Test func theFixtureLoads() {
        #expect(Self.fixture.blocks.count > 10 && Self.fixture.tables.count > 2)
    }

    @Test(arguments: fixture.blocks)
    func readsABlock(_ block: Block) throws {
        let spec = ChartSpec(code: block.code)
        #expect(spec == block.chart?.spec)
        // What is copied from a chart can be written back into one.
        if let spec {
            let heading = "\(spec.shape.rawValue) | \(spec.title) | \(spec.unit)"
            #expect(ChartSpec(code: heading + "\n" + spec.csv + spec.markLines) == spec)
        }
    }

    @Test func placesWhatHappenedBetweenLabels() {
        func place(_ at: String, _ labels: [String]) -> Double? {
            ChartSpec(shape: .line, title: "", unit: "", axis: "", labels: labels, series: []).place(of: at)
        }
        let hours = ["09:00", "10:00", "11:00"]
        #expect(place("10:00", hours) == 1)
        #expect(place("10:30", hours) == 1.5)
        #expect(place("9:15", hours) == 0.25)
        #expect(place("08:59", hours) == nil && place("11:01", hours) == nil && place("Deploy", hours) == nil)
        // Past midnight.
        let night = ["22:00", "23:00", "00:00", "01:00"]
        #expect(place("23:30", night) == 1.5)
        #expect(place("00:30", night) == 2.5)
        #expect(place("12:00", night) == nil)
        #expect(place("2026-03-02 12:00", ["2026-03-01", "2026-03-02", "2026-03-03"]) == 1.5)
        #expect(place("2026-02-15", ["2026-01", "2026-02", "2026-03"]) == 1.5)
        #expect(place("15", ["10", "20"]) == 0.5)
        // The same moment, written another way.
        #expect(place("9:00", hours) == 0 && place("9:00", ["08:00", "09:00"]) == 1)
        #expect(place("2026-01-01", ["2026-01", "2026-02"]) == 0)
        // Before the start is not a day later, except on a clock.
        #expect(place("2019-01", ["2020-01", "2022-01", "2026-01"]) == nil)
        #expect(place("-100", ["0", "1000", "2000"]) == nil)
        // Names, and times out of order, have nothing between them.
        #expect(place("10:30", ["login", "search"]) == nil)
        #expect(place("2026-03-02", ["2026-03-03", "2026-03-01"]) == nil)
        #expect(place("b", ["a", "c"]) == nil)
    }

    @Test(arguments: fixture.tables)
    func chartsATable(_ table: Table) {
        #expect(ChartSpec(headers: table.headers, rows: table.rows) == table.chart?.spec)
    }
}
