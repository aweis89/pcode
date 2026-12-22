import Darwin
import Foundation

/// What a closed session's Peek leads with, read from `transcript.jsonl` without decoding the
/// rest of it: every question, the latest final answer, and the plan. Most of a journal's bytes
/// are tool calls and their output, which this never parses, so the card is ready long before
/// the whole transcript is. Earlier answers are left out (`PCodePeekDigestCache.loadFullTree`).
struct PCodePeekDigest: Equatable, Sendable {
    /// Every turn, but only the turns from the latest answer on have their messages.
    let tree: PCodeConversationTree
    let plan: [PCodePlanItem]

    var hasAnswer: Bool { PCodeSessionResults.hasAnswer(in: tree) }

    private enum LineKind {
        /// Turn boundaries and branch moves: always decoded.
        case structure
        case message
        /// Where a model response ended, or the user wrote mid-turn: which messages were replies.
        case boundary
        /// A tool call or an edit, which matters only after a turn's last message.
        case toolLike
        case plan
    }

    private struct Line {
        let kind: LineKind
        let range: Range<Int>
        /// Index into `mainTurns` of the main turn being recorded here (-1 before the first).
        var turn = -1
    }

    private static let kindsByName: KeyValuePairs<String, LineKind> = [
        "turn_started": .structure, "turn_completed": .structure, "turn_failed": .structure,
        "turn_cancelled": .structure, "tree_selected": .structure, "compaction_checkpoint": .structure,
        "Message": .message, "ResponseEnd": .boundary, "steering": .boundary, "ToolStarted": .toolLike, "EditCompleted": .toolLike, "PlanUpdated": .plan,
    ]
    private static let kinds: [(name: [UInt8], kind: LineKind)] =
        kindsByName.map { (name: Array($0.key.utf8), kind: $0.value) }
    private static let kindPrefix = Array("\"kind\": \"".utf8)

    /// The lines worth keeping, found by their `kind` alone.
    private static func scan(_ raw: UnsafeRawBufferPointer) -> [Line] {
        guard let base = raw.baseAddress else { return [] }
        var lines: [Line] = []
        var start = 0
        while start < raw.count {
            let newline = memchr(base + start, 0x0A, raw.count - start)
            let end = newline.map { base.distance(to: UnsafeRawPointer($0)) } ?? raw.count
            defer { start = end + 1 }
            // `kind` follows the version and time, within the first couple of hundred bytes.
            let window = min(end - start, 200)
            guard window > 0,
                  let found = memmem(base + start, window, kindPrefix, kindPrefix.count)
            else { continue }
            let name = base.distance(to: UnsafeRawPointer(found)) + kindPrefix.count
            let match = kinds.first { candidate in
                name + candidate.name.count < end
                    && raw[name + candidate.name.count] == 0x22
                    && memcmp(base + name, candidate.name, candidate.name.count) == 0
            }
            if let match { lines.append(Line(kind: match.kind, range: start..<end)) }
        }
        return lines
    }

