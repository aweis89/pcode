import Foundation

/// Whether every line of a `mermaid` block is one MermaidKit reads in full.
///
/// Except for flowcharts and pies (`MermaidParser.diagnose`), it skips what it doesn't know
/// without saying so, and a diagram missing a note or an arrow looks as finished as a whole one.
/// So this knows the lines that are safe, and a diagram with any other stays code.
struct MermaidGrammar {
    enum Kind { case flowchart, sequence, state, classes, entities, pie, git }

    let kind: Kind
    /// Messages of a sequence, as sender, receiver and text.
    private(set) var messages: [[String]] = []

    init?(_ source: String) {
        var lines = source.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        if lines.first == "---" {
            guard let end = lines.dropFirst().firstIndex(of: "---") else { return nil }
            lines.removeSubrange(...end)
        }
        lines.removeAll {
            $0.isEmpty || $0.hasPrefix("%%") || $0.firstMatch(of: /^acc(Title|Descr)\s*:/) != nil
        }
        // Longer than anyone writes, and slow to match.
        guard let header = lines.first, lines.count <= 400, lines.allSatisfy({ $0.utf8.count <= 600 }) else { return nil }
        switch header.prefix(while: { $0.isLetter || $0.isNumber || $0 == "-" }) {
        case "flowchart", "graph": kind = .flowchart
        case "pie": kind = .pie
        case "sequenceDiagram": kind = .sequence
        case "stateDiagram", "stateDiagram-v2": kind = .state
        case "classDiagram", "classDiagram-v2": kind = .classes
        case "erDiagram": kind = .entities
        case "gitGraph": kind = .git
        default: return nil
        }
        let body = lines.dropFirst()
        let isKnown: Bool
        switch kind {
        case .flowchart, .pie: return
        case .sequence: isKnown = readSequence(body)
        case .state: isKnown = Self.knowsStates(body)
        case .classes: isKnown = Self.knowsClasses(body)
        case .entities: isKnown = Self.knowsEntities(body)
        case .git: isKnown = Self.knowsGit(body)
        }
        // Anything after a header's own word is a setting we would be ignoring.
        guard isKnown, header.allSatisfy({ $0.isLetter || $0.isNumber || "-:".contains($0) }) else { return nil }
    }

    private mutating func readSequence(_ lines: ArraySlice<String>) -> Bool {
        var depth = 0
        for line in lines {
            if let message = line.wholeMatch(
                of: /([\w][\w .\/]*?(?:-\w+)*)\s*(?:<<-->>|<<->>|-->>|->>|-->|->|--x|-x|--\)|-\))\s*[+\-]?\s*([\w][\w .\/\-]*?)\s*:\s*(.*)/) {
                // Mermaid takes what follows as the next line.
                if message.3.contains(/;\s*[\w .]+-{1,2}(?:>|x|\))/) { return false }
                messages.append([String(message.1), String(message.2), String(message.3)])
            } else if line.wholeMatch(of: /(?:loop|alt|opt|par|critical|break|rect|box)(?:\s.*)?/) != nil {
                depth += 1
            } else if line == "end" {
                depth -= 1
                if depth < 0 { return false }
            } else if line.wholeMatch(of: /(?:else|and|option)(?:\s.*)?/) != nil {
                if depth == 0 { return false }
            } else if line.wholeMatch(of: /autonumber(?: \d{1,6}){0,2}|(?:de)?activate [\w][\w .\/\-]*/) == nil,
                      line.wholeMatch(of: /(?:participant|actor) [\w][\w .\/\-]*(?: as \S.*)?/) == nil,
                      line.wholeMatch(of: /[Nn]ote (?:(?:left|right) of|over) [\w][\w .,\/\-]*?\s*:\s*\S.*/) == nil {
                return false
            }
        }
        return depth == 0
    }

    private static func knowsStates(_ lines: ArraySlice<String>) -> Bool {
        var depth = 0
        for line in lines {
            if line.wholeMatch(of: /state \w+\s*\{/) != nil {
                depth += 1
            } else if line == "}" {
                depth -= 1
                if depth < 0 { return false }
            } else if line.wholeMatch(of: /(?:\[\*\]|\w+)\s*-->\s*(?:\[\*\]|\w+)(?:\s*:(?!:).*)?/) == nil,
                      line.wholeMatch(of: /\w+(?:\s*:\s*[^:\s].*)?/) == nil,
                      line.wholeMatch(of: /state "[^"]*" as \w+|state \w+(?:\s*<<(?:choice|fork|join)>>)?/) == nil,
                      line.wholeMatch(of: /direction (?:TB|TD|LR|RL|BT)|classDef \w+ .*|class [\w, ]+ \w+/) == nil {
                return false
            }
        }
        return depth == 0
    }

    private static func knowsClasses(_ lines: ArraySlice<String>) -> Bool {
        var isOpen = false
        for line in lines {
            if isOpen {
                isOpen = line != "}"
            } else if line.wholeMatch(of: /class \w+(?:~[^~]+~)?\s*\{/) != nil {
                isOpen = true
            } else if line.wholeMatch(of: /class \w+(?:~[^~]+~)?/) == nil,
                      line.wholeMatch(
                        of: /\w+\s*(?:<\|--|--\|>|<\|\.\.|\.\.\|>|\*--|--\*|o--|--o|<--|-->|<\.\.|\.\.>|--|\.\.)\s*\w+(?:\s*:.*)?/) == nil,
                      line.wholeMatch(of: /\w+\s*:\s*[^:\s].*/) == nil || line.contains("--") || line.contains("..") {
                return false
            }
        }
        return !isOpen
    }

    private static func knowsEntities(_ lines: ArraySlice<String>) -> Bool {
        var isOpen = false
        for line in lines {
            if isOpen {
                if line == "}" {
                    isOpen = false
                } else if line.wholeMatch(of: /\S+ +[\w\-*]+(?: +(?:PK|FK|UK)(?:, *(?:PK|FK|UK))*)?(?: +"[^"]*")?/) == nil {
                    return false
                }
            } else if line.wholeMatch(of: /[\w\-]+\s*\{/) != nil {
                isOpen = true
            } else if line.wholeMatch(
                of: /\w+(?:-\w+)*\s*(?:\|\||\|o|\}\||\}o)(?:--|\.\.)(?:\|\||o\||\|\{|o\{)\s*\w+(?:-\w+)*(?:\s*:.*)?/) == nil {
                return false
            }
        }
        return !isOpen
    }

    private static func knowsGit(_ lines: ArraySlice<String>) -> Bool {
        var branches: Set = ["main"]
        for line in lines {
            if let branch = line.wholeMatch(of: /branch ([\w\-\/.]+)/) {
                guard branches.insert(String(branch.1)).inserted else { return false }
            } else if let other = line.wholeMatch(of: /(?:checkout|switch|merge) ([\w\-\/.]+)(?: +(?:id|tag): *"[^"]*"){0,2}/) {
                guard branches.contains(String(other.1)) else { return false }
            } else if line.wholeMatch(of: /commit(?: +(?:id|tag): *"[^"]*"){0,2}/) == nil {
                return false
            }
        }
        return true
    }
}
