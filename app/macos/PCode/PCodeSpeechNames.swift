import Foundation

/// Swaps something heard that isn't a word for the closest name on the list: "Gosti" becomes
/// "Ghostty". Plain spelling distance, so it is instant, always gives the same answer and
/// works without Apple Intelligence. (The cleanup model turned "Gosti" into "GitLab" once and
/// "GitHub" another time.) Real words are never touched.
///
/// Apple's own hint words (`AnalysisContext.contextualStrings`) were tried first:
/// `SpeechTranscriber` ignores them, with the same output in all of 1,189 hinted runs.
enum PCodeSpeechNames {
    /// Widely used names for matching only. The cleanup model isn't told them: it follows
    /// `builtInTerms` better when that list is short.
    static let popular = [
        "React", "Next.js", "Vue", "Angular", "Svelte", "Node.js", "Django", "FastAPI", "Flask", "Postgres",
        "PostgreSQL", "MySQL", "SQLite", "MongoDB", "Redis", "Kafka", "GraphQL", "AWS", "Azure", "Vercel",
        "Cloudflare", "Nginx", "Grafana", "Prometheus", "Ansible", "Helm", "Jira", "Confluence", "Figma", "Notion",
        "OpenAI", "ChatGPT", "Anthropic", "Codex", "PyTorch", "TensorFlow", "NumPy", "Pandas", "Kotlin", "Golang",
        "Webpack", "Vite", "ESLint", "Tailwind", "Supabase", "Firebase", "Linux", "Ubuntu", "Homebrew", "Postman",
        "Jenkins", "Sentry", "Elasticsearch", "RabbitMQ", "Bash", "WebSocket",
    ]

    /// Developer words and people's names the dictionary doesn't have ("npx", "podman"), which
    /// are right as heard. Nil when the app was built without the file (tests).
    static let known: Known? = Bundle.main.url(forResource: "developer-words", withExtension: "txt")
        .flatMap { try? Data(contentsOf: $0, options: .mappedIfSafe) }.map(Known.init)

    /// A list of words, one to a line, searched in place: it is large and rarely needed.
    struct Known {
        let lines: Data
        func contains(_ key: String) -> Bool { lines.range(of: Data("\n\(key)\n".utf8)) != nil }
    }

    struct Result: Equatable {
        var text: String
        /// What was heard for each name put in, by the name's key: undoing a swap teaches the
        /// word that was there, not a fix for the name (`PCodeDictationWatch`).
        var heard: [String: String] = [:]
    }

    private struct Name {
        let spelling: String
        /// The key without the digits it ends in ("iterm", "2").
        let letters: String
        let digits: String
    }

    private struct Match {
        let name: Name
        let share: Double
    }

    /// `text` with every near miss swapped in place. `unknown` are the keys of the words in it
    /// that aren't in the dictionary (`PCodeSpeechPreferences.unknownWords`). Without `known`
    /// it does nothing: a guess that can't tell "podman" from a mishearing does harm.
    static func apply(_ text: String, names: [String], unknown: Set<String>, known: Known? = known) -> Result {
        var result = Result(text: text)
        guard !unknown.isEmpty, let known else { return result }
        // Only names of one word: "Srinath" alone is not a mishearing of "Srinath Rao".
        let single = names.filter { !$0.contains(" ") }.compactMap { spelling -> Name? in
            let key = PCodeSpeechGuard.key(spelling)
            let digits = String(key.reversed().prefix(while: \.isNumber).reversed())
            let letters = String(key.dropLast(digits.count))
            return letters.count >= 3 ? Name(spelling: spelling, letters: letters, digits: digits) : nil
        }
        let listed = Set(names.flatMap { PCodeSpeechGuard.tokens($0).map(\.key) })
        let words = text.split(whereSeparator: \.isWhitespace)
        var copied = text.startIndex
        result.text = ""
        for index in words.indices {
            let word = words[index]
            guard let core = core(of: word), unknown.contains(PCodeSpeechGuard.key(String(word))) else { continue }
            let heard = PCodeSpeechGuard.key(String(core))
            guard isMisheard(String(core), key: heard, listed: listed, known: known) else { continue }
            // The digits a name may end in, when they are the next word ("Itom 2").
            var digits = "", end = core.endIndex
            if core.endIndex == word.endIndex, index + 1 < words.count {
                let next = words[index + 1]
                digits = String(next.prefix(while: \.isNumber))
                let rest = next.dropFirst(digits.count)
                if !rest.allSatisfy({ ".,;:!?".contains($0) }) { digits = "" }
                end = next.index(next.startIndex, offsetBy: digits.count)
            }
            guard let name = closest(to: heard, digits: digits, in: single) else { continue }
            if digits.isEmpty || name.digits != digits { end = core.endIndex }
            let plural = heard.hasSuffix("s") && !name.letters.hasSuffix("s") && name.digits.isEmpty
            result.heard[PCodeSpeechGuard.key(name.spelling)] = String(core)
            result.text += text[copied..<core.startIndex] + name.spelling + (plural ? "s" : "")
            copied = end
        }
        result.text += text[copied...]
        return result
    }

