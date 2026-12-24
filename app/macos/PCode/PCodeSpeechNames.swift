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

    private struct Name {
        let spelling: String
        /// The key without the digits it ends in ("iterm", "2").
        let letters: String
        let digits: String
        var key: String { letters + digits }
    }

    /// `text` with every near miss swapped in place. `unknown` are the keys of the words in it
    /// that aren't in the dictionary (`PCodeSpeechPreferences.unknownWords`).
    static func apply(_ text: String, names: [String], unknown: Set<String>) -> String {
        guard !unknown.isEmpty else { return text }
        let names = names.compactMap { spelling -> Name? in
            let key = PCodeSpeechGuard.tokens(spelling).map(\.key).joined()
            let digits = String(key.reversed().prefix(while: \.isNumber).reversed())
            let letters = String(key.dropLast(digits.count))
            return letters.count >= 3 ? Name(spelling: spelling, letters: letters, digits: digits) : nil
        }
        let words = text.components(separatedBy: " ")
        var out: [String] = []
        var index = 0
        while index < words.count {
            let word = words[index]
            index += 1
            guard unknown.contains(PCodeSpeechGuard.key(word)), let core = core(of: word),
                  let name = closest(to: String(word[core]), in: names)
            else {
                out.append(word)
                continue
            }
            var fixed = word.replacingCharacters(in: core, with: name.spelling)
            // "Itom 2" is all of "iTerm2".
            if !name.digits.isEmpty, core.upperBound == word.endIndex, index < words.count,
               PCodeSpeechGuard.key(words[index]) == name.digits {
                fixed += words[index].trimmingCharacters(in: .alphanumerics)
                index += 1
            }
            out.append(fixed)
        }
        return out.joined(separator: " ")
    }

    /// The word itself, apart from the punctuation around it and a possessive ending.
    private static func core(of word: String) -> Range<String.Index>? {
        var core = word.trimmingCharacters(in: .punctuationCharacters)
        for ending in ["'s", "’s"] where core.hasSuffix(ending) { core.removeLast(2) }
        return core.isEmpty ? nil : word.range(of: core)
    }

    /// The name spelled most like `word`, or nil when none is close or two are equally so.
    private static func closest(to word: String, in names: [Name]) -> Name? {
        let heard = PCodeSpeechGuard.key(word)
        // A capital inside it means the recogniser knew what it was writing ("WebP", "IPs").
        guard heard.count >= 3, !word.dropFirst().contains(where: \.isUppercase) else { return nil }
        // A listed name, or a form of one: "Pandas", "dockerized".
        guard !names.contains(where: { heard == $0.key || ($0.key.count >= 4 && heard.hasPrefix($0.key)) })
        else { return nil }
        let letters = heard.map(String.init)
        let near = names.compactMap { name -> (name: Name, share: Double)? in
            let differ = PCodeSpeechGuard.editDistance(letters, name.letters.map(String.init))
            let share = Double(differ) / Double(max(heard.count, name.letters.count))
            // "Gosti" is 3 letters in 7 from "Ghostty". Past a quarter it must start alike too.
            guard share <= 3.0 / 7, share <= 0.25 || startsAlike(heard, name.letters) else { return nil }
            return (name, share)
        }.sorted { $0.share < $1.share }
        guard let best = near.first else { return nil }
        return near.count > 1 && near[1].share == best.share ? nil : best.name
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
