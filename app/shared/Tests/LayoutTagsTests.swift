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
        // A long label on an arrow back to its own box, below another box.
        """
        <svg><row><box id="a">API</box><box id="b">Worker</box></row><box id="c">Scheduler</box>
        <arrow from="a" to="b">enqueue</arrow>
        <arrow from="c" to="c">polls for due jobs every 30 seconds, then sleeps until the next one</arrow></svg>
        """,
        // Arrows that once left where another arrived.
        """
        <svg>
        <box id="v">View</box><row><box id="m">Model</box><box id="c">Controller</box></row>
        <arrow from="v" to="c">user action</arrow>
        <arrow from="c" to="m">updates</arrow>
        <arrow from="m" to="v">notifies</arrow>
        <arrow from="c" to="v">selects</arrow>
        </svg>
        """,
        """
        <svg>
        <row><box id="o">Order</box><box id="p">Payment</box><box id="i">Inventory</box><box id="s">Shipping</box></row><box id="c" color="accent">Coordinator</box>
        <arrow from="c" to="o">create</arrow>
        <arrow from="c" to="p">charge</arrow>
        <arrow from="c" to="i">reserve</arrow>
        <arrow from="c" to="s">book</arrow>
        <arrow from="p" to="c" color="danger">declined</arrow>
        <arrow from="i" to="c" color="danger">out of stock</arrow>
        <arrow from="s" to="c" color="danger">no carrier</arrow>
        </svg>
        """,
        // One whose label once hid its own arrowhead.
        """
        <svg>
        <box id="u">Browser</box>
        <box id="cdn" color="accent">CDN | serves cached files at the edge</box>
        <box id="lb">Load balancer | picks a healthy server</box>
        <group title="API servers" id="api"><row><box>API 1</box><box>API 2</box></row></group>
        <row><box id="redis">Redis | cache</box><box id="q">Job queue</box><box id="pg">Postgres primary | reads and writes</box></row>
        <row><box id="s3">Object storage | files</box><box id="w">Worker</box><box id="rep">Postgres replica | read-only copy</box></row>
        <arrow from="u" to="cdn">HTTPS</arrow>
        <arrow from="cdn" to="lb">cache miss or API call</arrow>
        <arrow from="lb" to="api"/>
        <arrow from="api" to="redis">check first</arrow>
        <arrow from="api" to="q">slow work</arrow>
        <arrow from="api" to="pg">query</arrow>
        <arrow from="q" to="w" dash="true">async</arrow>
        <arrow from="w" to="s3">store files</arrow>
        <arrow from="w" to="pg">save results</arrow>
        <arrow from="pg" to="rep" dash="true">replicates</arrow>
        </svg>
        """,
        // Answers whose labels once landed on another arrow's line.
        """
        <svg>
        <box id="pending" color="info">Pending | accepted, awaiting node and images</box>
        <row>
        <box id="running" color="accent">Running | bound to node, containers active</box>
        <box id="unknown" color="warning">Unknown | kubelet unreachable</box>
        </row>
        <group title="Terminal (not restarted)" id="terminal">
        <row>
        <box id="succeeded" color="success">Succeeded | all containers exited 0</box>
        <box id="failed" color="danger">Failed | non-zero exit or evicted</box>
        </row>
        </group>
        <arrow from="pending" to="running">scheduled and started</arrow>
        <arrow from="pending" to="failed">init fails or deadline</arrow>
        <arrow from="running" to="succeeded">all exit 0</arrow>
        <arrow from="running" to="failed">error exit or killed</arrow>
        <arrow from="running" to="unknown" both="true" dash="true">node lost / recovers</arrow>
        </svg>
        """,
        """
        <svg>
          <box id="pending" color="info">Pending | Waiting for scheduling, images, or setup</box>
          <box id="running" color="accent">Running | At least one container running, starting, or restarting</box>
          <row>
            <box id="success" color="success">Succeeded | All containers exited successfully</box>
            <box id="failed" color="danger">Failed | At least one container failed</box>
          </row>
          <box id="unknown" color="warning">Unknown | Kubernetes cannot determine Pod status</box>
          <arrow from="pending" to="running">Scheduled and containers created</arrow>
          <arrow from="running" to="success">All exit successfully; no restarts</arrow>
          <arrow from="running" to="failed">Failure; no more restarts</arrow>
          <arrow from="pending" to="failed">Terminal startup failure or eviction</arrow>
          <arrow from="running" to="unknown" dash="true" both="true">Node communication lost or restored</arrow>
          <text>Container restarts can occur within Running, depending on restartPolicy.</text>
          <text>CrashLoopBackOff and Terminating are display statuses, not Pod phases.</text>
        </svg>
        """,
        """
        <svg>
        <group title="Active" id="active">
        <row>
        <box id="pending" color="warning">Pending | scheduling, pulling, init</box>
        <box id="running" color="accent">Running | running or restarting</box>
        </row>
        </group>
        <row>
        <box id="succeeded" color="success">Succeeded | all exited 0</box>
        <box id="failed" color="danger">Failed | error exit or evicted</box>
        <box id="unknown" color="muted">Unknown | node unreachable</box>
        </row>
        <arrow from="pending" to="running">scheduled, containers start</arrow>
        <arrow from="running" to="succeeded" color="success">all exit 0, no restart</arrow>
        <arrow from="running" to="failed" color="danger">error exit, no restart</arrow>
        <arrow from="pending" to="failed" color="danger">init fails or deadline</arrow>
        <arrow from="active" to="unknown" color="muted">kubelet contact lost</arrow>
        <arrow from="unknown" to="running" color="muted">node reconnects</arrow>
        </svg>
        """,
        """
        <svg>
        <group title="Clients">
        <row><group title="Direct" id="clients"><row><box>Terminal UI</box><box>Pcode.app</box><box>ACP client</box></row></group><col><box id="iphone">iPhone app</box><box id="gw">Mobile gateway</box></col></row>
        </group>
        <group title="Session host">
        <box id="sock">Socket server</box>
        <box id="check">Turn running? | no: start, yes: steer</box>
        </group>
        <group title="Agent">
        <box id="loop" color="accent">Agent loop</box>
        <row><box id="plan">Plan store</box><box id="compact">Compaction</box><box id="tools">Tool runner</box></row>
        </group>
        <row><group title="Models" id="models"><col><box>Claude</box><box>Gemini</box><box>OpenAI</box></col></group><group title="Tools" id="work"><col><box>Shell jobs</box><box>File edits</box><box>MCP servers</box></col></group><box id="sub">Sub-agents</box></row>
        <group title="Disk">
        <row><box id="transcript">transcript.jsonl</box><box id="steps">steps.sqlite3</box><box id="errors" color="danger">errors.log</box></row>
        </group>
        <arrow from="iphone" to="gw"/>
        <arrow from="clients, gw" to="sock"/>
        <arrow from="sock" to="check"/>
        <arrow from="check" to="loop">start or steer</arrow>
        <arrow from="loop" to="plan, tools"/>
        <arrow from="loop" to="compact" both="true">context full</arrow>
        <arrow from="loop" to="models">calls</arrow>
        <arrow from="tools" to="work, sub">runs</arrow>
        <arrow from="sub" to="loop" dash="true">new agent loop</arrow>
        <arrow from="loop" to="transcript, steps"/>
        <arrow from="loop" to="errors" color="danger">on failure</arrow>
        <arrow from="tools" to="transcript"/>
        <arrow from="transcript" to="sock" dash="true">replay</arrow>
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
            // One leaving where another arrives would look like a single arrow pointing both ways.
            for other in routes where !other.arrow.pointsBack && !route.arrow.pointsBack && other.arrow.tag != route.arrow.tag {
                let start = try #require(other.points.first)
                #expect(abs(start.x - last.x) + abs(start.y - last.y) >= 7, "\(route.arrow.label) meets \(other.arrow.label)")
            }
            guard !route.arrow.label.isEmpty else { continue }
            #expect(route.labelLines.joined(separator: " ") == route.arrow.label)
            #expect(boxes.allSatisfy { !$0.frame.intersects(route.label) }, "\(route.arrow.label) covers a box")
            #expect(route.heads.allSatisfy { !$0.intersects(route.label) }, "\(route.arrow.label) hides an arrowhead")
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

    /// Making way for labels once took seconds here. Counted, not timed: a busy machine is slow.
    @Test func aTangleGetsFewRepairs() throws {
        let rows = (0..<8).map { row in "<row>" + (0..<3).map { "<box id=\"b\(row * 3 + $0)\">Box \(row * 3 + $0)</box>" }.joined() + "</row>" }
        let arrows = (0..<40).map { "<arrow from=\"b\($0 * 7 % 24)\" to=\"b\(($0 * 7 + 1 + $0 % 6) % 24)\">label number \($0)</arrow>" }
        let tags = try #require(LayoutTags("<svg>\((rows + arrows).joined())</svg>"))
        _ = try #require(LayoutPlacement(tags))
        var effort = LayoutRoutes.effort
        let routes = try #require(LayoutRoutes(tags, effort: &effort))
        // Some labels are left unclear, and only the repair under way may overrun.
        #expect(routes.misplaced > 0 && effort <= 0)
        #expect(LayoutRoutes.effort - effort < LayoutRoutes.effort + 10 * 40 * 40)
        #expect(tags.laidOut() != nil)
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
        #expect(await DrawingCasesTests.patientRenderer().draw(Data(drawing.filled(colors).utf8), pixels: drawing.size) != nil)
    }
}