    static func parse(journalData data: Data) -> PCodePeekDigest {
        // Offsets below count from the start of the buffer.
        let data = data.startIndex == 0 ? data : Data(data)
        var lines = data.withUnsafeBytes(scan)
        func record(_ line: Line) -> [String: Any]? {
            (try? JSONSerialization.jsonObject(with: data[line.range])) as? [String: Any]
        }

        var tree = PCodeConversationTree()
        var mainTurns: [String] = []
        for index in lines.indices {
            if lines[index].kind == .structure, let object = record(lines[index]) {
                tree.consume(record: object)
                if PCodeJournalBranches.isMainTurnStart(object) {
                    mainTurns.append(object["run_id"] as? String ?? "")
                }
            }
            lines[index].turn = mainTurns.count - 1
        }

        // Newest first, back to the user's own request whose answer turns up, through whatever the
        // session continued by itself and requests that failed: the grouping needs all of it.
        var foundAnswer = false
        /// A report that came in by itself, an answer only if the request before it finished.
        var foundReport = false
        let path = tree.activePathSet()
        var upper = lines.count
        while upper > 0 {
            let turn = lines[upper - 1].turn
            let lower = (lines[..<upper].lastIndex { $0.turn != turn }).map { $0 + 1 } ?? 0
            defer { upper = lower }
            guard turn >= 0, path.contains(mainTurns[turn]) else { continue }
            let id = mainTurns[turn]
            /// `line`'s record if it belongs to the turn itself and not to a side question in it.
            func own(_ line: Line) -> [String: Any]? {
                guard var object = record(line) else { return nil }
                let run = object["run_id"] as? String ?? ""
                guard run.isEmpty || run == id else { return nil }
                object["run_id"] = id
                return object
            }
            // The messages first: tools matter only after the last of them that isn't blank (as
            // in `consume`), or between one and the end of its response.
            var messages: [Int: [String: Any]] = [:]
            var lastMessage = upper
            for index in lower..<upper where lines[index].kind == .message {
                guard let object = own(lines[index]) else { continue }
                messages[index] = object
                let text = object["markdown"] as? String ?? ""
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { lastMessage = index }
            }
            // A tool call right after a message or a mid-turn question changes what it was.
            var toolMatters = false
            for index in lower..<upper {
                switch lines[index].kind {
                case .message:
                    guard let object = messages[index] else { continue }
                    tree.consume(record: object)
                    toolMatters = true
                case .boundary:
                    guard let object = own(lines[index]) else { continue }
                    tree.consume(record: object)
                    if object["kind"] as? String == "steering" { toolMatters = true }
                case .toolLike:
                    guard toolMatters || index > lastMessage, let object = own(lines[index]) else { continue }
                    tree.consume(record: object)
                    if (object["parent_call_id"] as? String ?? "").isEmpty { toolMatters = false }
                case .structure, .plan: continue
                }
            }
            guard let node = tree.nodesByID[id] else { continue }
            if node.drivesRequest {
                if node.finalAnswer != nil || (foundReport && node.status == .completed) { foundAnswer = true }
                foundReport = false
            } else if node.finalAnswer != nil {
                foundReport = true
            }
            if foundAnswer, !node.continuation, !node.isAutomatic { break }
        }

        var plan: [PCodePlanItem] = []
        for line in lines.reversed() where line.kind == .plan {
            guard let object = record(line) else { continue }
            let run = (object["run_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? (line.turn >= 0 ? mainTurns[line.turn] : "")
            if tree.isEmpty || path.contains(run) {
                plan = PCodePlanItem.decode(object["items"])
                break
            }
        }
        return PCodePeekDigest(tree: tree, plan: plan)
    }
}

/// Digests of the sessions peeked lately, and the full trees of those whose earlier answers
/// were opened, each good for as long as the journal it was read from is unchanged. Returning
/// to a session draws from here in the same frame.
@MainActor
final class PCodePeekDigestCache {
    static let shared = PCodePeekDigestCache()
    static let capacity = 64
    /// A full tree holds every answer of its session, so fewer are kept.
    static let fullTreeCapacity = 8

    private struct Entry<Value> {
        let stamp: PCodeJournalStamp
        let value: Value
    }

    /// The newest `capacity` values, by session.
    private struct Store<Value> {
        let capacity: Int
        private(set) var entries: [String: Entry<Value>] = [:]
        private var order: [String] = []

        init(capacity: Int) { self.capacity = capacity }

        mutating func value(_ id: String, stamp: PCodeJournalStamp) -> Value? {
            guard let entry = entries[id], entry.stamp == stamp else { return nil }
            order.removeAll { $0 == id }
            order.append(id)
            return entry.value
        }

        mutating func insert(_ value: Value, id: String, stamp: PCodeJournalStamp) {
            entries[id] = Entry(stamp: stamp, value: value)
            order.removeAll { $0 == id }
            order.append(id)
            while order.count > capacity { entries.removeValue(forKey: order.removeFirst()) }
        }

        mutating func removeAll() {
            entries.removeAll()
            order.removeAll()
        }
    }

    private let root: URL
    private var digests = Store<PCodePeekDigest>(capacity: PCodePeekDigestCache.capacity)
    private var fullTrees = Store<PCodeConversationTree>(capacity: PCodePeekDigestCache.fullTreeCapacity)
    private var inFlight: [String: Task<PCodePeekDigest?, Never>] = [:]
    private var inFlightTrees: [String: Task<PCodeConversationTree?, Never>] = [:]

    init(root: URL = PCodeSessionInfo.root) {
        self.root = root
    }

    private func stamp(_ sessionID: String) -> PCodeJournalStamp? {
        PCodeJournalStamp(path: root.appendingPathComponent(sessionID).appendingPathComponent("transcript.jsonl").path)
    }

    func cached(_ sessionID: String) -> PCodePeekDigest? {
        stamp(sessionID).flatMap { digests.value(sessionID, stamp: $0) }
    }

    /// The session's digest, read off the main thread unless cached. Nil when there is no
    /// journal to read. Callers asking while a read is out share it.
    func load(_ sessionID: String) async -> PCodePeekDigest? {
        if let cached = cached(sessionID) { return cached }
        if let running = inFlight[sessionID] { return await running.value }
        let root = root
        let task = Task { [weak self] () -> PCodePeekDigest? in
            let read = await Task.detached(priority: .userInitiated) {
                PCodeConversationTree.readJournal(sessionID: sessionID, root: root).map {
                    (digest: PCodePeekDigest.parse(journalData: $0.data), stamp: $0.stamp)
                }
            }.value
            self?.inFlight[sessionID] = nil
            guard let read else { return nil }
            self?.digests.insert(read.digest, id: sessionID, stamp: read.stamp)
            return read.digest
        }
        inFlight[sessionID] = task
        return await task.value
    }

    /// Every turn with its answer, for opening an earlier question. Nil when it can't be read.
    /// Questions opened together share one read.
    func loadFullTree(_ sessionID: String) async -> PCodeConversationTree? {
        if let stamp = stamp(sessionID), let cached = fullTrees.value(sessionID, stamp: stamp) { return cached }
        if let running = inFlightTrees[sessionID] { return await running.value }
        let root = root
        let task = Task { [weak self] () -> PCodeConversationTree? in
            let read = await Task.detached(priority: .userInitiated) {
                PCodeConversationTree.readJournal(sessionID: sessionID, root: root).map {
                    (tree: PCodeConversationTree.parse(journalData: $0.data), stamp: $0.stamp)
                }
            }.value
            self?.inFlightTrees[sessionID] = nil
            guard let read else { return nil }
            self?.fullTrees.insert(read.tree, id: sessionID, stamp: read.stamp)
            return read.tree
        }
        inFlightTrees[sessionID] = task
        return await task.value
    }

    func trim(for level: PCodeMemoryPressure.Level) {
        fullTrees.removeAll()
        if level == .critical { digests.removeAll() }
    }
}
