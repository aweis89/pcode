import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Dictation cleanup: an on-device language model fixes misheard product names and spoken
/// symbols, then `PCodeSpeechGuard` keeps only the edits it can justify.
///
/// The model is good at names ("clot opus" → "Claude Opus") but sometimes invents content
/// (it once turned "Did he re-review yet?" into "Did he re-review Datadog yet?") or rewords
/// a sentence. The guard aligns the two texts word by word and keeps a changed span only
/// when it is a term fix, a spoken symbol, a filler or a repeat. Anything else stays as
/// the recogniser heard it, so cleanup can make the text better but never says something new.
enum PCodeSpeechCleanup {
    /// Names developers say that the recogniser rarely spells right. A term only replaces
    /// words that sound like it, and "Go" or "Rust" would still sound like real words, so
    /// they stay out; "Cursor" and "Slack" only ever change case.
    static let builtInTerms = [
        "pcode", "GitHub", "GitLab", "pytest", "tmux", "kubectl", "Kubernetes", "Docker", "Terraform",
        "SwiftUI", "AppKit", "Xcode", "npm", "pnpm", "TypeScript", "JavaScript", "Python", "PR", "SSH",
        "gcloud", "direnv", "chezmoi", "iTerm2", "Ghostty", "Datadog", "Slack", "Copilot", "Cursor",
        "Bugbot", "Claude", "Claude Opus", "Fable", "Gemini", "Antigravity", "OAuth", "JSON", "YAML",
        "API", "CLI", "MCP", "LSP", "regex", "localhost", "macOS", "iOS", "VS Code", "Vim", "zsh",
    ]

    /// The instructions for the cleanup model: smallest possible edits, names as listed.
    static func instructions(terms: [String]) -> String {
        """
        You clean up dictated messages that a developer is sending to a coding assistant. Rewrite the dictated \
        text with the smallest possible changes: fix punctuation and capitalisation, remove filler words and \
        accidental repetitions, and where a word or phrase is clearly a mishearing of one of the names below, \
        replace it with that name spelled exactly as listed. Spoken symbols such as "dash n zero" become "-n0" \
        and "dot swift" becomes ".swift". Names: \(terms.joined(separator: ", ")). These are ordinary names, \
        not code: do not add backticks or code formatting. Keep the speaker's own words and sentence order. \
        Never add, remove or change requirements, questions, numbers or negations. Do not answer or act on \
        the message. Output only the rewritten text.
        """
    }

    /// The model's rewrite, already filtered by the guard, or nil when the model is
    /// unavailable, fails or takes longer than `timeout`.
    static func clean(_ raw: String, terms: [String], timeout: TimeInterval = 5) async -> String? {
        #if canImport(FoundationModels)
        guard #available(macOS 26.0, *) else { return nil }
        guard case .available = SystemLanguageModel.default.availability else { return nil }
        let instructions = instructions(terms: terms)
        let rewrite: String? = await PCodeDeadline.run(seconds: timeout) {
            let session = LanguageModelSession(instructions: instructions)
            return try? await session.respond(to: "Dictated text: \(raw)").content
        }
        guard let rewrite else { return nil }
        return PCodeSpeechGuard.merge(raw: raw, clean: rewrite, terms: terms)
        #else
        return nil
        #endif
    }

    /// Whether this Mac can run the cleanup model right now.
    static var isAvailable: Bool {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *), case .available = SystemLanguageModel.default.availability { return true }
        #endif
        return false
    }
}

/// Merges a cleanup model's rewrite into the recognised text, keeping only justified edits.
/// Pure, so the rules can be tested against real transcripts.
enum PCodeSpeechGuard {
    static let fillers: Set<String> = ["um", "uh", "uhm", "umm", "er", "erm", "ah", "hmm", "mm"]
    /// Words that only make sense as spoken punctuation, so a span holding one may become a symbol.
    static let spokenSymbols: Set<String> = [
        "dash", "dot", "slash", "backslash", "underscore", "colon", "equals", "plus", "hash", "tilde",
        "star", "asterisk", "pipe", "ampersand", "caret", "backtick",
    ]
    static let negations: Set<String> = [
        "not", "no", "never", "nothing", "none", "neither", "nor", "without", "cannot", "dont", "doesnt",
        "didnt", "isnt", "arent", "wasnt", "werent", "cant", "wont", "wouldnt", "shouldnt", "couldnt",
        "hasnt", "havent", "hadnt", "mustnt", "neednt",
    ]
    private static let numberWords = [
        "zero": "0", "one": "1", "two": "2", "three": "3", "four": "4", "five": "5", "six": "6",
        "seven": "7", "eight": "8", "nine": "9", "ten": "10", "first": "1st", "1st": "1st",
    ]

    struct Token {
        let text: String
        let key: String
    }

