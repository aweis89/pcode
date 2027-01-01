import AppKit
import Foundation

/// Per-kind fonts for highlighted code: comments italic, keywords one weight
/// step heavier. A variant is used only if it keeps the base font's advance
/// and vertical metrics, so swapping highlighted text in for plain text (whose
/// widths were measured with the base font) never shifts layout; otherwise
/// that kind falls back to the base font.
enum SyntaxFonts {
    struct Variants: Sendable {
        let comment: NSFont
        let keyword: NSFont
    }

    private static let weightSteps: [NSFont.Weight] = [
        .ultraLight, .thin, .light, .regular, .medium, .semibold, .bold, .heavy, .black,
    ]

    private final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [NSFont: Variants] = [:]

        func variants(for font: NSFont, make: () -> Variants) -> Variants {
            lock.lock()
            if let hit = entries[font] {
                lock.unlock()
                return hit
            }
            lock.unlock()
            let made = make()
            lock.lock()
            if entries.count >= 32 { entries.removeAll() }
            entries[font] = made
            lock.unlock()
            return made
        }
    }

    private static let cache = Cache()

    static func variants(of font: NSFont) -> Variants {
        cache.variants(for: font) {
            Variants(
                comment: italic(of: font).flatMap { sameMetrics($0, as: font) ? $0 : nil } ?? font,
                keyword: heavier(than: font).flatMap { sameMetrics($0, as: font) ? $0 : nil } ?? font)
        }
    }

    static func isItalic(_ font: NSFont) -> Bool {
        font.fontDescriptor.symbolicTraits.contains(.italic)
    }

    static func weight(of font: NSFont) -> NSFont.Weight {
        let traits = font.fontDescriptor.object(forKey: .traits) as? [NSFontDescriptor.TraitKey: Any]
        let raw = (traits?[.weight] as? NSNumber)?.doubleValue ?? 0
        return NSFont.Weight(rawValue: CGFloat(raw))
    }

    private static func italic(of font: NSFont) -> NSFont? {
        guard !isItalic(font) else { return nil }
        let converted = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
        if isItalic(converted) { return converted }
        let desc = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(.italic))
        return NSFont(descriptor: desc, size: font.pointSize).flatMap { isItalic($0) ? $0 : nil }
    }

    private static func heavier(than font: NSFont) -> NSFont? {
        let base = weight(of: font)
        let index = weightSteps.lastIndex { $0.rawValue <= base.rawValue + 0.01 } ?? 3
        guard index + 1 < weightSteps.count else { return nil }
        let target = weightSteps[index + 1]
        if font.familyName?.hasPrefix(".") ?? true {
            // System UI families are hidden from NSFontManager; ask for the weight directly.
            let candidate = NSFont.monospacedSystemFont(ofSize: font.pointSize, weight: target)
            return weight(of: candidate).rawValue > base.rawValue + 0.01 ? candidate : nil
        }
        // The family's next heavier member, keeping its other traits (e.g. italic).
        let manager = NSFontManager.shared
        let candidate = manager.convertWeight(true, of: font)
        return manager.weight(of: candidate) > manager.weight(of: font) ? candidate : nil
    }

    /// Same advance for a representative glyph and same line metrics.
    private static func sameMetrics(_ variant: NSFont, as base: NSFont) -> Bool {
        func advance(_ font: NSFont) -> CGFloat {
            ("M" as NSString).size(withAttributes: [.font: font]).width
        }
        return abs(advance(variant) - advance(base)) < 0.01
            && abs(variant.ascender - base.ascender) < 0.5
            && abs(variant.descender - base.descender) < 0.5
    }
}

/// Pluggable syntax highlighter abstraction (backed by off-main Prism in `JavaScriptCore`).
protocol SyntaxHighlighter: AnyObject, Sendable {
    func cachedTokens(code: String, language: String?) -> [SyntaxToken]?
    func tokenize(code: String, language: String?) async -> [SyntaxToken]
}

extension SyntaxHighlighter {
    static func normalizeLanguage(_ raw: String?) -> String { PrismLanguage.named(raw) }

    /// Render a cached token array into a styled `NSAttributedString`.
    static func attributedString(
        from tokens: [SyntaxToken],
        font: NSFont,
        palette: SyntaxPalette,
        lineHeight: CGFloat
    ) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.minimumLineHeight = lineHeight
        paragraph.maximumLineHeight = lineHeight
        paragraph.lineBreakMode = .byClipping

