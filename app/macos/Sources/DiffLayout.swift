import AppKit
import CoreText
import Foundation
import QuartzCore
import SwiftUI

// MARK: - Shared Keys & Theme

struct DiffExpandedGapKey: Hashable, Sendable {
    let fileID: String
    let gapID: String
}

/// Concrete AppKit palette for `DiffScrollView`, immune to macOS Light Mode
/// resolving dynamic catalog colors against the wrong appearance when Ghostty uses a dark theme.
struct DiffTheme: Equatable {
    let isDark: Bool
    let background: NSColor
    let foreground: NSColor
    let secondaryForeground: NSColor
    let accent: NSColor
    let codeFont: NSFont
    let gutterFont: NSFont
    let headerTitleFont: NSFont
    let headerPathFont: NSFont
    let hunkHeaderFont: NSFont
    let noticeFont: NSFont
    let syntaxPalette: SyntaxPalette

    let addedRowFill: NSColor
    let deletedRowFill: NSColor
    let metaRowFill: NSColor
    let selectedRowFill: NSColor
    let addedIntralineFill: NSColor
    let deletedIntralineFill: NSColor
    let addedMarkerColor: NSColor
    let deletedMarkerColor: NSColor
    let mutedMarkerColor: NSColor
    let hunkHeaderFill: NSColor
    let hunkHeaderTextColor: NSColor
    let headerBaseFill: NSColor
    let headerFocusedTint: NSColor
    let headerStreamingTint: NSColor
    let expandBarFill: NSColor
    let expandBarHoverFill: NSColor
    let dividerColor: NSColor
    let fillerCellFill: NSColor

    let lineRowHeight: CGFloat
    let charAdvance: CGFloat
    let unifiedNumWidth: CGFloat
    let unifiedMarkerWidth: CGFloat
    let sideBySideNumWidth: CGFloat
    let sideBySideMarkerWidth: CGFloat

    var unifiedGutterWidth: CGFloat {
        unifiedNumWidth + unifiedMarkerWidth
    }

    var sideBySideHalfGutterWidth: CGFloat {
        sideBySideNumWidth + sideBySideMarkerWidth
    }

    /// Highest line number displayed across `diffs` and any loaded `expandedGaps`,
    /// used to size the line-number gutter dynamically without reserving 5 digits for small files.
    static func maxLineNumber(
        in diffs: [FileDiff],
        expandedGaps: [DiffExpandedGapKey: [DiffLine]] = [:]
    ) -> Int {
        var highest = 0
        for diff in diffs {
            for hunk in diff.hunks {
                if hunk.oldCount > 0 {
                    highest = max(highest, hunk.oldStart + hunk.oldCount - 1)
                } else {
                    highest = max(highest, hunk.oldStart)
                }
                if hunk.newCount > 0 {
                    highest = max(highest, hunk.newStart + hunk.newCount - 1)
                } else {
                    highest = max(highest, hunk.newStart)
                }
                if let last = hunk.lines.last {
                    if let old = last.oldLineNumber { highest = max(highest, old) }
                    if let new = last.newLineNumber { highest = max(highest, new) }
                }
            }
        }
        if !expandedGaps.isEmpty {
            let activeFileIDs = Set(diffs.map(\.id))
            for (key, lines) in expandedGaps where activeFileIDs.contains(key.fileID) {
                if let first = lines.first {
                    if let old = first.oldLineNumber { highest = max(highest, old) }
                    if let new = first.newLineNumber { highest = max(highest, new) }
                }
                if let last = lines.last {
                    if let old = last.oldLineNumber { highest = max(highest, old) }
                    if let new = last.newLineNumber { highest = max(highest, new) }
                }
            }
        }
        return highest
    }

