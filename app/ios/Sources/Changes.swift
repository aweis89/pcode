import SwiftUI

/// What a session changed and where that stands (`src/pcode/mobile_changes.py`).
struct Changes: Decodable, Equatable {
    struct File: Decodable, Equatable, Hashable, Identifiable {
        let id: String
        let path: String
        /// `added`, `deleted`, `renamed` or `modified`.
        let kind: String
        let added: Int
        let removed: Int

        var name: String { (path as NSString).lastPathComponent }
        var folder: String { (path as NSString).deletingLastPathComponent }

        /// The files to read in order: what is `listed`, and the one being read where it was,
        /// if it is no longer there.
        static func pages(_ listed: [File], keeping shown: File, at place: Int) -> [File] {
            guard !listed.contains(where: { $0.id == shown.id }) else { return listed }
            var files = listed
            files.insert(shown, at: min(place, files.count))
            return files
        }
    }

    struct Pull: Decodable, Equatable, Identifiable {
        let repo: String
        let number: Int
        let url: URL
        let title: String
        /// `OPEN`, `MERGED` or `CLOSED`. Empty when GitHub was not asked, or did not say.
        let state: String
        let draft: Bool
        /// `passed`, `failed`, `pending` or empty.
        let checks: String
        /// It holds the session's changes. Others only are ones it made, or its branch's in a
        /// shared checkout.
        let own: Bool

        var id: String { url.absoluteString }
    }

    /// Of all the files, also those not in `files`.
    let added: Int
    let removed: Int
    let count: Int
    /// `uncommitted`, `unmerged`, `unpushed`, `merged`, or empty when Git can't say.
    let state: String
    /// The branch they are meant for.
    let base: String
    let files: [File]
    let pulls: [Pull]
    /// What CI says of the commit the work was pushed in, if it says anything.
    var ci: CommitCI?

    private enum CodingKeys: String, CodingKey { case added, removed, count, state, base, files, pulls }

    var isEmpty: Bool { count == 0 && pulls.isEmpty }

    /// Where the changes stand, as Pcode.app's title bar has it. While the session works the
    /// files are still changing, so it doesn't say that they are not committed yet.
    func status(isWorking: Bool, now: Date = Date()) -> ChangesStatus? {
        let own = pulls.first(where: \.own)
        if state == "uncommitted" {
            guard isWorking else { return ChangesStatus(state: state, base: base) }
            return own?.state == "OPEN" ? own.flatMap(ChangesStatus.init) : nil
        }
        if let status = own.flatMap(ChangesStatus.init) { return status }
        if state == "merged", let status = ci.flatMap({ ChangesStatus($0, now: now) }) { return status }
        return isWorking && state != "merged" ? nil : ChangesStatus(state: state, base: base)
    }

    /// Exact under 1,000, then `1.2k`, `12k`, as in Pcode.app's title bar.
    static func compact(_ count: Int) -> String {
        switch count {
        case ..<1000: "\(count)"
        case ..<9950:
            (Double(count) / 1000).formatted(.number.precision(.fractionLength(0...1)).grouping(.never)) + "k"
        default: "\((count + 500) / 1000)k"
        }
    }
}

struct ChangesStatus: Equatable {
    enum Tone { case good, neutral, attention, bad }

    let text: String
    let symbol: String
    let tone: Tone

    init?(state: String, base: String) {
        let branch = base.isEmpty ? "its branch" : base
        switch state {
        case "uncommitted": (text, symbol, tone) = ("Uncommitted changes", "pencil.circle", .attention)
        case "unmerged": (text, symbol, tone) = ("Not merged into \(branch)", "arrow.triangle.branch", .neutral)
        case "unpushed": (text, symbol, tone) = ("Merged into \(branch), not pushed", "arrow.up.circle", .attention)
        case "merged": (text, symbol, tone) = ("Merged into \(branch)", "arrow.triangle.merge", .good)
        default: return nil
        }
    }

    init?(_ ci: CommitCI, now: Date) {
        guard let status = ci.status(now: now) else { return nil }
        (text, symbol, tone) = (status.text, status.symbol, ci.state == .failed ? .bad : .neutral)
    }

    init?(_ pull: Changes.Pull) {
        let number = "#\(pull.number)"
        switch (pull.state, pull.checks) {
        case ("MERGED", _): (text, symbol, tone) = ("\(number) merged", "arrow.triangle.merge", .good)
        case ("CLOSED", _): (text, symbol, tone) = ("\(number) closed", "xmark.circle", .neutral)
        case ("OPEN", "failed"): (text, symbol, tone) = ("\(number) checks failed", "xmark.circle.fill", .bad)
        case ("OPEN", "pending"): (text, symbol, tone) = ("\(number) checks running", "clock", .neutral)
        case ("OPEN", _) where pull.draft: (text, symbol, tone) = ("\(number) draft", "pencil.circle", .neutral)
        case ("OPEN", "passed"): (text, symbol, tone) = ("\(number) checks passed", "checkmark.circle.fill", .good)
        case ("OPEN", _): (text, symbol, tone) = ("\(number) open", "arrow.triangle.pull", .neutral)
        default: return nil
        }
    }
}

/// One line of a file's diff as it is drawn.
struct DiffLine: Equatable, Identifiable {
    enum Kind { case hunk, added, removed, context, note }

    let id: Int
    let kind: Kind
    let text: String

    static func lines(_ patch: String) -> [DiffLine] {
        guard !patch.isEmpty else { return [] }
        // The Mac sends hunks, and before them only what Git says of a rename or the like.
        var isInHunk = false
        return patch.split(separator: "\n", omittingEmptySubsequences: false).enumerated().map { index, line in
            if let header = line.firstMatch(of: /^@@ -\d+(?:,\d+)? \+(\d+)(?:,\d+)? @@ ?(.*)$/) {
                isInHunk = true
                let place = header.2.isEmpty ? "" : "  \(header.2)"
                return DiffLine(id: index, kind: .hunk, text: "Line \(header.1)\(place)")
            }
            let kind: Kind = switch line.first {
            case "+" where isInHunk: .added
            case "-" where isInHunk: .removed
            case " ", nil: .context
            default: .note
            }
            if kind == .note { isInHunk = false }
            return DiffLine(id: index, kind: kind, text: String(line))
        }
    }

    /// With the colors the Mac found, if it has any.
    func colored(_ numbers: [Int]) -> AttributedString? {
        let spans = CodeColors.unpacked(numbers, length: text.utf16.count)
        guard !spans.isEmpty else { return nil }
        var text = AttributedString(text)
        for span in spans {
            if let range = Range(span.range, in: text) { text[range].swiftUI.foregroundColor = Color(uiColor: span.kind.color) }
        }
        return text
    }

    /// How many columns of a fixed-width font it takes. Chinese, emoji and the like take two.
    var columns: Int {
        text.unicodeScalars.reduce(0) { $0 + ($1.value < 0x1100 ? 1 : 2) }
    }
}