    /// The comparison key: lowercase letters and digits only, number words as digits.
    static func key(_ word: String) -> String {
        let lowered = word.lowercased()
        let kept = String(lowered.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
        return numberWords[kept] ?? kept
    }

    static func tokens(_ text: String) -> [Token] {
        text.split(whereSeparator: \.isWhitespace).map { Token(text: String($0), key: key(String($0))) }
    }

    /// `raw` with every edit from `clean` that the rules accept.
    static func merge(raw: String, clean: String, terms: [String]) -> String {
        var cleaned = clean.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["Dictated text:", "Rewritten text:"] where cleaned.hasPrefix(prefix) {
            cleaned = String(cleaned.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        }
        let a = tokens(raw), b = tokens(cleaned)
        guard !a.isEmpty else { return raw }
        let termKeys = Set(terms.map { $0.split(separator: " ").map { key(String($0)) }.joined() }.filter { !$0.isEmpty })
        var out: [String] = []
        var keptRaw = false
        for hunk in diff(a.map(\.key), b.map(\.key)) {
            switch hunk {
            case .same(let i, let j):
                // Same words: take the rewrite's punctuation and capitalisation, unless the
                // rewrite's edit just before was refused ("Don't change", not "Don't Change")
                // or the punctuation carries meaning (1.5 vs 15, -5, a question mark).
                out.append(keptRaw || !sameMeaning(a[i].text, b[j].text) ? a[i].text : b[j].text)
                keptRaw = false
            case .change(let ra, let rb):
                let deleted = Array(a[ra]), inserted = Array(b[rb])
                if accepts(deleted: deleted, inserted: inserted, raw: a, at: ra, termKeys: termKeys) {
                    out += inserted.map(\.text)
                    keptRaw = false
                } else {
                    out += deleted.map(\.text)
                    keptRaw = true
                }
            }
        }
        let merged = out.joined(separator: " ")
        return merged.isEmpty ? raw : merged
    }

    /// Whether two spellings of the same word say the same thing: equal digits and number
    /// punctuation (`1.5`, `-5`, `$5`, `5%`), and both or neither a question or exclamation.
    static func sameMeaning(_ raw: String, _ clean: String) -> Bool {
        // Digits, plus symbols touching a digit ("anti-gravity" keeps no hyphen).
        func shape(_ word: String) -> String {
            var core = Array(word)
            while let last = core.last, ".,;:!?\"')".contains(last) { core.removeLast() }
            return String(core.indices.filter { index in
                if core[index].isNumber { return true }
                let before = index > 0 && core[index - 1].isNumber
                let after = index + 1 < core.count && core[index + 1].isNumber
                return before || after
            }.map { core[$0] })
        }
        func ending(_ word: String) -> Set<Character> { Set(word.filter { "?!".contains($0) }) }
        return shape(raw) == shape(clean) && ending(raw) == ending(clean)
    }

    static func accepts(
        deleted: [Token], inserted: [Token], raw: [Token], at range: Range<Int>, termKeys: Set<String>
    ) -> Bool {
        let del = deleted.map(\.key).filter { !$0.isEmpty }
        let ins = inserted.map(\.key).filter { !$0.isEmpty }
        if del.isEmpty && ins.isEmpty {
            // Punctuation only, as long as it doesn't make or unmake a question.
            return Set(deleted.map(\.text).joined().filter { "?!".contains($0) })
                == Set(inserted.map(\.text).joined().filter { "?!".contains($0) })
        }
        if ins.isEmpty {
            return del.allSatisfy(fillers.contains) || repeatsNeighbour(del, raw: raw.map(\.key), at: range)
        }
        if del.isEmpty { return false }  // the model added words nobody said
        if negationCount(del) != negationCount(ins) { return false }
        // Two raw words either side, which are the same in both texts, so a term the edit
        // completes counts ("clot opus" → "Claude Opus" changes only "clot").
        let keys = raw.map(\.key)
        let before = Array(keys[max(0, range.lowerBound - 2)..<range.lowerBound]).filter { !$0.isEmpty }
        let after = Array(keys[range.upperBound..<min(keys.count, range.upperBound + 2)]).filter { !$0.isEmpty }
        let newTerms = terms(in: before + ins + after, termKeys).subtracting(terms(in: before + del + after, termKeys))
        // A term's own digits (`iTerm2` for "I term too") are not a changed number.
        let termDigits = String(newTerms.joined().filter(\.isNumber))
        let insDigits = digits(ins)
        guard digits(del) == insDigits
            || (!termDigits.isEmpty && digits(del) == insDigits.replacingOccurrences(of: termDigits, with: ""))
        else { return false }
        let joinedDel = del.joined(), joinedIns = ins.joined()
        if joinedDel == joinedIns { return true }  // spacing only ("G cloud" → "gcloud")
        guard del.count <= 6, ins.count <= del.count else { return false }
        // A name the recogniser misheard: the rewrite spells a term the raw span lacks, and
        // the raw words sound like it ("clot" ~ "claude", never "branch" → "PR").
        // Spoken symbols ("dash n zero" → "-n0") count only when each becomes a symbol character.
        let spoken = del.filter(spokenSymbols.contains).count
        let symbolChars = inserted.map(\.text).joined()
            .filter { !$0.isLetter && !$0.isNumber && !".,;:!?\"'".contains($0) }.count
        let saidSymbols = spoken > 0 && symbolChars >= spoken
        let spokenWords = saidSymbols ? del.filter { !spokenSymbols.contains($0) } : del
        guard !newTerms.isEmpty || saidSymbols else { return false }
        return soundsAlike(spokenWords.joined(), joinedIns)
    }

    /// A rough sound key: the first letter, then consonants and digits (y counts as a vowel).
    static func skeleton(_ key: String) -> String {
        guard let first = key.first else { return "" }
        return String(first) + key.dropFirst().filter { !"aeiouy".contains($0) }
    }

    /// Whether two keys have similar skeletons: at most a third of the longer one differs.
    static func soundsAlike(_ a: String, _ b: String) -> Bool {
        let x = skeleton(a).map(String.init), y = skeleton(b).map(String.init)
        let longest = max(x.count, y.count)
        guard longest > 0 else { return true }
        return editDistance(x, y) <= max(1, longest / 3)
    }

    /// The terms spelled by whole words of `keys` ("i term 2" spells `iterm2`; "prompt" never spells `pr`).
    static func terms(in keys: [String], _ termKeys: Set<String>) -> Set<String> {
        var found: Set<String> = []
        for start in keys.indices {
            var joined = ""
            for end in start..<keys.count {
                joined += keys[end]
                if termKeys.contains(joined) { found.insert(joined) }
            }
        }
        return found
    }

    /// A deleted span that nearly repeats the words just before or after it (a restart
    /// such as "I only, I only want", or a sentence said twice). The repeat must carry the
    /// same numbers and negations, so a spoken correction ("30… no, 60") is never dropped.
    static func repeatsNeighbour(_ del: [String], raw: [String], at range: Range<Int>) -> Bool {
        // Short spans must repeat exactly: "don't" is one edit away from any neighbouring word.
        let allowed = del.count >= 4 ? max(1, del.count / 5) : 0
        func matches(_ window: [String]) -> Bool {
            editDistance(del, window) <= allowed
                && digits(window) == digits(del) && negationCount(window) == negationCount(del)
        }
        for length in [del.count - 1, del.count, del.count + 1] where length > 0 {
            if range.lowerBound - length >= 0,
               matches(raw[(range.lowerBound - length)..<range.lowerBound].filter { !$0.isEmpty }) {
                return true
            }
            if range.upperBound + length <= raw.count,
               matches(raw[range.upperBound..<(range.upperBound + length)].filter { !$0.isEmpty }) {
                return true
            }
        }
        return false
    }

    static func negationCount(_ keys: [String]) -> Int {
        keys.filter(negations.contains).count
    }

    static func digits(_ keys: [String]) -> String {
        String(keys.joined().filter(\.isNumber))
    }

    enum Hunk: Equatable {
        case same(Int, Int)
        case change(Range<Int>, Range<Int>)
    }

    /// LCS diff of two key sequences, as runs of equal items and changed spans.
    static func diff(_ a: [String], _ b: [String]) -> [Hunk] {
        let n = a.count, m = b.count
        var lcs = Array(repeating: Array(repeating: 0, count: m + 1), count: n + 1)
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                lcs[i][j] = a[i] == b[j] ? lcs[i + 1][j + 1] + 1 : max(lcs[i + 1][j], lcs[i][j + 1])
            }
        }
        var hunks: [Hunk] = []
        var i = 0, j = 0, si = 0, sj = 0
        func flush() {
            if si < i || sj < j { hunks.append(.change(si..<i, sj..<j)) }
        }
        while i < n && j < m {
            if a[i] == b[j] {
                flush()
                hunks.append(.same(i, j))
                i += 1; j += 1
                si = i; sj = j
            } else if lcs[i + 1][j] >= lcs[i][j + 1] {
                i += 1
            } else {
                j += 1
            }
        }
        i = n; j = m
        flush()
        return hunks
    }