    static func make(
        isDark: Bool,
        surfaceBackground: NSColor,
        foreground: NSColor?,
        codeFont: NSFont,
        maxLineNumber: Int = 999
    ) -> DiffTheme {
        let concreteFg = foreground ?? (isDark ? NSColor(white: 0.90, alpha: 1.0) : NSColor(white: 0.12, alpha: 1.0))
        let secondaryFg = concreteFg.withAlphaComponent(0.62)
        let accent = NSColor.pcodeAccent
        let palette = SyntaxPalette.make(background: surfaceBackground, foreground: concreteFg)

        let gutterFont = NSFont.monospacedDigitSystemFont(ofSize: max(8.5, codeFont.pointSize - 1.2), weight: .regular)
        let headerTitleFont = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        let headerPathFont = NSFont.systemFont(ofSize: 10.5, weight: .regular)
        let hunkHeaderFont = NSFont.monospacedSystemFont(ofSize: 10, weight: .regular)
        let noticeFont = NSFont.systemFont(ofSize: 11, weight: .regular)

        let rowHeight = ceil(codeFont.pointSize * 1.32) + 1
        let sampleWidth = ("M" as NSString).size(withAttributes: [.font: codeFont]).width
        let charAdvance = max(6.0, sampleWidth)
        let digits = max(2, String(max(1, maxLineNumber)).count)
        let digitsSample = String(repeating: "9", count: digits)
        let digitsWidth = ceil((digitsSample as NSString).size(withAttributes: [.font: gutterFont]).width)
        // 3.5pt left (clears the 2.5pt selection bar) + 3.5pt right before the +/- marker.
        let numColWidth = max(20, digitsWidth + 7)
        let markerWidth = max(11, ceil(("+" as NSString).size(withAttributes: [.font: gutterFont]).width) + 3)

        let primaryTintBase = isDark ? NSColor.white : NSColor.black
        let headerBase = surfaceBackground.blended(
            withFraction: isDark ? 0.06 : 0.045,
            of: primaryTintBase
        ) ?? surfaceBackground

        return DiffTheme(
            isDark: isDark,
            background: surfaceBackground,
            foreground: concreteFg,
            secondaryForeground: secondaryFg,
            accent: accent,
            codeFont: codeFont,
            gutterFont: gutterFont,
            headerTitleFont: headerTitleFont,
            headerPathFont: headerPathFont,
            hunkHeaderFont: hunkHeaderFont,
            noticeFont: noticeFont,
            syntaxPalette: palette,
            addedRowFill: NSColor.systemGreen.withAlphaComponent(isDark ? 0.14 : 0.10),
            deletedRowFill: NSColor.systemRed.withAlphaComponent(isDark ? 0.14 : 0.10),
            metaRowFill: primaryTintBase.withAlphaComponent(isDark ? 0.04 : 0.03),
            selectedRowFill: accent.withAlphaComponent(isDark ? 0.24 : 0.16),
            addedIntralineFill: NSColor.systemGreen.withAlphaComponent(isDark ? 0.34 : 0.28),
            deletedIntralineFill: NSColor.systemRed.withAlphaComponent(isDark ? 0.34 : 0.28),
            addedMarkerColor: isDark
                ? NSColor(red: 0.52, green: 0.87, blue: 0.56, alpha: 1.0)
                : NSColor(red: 0.11, green: 0.50, blue: 0.22, alpha: 1.0),
            deletedMarkerColor: isDark
                ? NSColor(red: 0.98, green: 0.50, blue: 0.50, alpha: 1.0)
                : NSColor(red: 0.76, green: 0.14, blue: 0.16, alpha: 1.0),
            mutedMarkerColor: secondaryFg.withAlphaComponent(0.55),
            hunkHeaderFill: accent.withAlphaComponent(isDark ? 0.08 : 0.05),
            hunkHeaderTextColor: accent.withAlphaComponent(isDark ? 0.85 : 0.90),
            headerBaseFill: headerBase,
            headerFocusedTint: accent.withAlphaComponent(isDark ? 0.10 : 0.06),
            headerStreamingTint: NSColor.systemGreen.withAlphaComponent(isDark ? 0.08 : 0.05),
            expandBarFill: primaryTintBase.withAlphaComponent(isDark ? 0.04 : 0.03),
            expandBarHoverFill: primaryTintBase.withAlphaComponent(isDark ? 0.09 : 0.07),
            dividerColor: primaryTintBase.withAlphaComponent(isDark ? 0.14 : 0.10),
            fillerCellFill: primaryTintBase.withAlphaComponent(isDark ? 0.035 : 0.025),
            lineRowHeight: rowHeight,
            charAdvance: charAdvance,
            unifiedNumWidth: numColWidth,
            unifiedMarkerWidth: markerWidth,
            sideBySideNumWidth: numColWidth,
            sideBySideMarkerWidth: max(10, markerWidth - 1)
        )
    }
}

// MARK: - Flat Virtualized Row Model & Layout Engine

enum DiffRowKind: Hashable {
    case fileHeader
    case hunkHeader
    case expandGap
    case unifiedLine
    case sideBySideRow
    case notice
    case spacer
}

