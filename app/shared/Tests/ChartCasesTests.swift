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

    @Test(arguments: fixture.tables)
    func chartsATable(_ table: Table) {
        #expect(ChartSpec(headers: table.headers, rows: table.rows) == table.chart?.spec)
    }
}
