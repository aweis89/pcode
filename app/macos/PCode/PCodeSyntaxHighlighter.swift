import AppKit
import Foundation
import JavaScriptCore

/// One syntax-highlighted token produced by a `PCodeSyntaxHighlighter`.
///
/// Token arrays (not colors) are cached so light/dark theme switches re-color
/// instantaneously without re-tokenizing.
struct PCodeSyntaxToken: Equatable, Hashable, Sendable {
    enum Kind: String, Equatable, Hashable, Sendable {
        case plain
        case comment
        case keyword
        case string
        case number
        case type
        case function
        case property
        case `operator`
        case punctuation
        case tag
        case attribute
        case builtin
        case boolean
        case constant
        case variable
        case regex
        case inserted
        case deleted

        init(prismType: String) {
            switch prismType {
            case "comment", "prolog", "doctype", "cdata", "doc-comment":
                self = .comment
            case "keyword", "atrule", "rule", "important", "directive":
                self = .keyword
            case "string", "char", "template-string", "url":
                self = .string
            case "number":
                self = .number
            case "class-name", "namespace", "type-definition":
                self = .type
            case "function", "function-variable", "function-definition", "method":
                self = .function
            case "property", "symbol", "macro":
                self = .property
            case "operator":
                self = .operator
            case "punctuation":
                self = .punctuation
            case "tag", "selector":
                self = .tag
            case "attr-name", "attr-value", "decorator":
                self = .attribute
            case "builtin":
                self = .builtin
            case "boolean":
                self = .boolean
            case "constant":
                self = .constant
            case "variable", "parameter":
                self = .variable
            case "regex":
                self = .regex
            case "inserted", "inserted-sign", "inserted-arrow":
                self = .inserted
            case "deleted", "deleted-sign", "deleted-arrow":
                self = .deleted
            case "coord":
                self = .keyword
            default:
                self = .plain
            }
        }
    }

    let content: String
    let kind: Kind
}

/// Per-kind fonts for highlighted code: comments italic, keywords one weight
/// step heavier. A variant is used only if it keeps the base font's advance
/// and vertical metrics, so swapping highlighted text in for plain text (whose
/// widths were measured with the base font) never shifts layout; otherwise
/// that kind falls back to the base font.
enum PCodeSyntaxFonts {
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
protocol PCodeSyntaxHighlighter: AnyObject, Sendable {
    func cachedTokens(code: String, language: String?) -> [PCodeSyntaxToken]?
    func tokenize(code: String, language: String?) async -> [PCodeSyntaxToken]
}

extension PCodeSyntaxHighlighter {
    /// Normalize common Markdown fence language tags into Prism grammar names.
    static func normalizeLanguage(_ raw: String?) -> String {
        guard let raw else { return "plain" }
        let cleaned = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .split(whereSeparator: { $0 == " " || $0 == "{" || $0 == "," })
            .first
            .map(String.init) ?? ""
        switch cleaned {
        case "", "text", "txt", "plaintext", "plain": return "plain"
        case "py", "py3", "python3": return "python"
        case "js", "mjs", "cjs", "node": return "javascript"
        case "ts", "mts", "cts": return "typescript"
        case "sh", "shell", "zsh", "fish", "console": return "bash"
        case "yml": return "yaml"
        case "rb": return "ruby"
        case "rs": return "rust"
        case "md": return "markdown"
        case "c++", "cc", "cxx", "hpp", "hh": return "cpp"
        case "h": return "c"
        case "objc", "obj-c", "m", "mm": return "objectivec"
        case "cs": return "csharp"
        case "kt", "kts": return "kotlin"
        case "dockerfile": return "docker"
        case "patch": return "diff"
        default: return cleaned
        }
    }

    /// Render a cached token array into a styled `NSAttributedString`.
    static func attributedString(
        from tokens: [PCodeSyntaxToken],
        font: NSFont,
        palette: PCodeSyntaxPalette,
        lineHeight: CGFloat
    ) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.minimumLineHeight = lineHeight
        paragraph.maximumLineHeight = lineHeight
        paragraph.lineBreakMode = .byClipping

