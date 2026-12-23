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
/// when it is a term fix, a similar spelling of something that isn't a word ("gidelines"),
/// a spoken symbol, a filler or a repeat. Anything else stays as the recogniser heard it.
///
/// Measured on 387 past prompts read aloud: taking the rewrite unfiltered made 104 sentences
/// worse and 44 better, so the guard stays.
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

    /// What to tell the model about the learned corrections whose heard words are in `raw`.
    /// Without this it almost never proposes them: an ordinary word looks right to it.
    static func instructions(for corrections: [PCodeSpeechCorrection], in raw: String) -> String {
        let heard = " " + PCodeSpeechGuard.tokens(raw).map(\.key).joined(separator: " ") + " "
        let said = corrections.filter { correction in
            let words = PCodeSpeechGuard.tokens(correction.heard).map(\.key).joined(separator: " ")
            return correction.contextual && heard.contains(" " + words + " ")
        }
        guard let first = said.first else { return "" }
        let pairs = said.map { "\"\($0.heard)\" for \"\($0.meant)\"" }.joined(separator: ", ")
        return """
         For this speaker the recogniser often writes ordinary words where they said a name: \(pairs). Write the \
        name when the words are used like the name of a product, project or tool ("in \(first.heard)", "the \
        \(first.heard) app", "restart \(first.heard)"). Keep the ordinary words when they are used in their \
        ordinary sense, or are part of another name.
        """
    }

    struct Cleaned {
        /// The model's rewrite.
        let suggested: String
        /// What the guard let through.
        let kept: String
    }

    /// The model's rewrite and what the guard kept of it, or nil when the model is
    /// unavailable, fails or takes longer than `timeout`.
    ///
    /// `terms` are spelled out for the model. `names` are the ones the guard lets replace
    /// sound-alike words: only terms that aren't ordinary words, since "there" or "Fable"
    /// as a sound-alike target would swallow "throw" or "table". `unknown` are the keys of
    /// heard words that aren't in the dictionary, which any similar word may replace.
    /// Learned `corrections` are allowed as exact swaps only.
    static func clean(
        _ raw: String, terms: [String], names: [String], unknown: Set<String> = [],
        corrections: [PCodeSpeechCorrection] = [], timeout: TimeInterval = 5
    ) async -> Cleaned? {
        #if canImport(FoundationModels)
        guard #available(macOS 26.0, *) else { return nil }
        guard case .available = SystemLanguageModel.default.availability else { return nil }
        var seen = Set<String>()
        let spelled = (terms + corrections.map(\.meant)).filter { seen.insert($0.lowercased()).inserted }
        let instructions = instructions(terms: spelled) + instructions(for: corrections, in: raw)
        let rewrite: String? = await PCodeDeadline.run(seconds: timeout) {
            let session = LanguageModelSession(instructions: instructions)
            return try? await session.respond(to: "Dictated text: \(raw)").content
        }
        guard let rewrite else { return nil }
        let kept = PCodeSpeechGuard.merge(
            raw: raw, clean: rewrite, terms: names, listed: terms, unknown: unknown, corrections: corrections)
        return Cleaned(suggested: rewrite, kept: kept)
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
    ///
    /// `terms` may replace real words that sound like them. `listed` are all the names on the
    /// list, which are never swapped for something else. `unknown` are the keys of heard words
    /// that aren't in the dictionary.
    static func merge(
        raw: String, clean: String, terms: [String], listed: [String] = [], unknown: Set<String> = [],
        corrections: [PCodeSpeechCorrection] = []
    ) -> String {
        var cleaned = clean.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["Dictated text:", "Rewritten text:"] where cleaned.hasPrefix(prefix) {
            cleaned = String(cleaned.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        }
        let a = tokens(raw), b = tokens(cleaned)
        guard !a.isEmpty else { return raw }
        func keys(_ terms: [String]) -> Set<String> {
            Set(terms.map { tokens($0).map(\.key).joined() }.filter { !$0.isEmpty })
        }
        // Too much sounds like a short name ("is" ~ "iOS") to let it replace a real word.
        let termKeys = keys(terms).filter { $0.count >= 6 }, listedKeys = keys(terms + listed)
        // Pairs the user confirmed: the rewrite may make exactly these swaps.
        let pairs = Set(corrections.map { $0.heardKey + "\u{1}" + $0.meantKey })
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
                if accepts(
                    deleted: deleted, inserted: inserted, raw: a, at: ra, termKeys: termKeys,
                    listedKeys: listedKeys, unknown: unknown, pairs: pairs) {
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
        deleted: [Token], inserted: [Token], raw: [Token], at range: Range<Int>, termKeys: Set<String>,
        listedKeys: Set<String> = [], unknown: Set<String> = [], pairs: Set<String> = []
    ) -> Bool {
        let del = deleted.map(\.key).filter { !$0.isEmpty }
        let ins = inserted.map(\.key).filter { !$0.isEmpty }
        if !del.isEmpty, pairs.contains(del.joined() + "\u{1}" + ins.joined()) { return true }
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
        func ending(_ span: [Token]) -> Set<Character> { Set(span.map(\.text).joined().filter { "?!".contains($0) }) }
        if ending(deleted) != ending(inserted) { return false }
        // Something heard that isn't a word may be any listed name.
        let nonWord = del.contains(where: unknown.contains)
        let candidates = nonWord ? listedKeys : termKeys
        // Two raw words either side, which are the same in both texts, so a term the edit
        // completes counts ("clot opus" → "Claude Opus" changes only "clot").
        let keys = raw.map(\.key)
        let before = Array(keys[max(0, range.lowerBound - 2)..<range.lowerBound]).filter { !$0.isEmpty }
        let after = Array(keys[range.upperBound..<min(keys.count, range.upperBound + 2)]).filter { !$0.isEmpty }
        let newTerms = terms(in: before + ins + after, candidates).subtracting(terms(in: before + del + after, candidates))
        // A term's own digits (`iTerm2` for "I term too") are not a changed number.
        let termDigits = String(newTerms.joined().filter(\.isNumber))
        let insDigits = digits(ins)
        guard digits(del) == insDigits
            || (!termDigits.isEmpty && digits(del) == insDigits.replacingOccurrences(of: termDigits, with: ""))
        else { return false }
        let joinedDel = del.joined(), joinedIns = ins.joined()
        if joinedDel == joinedIns { return true }  // spacing only ("G cloud" → "gcloud")
        guard del.count <= 6, ins.count <= del.count else { return false }
        // A listed name that was heard right stays ("GitHub" never becomes "GitLab").
        guard terms(in: before + del + after, listedKeys).isSubset(of: terms(in: before + ins + after, listedKeys))
        else { return false }
        // A name the recogniser misheard: the rewrite spells a term the raw span lacks, and
        // the raw words sound like it ("clot" ~ "claude", never "branch" → "PR").
        // Spoken symbols ("dash n zero" → "-n0") count only when each becomes a symbol character.
        let spoken = del.filter(spokenSymbols.contains).count
        let symbolChars = inserted.map(\.text).joined()
            .filter { !$0.isLetter && !$0.isNumber && !".,;:!?\"'".contains($0) }.count
        let saidSymbols = spoken > 0 && symbolChars >= spoken
        let spokenWords = saidSymbols ? del.filter { !spokenSymbols.contains($0) } : del
        let heard = spokenWords.joined()
        if !newTerms.isEmpty || saidSymbols {
            // A real word that only starts a longer name was meant ("Swift", not "SwiftUI").
            let said = del.filter { !fillers.contains($0) }
            let cutShort = !saidSymbols && !nonWord && said.count == 1 && joinedIns.hasPrefix(said[0])
            // No real word may go with it ("in Chesmoe" is not "chezmoi"); a digit may ("Itom 2").
            let onlyNonWords = nonWord && del.allSatisfy { unknown.contains($0) || $0.allSatisfy(\.isNumber) }
            if !cutShort, soundsAlike(heard, joinedIns) || (onlyNonWords && looksAlike(heard, joinedIns)) { return true }
        }
        // Something that isn't a word was misheard, so a similar spelling is worth having
        // ("Cle" → "CLI", "gidelines" → "guidelines"). Word for word: real words beside it stay.
        // A lost or added start is a different word ("unstaged" is not "staged").
        return del.count == ins.count && zip(del, ins).allSatisfy {
            unknown.contains($0) && looksAlike($0, $1) && !$0.hasSuffix($1) && !$1.hasSuffix($0)
        }
    }

    /// Whether two keys are spelled alike: fewer than half the letters differ ("gosti" ~ "ghostty").
    /// Loose, so only for replacing something that isn't a word.
    static func looksAlike(_ a: String, _ b: String) -> Bool {
        editDistance(a.map(String.init), b.map(String.init)) * 2 < max(a.count, b.count)
    }

    /// A rough sound key: the first letter, then consonants and digits (y counts as a vowel).
    static func skeleton(_ key: String) -> String {
        guard let first = key.first else { return "" }
        return String(first) + key.dropFirst().filter { !"aeiouy".contains($0) }
    }

    /// Whether two keys have similar skeletons: at most a third of the longer one differs
    /// (half with `tolerance: 2`, for offers the user confirms themselves).
    static func soundsAlike(_ a: String, _ b: String, tolerance: Int = 3) -> Bool {
        let x = skeleton(a).map(String.init), y = skeleton(b).map(String.init)
        let longest = max(x.count, y.count)
        guard longest > 0 else { return true }
        return editDistance(x, y) <= max(1, longest / tolerance)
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

/// A fix the user confirmed after correcting dictated text: what the recogniser wrote and
/// what they meant (`PCodeDictationWatch` spots the correction, the chip asks).
struct PCodeSpeechCorrection: Codable, Equatable, Hashable, Identifiable {
    var heard: String
    var meant: String
    /// The heard words are ordinary English ("get up" for "GitHub"), so swapping them
    /// everywhere would break real sentences: the swap applies only when the cleanup model
    /// proposes it in context. Otherwise ("Shezmoi") it always applies.
    var contextual: Bool

    var id: String { heardKey }
    var heardKey: String { PCodeSpeechGuard.tokens(heard).map(\.key).joined() }
    var meantKey: String { PCodeSpeechGuard.tokens(meant).map(\.key).joined() }
}

enum PCodeSpeechCorrections {
    /// `text` with every always-on correction swapped in place, longest first. Only whole
    /// words written as they were heard match (any capitals), so "Shezmoi's" and "(Shezmoi),"
    /// are fixed, "Shezmoist" is not, and nothing else in the text moves.
    static func apply(_ text: String, _ corrections: [PCodeSpeechCorrection]) -> String {
        let rules = corrections.filter { !$0.contextual }
            .map { (words: $0.heard.split(whereSeparator: \.isWhitespace).map(String.init), meant: $0.meant) }
            .filter { !$0.words.isEmpty }
            .sorted { $0.words.count > $1.words.count }
        var out = text
        for rule in rules {
            let body = rule.words.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "[ \\t]+")
            let pattern = "(?<![\\p{L}\\p{N}])" + body + "(?![\\p{L}\\p{N}])"
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
            out = regex.stringByReplacingMatches(
                in: out, range: NSRange(location: 0, length: (out as NSString).length),
                withTemplate: NSRegularExpression.escapedTemplate(for: rule.meant))
        }
        return out
    }
}

/// Watches a draft after a dictation lands for the user fixing a word in it.
///
/// The draft is compared with how the dictation left it (`baseline`). One small replaced
/// span inside the dictated range, whose new words sound like the old ones, is a correction
/// worth offering to remember; typing elsewhere just moves the baseline along.
struct PCodeDictationWatch: Equatable {
    enum Offer: Equatable {
        /// Different words: remember `heard` → `meant`.
        case pair(heard: String, meant: String)
        /// The same letters respelled ("fable" → "Fable", "git hub" → "GitHub"): remember the
        /// spelling as a term.
        case term(String)
    }

    private(set) var baseline: String
    /// The dictated text's range in `baseline` (UTF-16).
    private(set) var dictated: NSRange
    /// The last update was an edit somewhere else, so an offer already made still stands.
    private(set) var movedOn = false
    /// The draft at the last update, and the edited span then (in that draft).
    private var last: String
    private var lastSpan: NSRange?

    static let maxWords = 4

    init(baseline: String, dictated: NSRange) {
        self.baseline = baseline
        self.dictated = dictated
        last = baseline
    }

    /// Takes the draft's new text and returns what to offer, if anything.
    ///
    /// `isName` says whether a word is a name rather than an ordinary word, which is what
    /// tells "code" → "pcode" (misheard) from "able" → "unable" (a change of mind).
    mutating func update(_ current: String, isName: (String) -> Bool = { _ in false }) -> Offer? {
        movedOn = false
        // An edit away from the word being fixed starts a fresh comparison, so two
        // corrections in a row are two offers, not one long rewrite.
        if let lastSpan, last != current {
            let step = Self.changedSpan(from: last as NSString, to: current as NSString)
            if step.old.location > NSMaxRange(lastSpan) || NSMaxRange(step.old) < lastSpan.location {
                rebase(to: last)
                movedOn = true
            }
        }
        last = current
        let old = baseline as NSString, new = current as NSString
        let change = Self.changedSpan(from: old, to: new)
        // Back to how it was (a fix undone by hand): nothing to offer, nothing to follow.
        if change.old.length == 0, change.newLength == 0 {
            lastSpan = nil
            return nil
        }
        // Typing before or after the dictation: follow it.
        if Self.isOutside(change.old, of: dictated) {
            rebase(to: current)
            movedOn = true
            return nil
        }
        // Widen to whole words (the text either side is the same in both drafts), except on
        // a side where the edit already ends at a space: adding or removing a whole word
        // must not swallow its neighbour.
        let removed = old.substring(with: change.old)
        let added = new.substring(with: NSRange(location: change.old.location, length: change.newLength))
        func edge(_ text: String, _ pick: (String) -> Character?) -> Bool { pick(text)?.isWhitespace ?? false }
        let openLeft = !edge(removed, \.first) && !edge(added, \.first)
        let openRight = !edge(removed, \.last) && !edge(added, \.last)
        var start = change.old.location, tail = old.length - NSMaxRange(change.old)
        if openLeft { while start > 0, !Self.isSpace(old.character(at: start - 1)) { start -= 1 } }
        if openRight { while tail > 0, !Self.isSpace(old.character(at: old.length - tail)) { tail -= 1 } }
        let oldSpan = NSRange(location: start, length: old.length - tail - start)
        let newSpan = NSRange(location: start, length: max(0, new.length - tail - start))
        lastSpan = newSpan
        guard oldSpan.location >= dictated.location, NSMaxRange(oldSpan) <= NSMaxRange(dictated) else { return nil }
        let punctuation = CharacterSet(charactersIn: ".,;:!?\"'()[]")
        let heard = old.substring(with: oldSpan).trimmingCharacters(in: punctuation.union(.whitespaces))
        let meant = new.substring(with: newSpan).trimmingCharacters(in: punctuation.union(.whitespaces))
        guard !heard.isEmpty, meant.count >= 2, heard != meant,
              !heard.contains("\n"), !meant.contains("\n"),
              (1...Self.maxWords).contains(heard.split(separator: " ").count),
              (1...Self.maxWords).contains(meant.split(separator: " ").count)
        else { return nil }
        let heardKeys = PCodeSpeechGuard.tokens(heard).map(\.key), meantKeys = PCodeSpeechGuard.tokens(meant).map(\.key)
        let heardKey = heardKeys.joined(), meantKey = meantKeys.joined()
        // A changed number or negation is a change of mind, not a misheard name.
        guard !heardKey.isEmpty, !meantKey.isEmpty,
              PCodeSpeechGuard.digits(heardKeys) == PCodeSpeechGuard.digits(meantKeys),
              PCodeSpeechGuard.negationCount(heardKeys) == PCodeSpeechGuard.negationCount(meantKeys)
        else { return nil }
        if heardKey == meantKey {
            // The same letters respelled. Worth remembering as a name when it is one word
            // with capitals of its own: not lowercasing, and not a sentence's first word.
            let respelled = !meant.contains(" ") && meant != meant.lowercased()
            let sentenceCapital = heard.lowercased() == meant.lowercased() && Self.startsSentence(old, at: oldSpan.location)
            return respelled && !sentenceCapital ? .term(meant) : nil
        }
        // A rephrase ("fix" → "repair") or a longer or shorter form ("able" → "unable",
        // "repo" → "repos") is the user changing their words, not fixing a mishearing.
        // Unless the longer form is a name the recogniser cut short ("code" → "pcode").
        guard !heardKey.hasPrefix(meantKey), !heardKey.hasSuffix(meantKey),
              !(meantKey.hasPrefix(heardKey) || meantKey.hasSuffix(heardKey))
                || (Self.isLonger(meantKey, than: heardKey) && isName(meant)),
              PCodeSpeechGuard.soundsAlike(heardKey, meantKey, tolerance: 2)
        else { return nil }
        return .pair(heard: heard, meant: meant)
    }

    /// Whether `name` adds a few letters to `heard` that aren't an ordinary ending or
    /// beginning: the dictionary doesn't know every "redeploy" and "repos".
    private static func isLonger(_ name: String, than heard: String) -> Bool {
        let added = name.hasPrefix(heard) ? String(name.dropFirst(heard.count)) : String(name.dropLast(heard.count))
        let affixes: Set<String> = [
            "s", "es", "d", "ed", "r", "er", "ers", "ing", "ly", "y", "al", "un", "re", "pre", "non", "sub", "de", "dis",
        ]
        return added.count <= 3 && !affixes.contains(added)
    }

    /// Accept the draft as it is now: the next comparison starts from here.
    mutating func rebase(to current: String) {
        let change = Self.changedSpan(from: baseline as NSString, to: current as NSString)
        let delta = (current as NSString).length - (baseline as NSString).length
        if NSMaxRange(change.old) <= dictated.location {
            dictated.location += delta
        } else if change.old.location < dictated.location {
            // The edit ran across the start of the dictated text: nothing left to watch.
            dictated = NSRange(location: 0, length: 0)
        } else if change.old.location < NSMaxRange(dictated) {
            dictated.length = max(0, dictated.length + delta)
        }
        baseline = current
        last = current
        lastSpan = nil
    }

    /// The span that differs between two strings: what was removed from `old`, and the
    /// length of what replaced it.
    static func changedSpan(from old: NSString, to new: NSString) -> (old: NSRange, newLength: Int) {
        let limit = min(old.length, new.length)
        var prefix = 0
        while prefix < limit, old.character(at: prefix) == new.character(at: prefix) { prefix += 1 }
        var suffix = 0
        while suffix < limit - prefix,
              old.character(at: old.length - 1 - suffix) == new.character(at: new.length - 1 - suffix) { suffix += 1 }
        return (NSRange(location: prefix, length: old.length - prefix - suffix), new.length - prefix - suffix)
    }

    /// An edit wholly before the dictated text or at or after its end.
    private static func isOutside(_ edit: NSRange, of dictated: NSRange) -> Bool {
        edit.location >= NSMaxRange(dictated) || NSMaxRange(edit) <= dictated.location
    }

    /// Whether the word at `index` opens the draft, a line or a sentence.
    private static func startsSentence(_ text: NSString, at index: Int) -> Bool {
        var cursor = index
        while cursor > 0, let scalar = UnicodeScalar(text.character(at: cursor - 1)) {
            if scalar == "\n" || ".?!".unicodeScalars.contains(scalar) { return true }
            if !CharacterSet.whitespaces.contains(scalar) { return false }
            cursor -= 1
        }
        return cursor == 0
    }

    private static func isSpace(_ unit: unichar) -> Bool {
        UnicodeScalar(unit).map { CharacterSet.whitespacesAndNewlines.contains($0) } ?? false
    }
}
