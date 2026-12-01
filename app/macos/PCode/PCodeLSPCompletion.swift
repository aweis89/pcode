import AppKit
import CodeEditSourceEditor
import Foundation
import LanguageServerProtocol
import SwiftUI

/// One LSP completion item adapted for `CodeEditSourceEditor`'s suggestion popup.
struct PCodeLSPCompletionEntry: CodeSuggestionEntry, Sendable {
    let item: CompletionItem
    let label: String
    let detail: String?
    let documentation: String?
    let pathComponents: [String]? = nil
    let targetPosition: CursorPosition? = nil
    let sourcePreview: String? = nil
    let symbolName: String
    let imageColor: SwiftUI.Color
    let deprecated: Bool
    let filterText: String
    let sortText: String
    let preselect: Bool
    let originalIndex: Int

    var image: Image {
        Image(systemName: symbolName)
    }

    init(item: CompletionItem, originalIndex: Int = 0) {
        self.item = item
        self.label = item.label
        self.detail = Self.extractDetail(from: item)
        self.documentation = Self.extractDocumentation(from: item)
        let (symbol, color) = Self.icon(for: item.kind)
        self.symbolName = symbol
        self.imageColor = color
        self.deprecated = item.deprecated ?? false
        self.filterText = item.filterText ?? item.label
        self.sortText = item.sortText ?? item.label
        self.preselect = item.preselect ?? false
        self.originalIndex = originalIndex
    }

    static func icon(for kind: CompletionItemKind?) -> (symbolName: String, color: SwiftUI.Color) {
        switch kind {
        case .method: return ("m.square.fill", .purple)
        case .function: return ("f.square.fill", .purple)
        case .constructor: return ("c.square.fill", .indigo)
        case .field: return ("f.square.fill", .cyan)
        case .variable: return ("v.square.fill", .blue)
        case .property: return ("p.square.fill", .blue)
        case .class: return ("c.square.fill", .orange)
        case .struct: return ("s.square.fill", .orange)
        case .interface: return ("i.square.fill", .teal)
        case .enum: return ("e.square.fill", .orange)
        case .enumMember: return ("e.square.fill", .cyan)
        case .typeParameter: return ("t.square.fill", .teal)
        case .module: return ("m.square.fill", .indigo)
        case .keyword: return ("k.square.fill", .pink)
        case .constant: return ("k.square.fill", .mint)
        case .value: return ("v.square.fill", .mint)
        case .unit: return ("u.square.fill", .gray)
        case .snippet: return ("s.square.fill", .green)
        case .color: return ("c.square.fill", .pink)
        case .file: return ("f.square.fill", .gray)
        case .folder: return ("d.square.fill", .blue)
        case .reference: return ("r.square.fill", .blue)
        case .event: return ("e.square.fill", .yellow)
        case .operator: return ("o.square.fill", .pink)
        case .text: return ("t.square.fill", .gray)
        case nil: return ("dot.square.fill", .gray)
        }
    }

