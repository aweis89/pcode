import CoreGraphics
import Foundation
import Testing
#if os(iOS)
@testable import PcodeMobile
#else
@testable import Pcode
#endif

/// How a block of layout tags is laid out. What is read from one is in `drawing_cases.json`.
struct LayoutTagsTests {
    /// As models write them: neighbours, a frame, a branch, a way back and a label on most.
    private static let blocks = [
        """
        <svg><row><box id="b">Build</box><box id="t">Test</box><box id="s">Staging</box></row>
        <box id="a" color="warning">Manual approval | a person signs off</box><box id="h">Health checks</box>
        <row><box id="ok" color="success">Release stays live</box><box id="r" color="danger">Rollback | restore previous version</box></row>
        <arrow from="b" to="t"/><arrow from="t" to="s"/><arrow from="s" to="a"/><arrow from="a" to="h">approved</arrow>
        <arrow from="h" to="ok" color="success">pass</arrow><arrow from="h" to="r" color="danger">fail</arrow></svg>
        """,
        """
        <svg><group title="Direct over a VPN"><row><box id="a">iPhone | VPN app on</box><box id="b">Mac | accepts connections</box></row>
        <text>No server of ours, but both devices must join the same VPN and keep it running all day long</text></group>
        <group title="Through a relay"><row><box id="c">iPhone</box><box id="r" color="accent">Our relay</box><box id="d">Mac</box></row></group>
        <arrow from="a" to="b" both>encrypted tunnel between the two of them</arrow><arrow from="c" to="r">dials out</arrow>
        <arrow from="d" to="r">dials out</arrow></svg>
        """,
        """
        <svg><box id="p">Pending</box><box id="run" color="accent">Running</box>
        <row><box id="s" color="success">Succeeded</box><box id="f" color="danger">Failed</box><box id="u">Unknown</box></row>
        <arrow from="p" to="run">scheduled and started</arrow><arrow from="p" to="f" dash>rejected</arrow><arrow from="run" to="run">restarts</arrow>
        <arrow from="run" to="s">exit 0</arrow><arrow from="run" to="f">gives up</arrow><arrow from="run" to="u" both>node lost</arrow></svg>
        """,
        """
        <svg><row><box id="q">Queue</box><group title="Stores" id="g"><box id="x">Redis</box><box id="y">Postgres</box></group></row>
        <row><box id="w">Worker</box><col><box id="i">Images</box><box id="j">Files</box></col></row>
        <arrow from="q" to="w">consume</arrow><arrow from="w" to="g">results</arrow><arrow from="w" to="i,j">writes</arrow><arrow from="j" to="q">requeue</arrow></svg>
        """,
        """
        <svg>
        <group title="Active" id="active">
          <row>
            <box id="pending">Pending | scheduling, image pull</box>
            <box id="running" color="accent">Running | container active</box>
          </row>
        </group>
        <row>
          <box id="succeeded" color="success">Succeeded | all exited 0</box>
          <box id="failed" color="danger">Failed | error or evicted</box>
          <box id="unknown" color="warning">Unknown | node unreachable</box>
        </row>
        <arrow from="pending" to="running">scheduled, started</arrow>
        <arrow from="running" to="succeeded">all exit 0</arrow>
        <arrow from="running" to="failed">error exit, no restart</arrow>
        <arrow from="pending" to="failed" dash="true">startup or deadline failure</arrow>
        <arrow from="active" to="unknown" dash="true" both="true">node lost / restored</arrow>
        </svg>
        """,
        """
        <svg><row><box id="a">Running</box><box id="b">Stopped</box></row><group title="Later"><box id="c">Done</box></group>
        <arrow from="a" to="a">retries a few times before it gives up</arrow><arrow from="a" to="b">stop</arrow>
        <arrow from="b" to="b"/><arrow from="b" to="c">finish</arrow><arrow from="c" to="c">again</arrow></svg>
        """,
    ]