        let variants = PCodeSyntaxFonts.variants(of: font)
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

/// Actor isolating the `JSContext` running Prism.js off the main thread.
private actor PCodePrismJSRuntime {
    static let maxInputBytes = 65_536

    private var context: JSContext?
    private var loaded = false

    private func ensureLoaded() -> JSContext? {
        if loaded { return context }
        loaded = true
        guard let scriptURL = Self.locatePrismBundle(),
              let script = try? String(contentsOf: scriptURL, encoding: .utf8),
              let ctx = JSContext()
        else {
            return nil
        }
        ctx.exception = nil
        ctx.evaluateScript(script)
        if ctx.exception != nil {
            // Clear any JS load exception so subsequent calls see a clean context.
            ctx.exception = nil
        }
        context = ctx
        return ctx
    }

    private static func locatePrismBundle() -> URL? {
        // 1. Branded Pcode.app bundle (`Contents/Resources/prism-bundle.js`).
        if let url = Bundle.main.url(forResource: "prism-bundle", withExtension: "js") {
            return url
        }
        // 2. Fallback to Textual's resource bundle during unbranded `xcodebuild test`.
        if let resURL = Bundle.main.resourceURL {
            let textualBundle = resURL
                .appendingPathComponent("textual_Textual.bundle/Contents/Resources/prism-bundle.js")
            if FileManager.default.fileExists(atPath: textualBundle.path) {
                return textualBundle
            }
        }
        for bundle in Bundle.allBundles {
            if let url = bundle.url(forResource: "prism-bundle", withExtension: "js") {
                return url
            }
        }
        return nil
    }

    func tokenize(code: String, language: String) -> [PCodeSyntaxToken] {
        guard !Task.isCancelled,
              language != "plain",
              !code.isEmpty,
              code.utf8.count <= Self.maxInputBytes,
              let ctx = ensureLoaded(),
              let fn = ctx.objectForKeyedSubscript("tokenizeCode"),
              let result = fn.call(withArguments: [code, language]),
              let array = result.toArray() as? [[String: String]]
        else {
            return [PCodeSyntaxToken(content: code, kind: .plain)]
        }

        var tokens: [PCodeSyntaxToken] = []
        tokens.reserveCapacity(array.count)
        for item in array {
            guard let content = item["content"], !content.isEmpty else { continue }
            let kind = PCodeSyntaxToken.Kind(prismType: item["type"] ?? "plain")
            tokens.append(PCodeSyntaxToken(content: content, kind: kind))
        }
        return tokens.isEmpty ? [PCodeSyntaxToken(content: code, kind: .plain)] : tokens
    }
}

/// Thread-safe, caching, in-flight-deduplicating Prism syntax highlighter.
final class PCodePrismSyntaxHighlighter: PCodeSyntaxHighlighter, @unchecked Sendable {
    static let shared = PCodePrismSyntaxHighlighter()

    private let runtime = PCodePrismJSRuntime()
    private let lock = NSLock()
    private var cache: [String: [PCodeSyntaxToken]] = [:]
    private var cacheOrder: [String] = []
    private var inFlight: [String: Task<[PCodeSyntaxToken], Never>] = [:]
    private static let maxCacheEntries = 512

    /// Use `shared`; tests make their own so trimming one never touches the app's cache.
    init() {}

    func cachedTokens(code: String, language: String?) -> [PCodeSyntaxToken]? {
        let lang = Self.normalizeLanguage(language)
        if lang == "plain" || code.isEmpty || code.utf8.count > PCodePrismJSRuntime.maxInputBytes {
            return [PCodeSyntaxToken(content: code, kind: .plain)]
        }
        let key = cacheKey(code: code, language: lang)
        lock.lock()
        defer { lock.unlock() }
        return cache[key]
    }

    func tokenize(code: String, language: String?) async -> [PCodeSyntaxToken] {
        let lang = Self.normalizeLanguage(language)
        if lang == "plain" || code.isEmpty || code.utf8.count > PCodePrismJSRuntime.maxInputBytes {
            return [PCodeSyntaxToken(content: code, kind: .plain)]
        }
        let key = cacheKey(code: code, language: lang)
        if let hit = lookupCache(key) {
            return hit
        }
        let task: Task<[PCodeSyntaxToken], Never> = {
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

    private func lookupCache(_ key: String) -> [PCodeSyntaxToken]? {
        lock.lock()
        defer { lock.unlock() }
        return cache[key]
    }

    /// Entries a critical memory warning keeps: the most recently highlighted, usually the code
    /// blocks just shown, so their next reconfigure is less likely to flash plain text. (Order is
    /// by insertion; a hit doesn't refresh an entry.)
    static let criticalPressureKeep = 32

    /// Under memory pressure: keep the newest half on a warning, the newest few on a critical one.
    func trim(for level: PCodeMemoryPressure.Level) {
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

    private func storeCache(_ key: String, tokens: [PCodeSyntaxToken]) {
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
