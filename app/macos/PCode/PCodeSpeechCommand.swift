import Foundation

/// Turns "Slash by the way, why is the build slow?" into `/btw why is the build slow?`.
///
/// Only a dictation that opens with "slash" and names a command the catalog offers counts,
/// matched by letters alone since the recogniser picks the spacing ("work tree finish").
enum PCodeSpeechCommand {
    /// How commands are said when that isn't how they are spelled.
    private static let sayings = ["bytheway": "/btw"]
    /// The most words one name or argument is heard as.
    private static let longestName = 6

    /// The command line `text` says, or nil when it is ordinary dictation.
    static func commandLine(in text: String, catalog: PCodeCommandCatalog) -> String? {
        var words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        while let first = words.first, PCodeSpeechGuard.fillers.contains(letters(first)) { words.removeFirst() }
        if words.count > 1, letters(words[0]) == "forward", letters(words[1]) == "slash" { words.removeFirst() }
        guard let opening = words.first else { return nil }
        if letters(opening) == "slash" {
            words.removeFirst()
        } else if opening.hasPrefix("/") {
            // Cleanup may already have made it a symbol.
            words[0] = String(opening.dropFirst())
            if words[0].isEmpty { words.removeFirst() }
        } else {
            return nil
        }

        guard let (name, count) = longestMatch(of: words, in: names(catalog)), let command = catalog.find(name)
        else { return nil }
        var rest = Array(words.dropFirst(count))
        var line = name
        let arguments = Dictionary(command.arguments.map { (letters($0), $0) }, uniquingKeysWith: { first, _ in first })
        if let (argument, count) = longestMatch(of: rest, in: arguments) {
            line += " " + argument
            rest.removeFirst(count)
        }
        guard !rest.isEmpty else { return line }
        // "Slash commands are broken" talks about commands; `/commands` takes nothing.
        guard command.freeArguments else { return nil }
        // A title or a model name isn't a sentence.
        if rest.count <= 4, let last = rest.last, last.hasSuffix("."), !last.hasSuffix("..") {
            rest[rest.count - 1] = String(last.dropLast())
        }
        return line + " " + rest.joined(separator: " ")
    }

    /// Names, aliases and sayings by how they sound. A skill also answers without "skill".
    private static func names(_ catalog: PCodeCommandCatalog) -> [String: String] {
        var names: [String: String] = [:]
        for command in catalog.commands where command.name.hasPrefix("/skill:") {
            names[letters(String(command.name.dropFirst("/skill:".count)))] = command.name
        }
        for (saying, name) in sayings where catalog.find(name) != nil { names[saying] = name }
        for command in catalog.commands {
            for name in command.aliases + [command.name] { names[letters(name)] = name }
        }
        return names
    }

    private static func longestMatch(of words: [String], in names: [String: String]) -> (name: String, count: Int)? {
        for count in stride(from: min(longestName, words.count), to: 0, by: -1) {
            if let name = names[letters(words.prefix(count).joined())] { return (name, count) }
        }
        return nil
    }

    private static func letters(_ text: String) -> String {
        String(text.lowercased().unicodeScalars.filter(CharacterSet.alphanumerics.contains).map(Character.init))
    }
}