struct DiffExpandGapPayload: Equatable {
    let fileID: String
    let gapID: String
    let filePath: String
    let afterLine: Int
    let beforeLine: Int
    let oldLineOffset: Int
    let fromBottom: Bool
    let hiddenCount: Int
    let step: Int
}

/// Precomputed syntax-highlighting payload shared by all lines in a single hunk or expanded gap,
/// avoiding per-line `joined(separator: "\n")` allocations and multi-KB key hashing during 120fps scrolling.
final class DiffHunkSyntaxContext {
    let hunkKey: String
    let hunkKeyHash: Int
    let joinedCode: String
    let lineCount: Int
    let normalizedLanguage: String

    init(lines: [String], language: String?) {
        let lang = PrismSyntaxHighlighter.normalizeLanguage(language)
        let joined = lines.joined(separator: "\n")
        let key = "\(lang)\u{0}\(joined)"
        self.hunkKey = key
        self.hunkKeyHash = key.hashValue
        self.joinedCode = joined
        self.lineCount = lines.count
        self.normalizedLanguage = lang
    }
}

struct DiffUnifiedLinePayload {
    let fileID: String
    let filePath: String
    let syntaxContext: DiffHunkSyntaxContext
    let lineIndex: Int
    let line: DiffLine
}

struct DiffSideBySidePayload {
    let fileID: String
    let filePath: String
    let syntaxContext: DiffHunkSyntaxContext
    let row: SideBySideRow
    let leftLineIndex: Int?
    let rightLineIndex: Int?
}

enum DiffFlatRow {
    case fileHeader(diff: FileDiff, isCollapsed: Bool, isFocused: Bool, hasUnseenUpdate: Bool, isCopied: Bool)
    case hunkHeader(fileID: String, hunkID: String, header: String)
    case expandGap(DiffExpandGapPayload)
    case unifiedLine(DiffUnifiedLinePayload)
    case sideBySideRow(DiffSideBySidePayload)
    case notice(fileID: String, symbolName: String?, message: String)
    case spacer(fileID: String)

    var kind: DiffRowKind {
        switch self {
        case .fileHeader: return .fileHeader
        case .hunkHeader: return .hunkHeader
        case .expandGap: return .expandGap
        case .unifiedLine: return .unifiedLine
        case .sideBySideRow: return .sideBySideRow
        case .notice: return .notice
        case .spacer: return .spacer
        }
    }

    var hunkKey: String? {
        switch self {
        case .unifiedLine(let payload): return payload.syntaxContext.hunkKey
        case .sideBySideRow(let payload): return payload.syntaxContext.hunkKey
        default: return nil
        }
    }
}

/// O(log N) flat layout engine for virtualized diff scrolling.
/// Supports fixed-height single-line rows (default) and optional soft-wrapped rows.
struct DiffLayoutSnapshot {
    static let fileHeaderHeight: CGFloat = 26
    static let hunkHeaderHeight: CGFloat = 20
    static let expandGapHeight: CGFloat = 20
    static let noticeHeight: CGFloat = 28
    static let truncatedNoticeHeight: CGFloat = 22
    static let fileBottomSpacerHeight: CGFloat = 4
    static let wrapRightPadding: CGFloat = 10
    static let minWrapCodeWidth: CGFloat = 40

    static func unifiedWrapCodeWidth(viewportWidth: CGFloat, theme: DiffTheme) -> CGFloat {
        floor(max(minWrapCodeWidth, viewportWidth - theme.unifiedGutterWidth - wrapRightPadding))
    }

    static func sideBySideWrapCodeWidth(viewportWidth: CGFloat, theme: DiffTheme) -> CGFloat {
        let halfW = floor((viewportWidth - 1) * 0.5)
        return floor(max(minWrapCodeWidth, halfW - theme.sideBySideHalfGutterWidth - wrapRightPadding))
    }

    /// Compute the number of visual wrapped lines for `text` at `wrapWidth` using CoreText's
    /// `CTTypesetterSuggestLineBreak` (matching `DiffCTLineCache` exactly).
    static func wrappedLineCount(
        for text: String,
        wrapWidth: CGFloat,
        codeFont: NSFont,
        charAdvance: CGFloat
    ) -> Int {
        guard !text.isEmpty, wrapWidth > 0 else { return 1 }
        var approxWidth: CGFloat = 0
        var canUseFastPath = true
        for byte in text.utf8 {
            if byte == 9 { // tab: CoreText default tab interval is 28pt
                approxWidth += 28.0
            } else if byte < 0x20 || byte >= 0x7F {
                canUseFastPath = false
                break
            } else {
                approxWidth += charAdvance
            }
        }
        if canUseFastPath && approxWidth <= wrapWidth - charAdvance * 2 {
            return 1
        }
        let attr = NSAttributedString(string: text, attributes: [.font: codeFont])
        let typesetter = CTTypesetterCreateWithAttributedString(attr)
        let totalLen = attr.length
        var start = 0
        var count = 0
        while start < totalLen {
            var breakLen = CTTypesetterSuggestLineBreak(typesetter, start, Double(wrapWidth))
            if breakLen <= 0 {
                breakLen = max(1, CTTypesetterSuggestClusterBreak(typesetter, start, Double(wrapWidth)))
            }
            start += breakLen
            count += 1
        }
        return max(1, count)
    }