    /// The word itself, apart from the punctuation around it and a possessive ending. Nil for
    /// anything but letters inside ("$gosti", "and/or").
    private static func core(of word: Substring) -> Substring? {
        let marks = ".,;:!?\"“”()'’"
        var core = word.drop { marks.contains($0) }
        while let last = core.last, marks.contains(last) { core.removeLast() }
        for ending in ["'s", "’s"] where core.hasSuffix(ending) { core.removeLast(2) }
        return !core.isEmpty && core.allSatisfy(\.isLetter) ? core : nil
    }

    /// Whether a word the dictionary doesn't have is likely a mishearing, not a word of its own.
    private static func isMisheard(_ word: String, key: String, listed: Set<String>, known: Known) -> Bool {
        // A capital inside it means the recogniser knew what it was writing ("WebP", "IPs").
        guard key.count >= 3, !word.dropFirst().contains(where: \.isUppercase) else { return false }
        // A listed name or a form of one ("npms", "dockerized").
        for form in key.hasSuffix("s") ? [key, String(key.dropLast())] : [key]
        where listed.contains(form) || known.contains(form) {
            return false
        }
        return !listed.contains { $0.count >= 4 && key.hasPrefix($0) }
    }

    /// The name spelled most like `heard`, or nil when none is close or two are equally so.
    private static func closest(to heard: String, digits: String, in names: [Name]) -> Name? {
        let near = names.compactMap { name -> Match? in
            // "Eterm 3" is not "iTerm2".
            if !name.digits.isEmpty, !digits.isEmpty, name.digits != digits { return nil }
            // A plural is as close as its singular.
            let forms = heard.hasSuffix("s") && !name.letters.hasSuffix("s") ? [String(heard.dropLast())] : [heard]
            return forms.compactMap { match($0, name, sameDigits: !digits.isEmpty && name.digits == digits) }.first
        }.sorted { $0.share < $1.share }
        guard let best = near.first else { return nil }
        return near.count > 1 && near[1].share == best.share ? nil : best.name
    }

    private static func match(_ heard: String, _ name: Name, sameDigits: Bool) -> Match? {
        let differ = PCodeSpeechGuard.editDistance(heard.map(String.init), name.letters.map(String.init))
        let longest = max(heard.count, name.letters.count)
        let share = Double(differ) / Double(longest)
        // "Gosti" is 3 letters in 7 from "Ghostty". Short names get less: "reep" isn't "regex".
        let limit = longest >= 6 || sameDigits ? 3.0 / 7 : 1.0 / 3
        // Past a quarter it must start alike too.
        guard share <= limit, share <= 0.25 || startsAlike(heard, name.letters) else { return nil }
        return Match(name: name, share: share)
    }

    /// Whether two keys start with the same letter, or one that sounds like it ("cube", "kube").
    private static func startsAlike(_ a: String, _ b: String) -> Bool {
        func sound(_ key: String) -> Character? {
            switch key.first {
            case "c", "q": "k"
            case "z": "s"
            case "j": "g"
            default: key.first
            }
        }
        return sound(a) == sound(b)
    }
}
