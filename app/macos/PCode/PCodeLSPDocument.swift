import CodeEditSourceEditor
import Foundation
import LanguageServerProtocol

/// Conversions between the editor's coordinates and LSP's.
///
/// LSP positions are 0-based lines and UTF-16 code-unit characters (we never advertise
/// other `positionEncodings`). `NSRange` offsets are UTF-16 too, and `CursorPosition` is
/// 1-based line and column. Lines break at `\n`, `\r\n` or `\r`, as LSP specifies.
enum PCodeLSPText {
    static func position(utf16Offset: Int, in text: String) -> Position {
        let ns = text as NSString
        let target = min(max(0, utf16Offset), ns.length)
        var line = 0
        var lineStart = 0
        var idx = 0
        while idx < target {
            let ch = ns.character(at: idx)
            if ch == 0x0A {
                line += 1
                lineStart = idx + 1
            } else if ch == 0x0D, !(idx + 1 < ns.length && ns.character(at: idx + 1) == 0x0A) {
                // A lone `\r`; in `\r\n` the `\n` ends the line.
                line += 1
                lineStart = idx + 1
            }
            idx += 1
        }
        return Position(line: line, character: target - lineStart)
    }

    /// The UTF-16 offset of `position`, clamped to its line's end (and the text's end).
    static func utf16Offset(of position: Position, in text: String) -> Int {
        let ns = text as NSString
        guard let (start, end) = lineBounds(position.line, in: ns) else { return ns.length }
        return min(start + max(0, position.character), end)
    }

    /// The text of 0-based `line` without its line break, or nil past the end.
    static func lineText(_ line: Int, in text: String) -> String? {
        let ns = text as NSString
        guard let (start, end) = lineBounds(line, in: ns) else { return nil }
        return ns.substring(with: NSRange(location: start, length: end - start))
    }

    static func range(of lspRange: LSPRange, in text: String) -> NSRange {
        let start = utf16Offset(of: lspRange.start, in: text)
        let end = max(start, utf16Offset(of: lspRange.end, in: text))
        return NSRange(location: start, length: end - start)
    }

    /// The editor's 1-based cursor position for an LSP position.
    static func cursorPosition(_ position: Position) -> CursorPosition {
        CursorPosition(line: position.line + 1, column: position.character + 1)
    }

    /// Start and end (before the break) offsets of 0-based `line`.
    private static func lineBounds(_ line: Int, in ns: NSString) -> (Int, Int)? {
        guard line >= 0 else { return nil }
        var current = 0
        var start = 0
        var idx = 0
        let length = ns.length
        while current < line {
            guard idx < length else { return nil }
            let ch = ns.character(at: idx)
            idx += 1
            if ch == 0x0A {
                current += 1
                start = idx
            } else if ch == 0x0D {
                if idx < length, ns.character(at: idx) == 0x0A { idx += 1 }
                current += 1
                start = idx
            }
        }
        var end = start
        while end < length {
            let ch = ns.character(at: end)
            if ch == 0x0A || ch == 0x0D { break }
            end += 1
        }
        return (start, end)
    }
}

/// File paths and `file://` URIs.
enum PCodeLSPURI {
    static func uri(forPath path: String) -> DocumentUri {
        URL(fileURLWithPath: path).absoluteString
    }

    /// The local path of a `file:` URI, or nil for other schemes.
    static func path(forURI uri: DocumentUri) -> String? {
        guard let url = URL(string: uri), url.isFileURL else { return nil }
        return url.standardizedFileURL.path
    }

    /// Whether two paths name the same file, looking through symlinks (`/tmp`).
    static func samePath(_ lhs: String, _ rhs: String) -> Bool {
        if lhs == rhs { return true }
        return URL(fileURLWithPath: lhs).resolvingSymlinksInPath().path
            == URL(fileURLWithPath: rhs).resolvingSymlinksInPath().path
    }
}

/// What the client has told the server about one open document, and the version
/// counter LSP requires to increase with every change.
struct PCodeLSPDocumentState: Equatable {
    let uri: DocumentUri
    let languageID: String
    /// The latest text in the editor (may be ahead of the server).
    private(set) var text: String
    private(set) var version: Int = 0
    /// The text the server last received, or nil while not open on the server.
    private(set) var sentText: String?

