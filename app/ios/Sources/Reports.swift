import Foundation
import MetricKit

/// What the app did lately, for finding out why it crashed, froze or showed nothing. On disk
/// at once, so it survives that. IDs, counts and times only: never text of a conversation.
@MainActor final class Trail {
    static let limit = 1000

    /// Of this run, the oldest first.
    private(set) var lines: [String] = []
    /// Of the run before, which is the one that crashed when a report comes.
    let before: [String]
    private let file: URL?
    private var handle: FileHandle?

    /// `folder` is where it is kept, or nil to keep it only while the app runs.
    init(folder: URL? = nil) {
        file = folder?.appending(path: "trail.log")
        before = file.flatMap { try? String(contentsOf: $0, encoding: .utf8) }?
            .split(separator: "\n").map(String.init) ?? []
        guard let folder, let file else { return }
        let files = FileManager.default
        try? files.createDirectory(at: folder, withIntermediateDirectories: true)
        // Kept for `devicectl`, which can copy it off a phone that never sent it.
        let old = folder.appending(path: "trail-before.log")
        try? files.removeItem(at: old)
        try? files.moveItem(at: file, to: old)
        restart()
    }

    func note(_ event: String) {
        let line = "\(Date.now.formatted(.iso8601.time(includingFractionalSeconds: true))) \(event)"
        lines.append(line)
        if lines.count > Self.limit {
            lines.removeFirst(Self.limit / 2)
            restart()
        } else {
            try? handle?.write(contentsOf: Data("\(line)\n".utf8))
        }
    }

    /// Write the file anew, with the lines there are.
    private func restart() {
        guard let file else { return }
        try? handle?.close()
        try? Data(lines.map { "\($0)\n" }.joined().utf8).write(to: file)
        handle = try? FileHandle(forWritingTo: file)
        _ = try? handle?.seekToEnd()
    }
}

/// Reports of crashes and freezes, which iOS hands over when the app next starts, kept with the
/// `Trail` until a Mac has them (`src/pcode/mobile_reports.py`).
@MainActor final class Reports: NSObject {
    /// The Mac takes no more. A long one has a call stack for each of many threads.
    static let maxBytes = 5_000_000
    static let limit = 20

    struct Report: Equatable {
        let name: String
        let data: Data
    }

    let trail: Trail
    /// A new one came while the app runs.
    var onNew: () -> Void = {}
    private let folder: URL?

    init(folder: URL? = nil) {
        self.folder = folder?.appending(path: "pending")
        trail = Trail(folder: folder)
    }

    /// The ones of this app, listening for more.
    static func launched() -> Reports {
        let reports = Reports(folder: URL.applicationSupportDirectory.appending(path: "Reports"))
        MXMetricManager.shared.add(reports)
        return reports
    }

    /// `diagnostics` is iOS's own JSON.
    func keep(_ diagnostics: Data, kind: String) {
        guard let folder, let said = try? JSONSerialization.jsonObject(with: diagnostics),
              let data = try? JSONSerialization.data(withJSONObject: [
                  "diagnostics": said, "trail_before": trail.before, "trail": trail.lines,
              ]), data.count <= Self.maxBytes else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // The time first, so they sort by it, and a name of its own when two come at once.
        let time = Date.now.formatted(.iso8601.dateSeparator(.omitted).timeSeparator(.omitted))
        let name = "\(time)-\(kind)-\(UUID().uuidString.prefix(8))"
        try? data.write(to: folder.appending(path: "\(name).json"), options: .atomic)
        for old in files().dropLast(Self.limit) { try? FileManager.default.removeItem(at: old) }
        onNew()
    }

    /// The oldest first.
    func pending() -> [Report] {
        files().compactMap { file in
            (try? Data(contentsOf: file)).map {
                Report(name: file.deletingPathExtension().lastPathComponent, data: $0)
            }
        }
    }

    /// A Mac has it.
    func remove(_ report: Report) {
        guard let folder else { return }
        try? FileManager.default.removeItem(at: folder.appending(path: "\(report.name).json"))
    }

    private func files() -> [URL] {
        guard let folder else { return [] }
        let found = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        return (found ?? []).filter { $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
}

extension Reports: MXMetricManagerSubscriber {
    nonisolated func didReceive(_ payloads: [MXDiagnosticPayload]) {
        let received = payloads.map { payload in
            let kind = if payload.crashDiagnostics?.isEmpty == false { "crash" }
                else if payload.hangDiagnostics?.isEmpty == false { "hang" }
                else { "other" }
            return (payload.jsonRepresentation(), kind)
        }
        Task { @MainActor in
            for (data, kind) in received { keep(data, kind: kind) }
        }
    }
}
