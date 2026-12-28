import Foundation

/// Whether every line of a `mermaid` block is one MermaidKit reads in full.
///
/// It skips what it doesn't know without saying so, and a diagram missing a note or an arrow
/// looks as finished as a whole one. So this knows the lines that are safe, and a diagram with
/// any other stays code.
///
/// Sequences and schemas only: their lanes and tables are what `LayoutTags` can't draw, which
/// does the rest better.
struct MermaidGrammar {
    /// What was read, with the spaces and line ends MermaidKit expects.
    let source: String
    /// Messages of a sequence, as sender, receiver and text.
    private(set) var messages: [[String]] = []

    init?(_ written: String) {
        // Its words are split at spaces and its lines at "\n", whatever else was typed.
        let all = written.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map { $0.replacing("\t", with: " ") }
        source = all.joined(separator: "\n")
        var lines = all.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if lines.first == "---" {
            guard let end = lines.dropFirst().firstIndex(of: "---") else { return nil }
            lines.removeSubrange(...end)
        }
        lines.removeAll { $0.hasPrefix("%%") || $0.firstMatch(of: /^acc(Title|Descr)\s*:/) != nil }
        // Longer than anyone writes, and slow to match.
        guard let header = lines.first, lines.count <= 400, lines.allSatisfy({ $0.utf8.count <= 600 }) else { return nil }
        switch header {
        case "sequenceDiagram": guard readSequence(lines.dropFirst()) else { return nil }
        case "erDiagram": guard Self.knowsEntities(lines.dropFirst()) else { return nil }
        default: return nil
        }
    }

    private mutating func readSequence(_ lines: ArraySlice<String>) -> Bool {
        var depth = 0, first: String?
        for line in lines {
            if let message = line.wholeMatch(
                of: /([\w][\w .\/]*?(?:-\w+)*)\s*(?:<<-->>|<<->>|-->>|->>|-->|->|--x|-x|--\)|-\))\s*[+\-]?\s*([\w][\w .\/\-]*?)\s*:\s*(.*)/) {
                // Mermaid takes what follows as the next line.
                if message.3.contains(/;[\w .]+-{1,2}(?:>|x|\))/) { return false }
                // `#35;` and `&lt;` would be printed as they are.
                if message.3.contains(/[#&]\w+;/) { return false }
                first = first ?? String(message.1)
                messages.append([String(message.1), String(message.2), String(message.3)])
            } else if let frame = line.wholeMatch(of: /(?:loop|alt|opt|par|critical|break|rect|(box))(?:\s+(.*))?/) {
                // Whether its first word is a colour or part of its name is a guess.
                if frame.1 != nil, let name = frame.2?.lowercased(),
                   Self.colors.contains(where: { name.hasPrefix($0) }) { return false }
                depth += 1
            } else if line == "end" {
                depth -= 1
                if depth < 0 { return false }
            } else if line.wholeMatch(of: /(?:else|and|option)(?:\s.*)?/) != nil {
                if depth == 0 { return false }
            } else if let participant = line.wholeMatch(of: /(?:participant|actor) ([\w][\w .\/\-]*?)(?: as \S.*)?/) {
                first = first ?? String(participant.1)
            } else if let note = line.wholeMatch(of: /[Nn]ote (left of|right of|over) ([\w][\w .,\/\-]*?)\s*:\s*\S.*/) {
                // Left of everything, it pushes a frame's edge out of the picture.
                if note.1 == "left of", depth > 0, first == nil || note.2 == first! { return false }
            } else if line.wholeMatch(of: /autonumber(?: off| [1-9]\d{0,5}(?: [1-9]\d{0,5})?)?|(?:de)?activate [\w][\w .\/\-]*/) == nil {
                return false
            }
        }
        return depth == 0
    }

    private static let colors = [
        "rgb", "hsl", "#", "transparent", "aqua", "black", "blue", "brown", "coral", "cyan", "dark", "gold", "gray", "green", "grey",
        "indigo", "lavender", "light", "lime", "magenta", "maroon", "mistyrose", "navy", "olive", "orange", "pink", "purple", "red",
        "salmon", "silver", "teal", "violet", "white", "yellow", "alice", "beige",
    ]

    private static func knowsEntities(_ lines: ArraySlice<String>) -> Bool {
        var isOpen = false, pairs: Set<Set<String>> = []
        for line in lines {
            if isOpen {
                if line == "}" {
                    isOpen = false
                } else if line.contains("<br") {
                    return false
                } else if line.wholeMatch(of: /\S+ +[\w\-*]+(?: +(?:PK|FK|UK)(?:, *(?:PK|FK|UK))*)?(?: +"[^"]*")?/) == nil {
                    return false
                }
            } else if line.wholeMatch(of: /[\w\-]+\s*\{/) != nil {
                isOpen = true
            } else if let relation = line.wholeMatch(
                of: /(\w+(?:-\w+)*)\s*(?:\|\||\|o|\}\||\}o)(?:--|\.\.)(?:\|\||o\||\|\{|o\{)\s*(\w+(?:-\w+)*)(?:\s*:.*)?/) {
                // A second one between the same two is drawn over the first, and one from a table
                // to itself misses it.
                guard relation.1 != relation.2, pairs.insert([String(relation.1), String(relation.2)]).inserted else { return false }
            } else {
                return false
            }
        }
        return !isOpen
    }
}