    let rows: [DiffFlatRow]
    let yOffsets: [CGFloat]
    let heights: [CGFloat]
    let totalHeight: CGFloat
    /// Row indices of `.fileHeader` rows in ascending order (for O(log F) sticky header lookup).
    let fileHeaderIndices: [Int]
    /// Map from `diff.id` (and `diff.path` for last occurrence) to header Y offset.
    let anchorYByID: [String: CGFloat]
    let anchorYByPath: [String: CGFloat]
    /// Estimated max code text width (excluding gutter) in unified and side-by-side modes.
    let maxUnifiedCodeWidth: CGFloat
    let maxLeftCodeWidth: CGFloat
    let maxRightCodeWidth: CGFloat
    /// Active wrap width (in points) used to size rows when soft-wrap is enabled; `nil` when unwrapped.
    let wrapCodeWidth: CGFloat?

    static let empty = DiffLayoutSnapshot(
        rows: [],
        yOffsets: [],
        heights: [],
        totalHeight: 0,
        fileHeaderIndices: [],
        anchorYByID: [:],
        anchorYByPath: [:],
        maxUnifiedCodeWidth: 0,
        maxLeftCodeWidth: 0,
        maxRightCodeWidth: 0,
        wrapCodeWidth: nil
    )

    static func build(
        diffs: [FileDiff],
        layout: DiffLayout,
        collapsedFiles: Set<String>,
        expandedGaps: [DiffExpandedGapKey: [DiffLine]],
        focusedFilePath: String?,
        updatedUnseenFiles: Set<String>,
        copiedPath: String?,
        lineRowHeight: CGFloat,
        charAdvance: CGFloat,
        bottomPadding: CGFloat,
        wrapCodeWidth: CGFloat? = nil,
        codeFont: NSFont? = nil,
        showsFileHeaders: Bool = true,
        showsFirstHunkHeader: Bool = true
    ) -> DiffLayoutSnapshot {
        guard !diffs.isEmpty else { return .empty }

        var rows: [DiffFlatRow] = []
        var yOffsets: [CGFloat] = []
        var heights: [CGFloat] = []
        var fileHeaderIndices: [Int] = []
        var anchorYByID: [String: CGFloat] = [:]
        var anchorYByPath: [String: CGFloat] = [:]

        var maxUnifiedChars = 0
        var maxLeftChars = 0
        var maxRightChars = 0

        var cursorY: CGFloat = 0

        @inline(__always)
        func appendRow(_ row: DiffFlatRow, height: CGFloat) {
            rows.append(row)
            yOffsets.append(cursorY)
            heights.append(height)
            cursorY += height
        }

        @inline(__always)
        func visualColumnCount(_ text: String) -> Int {
            var cols = 0
            for ch in text.utf8 {
                if ch == 9 { // tab
                    cols += 4
                } else {
                    cols += 1
                }
            }
            return cols
        }

        @inline(__always)
        func rowHeight(for text: String) -> CGFloat {
            guard let wrapWidth = wrapCodeWidth, let font = codeFont else {
                return lineRowHeight
            }
            let lines = wrappedLineCount(
                for: text,
                wrapWidth: wrapWidth,
                codeFont: font,
                charAdvance: charAdvance
            )
            return CGFloat(lines) * lineRowHeight
        }

        @inline(__always)
        func sideBySideRowHeight(left: DiffLine?, right: DiffLine?, isMeta: Bool) -> CGFloat {
            guard !isMeta, let wrapWidth = wrapCodeWidth, let font = codeFont else {
                return lineRowHeight
            }
            if let l = left, let r = right, l.text == r.text {
                let lines = wrappedLineCount(for: l.text, wrapWidth: wrapWidth, codeFont: font, charAdvance: charAdvance)
                return CGFloat(lines) * lineRowHeight
            }
            let leftLines = left.map {
                wrappedLineCount(for: $0.text, wrapWidth: wrapWidth, codeFont: font, charAdvance: charAdvance)
            } ?? 1
            let rightLines = right.map {
                wrappedLineCount(for: $0.text, wrapWidth: wrapWidth, codeFont: font, charAdvance: charAdvance)
            } ?? 1
            return CGFloat(max(leftLines, rightLines)) * lineRowHeight
        }

        for diff in diffs {
            let isCollapsed = collapsedFiles.contains(diff.id)
            let isFocused = (focusedFilePath == diff.path || focusedFilePath == diff.id)
            let hasUnseen = updatedUnseenFiles.contains(diff.path)
            let isCopied = (copiedPath == diff.path)

            anchorYByID[diff.id] = cursorY
            anchorYByPath[diff.path] = cursorY
            if showsFileHeaders {
                fileHeaderIndices.append(rows.count)
                appendRow(
                    .fileHeader(
                        diff: diff,
                        isCollapsed: isCollapsed,
                        isFocused: isFocused,
                        hasUnseenUpdate: hasUnseen,
                        isCopied: isCopied
                    ),
                    height: fileHeaderHeight
                )
                if isCollapsed { continue }
            }

            if diff.hunks.isEmpty {
                let (symbol, message): (String?, String) = {
                    if DiffParser.isBinaryPatch(diff.rawPatch) {
                        return ("doc.fill", "Binary file changed")
                    } else if diff.kind == .renamed {
                        return ("arrow.right.doc.on.clipboard", "File renamed with no content changes")
                    } else if diff.kind == .added {
                        return ("doc.badge.plus", "Empty file created")
                    } else if diff.kind == .deleted {
                        return ("trash", "File deleted")
                    } else {
                        return (nil, "No textual hunks to display")
                    }
                }()
                appendRow(.notice(fileID: diff.id, symbolName: symbol, message: message), height: noticeHeight)
                continue
            }

            func appendExpandedLines(_ loaded: [DiffLine], gapKey: String) {
                guard !loaded.isEmpty else { return }
                let syntaxCtx = DiffHunkSyntaxContext(lines: loaded.map(\.text), language: diff.language)
                for (idx, line) in loaded.enumerated() {
                    let cols = visualColumnCount(line.text)
                    maxUnifiedChars = max(maxUnifiedChars, cols)
                    maxLeftChars = max(maxLeftChars, cols)
                    maxRightChars = max(maxRightChars, cols)
                    if layout == .sideBySide {
                        let sbsRow = SideBySideRow(id: "exp-\(gapKey)-\(idx)", left: line, right: line, isMeta: false)
                        appendRow(
                            .sideBySideRow(DiffSideBySidePayload(
                                fileID: diff.id,
                                filePath: diff.path,
                                syntaxContext: syntaxCtx,
                                row: sbsRow,
                                leftLineIndex: idx,
                                rightLineIndex: idx
                            )),
                            height: sideBySideRowHeight(left: line, right: line, isMeta: false)
                        )
                    } else {
                        appendRow(
                            .unifiedLine(DiffUnifiedLinePayload(
                                fileID: diff.id,
                                filePath: diff.path,
                                syntaxContext: syntaxCtx,
                                lineIndex: idx,
                                line: line
                            )),
                            height: rowHeight(for: line.text)
                        )
                    }
                }
            }

            func appendGap(
                gapID: String,
                filePath: String,
                afterLine: Int,
                beforeLine: Int,
                oldLineOffset: Int,
                fromBottom: Bool
            ) {
                let key = DiffExpandedGapKey(fileID: diff.id, gapID: gapID)
                let loaded = expandedGaps[key] ?? []
                let remainingAfter = fromBottom ? afterLine : (loaded.last?.newLineNumber ?? afterLine)
                let remainingBefore = fromBottom ? (loaded.first?.newLineNumber ?? beforeLine) : beforeLine
                let hiddenCount = max(0, remainingBefore - remainingAfter - 1)

                if !fromBottom && !loaded.isEmpty {
                    appendExpandedLines(loaded, gapKey: gapID)
                }
                if hiddenCount > 0 {
                    let step = min(20, hiddenCount)
                    appendRow(
                        .expandGap(DiffExpandGapPayload(
                            fileID: diff.id,
                            gapID: gapID,
                            filePath: filePath,
                            afterLine: remainingAfter,
                            beforeLine: remainingBefore,
                            oldLineOffset: oldLineOffset,
                            fromBottom: fromBottom,
                            hiddenCount: hiddenCount,
                            step: step
                        )),
                        height: expandGapHeight
                    )
                }
                if fromBottom && !loaded.isEmpty {
                    appendExpandedLines(loaded, gapKey: gapID)
                }
            }

            for (hunkIndex, hunk) in diff.hunks.enumerated() {
                if hunkIndex == 0 && hunk.newStart > 1, let absPath = diff.absolutePath {
                    appendGap(
                        gapID: "top-\(hunk.id)",
                        filePath: absPath,
                        afterLine: 0,
                        beforeLine: hunk.newStart,
                        oldLineOffset: hunk.oldStart - hunk.newStart,
                        fromBottom: true
                    )
                } else if hunkIndex > 0, let absPath = diff.absolutePath {
                    let prev = diff.hunks[hunkIndex - 1]
                    let prevEndNew = prev.newStart + max(0, prev.newCount - 1)
                    let prevEndOld = prev.oldStart + max(0, prev.oldCount - 1)
                    if hunk.newStart - prevEndNew > 1 {
                        appendGap(
                            gapID: "between-\(prev.id)-\(hunk.id)",
                            filePath: absPath,
                            afterLine: prevEndNew,
                            beforeLine: hunk.newStart,
                            oldLineOffset: prevEndOld - prevEndNew,
                            fromBottom: false
                        )
                    }
                }

                if hunkIndex > 0 || showsFirstHunkHeader {
                    appendRow(
                        .hunkHeader(fileID: diff.id, hunkID: hunk.id, header: hunk.header), height: hunkHeaderHeight)
                }

                let syntaxCtx = DiffHunkSyntaxContext(lines: hunk.lines.map(\.text), language: diff.language)

                if layout == .sideBySide {
                    let pairedRows = DiffParser.sideBySideRows(for: hunk)
                    var indexByLineID: [String: Int] = [:]
                    indexByLineID.reserveCapacity(hunk.lines.count)
                    for (idx, line) in hunk.lines.enumerated() {
                        indexByLineID[line.id] = idx
                    }
                    for sbsRow in pairedRows {
                        if let l = sbsRow.left { maxLeftChars = max(maxLeftChars, visualColumnCount(l.text)) }
                        if let r = sbsRow.right { maxRightChars = max(maxRightChars, visualColumnCount(r.text)) }
                        appendRow(
                            .sideBySideRow(DiffSideBySidePayload(
                                fileID: diff.id,
                                filePath: diff.path,
                                syntaxContext: syntaxCtx,
                                row: sbsRow,
                                leftLineIndex: sbsRow.left.flatMap { indexByLineID[$0.id] },
                                rightLineIndex: sbsRow.right.flatMap { indexByLineID[$0.id] }
                            )),
                            height: sideBySideRowHeight(left: sbsRow.left, right: sbsRow.right, isMeta: sbsRow.isMeta)
                        )
                    }
                } else {
                    for (idx, line) in hunk.lines.enumerated() {
                        maxUnifiedChars = max(maxUnifiedChars, visualColumnCount(line.text))
                        appendRow(
                            .unifiedLine(DiffUnifiedLinePayload(
                                fileID: diff.id,
                                filePath: diff.path,
                                syntaxContext: syntaxCtx,
                                lineIndex: idx,
                                line: line
                            )),
                            height: rowHeight(for: line.text)
                        )
                    }
                }
            }

            if diff.truncated {
                appendRow(
                    .notice(fileID: diff.id, symbolName: "ellipsis.circle", message: "Diff output was truncated"),
                    height: truncatedNoticeHeight
                )
            }

            appendRow(.spacer(fileID: diff.id), height: fileBottomSpacerHeight)
        }

        let totalHeight = cursorY + bottomPadding
        return DiffLayoutSnapshot(
            rows: rows,
            yOffsets: yOffsets,
            heights: heights,
            totalHeight: totalHeight,
            fileHeaderIndices: fileHeaderIndices,
            anchorYByID: anchorYByID,
            anchorYByPath: anchorYByPath,
            maxUnifiedCodeWidth: CGFloat(maxUnifiedChars) * charAdvance + 24,
            maxLeftCodeWidth: CGFloat(maxLeftChars) * charAdvance + 20,
            maxRightCodeWidth: CGFloat(maxRightChars) * charAdvance + 20,
            wrapCodeWidth: wrapCodeWidth
        )
    }