    private static func extractDetail(from item: CompletionItem) -> String? {
        if let detail = normalizedSingleLine(item.detail) {
            return detail
        }
        let parts = [
            normalizedSingleLine(item.labelDetails?.detail),
            normalizedSingleLine(item.labelDetails?.description),
        ].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    private static func extractDocumentation(from item: CompletionItem) -> String? {
        let raw: String?
        switch item.documentation {
        case .optionA(let string):
            raw = string
        case .optionB(let markup):
            raw = markup.value
        case nil:
            raw = nil
        }
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func normalizedSingleLine(_ text: String?) -> String? {
        guard let text else { return nil }
        let collapsed = text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return collapsed.isEmpty ? nil : collapsed
    }
}

/// Strips LSP TextMate snippet syntax (`$0`, `$1`, `${1:text}`, `${1|a,b|}`, `\$`, `\}`, `\\`)
/// into plain text while optionally capturing the UTF-16 offset of `$0` for cursor placement.
enum PCodeLSPSnippet {
    struct Result: Equatable, Sendable {
        let text: String
        /// UTF-16 offset within `text` where `$0` (or `${0}`) appeared, if present.
        let cursorUTF16Offset: Int?
    }

    static func strip(_ input: String) -> String {
        stripWithCursorOffset(input).text
    }

    static func stripWithCursorOffset(_ input: String) -> Result {
        var parser = Parser(input)
        let text = parser.parse(untilClosingBrace: false)
        return Result(text: text, cursorUTF16Offset: parser.cursorUTF16Offset)
    }

    private struct Parser {
        let chars: [Character]
        var index: Int = 0
        var output: String = ""
        var cursorUTF16Offset: Int?

        init(_ input: String) {
            self.chars = Array(input)
        }

        mutating func parse(untilClosingBrace: Bool) -> String {
            while index < chars.count {
                let ch = chars[index]
                if untilClosingBrace, ch == "}" {
                    index += 1
                    return output
                }
                if ch == "\\" {
                    if index + 1 < chars.count {
                        let next = chars[index + 1]
                        if next == "$" || next == "\\" || (untilClosingBrace && next == "}") {
                            output.append(next)
                            index += 2
                            continue
                        }
                    }
                    output.append(ch)
                    index += 1
                    continue
                }
                if ch == "$" {
                    if parseDollar() {
                        continue
                    }
                }
                output.append(ch)
                index += 1
            }
            return output
        }

        /// Attempts to consume a snippet tabstop, placeholder, or choice starting at `chars[index] == "$"`.
        /// Returns `false` (leaving `index` unchanged) if it isn't recognized snippet syntax.
        private mutating func parseDollar() -> Bool {
            let start = index
            guard start + 1 < chars.count else { return false }
            let next = chars[start + 1]

            // `$0`, `$1`, `$12`
            if next.isASCII && next.isNumber {
                var end = start + 1
                while end < chars.count, chars[end].isASCII && chars[end].isNumber {
                    end += 1
                }
                let digits = String(chars[(start + 1)..<end])
                if Int(digits) == 0, cursorUTF16Offset == nil {
                    cursorUTF16Offset = output.utf16.count
                }
                index = end
                return true
            }

            // `${...}`
            guard next == "{" else { return false }
            var cursor = start + 2
            guard cursor < chars.count, chars[cursor].isASCII && chars[cursor].isNumber else {
                return false
            }
            let numStart = cursor
            while cursor < chars.count, chars[cursor].isASCII && chars[cursor].isNumber {
                cursor += 1
            }
            let tabstopNumber = Int(String(chars[numStart..<cursor]))
            guard cursor < chars.count else { return false }

            switch chars[cursor] {
            case "}":
                // `${0}`, `${1}`
                if tabstopNumber == 0, cursorUTF16Offset == nil {
                    cursorUTF16Offset = output.utf16.count
                }
                index = cursor + 1
                return true

            case ":":
                // `${1:placeholder}` (supports nested placeholders)
                index = cursor + 1
                _ = parse(untilClosingBrace: true)
                if tabstopNumber == 0, cursorUTF16Offset == nil {
                    cursorUTF16Offset = output.utf16.count
                }
                return true

            case "|":
                // `${1|choice1,choice2|}` -> insert first choice
                var choiceCursor = cursor + 1
                var firstChoice = ""
                var inFirstChoice = true
                while choiceCursor < chars.count {
                    let c = chars[choiceCursor]
                    if c == "\\", choiceCursor + 1 < chars.count {
                        let escaped = chars[choiceCursor + 1]
                        if escaped == "," || escaped == "|" || escaped == "\\" {
                            if inFirstChoice { firstChoice.append(escaped) }
                            choiceCursor += 2
                            continue
                        }
                    }
                    if c == "," {
                        inFirstChoice = false
                        choiceCursor += 1
                        continue
                    }
                    if c == "|", choiceCursor + 1 < chars.count, chars[choiceCursor + 1] == "}" {
                        output.append(firstChoice)
                        if tabstopNumber == 0, cursorUTF16Offset == nil {
                            cursorUTF16Offset = output.utf16.count
                        }
                        index = choiceCursor + 2
                        return true
                    }
                    if inFirstChoice { firstChoice.append(c) }
                    choiceCursor += 1
                }
                return false

            default:
                return false
            }
        }
    }
}

/// Filters and ranks cached completion entries against the user's typed prefix.
enum PCodeLSPCompletionFilter {
    static let defaultLimit = 200

    private struct Rank: Comparable {
        /// Lower is better:
        /// 0 = exact match, 1 = case-sensitive prefix, 2 = case-insensitive prefix,
        /// 3 = word-boundary/camelCase match, 4 = case-insensitive substring, 5 = subsequence.
        let tier: Int
        let preselectRank: Int
        let sortText: String
        let labelLength: Int
        let originalIndex: Int

        static func < (lhs: Rank, rhs: Rank) -> Bool {
            if lhs.tier != rhs.tier { return lhs.tier < rhs.tier }
            if lhs.preselectRank != rhs.preselectRank { return lhs.preselectRank < rhs.preselectRank }
            if lhs.sortText != rhs.sortText { return lhs.sortText < rhs.sortText }
            if lhs.labelLength != rhs.labelLength { return lhs.labelLength < rhs.labelLength }
            return lhs.originalIndex < rhs.originalIndex
        }
    }

    static func filter(
        _ entries: [PCodeLSPCompletionEntry],
        prefix: String,
        limit: Int? = defaultLimit
    ) -> [PCodeLSPCompletionEntry] {
        let sorted: [PCodeLSPCompletionEntry]
        if prefix.isEmpty {
            sorted = entries.sorted { lhs, rhs in
                if lhs.preselect != rhs.preselect { return lhs.preselect }
                if lhs.sortText != rhs.sortText { return lhs.sortText < rhs.sortText }
                return lhs.originalIndex < rhs.originalIndex
            }
        } else {
            let lowerPrefix = prefix.lowercased()
            let prefixChars = Array(lowerPrefix)
            var scored: [(entry: PCodeLSPCompletionEntry, rank: Rank)] = []
            scored.reserveCapacity(entries.count)
            for entry in entries {
                guard let tier = matchTier(
                    prefix: prefix,
                    lowerPrefix: lowerPrefix,
                    prefixChars: prefixChars,
                    candidate: entry.filterText
                ) else { continue }
                let rank = Rank(
                    tier: tier,
                    preselectRank: entry.preselect ? 0 : 1,
                    sortText: entry.sortText,
                    labelLength: entry.label.count,
                    originalIndex: entry.originalIndex
                )
                scored.append((entry, rank))
            }
            scored.sort { $0.rank < $1.rank }
            sorted = scored.map(\.entry)
        }
        if let limit, sorted.count > limit {
            return Array(sorted.prefix(limit))
        }
        return sorted
    }

    static func matchTier(prefix: String, candidate: String) -> Int? {
        let lowerPrefix = prefix.lowercased()
        return matchTier(
            prefix: prefix,
            lowerPrefix: lowerPrefix,
            prefixChars: Array(lowerPrefix),
            candidate: candidate
        )
    }

    private static func matchTier(
        prefix: String,
        lowerPrefix: String,
        prefixChars: [Character],
        candidate: String
    ) -> Int? {
        if prefix.isEmpty { return 0 }
        if candidate == prefix { return 0 }
        if candidate.hasPrefix(prefix) { return 1 }
        let lowerCandidate = candidate.lowercased()
        if lowerCandidate.hasPrefix(lowerPrefix) { return 2 }
        if matchesWordBoundaries(prefixChars: prefixChars, candidate: candidate) { return 3 }
        if lowerCandidate.contains(lowerPrefix) { return 4 }
        if isSubsequence(prefixChars: prefixChars, in: lowerCandidate) { return 5 }
        return nil
    }

    /// True if `prefixChars` can be consumed as prefixes of one or more word segments in
    /// `candidate` (e.g. `"pl"` -> `"printLine"` or `"print_line"`, `"xmlp"` -> `"XMLParser"`).
    private static func matchesWordBoundaries(prefixChars: [Character], candidate: String) -> Bool {
        let words = wordSegments(of: candidate)
        guard !words.isEmpty else { return false }
        var positions: Set<Int> = [0]
        for word in words {
            var next = positions
            for pos in positions {
                for (offset, ch) in word.enumerated() {
                    let target = pos + offset
                    if target >= prefixChars.count || ch != prefixChars[target] { break }
                    next.insert(target + 1)
                }
            }
            if next.contains(prefixChars.count) { return true }
            positions = next
        }
        return false
    }

    private static func wordSegments(of text: String) -> [[Character]] {
        let chars = Array(text)
        guard !chars.isEmpty else { return [] }
        var segments: [[Character]] = []
        var current: [Character] = []

        func isSeparator(_ ch: Character) -> Bool {
            ch == "_" || ch == "-" || ch == "." || ch == "/" || ch == ":" || ch.isWhitespace
        }

        for i in chars.indices {
            let ch = chars[i]
            if isSeparator(ch) {
                if !current.isEmpty {
                    segments.append(current)
                    current = []
                }
                continue
            }
            let startsNewWord: Bool
            if current.isEmpty {
                startsNewWord = false
            } else {
                let prev = chars[i - 1]
                let camelBoundary = ch.isUppercase && (prev.isLowercase || prev.isNumber)
                let acronymBoundary = ch.isUppercase && prev.isUppercase
                    && i + 1 < chars.count && chars[i + 1].isLowercase
                let digitBoundary = ch.isNumber && !prev.isNumber
                startsNewWord = camelBoundary || acronymBoundary || digitBoundary
            }
            if startsNewWord {
                segments.append(current)
                current = []
            }
            for lower in ch.lowercased() {
                current.append(lower)
            }
        }
        if !current.isEmpty {
            segments.append(current)
        }
        return segments
    }

    private static func isSubsequence(prefixChars: [Character], in lowerCandidate: String) -> Bool {
        var idx = 0
        for ch in lowerCandidate {
            if ch == prefixChars[idx] {
                idx += 1
                if idx == prefixChars.count { return true }
            }
        }
        return false
    }
}

/// One text replacement in UTF-16 coordinates.
struct PCodeLSPCompletionReplacement: Equatable, Sendable {
    let range: NSRange
    let newText: String
}

/// The full edit plan for applying a `CompletionItem` to a buffer.
struct PCodeLSPCompletionEditPlan: Equatable, Sendable {
    /// Replacements sorted in descending `range.location` order so applying them sequentially
    /// does not shift offsets of subsequent edits.
    let replacements: [PCodeLSPCompletionReplacement]
    /// Desired caret UTF-16 offset after all `replacements` have been applied.
    let finalCursorUTF16Offset: Int
    /// Whether `finalCursorUTF16Offset` must be applied explicitly (e.g. `$0` tabstop or
    /// `additionalTextEdits`), rather than relying on the default post-replace selection.
    let needsExplicitCursor: Bool

    /// Applies the plan to a string (used by tests and pure verification).
    func apply(to text: String) -> String {
        let mutable = NSMutableString(string: text)
        for edit in replacements {
            let clampedLoc = min(max(0, edit.range.location), mutable.length)
            let clampedLen = min(max(0, edit.range.length), mutable.length - clampedLoc)
            mutable.replaceCharacters(in: NSRange(location: clampedLoc, length: clampedLen), with: edit.newText)
        }
        return mutable as String
    }

    /// Builds an edit plan for `item` against `currentText` at `currentCursorOffset`.
    ///
    /// When `requestText` and `requestOffset` are provided (from the cached completion session),
    /// any characters typed or deleted between the server request and acceptance adjust the end
    /// of the item's `textEdit` range so newly typed prefix characters are replaced cleanly.
    static func plan(
        for item: CompletionItem,
        currentText: String,
        currentCursorOffset: Int,
        anchorOffset: Int? = nil,
        requestText: String? = nil,
        requestOffset: Int? = nil
    ) -> PCodeLSPCompletionEditPlan {
        let currentLength = (currentText as NSString).length
        let clampedCursor = min(max(0, currentCursorOffset), currentLength)

        let rawText: String
        let mainRange: NSRange

        if let textEdit = item.textEdit {
            let lspRange: LSPRange
            switch textEdit {
            case .optionA(let edit):
                rawText = edit.newText
                lspRange = edit.range
            case .optionB(let insertReplace):
                rawText = insertReplace.newText
                // Single-action accept uses `replace` so completing mid-word doesn't leave
                // trailing fragments behind.
                lspRange = insertReplace.replace
            }
            mainRange = resolvedEditRange(
                lspRange,
                currentText: currentText,
                currentCursorOffset: clampedCursor,
                requestText: requestText,
                requestOffset: requestOffset
            )
        } else {
            rawText = item.insertText ?? item.label
            let start: Int
            if let anchorOffset, anchorOffset <= clampedCursor {
                start = max(0, anchorOffset)
            } else {
                start = PCodeLSPCompletionProvider.wordStartOffset(before: clampedCursor, in: currentText)
            }
            mainRange = NSRange(location: start, length: max(0, clampedCursor - start))
        }

        let finalText: String
        let snippetCursorOffset: Int?
        if item.insertTextFormat == .snippet {
            let stripped = PCodeLSPSnippet.stripWithCursorOffset(rawText)
            finalText = stripped.text
            snippetCursorOffset = stripped.cursorUTF16Offset
        } else {
            finalText = rawText
            snippetCursorOffset = nil
        }

        let mainReplacement = PCodeLSPCompletionReplacement(range: mainRange, newText: finalText)
        var allReplacements: [PCodeLSPCompletionReplacement] = [mainReplacement]
        var cursorOffset = mainRange.location + (snippetCursorOffset ?? (finalText as NSString).length)
        var hasAdditional = false

        if let additional = item.additionalTextEdits, !additional.isEmpty {
            let baseText = requestText ?? currentText
            let delta = requestOffset.map { clampedCursor - $0 } ?? 0
            let currentLen = (currentText as NSString).length
            for edit in additional {
                var editRange = PCodeLSPText.range(of: edit.range, in: baseText)
                if let requestOffset, editRange.location >= requestOffset, delta != 0 {
                    editRange.location = max(0, editRange.location + delta)
                }
                let clampedLoc = min(max(0, editRange.location), currentLen)
                let clampedEnd = min(max(clampedLoc, editRange.location + editRange.length), currentLen)
                editRange = NSRange(location: clampedLoc, length: clampedEnd - clampedLoc)
                // Skip anything overlapping the main edit or an earlier additional edit.
                if allReplacements.contains(where: { rangesOverlap(editRange, $0.range) }) { continue }
                let replacement = PCodeLSPCompletionReplacement(range: editRange, newText: edit.newText)
                allReplacements.append(replacement)
                hasAdditional = true
                if editRange.location + editRange.length <= mainRange.location {
                    cursorOffset += (edit.newText as NSString).length - editRange.length
                }
            }
        }

        allReplacements.sort { lhs, rhs in
            if lhs.range.location != rhs.range.location {
                return lhs.range.location > rhs.range.location
            }
            return lhs.range.length > rhs.range.length
        }

        let needsExplicitCursor = hasAdditional
            || (snippetCursorOffset != nil && snippetCursorOffset != (finalText as NSString).length)

        return PCodeLSPCompletionEditPlan(
            replacements: allReplacements,
            finalCursorUTF16Offset: max(0, cursorOffset),
            needsExplicitCursor: needsExplicitCursor
        )
    }

    private static func resolvedEditRange(
        _ lspRange: LSPRange,
        currentText: String,
        currentCursorOffset: Int,
        requestText: String?,
        requestOffset: Int?
    ) -> NSRange {
        let currentLength = (currentText as NSString).length
        guard lspRange.start.line == lspRange.end.line,
              let requestText,
              let requestOffset
        else {
            return PCodeLSPText.range(of: lspRange, in: currentText)
        }
        let origStart = PCodeLSPText.utf16Offset(of: lspRange.start, in: requestText)
        let origEnd = PCodeLSPText.utf16Offset(of: lspRange.end, in: requestText)
        // Characters after the cursor at request time that the server asked to replace
        // (e.g. the suffix of a word in InsertReplaceEdit.replace).
        let trailingLength = max(0, origEnd - requestOffset)
        let start = min(max(0, origStart), currentCursorOffset)
        let end = min(currentLength, max(start, currentCursorOffset + trailingLength))
        return NSRange(location: start, length: end - start)
    }

    private static func rangesOverlap(_ lhs: NSRange, _ rhs: NSRange) -> Bool {
        let lhsEnd = lhs.location + lhs.length
        let rhsEnd = rhs.location + rhs.length
        if lhs.length == 0 && rhs.length == 0 {
            return lhs.location == rhs.location
        }
        return lhs.location < rhsEnd && rhs.location < lhsEnd
    }
}

/// `CodeSuggestionDelegate` for one open file. Strongly retained by `PCodeLSPManager`
/// (`completionProvider(forPath:)`) because `SourceEditor` holds `completionDelegate` weakly.
@MainActor
final class PCodeLSPCompletionProvider: CodeSuggestionDelegate {
    typealias TriggerCharactersProvider = @MainActor () -> Set<String>
    typealias FetchCompletion = @MainActor (
        _ utf16Offset: Int,
        _ text: String,
        _ triggerCharacter: String?
    ) async -> CompletionResponse

    struct CachedSession {
        let entries: [PCodeLSPCompletionEntry]
        let anchorOffset: Int
        let anchorLine: Int
        let requestText: String
        let requestOffset: Int
        let requestPrefix: String
        let startedWithEmptyPrefix: Bool
        let isIncomplete: Bool
    }

    let path: String

    private let triggerCharactersProvider: TriggerCharactersProvider
    private let fetchCompletion: FetchCompletion

    private var requestGeneration: UInt64 = 0
    private(set) var cachedSession: CachedSession?
    private var lastDisplayedEntries: [PCodeLSPCompletionEntry] = []
    private var isApplyingCompletion = false

    convenience init(manager: PCodeLSPManager, path: String) {
        self.init(
            path: path,
            triggerCharacters: { [weak manager] in
                manager?.completionTriggerCharacters(forPath: path) ?? []
            },
            fetchCompletion: { [weak manager] utf16Offset, text, triggerCharacter in
                guard let manager else { return nil }
                return await manager.completion(
                    path: path,
                    utf16Offset: utf16Offset,
                    text: text,
                    triggerCharacter: triggerCharacter
                )
            }
        )
    }

    init(
        path: String,
        triggerCharacters: @escaping TriggerCharactersProvider,
        fetchCompletion: @escaping FetchCompletion
    ) {
        self.path = path
        self.triggerCharactersProvider = triggerCharacters
        self.fetchCompletion = fetchCompletion
    }

    // MARK: - CodeSuggestionDelegate

    func completionTriggerCharacters() -> Set<String> {
        triggerCharactersProvider()
    }

    func completionSuggestionsRequested(
        textView: TextViewController,
        cursorPosition: CursorPosition
    ) async -> (windowPosition: CursorPosition, items: [CodeSuggestionEntry])? {
        let initialText = textView.text
        return await requestCompletions(
            text: initialText,
            cursorPosition: cursorPosition,
            currentState: { [weak textView] in
                guard let textView else { return nil }
                let liveText = textView.text
                let livePos = textView.cursorPositions.first
                return (liveText, livePos)
            }
        )
    }

    func completionOnCursorMove(
        textView: TextViewController,
        cursorPosition: CursorPosition
    ) -> [CodeSuggestionEntry]? {
        filterOnCursorMove(text: textView.text, cursorPosition: cursorPosition)
    }

    func completionWindowDidClose() {
        cachedSession = nil
        lastDisplayedEntries = []
        requestGeneration &+= 1
    }

    func completionWindowApplyCompletion(
        item: CodeSuggestionEntry,
        textView: TextViewController,
        cursorPosition: CursorPosition?
    ) {
        guard let entry = item as? PCodeLSPCompletionEntry else { return }
        let currentText = textView.text
        let effectivePosition = cursorPosition ?? textView.cursorPositions.first
        let currentOffset: Int
        if let effectivePosition {
            currentOffset = Self.utf16Offset(for: effectivePosition, in: currentText)
        } else if let session = cachedSession {
            currentOffset = min(session.requestOffset, (currentText as NSString).length)
        } else {
            return
        }

        let plan = planApplication(for: entry, currentText: currentText, currentCursorOffset: currentOffset)
        guard !plan.replacements.isEmpty else { return }

        // Keep `completionOnCursorMove` from dismissing & immediately re-triggering
        // completions while `replaceCharacters` fires `didReplaceContentsIn`.
        isApplyingCompletion = true
        defer {
            isApplyingCompletion = false
            cachedSession = nil
            lastDisplayedEntries = []
            requestGeneration &+= 1
        }

        for replacement in plan.replacements {
            let maxLen = (textView.text as NSString).length
            let loc = min(max(0, replacement.range.location), maxLen)
            let len = min(max(0, replacement.range.length), maxLen - loc)
            textView.textView.replaceCharacters(in: NSRange(location: loc, length: len), with: replacement.newText)
        }
        if plan.needsExplicitCursor {
            let clamped = min(plan.finalCursorUTF16Offset, (textView.text as NSString).length)
            textView.setCursorPositions([CursorPosition(range: NSRange(location: clamped, length: 0))])
        }
    }

    // MARK: - Testable Core

    func requestCompletions(
        text: String,
        cursorPosition: CursorPosition,
        currentState: (() -> (text: String, cursorPosition: CursorPosition?)?)? = nil
    ) async -> (windowPosition: CursorPosition, items: [CodeSuggestionEntry])? {
        guard !isApplyingCompletion else { return nil }

        requestGeneration &+= 1
        let generation = requestGeneration

        let offset = Self.utf16Offset(for: cursorPosition, in: text)
        let triggers = completionTriggerCharacters()
        let trigger = Self.triggerCharacter(before: offset, in: text, triggerCharacters: triggers)
        let anchorOffset = trigger != nil ? offset : Self.wordStartOffset(before: offset, in: text)
        let anchorLine = PCodeLSPText.position(utf16Offset: anchorOffset, in: text).line
        let startedWithEmptyPrefix = trigger != nil || anchorOffset == offset

        let response = await fetchCompletion(offset, text, trigger)

        guard !Task.isCancelled, generation == requestGeneration, !isApplyingCompletion else {
            return nil
        }

        guard let response else {
            cachedSession = nil
            lastDisplayedEntries = []
            return nil
        }

        let rawItems = response.items
        guard !rawItems.isEmpty else {
            cachedSession = nil
            lastDisplayedEntries = []
            return nil
        }

        let entries = rawItems.enumerated().map { idx, item in
            PCodeLSPCompletionEntry(item: item, originalIndex: idx)
        }

        // Re-check live editor text/cursor in case the user kept typing while the server worked.
        let liveText: String
        let liveOffset: Int
        if let state = currentState?() {
            liveText = state.text
            if let livePos = state.cursorPosition {
                liveOffset = Self.utf16Offset(for: livePos, in: liveText)
            } else {
                liveOffset = min(offset, (liveText as NSString).length)
            }
        } else {
            liveText = text
            liveOffset = offset
        }

        let requestPrefix: String
        if offset > anchorOffset {
            requestPrefix = (text as NSString).substring(with: NSRange(location: anchorOffset, length: offset - anchorOffset))
        } else {
            requestPrefix = ""
        }

        let session = CachedSession(
            entries: entries,
            anchorOffset: anchorOffset,
            anchorLine: anchorLine,
            requestText: text,
            requestOffset: offset,
            requestPrefix: requestPrefix,
            startedWithEmptyPrefix: startedWithEmptyPrefix,
            isIncomplete: response.isIncomplete
        )

        guard let prefix = Self.activePrefix(in: liveText, cursorOffset: liveOffset, session: session),
              prefix.lowercased().hasPrefix(session.requestPrefix.lowercased()) else {
            cachedSession = nil
            lastDisplayedEntries = []
            return nil
        }

        let filtered = PCodeLSPCompletionFilter.filter(entries, prefix: prefix)
        guard !filtered.isEmpty else {
            cachedSession = nil
            lastDisplayedEntries = []
            return nil
        }

        cachedSession = session
        lastDisplayedEntries = filtered
        let windowPosition = CursorPosition(range: NSRange(location: anchorOffset, length: 0))
        return (windowPosition, filtered)
    }

    func filterOnCursorMove(
        text: String,
        cursorPosition: CursorPosition
    ) -> [CodeSuggestionEntry]? {
        if isApplyingCompletion {
            return lastDisplayedEntries.isEmpty ? nil : lastDisplayedEntries
        }
        guard let session = cachedSession else { return nil }
        let offset = Self.utf16Offset(for: cursorPosition, in: text)
        if session.isIncomplete && offset != session.requestOffset {
            cachedSession = nil
            lastDisplayedEntries = []
            return nil
        }
        guard let prefix = Self.activePrefix(in: text, cursorOffset: offset, session: session),
              prefix.lowercased().hasPrefix(session.requestPrefix.lowercased()) else {
            cachedSession = nil
            lastDisplayedEntries = []
            return nil
        }
        let filtered = PCodeLSPCompletionFilter.filter(session.entries, prefix: prefix)
        guard !filtered.isEmpty else {
            cachedSession = nil
            lastDisplayedEntries = []
            return nil
        }
        lastDisplayedEntries = filtered
        return filtered
    }

    func planApplication(
        for entry: PCodeLSPCompletionEntry,
        currentText: String,
        currentCursorOffset: Int
    ) -> PCodeLSPCompletionEditPlan {
        let sameLineSession: CachedSession?
        if let session = cachedSession,
           PCodeLSPText.position(utf16Offset: currentCursorOffset, in: currentText).line == session.anchorLine,
           currentCursorOffset >= session.anchorOffset {
            sameLineSession = session
        } else {
            sameLineSession = nil
        }
        return PCodeLSPCompletionEditPlan.plan(
            for: entry.item,
            currentText: currentText,
            currentCursorOffset: currentCursorOffset,
            anchorOffset: sameLineSession?.anchorOffset,
            requestText: sameLineSession?.requestText,
            requestOffset: sameLineSession?.requestOffset
        )
    }

    // MARK: - Text & Offset Helpers

    /// Converts a `CursorPosition` (either `NSRange`-based or 1-based line/column) into a
    /// clamped UTF-16 offset in `text`.
    nonisolated static func utf16Offset(for cursorPosition: CursorPosition, in text: String) -> Int {
        let length = (text as NSString).length
        if cursorPosition.range.location != NSNotFound {
            return min(max(0, cursorPosition.range.location), length)
        }
        guard cursorPosition.start.line > 0, cursorPosition.start.column > 0 else {
            return 0
        }
        let lspPosition = Position(
            line: cursorPosition.start.line - 1,
            character: cursorPosition.start.column - 1
        )
        return PCodeLSPText.utf16Offset(of: lspPosition, in: text)
    }

    nonisolated static func isIdentifierCharacter(_ ch: Character) -> Bool {
        ch == "_" || ch.isLetter || ch.isNumber
    }

    /// UTF-16 offset of the start of the identifier immediately preceding `utf16Offset`.
    nonisolated static func wordStartOffset(before utf16Offset: Int, in text: String) -> Int {
        var idx = stringIndex(utf16Offset: utf16Offset, in: text)
        while idx > text.startIndex {
            let prev = text.index(before: idx)
            guard isIdentifierCharacter(text[prev]) else { break }
            idx = prev
        }
        return idx.utf16Offset(in: text)
    }

    /// Returns the character immediately before `utf16Offset` if it is in `triggerCharacters`.
    nonisolated static func triggerCharacter(
        before utf16Offset: Int,
        in text: String,
        triggerCharacters: Set<String>
    ) -> String? {
        guard !triggerCharacters.isEmpty, utf16Offset > 0 else { return nil }
        let endIdx = stringIndex(utf16Offset: utf16Offset, in: text)
        guard endIdx > text.startIndex else { return nil }
        let prevIdx = text.index(before: endIdx)
        let ch = String(text[prevIdx])
        return triggerCharacters.contains(ch) ? ch : nil
    }

    /// Extracts the typed identifier prefix from `session.anchorOffset` to `cursorOffset`,
    /// or returns `nil` if the cursor left the session's line or word.
    private nonisolated static func activePrefix(
        in text: String,
        cursorOffset: Int,
        session: CachedSession
    ) -> String? {
        let ns = text as NSString
        guard cursorOffset >= session.anchorOffset, cursorOffset <= ns.length else {
            return nil
        }
        let currentLine = PCodeLSPText.position(utf16Offset: cursorOffset, in: text).line
        guard currentLine == session.anchorLine else {
            return nil
        }
        if cursorOffset == session.anchorOffset {
            return session.startedWithEmptyPrefix ? "" : nil
        }
        let prefix = ns.substring(with: NSRange(
            location: session.anchorOffset,
            length: cursorOffset - session.anchorOffset
        ))
        guard prefix.allSatisfy(isIdentifierCharacter) else {
            return nil
        }
        return prefix
    }

    private nonisolated static func stringIndex(utf16Offset: Int, in text: String) -> String.Index {
        let clamped = min(max(0, utf16Offset), text.utf16.count)
        var utf16Index = text.utf16.index(text.utf16.startIndex, offsetBy: clamped)
        if let exact = utf16Index.samePosition(in: text) {
            return exact
        }
        while utf16Index > text.utf16.startIndex {
            utf16Index = text.utf16.index(before: utf16Index)
            if let exact = utf16Index.samePosition(in: text) {
                return exact
            }
        }
        return text.startIndex
    }
}

/// Closes any visible CodeEditSourceEditor completion popup window (for tab switches,
/// file reloads, reader mode toggles, or editor dismissal).
@MainActor
enum PCodeLSPCompletionPopup {
    static func dismiss() {
        for window in NSApp.windows {
            if let controller = window.windowController as? SuggestionController {
                controller.close()
            }
            for child in window.childWindows ?? [] {
                if let controller = child.windowController as? SuggestionController {
                    controller.close()
                }
            }
        }
    }
}