        let variants = SyntaxFonts.variants(of: font)
        let out = NSMutableAttributedString()
        out.beginEditing()
        for token in tokens {
            let tokenFont: NSFont
            switch token.kind {
            case .comment: tokenFont = variants.comment
            case .keyword: tokenFont = variants.keyword
            default: tokenFont = font
            }
            let attrs: [NSAttributedString.Key: Any] = [
                .font: tokenFont,
                .foregroundColor: palette.color(for: token.kind),
                .paragraphStyle: paragraph,
            ]
            out.append(NSAttributedString(string: token.content, attributes: attrs))
        }
        out.endEditing()
        return out
    }

    /// Render unhighlighted plain code immediately while async tokenization runs.
    static func plainAttributedString(
        code: String,
        font: NSFont,
        foreground: NSColor,
        lineHeight: CGFloat
    ) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.minimumLineHeight = lineHeight
        paragraph.maximumLineHeight = lineHeight
        paragraph.lineBreakMode = .byClipping
        return NSAttributedString(
            string: code,
            attributes: [
                .font: font,
                .foregroundColor: foreground,
                .paragraphStyle: paragraph,
            ])
    }
}

/// Thread-safe, caching, in-flight-deduplicating Prism syntax highlighter.
final class PrismSyntaxHighlighter: SyntaxHighlighter, @unchecked Sendable {
    static let shared = PrismSyntaxHighlighter()

    private let runtime = PrismJSRuntime()
    private let lock = NSLock()
    private var cache: [String: [SyntaxToken]] = [:]
    private var cacheOrder: [String] = []
    private var inFlight: [String: Task<[SyntaxToken], Never>] = [:]
    private static let maxCacheEntries = 512

    /// Use `shared`; tests make their own so trimming one never touches the app's cache.
    init() {}

    func cachedTokens(code: String, language: String?) -> [SyntaxToken]? {
        let lang = Self.normalizeLanguage(language)
        if lang == "plain" || code.isEmpty || code.utf8.count > PrismJSRuntime.maxInputBytes {
            return [SyntaxToken(content: code, kind: .plain)]
        }
        let key = cacheKey(code: code, language: lang)
        lock.lock()
        defer { lock.unlock() }
        return cache[key]
    }

    func tokenize(code: String, language: String?) async -> [SyntaxToken] {
        let lang = Self.normalizeLanguage(language)
        if lang == "plain" || code.isEmpty || code.utf8.count > PrismJSRuntime.maxInputBytes {
            return [SyntaxToken(content: code, kind: .plain)]
        }
        let key = cacheKey(code: code, language: lang)
        if let hit = lookupCache(key) {
            return hit
        }
        let task: Task<[SyntaxToken], Never> = {
            lock.lock()
            defer { lock.unlock() }
            if let existing = inFlight[key] {
                return existing
            }
            let created = Task { [runtime] in
                await runtime.tokenize(code: code, language: lang)
            }
            inFlight[key] = created
            return created
        }()

        let tokens = await task.value
        storeCache(key, tokens: tokens)
        return tokens
    }

    private func cacheKey(code: String, language: String) -> String {
        "\(language)\u{0}\(code)"
    }

    private func lookupCache(_ key: String) -> [SyntaxToken]? {
        lock.lock()
        defer { lock.unlock() }
        return cache[key]
    }

    /// Entries a critical memory warning keeps: the most recently highlighted, usually the code
    /// blocks just shown, so their next reconfigure is less likely to flash plain text. (Order is
    /// by insertion; a hit doesn't refresh an entry.)
    static let criticalPressureKeep = 32

    /// Under memory pressure: keep the newest half on a warning, the newest few on a critical one.
    func trim(for level: MemoryPressure.Level) {
        lock.lock()
        defer { lock.unlock() }
        let keep = level == .critical ? Self.criticalPressureKeep : Self.maxCacheEntries / 2
        guard cacheOrder.count > keep else { return }
        for key in cacheOrder.prefix(cacheOrder.count - keep) {
            cache.removeValue(forKey: key)
        }
        cacheOrder.removeFirst(cacheOrder.count - keep)
    }

    /// Cached token lists (for tests).
    var cachedEntryCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return cache.count
    }

    private func storeCache(_ key: String, tokens: [SyntaxToken]) {
        lock.lock()
        defer { lock.unlock() }
        inFlight.removeValue(forKey: key)
        if cache[key] == nil {
            cacheOrder.append(key)
        }
        cache[key] = tokens
        while cacheOrder.count > Self.maxCacheEntries {
            let evicted = cacheOrder.removeFirst()
            cache.removeValue(forKey: evicted)
        }
    }
}