    /// O(log N) binary search returning the contiguous index range intersecting `rect`.
    func visibleRange(in rect: CGRect) -> Range<Int> {
        let count = rows.count
        guard count > 0, rect.height > 0 else { return 0..<0 }

        let minY = rect.minY
        let maxY = rect.maxY

        // First row whose bottom (yOffset + height) > minY
        var lo = 0
        var hi = count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if yOffsets[mid] + heights[mid] <= minY {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        let first = lo
        if first >= count || yOffsets[first] >= maxY {
            return first..<first
        }

        // First row whose top (yOffset) >= maxY
        lo = first
        hi = count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if yOffsets[mid] < maxY {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return first..<lo
    }

    /// O(log F) lookup of the sticky file header at `scrollY`, plus its push-up offset
    /// when the next file's header approaches the top edge.
    func stickyHeaderState(for scrollY: CGFloat) -> (rowIndex: Int, yOffset: CGFloat)? {
        guard !fileHeaderIndices.isEmpty else { return nil }
        // Find last file header whose yOffset <= scrollY.
        var lo = 0
        var hi = fileHeaderIndices.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if yOffsets[fileHeaderIndices[mid]] <= scrollY {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        let pos = lo - 1
        guard pos >= 0 else { return nil }
        let headerRowIdx = fileHeaderIndices[pos]
        var stickyY: CGFloat = 0
        if pos + 1 < fileHeaderIndices.count {
            let nextHeaderY = yOffsets[fileHeaderIndices[pos + 1]]
            let distanceToNext = nextHeaderY - scrollY
            if distanceToNext < Self.fileHeaderHeight {
                stickyY = distanceToNext - Self.fileHeaderHeight
            }
        }
        return (headerRowIdx, stickyY)
    }

    // MARK: Content anchoring

    /// A point in the content that survives a rebuild: a file section plus a distance into it.
    struct ContentAnchor: Equatable {
        let key: String
        let path: String
        let offset: CGFloat
    }

    /// Identity of a diff's section across rebuilds. A streaming edit preview and the finished
    /// edit that replaces it have different `id`s but share their tool call, so key on that.
    static func anchorKey(for diff: FileDiff) -> String {
        guard let callID = diff.callIDs.first else { return "id:\(diff.id)" }
        return "call:\(callID)|\(diff.path)"
    }

    /// The section containing `y` and how far into it `y` lies.
    func contentAnchor(atY y: CGFloat) -> ContentAnchor? {
        guard let (rowIndex, _) = stickyHeaderState(for: y),
              case .fileHeader(let diff, _, _, _, _) = rows[rowIndex] else { return nil }
        return ContentAnchor(key: Self.anchorKey(for: diff), path: diff.path, offset: y - yOffsets[rowIndex])
    }

    /// Where `anchor` sits in this snapshot, clamped to its section, or `nil` if the section is
    /// gone. A file listed once is still itself when its diff comes from other tool calls.
    func y(of anchor: ContentAnchor) -> CGFloat? {
        var samePath: [Int] = []
        // Newest first: a followed viewport sits near the end.
        for (pos, rowIndex) in fileHeaderIndices.enumerated().reversed() {
            guard case .fileHeader(let diff, _, _, _, _) = rows[rowIndex] else { continue }
            if Self.anchorKey(for: diff) == anchor.key { return y(of: anchor, inSection: pos) }
            if diff.path == anchor.path { samePath.append(pos) }
        }
        return samePath.count == 1 ? y(of: anchor, inSection: samePath[0]) : nil
    }

    private func y(of anchor: ContentAnchor, inSection pos: Int) -> CGFloat {
        let top = yOffsets[fileHeaderIndices[pos]]
        let end = pos + 1 < fileHeaderIndices.count ? yOffsets[fileHeaderIndices[pos + 1]] : totalHeight
        return top + min(max(0, anchor.offset), max(0, end - top))
    }

    /// A point on one row, as a share of its height: survives a rebuild that keeps the rows
    /// and changes only their heights (wrap toggled, or the wrap width moved).
    struct RowAnchor: Equatable {
        let rowIndex: Int
        let fraction: CGFloat
        let rowCount: Int
    }

    /// The row containing `y` and how far down it `y` lies.
    func rowAnchor(atY y: CGFloat) -> RowAnchor? {
        guard !rows.isEmpty else { return nil }
        // Last row whose top is at or above `y`.
        var lo = 0
        var hi = yOffsets.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if yOffsets[mid] <= y { lo = mid + 1 } else { hi = mid }
        }
        let index = max(0, lo - 1)
        let height = heights[index]
        let fraction = height > 0 ? min(1, max(0, (y - yOffsets[index]) / height)) : 0
        return RowAnchor(rowIndex: index, fraction: fraction, rowCount: rows.count)
    }

    /// Where `anchor` sits in this snapshot, or nil when the rows themselves changed.
    func y(of anchor: RowAnchor) -> CGFloat? {
        guard anchor.rowCount == rows.count, rows.indices.contains(anchor.rowIndex) else { return nil }
        return yOffsets[anchor.rowIndex] + anchor.fraction * heights[anchor.rowIndex]
    }
}

// MARK: - CoreText Line Cache

/// Bounded cache of shaped `CTLine` objects so scrolling never allocates `NSAttributedString`
/// or re-shapes CoreText glyphs for visible diff lines.
@MainActor
final class DiffCTLineCache {
    struct Entry {
        let ctLines: [CTLine]
        let width: CGFloat
    }

    private struct Key: Hashable {
        let text: String
        let lineKind: DiffLine.Kind
        let hunkKeyHash: Int
        let lineIndex: Int
        let hasTokens: Bool
        let isDark: Bool
        let fontName: String
        let fontSizeTenths: Int
        let wrapWidthTenths: Int
    }

    private static let maxEntries = 4096
    private var entries: [Key: Entry] = [:]
    private var keyOrder: [Key] = []

    func clear() {
        entries.removeAll(keepingCapacity: true)
        keyOrder.removeAll(keepingCapacity: true)
    }

    func ctLine(
        text: String,
        tokens: [SyntaxToken]?,
        lineKind: DiffLine.Kind,
        hunkKeyHash: Int,
        lineIndex: Int,
        theme: DiffTheme,
        wrapWidth: CGFloat? = nil
    ) -> Entry {
        let wrapWidthTenths = wrapWidth.map { max(1, Int(($0 * 10).rounded())) } ?? 0
        let key = Key(
            text: text,
            lineKind: lineKind,
            hunkKeyHash: hunkKeyHash,
            lineIndex: lineIndex,
            hasTokens: tokens != nil && !(tokens?.isEmpty ?? true),
            isDark: theme.isDark,
            fontName: theme.codeFont.fontName,
            fontSizeTenths: Int((theme.codeFont.pointSize * 10).rounded()),
            wrapWidthTenths: wrapWidthTenths
        )
        if let cached = entries[key] {
            return cached
        }

        let attr = NSMutableAttributedString()
        attr.beginEditing()
        if let tokens, !tokens.isEmpty {
            for token in tokens {
                attr.append(NSAttributedString(
                    string: token.content,
                    attributes: [
                        .font: theme.codeFont,
                        .foregroundColor: theme.syntaxPalette.color(for: token.kind),
                    ]
                ))
            }
        } else {
            let color = (lineKind == .meta) ? theme.syntaxPalette.comment : theme.syntaxPalette.plain
            attr.append(NSAttributedString(
                string: text,
                attributes: [
                    .font: theme.codeFont,
                    .foregroundColor: color,
                ]
            ))
        }
        attr.endEditing()

        let ctLines: [CTLine]
        let maxWidth: CGFloat
        if let wrapWidth, wrapWidth > 0, attr.length > 0 {
            let typesetter = CTTypesetterCreateWithAttributedString(attr)
            let totalLen = attr.length
            var start = 0
            var segments: [CTLine] = []
            var widest: CGFloat = 0
            while start < totalLen {
                var breakLen = CTTypesetterSuggestLineBreak(typesetter, start, Double(wrapWidth))
                if breakLen <= 0 {
                    breakLen = max(1, CTTypesetterSuggestClusterBreak(typesetter, start, Double(wrapWidth)))
                }
                let line = CTTypesetterCreateLine(typesetter, CFRange(location: start, length: breakLen))
                segments.append(line)
                widest = max(widest, CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)))
                start += breakLen
            }
            ctLines = segments
            maxWidth = widest
        } else {
            let line = CTLineCreateWithAttributedString(attr)
            ctLines = [line]
            maxWidth = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        }
        let entry = Entry(ctLines: ctLines, width: maxWidth)

        entries[key] = entry
        keyOrder.append(key)
        while entries.count > Self.maxEntries, !keyOrder.isEmpty {
            let oldest = keyOrder.removeFirst()
            entries.removeValue(forKey: oldest)
        }
        return entry
    }
}
