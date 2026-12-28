import Foundation

/// The few characters a list has room for to say what a session runs on.
enum ModelShorthand {
    /// `Opus 5.6` for `claude:claude-opus-5-6`, `Astra 6.3` for `openai-codex:gpt-6.3-astra`.
    /// These three makers name their models, so the name says enough without them. Any other
    /// model keeps all its words (`Grok 4.7`, `Kimi K2.7 Code`). Empty for no model.
    static func name(_ spec: String) -> String {
        var name = spec.trimmingCharacters(in: .whitespaces)
        // The user's own names.
        for own in ["team:", "chain:"] where name.hasPrefix(own) { return String(name.dropFirst(own.count)) }
        if let colon = name.firstIndex(of: ":") { name = String(name[name.index(after: colon)...]) }
        // `openrouter:anthropic/claude-…`, `…[1m]`, `…+high`.
        name = name.split(separator: "/").last.map(String.init) ?? name
        name = String(name.prefix { $0 != "[" && $0 != "+" })
        // Bedrock's `global.anthropic.claude-…-v1:0`.
        name = name.replacingOccurrences(
            of: #"^(\w+\.)?anthropic\.|-v\d+:\d+$"#, with: "", options: .regularExpression)

        var words = name.split(separator: "-").map(String.init)
        words.removeAll { $0 == "preview" || $0 == "latest" || ($0.count == 8 && $0.allSatisfy(\.isNumber)) }
        guard let maker = words.first else { return name }

        var version = ""
        if let start = words.firstIndex(where: isVersion) {
            let end = words[start...].firstIndex { !isVersion($0) } ?? words.endIndex
            version = words[start..<end].joined(separator: ".").replacingOccurrences(of: "p", with: ".")
            words.replaceSubrange(start..<end, with: [version])
        }
        if ["claude", "gemini", "gpt"].contains(maker) {
            let named = words.dropFirst().filter { $0 != version }
            if !named.isEmpty {
                return (named.map(capitalized) + [version]).filter { !$0.isEmpty }.joined(separator: " ")
            }
            if maker == "gpt" { return version.isEmpty ? "GPT" : "GPT-\(version)" }
        }
        return words.map(capitalized).joined(separator: " ")
    }

    /// `5`, `5.6`, or `5p3` as some providers write it. Not `1017`, a date.
    private static func isVersion(_ word: String) -> Bool {
        word.count <= 4 && word.first?.isNumber == true && word.last?.isNumber == true
            && word.allSatisfy { $0.isNumber || $0 == "." || $0 == "p" }
            && !(word.count == 4 && word.allSatisfy(\.isNumber))
    }

    private static func capitalized(_ word: String) -> String {
        if ["glm", "oss"].contains(word) { return word.uppercased() }
        // `o3` is how OpenAI writes it.
        if word.first == "o", word.dropFirst().first?.isNumber == true { return word }
        return word.prefix(1).uppercased() + word.dropFirst()
    }
}