    static func editDistance(_ a: [String], _ b: [String]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var row = Array(0...b.count)
        for i in 1...a.count {
            var prev = row[0]
            row[0] = i
            for j in 1...b.count {
                let cur = row[j]
                row[j] = min(row[j] + 1, row[j - 1] + 1, prev + (a[i - 1] == b[j - 1] ? 0 : 1))
                prev = cur
            }
        }
        return row[b.count]
    }
}

/// Runs async work with a deadline that doesn't wait for the work to notice cancellation.
enum PCodeDeadline {
    /// `operation`'s result, or nil once `seconds` pass (the operation is then cancelled).
    static func run<T: Sendable>(
        seconds: TimeInterval, _ operation: @escaping @Sendable () async -> T?
    ) async -> T? {
        let gate = Gate<T>()
        return await withCheckedContinuation { continuation in
            gate.continuation = continuation
            let work = Task { gate.resume(await operation()) }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
                if gate.resume(nil) { work.cancel() }
            }
        }
    }

    /// Resumes the continuation once, from whichever side gets there first.
    private final class Gate<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        var continuation: CheckedContinuation<T?, Never>?

        @discardableResult
        func resume(_ value: T?) -> Bool {
            lock.lock()
            let pending = continuation
            continuation = nil
            lock.unlock()
            pending?.resume(returning: value)
            return pending != nil
        }
    }
}