    init(uri: DocumentUri, languageID: String, text: String) {
        self.uri = uri
        self.languageID = languageID
        self.text = text
    }

    var isOpenOnServer: Bool { sentText != nil }

    var hasPendingChange: Bool {
        guard let sentText else { return false }
        return sentText != text
    }

    mutating func update(text newText: String) {
        text = newText
    }

    /// `didOpen` with the current text; marks the document open.
    mutating func makeOpen() -> DidOpenTextDocumentParams {
        version += 1
        sentText = text
        return DidOpenTextDocumentParams(textDocument: TextDocumentItem(
            uri: uri, languageId: languageID, version: version, text: text
        ))
    }

    /// A full-text `didChange` if the server is behind, else nil.
    mutating func makeChange() -> DidChangeTextDocumentParams? {
        guard hasPendingChange else { return nil }
        version += 1
        sentText = text
        return DidChangeTextDocumentParams(
            uri: uri,
            version: version,
            contentChange: TextDocumentContentChangeEvent(range: nil, rangeLength: nil, text: text)
        )
    }

    /// The server lost the document (it exited); the next open resends it.
    mutating func markClosedOnServer() {
        sentText = nil
    }
}

/// A definition target, normalized from `Location` or `LocationLink`.
struct PCodeLSPDefinitionTarget: Equatable {
    let uri: DocumentUri
    let range: LSPRange
}

enum PCodeLSPDefinitions {
    /// Targets in a `textDocument/definition` response (any of its three shapes), with
    /// duplicates removed. For a `LocationLink` the selection range (the name) is used.
    static func targets(from response: DefinitionResponse) -> [PCodeLSPDefinitionTarget] {
        let raw: [PCodeLSPDefinitionTarget]
        switch response {
        case .none:
            raw = []
        case .optionA(let location):
            raw = [PCodeLSPDefinitionTarget(uri: location.uri, range: location.range)]
        case .optionB(let locations):
            raw = locations.map { PCodeLSPDefinitionTarget(uri: $0.uri, range: $0.range) }
        case .optionC(let links):
            raw = links.map { PCodeLSPDefinitionTarget(uri: $0.targetUri, range: $0.targetSelectionRange) }
        }
        var seen: [PCodeLSPDefinitionTarget] = []
        for target in raw where !seen.contains(target) {
            seen.append(target)
        }
        return seen
    }

    /// Editor links for targets. A target in `currentPath` gets a nil URL and an
    /// `NSRange` position (the editor selects it in place); others get a file URL and a
    /// line/column position for `openLink`. `textForPath` supplies other files' text
    /// for the preview line (open buffer or disk); non-file URIs are dropped.
    static func links(
        for targets: [PCodeLSPDefinitionTarget],
        currentPath: String,
        currentText: String,
        textForPath: (String) -> String?
    ) -> [JumpToDefinitionLink] {
        targets.compactMap { target in
            guard let path = PCodeLSPURI.path(forURI: target.uri) else { return nil }
            let line = target.range.start.line
            let isSameFile = PCodeLSPURI.samePath(path, currentPath)
            let text = isSameFile ? currentText : textForPath(path)
            let preview = text.flatMap { PCodeLSPText.lineText(line, in: $0) }?
                .trimmingCharacters(in: .whitespaces) ?? ""
            let name = (path as NSString).lastPathComponent
            if isSameFile {
                return JumpToDefinitionLink(
                    url: nil,
                    targetRange: CursorPosition(range: PCodeLSPText.range(of: target.range, in: currentText)),
                    typeName: "\(name):\(line + 1)",
                    sourcePreview: preview,
                    documentation: nil
                )
            }
            return JumpToDefinitionLink(
                url: URL(fileURLWithPath: path),
                targetRange: PCodeLSPText.cursorPosition(target.range.start),
                typeName: "\(name):\(line + 1)",
                sourcePreview: preview,
                documentation: nil
            )
        }
    }
}