    @Test(arguments: blocks) func nothingCoversAnythingElse(_ block: String) throws {
        let tags = try #require(LayoutTags(block))
        let routes = try #require(tags.laidOut()).1
        let boxes = tags.root.all.filter { $0.kind == .box }
        for (index, box) in boxes.enumerated() {
            #expect(boxes[..<index].allSatisfy { !$0.frame.intersects(box.frame) })
            var parent = box.parent
            while let known = parent {
                #expect(known.frame.insetBy(dx: -0.5, dy: -0.5).contains(box.frame))
                parent = known.parent
            }
        }
        #expect(routes.count == tags.arrows.count)
        for route in routes {
            for (start, end) in zip(route.points, route.points.dropFirst()) {
                #expect(start.x == end.x || start.y == end.y)
                let line = CGRect(x: min(start.x, end.x), y: min(start.y, end.y), width: abs(start.x - end.x), height: abs(start.y - end.y))
                #expect(boxes.allSatisfy { !$0.frame.insetBy(dx: 1, dy: 1).intersects(line.insetBy(dx: -0.1, dy: -0.1)) })
            }
            let first = try #require(route.points.first), last = try #require(route.points.last)
            for (point, frame) in [(first, route.arrow.from.frame), (last, route.arrow.to.frame)] {
                #expect(frame.insetBy(dx: -0.5, dy: -0.5).contains(point) && !frame.insetBy(dx: 0.5, dy: 0.5).contains(point))
            }
            guard !route.arrow.label.isEmpty else { continue }
            #expect(route.labelLines.joined(separator: " ") == route.arrow.label)
            #expect(boxes.allSatisfy { !$0.frame.intersects(route.label) }, "\(route.arrow.label) covers a box")
            // On another's line it would read as that one's.
            for other in routes where other.arrow.tag != route.arrow.tag {
                for (start, end) in zip(other.points, other.points.dropFirst()) {
                    let line = CGRect(x: min(start.x, end.x), y: min(start.y, end.y), width: abs(start.x - end.x), height: abs(start.y - end.y))
                    #expect(!line.insetBy(dx: -0.1, dy: -0.1).intersects(route.label), "\(route.arrow.label) is on another line")
                }
            }
            #expect(routes.allSatisfy { $0.label == route.label || !$0.label.intersects(route.label) })
        }
    }

    @Test(arguments: blocks) func itFitsAnAnswerAndIsTheSameEveryTime(_ block: String) throws {
        let drawing = try #require(ThemedDrawing(block))
        #expect(drawing.size.width <= 710 && drawing.source == block)
        #expect(LayoutTags(block)?.svg() == LayoutTags(block)?.svg())
    }

    @Test func eachWordFitsItsBox() throws {
        let tags = try #require(LayoutTags("<svg><box>Supercalifragilisticexpialidociousness_and_more.jsonl | several quieter words that need more than one line</box></svg>"))
        _ = try #require(LayoutPlacement(tags))
        let box = try #require(tags.root.children.first)
        #expect(box.nameLines.count == 1 && box.detailLines.count > 1)
        #expect(box.nameLines.allSatisfy { LayoutPlacement.width($0, size: 13, isBold: true) <= box.frame.width })
    }

    @Test func tooMuchStaysCode() {
        func boxes(_ count: Int) -> String { (0..<count).map { "<box id=\"b\($0)\">Box</box>" }.joined() }
        #expect(ThemedDrawing("<svg>\(boxes(90))</svg>") == nil)
        #expect(ThemedDrawing("<svg><row>\(boxes(20))</row></svg>") == nil)
        #expect(ThemedDrawing("<svg>" + String(repeating: "<col>", count: 5000) + "</svg>") == nil)
        #expect(ThemedDrawing("<svg><box id=\"a\">\(String(repeating: "<b>", count: 9000))") == nil)
    }

    @MainActor @Test func webKitDrawsIt() async throws {
        let drawing = try #require(ThemedDrawing(Self.blocks[0]))
        let colors = Dictionary(uniqueKeysWithValues: ThemedDrawing.colorNames.map { ($0, "#336699") })
        #expect(await SVGRenderer.shared.draw(Data(drawing.filled(colors).utf8), pixels: drawing.size) != nil)
    }
}
