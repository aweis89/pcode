import Foundation

// Converts Adblock Plus / EasyList filter syntax into WebKit content-blocker rules.
//
// WebKit rejects a whole rule list if any single rule has an invalid `url-filter` regex or
// a non-lowercase-ASCII domain, so this converter is deliberately conservative: it only
// emits regex constructs WebKit is known to accept, and skips (rather than approximates)
// anything it can't express faithfully: regex filters, `$redirect`/`$csp`/`$removeparam`
// and other unsupported options, procedural or scriptlet cosmetic filters, cosmetic
// exceptions (`#@#`), and rules mixing included and excluded domains (WebKit forbids
// `if-domain` and `unless-domain` together, and dropping either side would over-block).
// Invalid CSS selectors are skipped by WebKit itself at compile time.

// MARK: - WebKit Rule Model

struct PCodeContentRule: Encodable, Hashable, Sendable {
    let trigger: PCodeContentRuleTrigger
    let action: PCodeContentRuleAction
}

struct PCodeContentRuleTrigger: Encodable, Hashable, Sendable {
    let urlFilter: String
    let caseSensitive: Bool?
    let loadType: [String]?
    let resourceType: [String]?
    let ifDomain: [String]?
    let unlessDomain: [String]?
    let ifTopURL: [String]?

    enum CodingKeys: String, CodingKey {
        case urlFilter = "url-filter"
        case caseSensitive = "url-filter-is-case-sensitive"
        case loadType = "load-type"
        case resourceType = "resource-type"
        case ifDomain = "if-domain"
        case unlessDomain = "unless-domain"
        case ifTopURL = "if-top-url"
    }

    init(
        urlFilter: String,
        caseSensitive: Bool? = nil,
        loadType: [String]? = nil,
        resourceType: [String]? = nil,
        ifDomain: [String]? = nil,
        unlessDomain: [String]? = nil,
        ifTopURL: [String]? = nil
    ) {
        self.urlFilter = urlFilter
        self.caseSensitive = caseSensitive
        self.loadType = loadType
        self.resourceType = resourceType
        self.ifDomain = ifDomain
        self.unlessDomain = unlessDomain
        self.ifTopURL = ifTopURL
    }
}

struct PCodeContentRuleAction: Encodable, Hashable, Sendable {
    let type: String
    let selector: String?

    init(type: String, selector: String? = nil) {
        self.type = type
        self.selector = selector
    }

    static let block = PCodeContentRuleAction(type: "block")
    static let ignorePreviousRules = PCodeContentRuleAction(type: "ignore-previous-rules")
    static func hide(_ selector: String) -> PCodeContentRuleAction {
        PCodeContentRuleAction(type: "css-display-none", selector: selector)
    }
}

// MARK: - Converter

enum PCodeBrowserFilterRuleConverter {
    /// Bump when conversion output changes so cached compiled lists are rebuilt.
    static let version = 1

    /// Converted rules, grouped so callers can order them: blocks, then element hiding,
    /// then exceptions (WebKit's `ignore-previous-rules` only overrides earlier rules).
    struct Output: Equatable, Sendable {
        var blocks: [PCodeContentRule] = []
        var hides: [PCodeContentRule] = []
        var exceptions: [PCodeContentRule] = []
        /// Non-comment lines that couldn't be converted.
        var skipped = 0

        var ruleCount: Int { blocks.count + hides.count + exceptions.count }
        /// Rules in WebKit evaluation order.
        var ordered: [PCodeContentRule] { blocks + hides + exceptions }
    }

    /// Converts filter-list `text`. With `bareHostsAsDomains`, a line that is just a host
    /// name (`example.com`) blocks that domain like `||example.com^`, which is friendlier
    /// for hand-written custom rules.
    static func convert(_ text: String, bareHostsAsDomains: Bool = false) -> Output {
        var output = Output()
        var seen: Set<Converted> = []
        text.enumerateLines { rawLine, _ in
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("!"), !line.hasPrefix("[") else { return }
            let converted: Converted?
            if let cosmetic = cosmeticRule(line) {
                converted = cosmetic
            } else if isCosmeticSyntax(line) {
                converted = nil
            } else if bareHostsAsDomains, isBareHost(line) {
                converted = networkRule("||\(line)^")
            } else {
                converted = networkRule(line)
            }
            guard let converted else {
                output.skipped += 1
                return
            }
            // Identical lines and different spellings of the same rule collapse to one.
            guard seen.insert(converted).inserted else { return }
            switch converted.kind {
            case .block: output.blocks.append(converted.rule)
            case .hide: output.hides.append(converted.rule)
            case .exception: output.exceptions.append(converted.rule)
            }
        }
        output.hides = chunkingGenericHides(output.hides)
        return output
    }

    /// Generic selectors per combined `css-display-none` rule.
    static let genericHideChunkSize = 64

    /// Joins simple generic selectors into comma-separated groups. Lists carry tens of
    /// thousands of generic hides and WebKit caps a rule list at 150,000 rules. WebKit skips
    /// a rule whose selector doesn't parse, so only selectors without functional
    /// pseudo-classes (no `(`) are grouped, keeping one odd selector from hiding a group.
    private static func chunkingGenericHides(_ hides: [PCodeContentRule]) -> [PCodeContentRule] {
        var kept: [PCodeContentRule] = []
        var simple: [String] = []
        for rule in hides {
            if rule.trigger.ifDomain == nil, rule.trigger.unlessDomain == nil,
               let selector = rule.action.selector, !selector.contains("(")
            {
                simple.append(selector)
            } else {
                kept.append(rule)
            }
        }
        var chunks: [PCodeContentRule] = []
        var start = 0
        while start < simple.count {
            let end = min(start + genericHideChunkSize, simple.count)
            let selector = simple[start..<end].joined(separator: ", ")
            chunks.append(PCodeContentRule(trigger: PCodeContentRuleTrigger(urlFilter: ".*"), action: .hide(selector)))
            start = end
        }
        return chunks + kept
    }

    private enum Kind { case block, hide, exception }

    private struct Converted: Hashable {
        let kind: Kind
        let rule: PCodeContentRule
    }

    // MARK: Cosmetic

    /// Cosmetic markers WebKit can't express (exceptions, procedural, scriptlet, HTML
    /// filtering). Any line containing one is skipped rather than parsed as a URL filter.
    private static let unsupportedCosmeticMarkers = ["#@#", "#?#", "#$#", "#%#", "#@$#", "#@?#", "#@%#", "##+js", "##^", "$$"]

    private static func isCosmeticSyntax(_ line: String) -> Bool {
        line.contains("##") || unsupportedCosmeticMarkers.contains { line.contains($0) }
    }

    /// Procedural / extended pseudo-classes that aren't real CSS.
    private static let proceduralMarkers = [
        ":-abp-", ":has-text(", ":contains(", ":xpath(", ":upward(", ":remove(", ":style(",
        ":matches-css", ":matches-path(", ":matches-attr(", ":matches-prop(", ":min-text-length(",
        ":watch-attr(", ":others(", ":if(", ":if-not(", ":nth-ancestor(", ":remove-attr(",
        ":remove-class(", ":shadow", ":-ext-", ":matches-media(", ":-abp-properties(",
    ]

    private static func cosmeticRule(_ line: String) -> Converted? {
        guard !unsupportedCosmeticMarkers.contains(where: { line.contains($0) }),
              let range = line.range(of: "##")
        else { return nil }
        let domainsPart = String(line[..<range.lowerBound])
        let selector = String(line[range.upperBound...]).trimmingCharacters(in: .whitespaces)
        guard !selector.isEmpty,
              selector.allSatisfy({ $0.isASCII && $0 != "{" && $0 != "}" }),
              !proceduralMarkers.contains(where: { selector.contains($0) })
        else { return nil }

        guard let domains = parseDomains(domainsPart, separator: ",") else { return nil }
        let trigger = PCodeContentRuleTrigger(
            urlFilter: ".*",
            ifDomain: domains.included.isEmpty ? nil : domains.included,
            unlessDomain: domains.excluded.isEmpty ? nil : domains.excluded
        )
        return Converted(kind: .hide, rule: PCodeContentRule(trigger: trigger, action: .hide(selector)))
    }

    // MARK: Network

    /// WebKit resource types for ABP type options.
    private static let resourceTypes: [String: [String]] = [
        "script": ["script"],
        "image": ["image"],
        "stylesheet": ["style-sheet"],
        "css": ["style-sheet"],
        "font": ["font"],
        "media": ["media"],
        "xmlhttprequest": ["raw"],
        "xhr": ["raw"],
        "websocket": ["raw"],
        "ping": ["raw"],
        "other": ["raw"],
        "object": ["raw"],
        "subdocument": ["document"],
        "frame": ["document"],
        "popup": ["popup"],
    ]
    private static let allResourceTypes = ["document", "image", "style-sheet", "script", "font", "raw", "svg-document", "media", "popup"]
    /// Options that don't change what a WebKit rule can express and are safe to ignore.
    private static let ignorableOptions: Set<String> = ["important", "all", "~important"]

    private static func networkRule(_ line: String) -> Converted? {
        var body = line
        let isException = body.hasPrefix("@@")
        if isException { body.removeFirst(2) }

        var options: [String] = []
        if let dollar = optionListIndex(in: body) {
            let tail = body[body.index(after: dollar)...]
            options = tail.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            body = String(body[..<dollar])
        }

        var loadType: [String]?
        var included: Set<String> = []
        var excluded: Set<String> = []
        var ifDomain: [String]?
        var unlessDomain: [String]?
        var caseSensitive: Bool?
        var isDocumentException = false
        for option in options {
            if option.hasPrefix("domain=") {
                guard let domains = parseDomains(String(option.dropFirst("domain=".count)), separator: "|"),
                      !domains.included.isEmpty || !domains.excluded.isEmpty
                else { return nil }
                ifDomain = domains.included.isEmpty ? nil : domains.included
                unlessDomain = domains.excluded.isEmpty ? nil : domains.excluded
                continue
            }
            switch option {
            case "third-party", "3p", "~first-party", "~1p":
                loadType = ["third-party"]
            case "~third-party", "~3p", "first-party", "1p":
                loadType = ["first-party"]
            case "match-case":
                caseSensitive = true
            case "document", "doc":
                guard isException else { return nil }
                isDocumentException = true
            default:
                if ignorableOptions.contains(option) { continue }
                let negated = option.hasPrefix("~")
                let name = negated ? String(option.dropFirst()) : option
                guard let types = resourceTypes[name] else { return nil }
                if negated { excluded.formUnion(types) } else { included.formUnion(types) }
            }
        }

        var resourceType: [String]?
        if !included.isEmpty {
            resourceType = allResourceTypes.filter { included.contains($0) && !excluded.contains($0) }
        } else if !excluded.isEmpty {
            resourceType = allResourceTypes.filter { !excluded.contains($0) }
        }
        if let types = resourceType, types.isEmpty { return nil }

        if isDocumentException {
            // `@@||example.com^$document` turns blocking off on that site.
            guard loadType == nil, resourceType == nil, ifDomain == nil, unlessDomain == nil,
                  let host = documentExceptionHost(body)
            else { return nil }
            let trigger = PCodeContentRuleTrigger(urlFilter: ".*", ifDomain: ["*" + host])
            return Converted(kind: .exception, rule: PCodeContentRule(trigger: trigger, action: .ignorePreviousRules))
        }

        // WebKit matches case-insensitively unless told otherwise; keep the filter lowercase.
        guard let urlFilter = urlFilter(for: caseSensitive == true ? body : body.lowercased()) else { return nil }
        let trigger = PCodeContentRuleTrigger(
            urlFilter: urlFilter,
            caseSensitive: caseSensitive,
            loadType: loadType,
            resourceType: resourceType,
            ifDomain: ifDomain,
            unlessDomain: unlessDomain
        )
        return Converted(
            kind: isException ? .exception : .block,
            rule: PCodeContentRule(trigger: trigger, action: isException ? .ignorePreviousRules : .block)
        )
    }

    /// Index of the `$` introducing an ABP option list, or nil if none looks like options.
    /// Scanning left-to-right handles option values that themselves contain `$` (such as
    /// `$removeparam=/^utm_$/`), while ignoring `$` inside a URL path or `/.../` regex.
    private static func optionListIndex(in body: String) -> String.Index? {
        var index = body.startIndex
        while index < body.endIndex {
            if body[index] == "$" {
                let tail = body[body.index(after: index)...]
                if looksLikeOptionList(tail) {
                    return index
                }
            }
            index = body.index(after: index)
        }
        return nil
    }

    private static func looksLikeOptionList(_ tail: Substring) -> Bool {
        guard !tail.isEmpty else { return false }
        var name = tail.prefix { $0 != "," && $0 != "=" }
        if name.hasPrefix("~") { name = name.dropFirst() }
        guard !name.isEmpty else { return false }
        var hasLetter = false
        for ch in name {
            if ch.isASCII && ch.isLetter {
                hasLetter = true
            } else if !(ch.isASCII && (ch.isNumber || ch == "-")) {
                return false
            }
        }
        return hasLetter
    }

    /// Host for a `||host^` document exception, or nil if the pattern is anything else.
    private static func documentExceptionHost(_ pattern: String) -> String? {
        guard pattern.hasPrefix("||") else { return nil }
        var host = String(pattern.dropFirst(2))
        if host.hasSuffix("^") { host.removeLast() }
        return normalizedDomain(host)
    }

    /// Matches a URL's scheme and any subdomains for `||` anchors.
    static let domainAnchor = "^[a-z]+://([^/?#]*\\.)?"
    /// ABP's `^` separator: any character that can't be part of a host or path segment.
    static let separatorClass = "[/:?&=]"

    /// The WebKit `url-filter` for an ABP pattern, or nil if it can't be expressed safely.
    static func urlFilter(for rawPattern: String) -> String? {
        var pattern = Substring(rawPattern)
        // `/.../` regex filters use syntax WebKit's limited regex engine often rejects.
        if pattern.count > 2, pattern.hasPrefix("/"), pattern.hasSuffix("/") { return nil }
        guard pattern.allSatisfy({ $0.isASCII && !$0.isWhitespace }) else { return nil }

        var prefix = ""
        var suffix = ""
        if pattern.hasPrefix("||") {
            prefix = domainAnchor
            pattern = pattern.dropFirst(2)
        } else if pattern.hasPrefix("|") {
            prefix = "^"
            pattern = pattern.dropFirst()
        }
        if pattern.hasSuffix("|") {
            suffix = "$"
            pattern = pattern.dropLast()
        }
        while pattern.hasPrefix("*") { pattern = pattern.dropFirst() }
        while pattern.hasSuffix("*"), suffix.isEmpty { pattern = pattern.dropLast() }

        // Require some literal text so a stray `*` or `|` can't block everything.
        let literalCount = pattern.filter { !"*^|".contains($0) }.count
        guard literalCount >= 3 || (prefix == domainAnchor && literalCount >= 2) else { return nil }
        guard !pattern.contains("|") else { return nil }

        var regex = prefix
        var lastWasWildcard = false
        for char in pattern {
            switch char {
            case "*":
                if !lastWasWildcard { regex += ".*" }
                lastWasWildcard = true
                continue
            case "^":
                regex += separatorClass
            case ".", "+", "?", "{", "}", "(", ")", "[", "]", "\\", "$":
                regex += "\\" + String(char)
            default:
                regex += String(char)
            }
            lastWasWildcard = false
        }
        return regex + suffix
    }

    // MARK: Domains

    private struct Domains {
        var included: [String] = []
        var excluded: [String] = []
    }

    /// Parses an ABP domain list. Returns nil when the list can't be represented: an
    /// unusable entry (wildcard TLDs, regex, non-ASCII), or a mix of included and excluded
    /// domains (WebKit allows only one of `if-domain` / `unless-domain`).
    private static func parseDomains(_ text: String, separator: Character) -> Domains? {
        var domains = Domains()
        for raw in text.split(separator: separator) {
            var entry = raw.trimmingCharacters(in: .whitespaces).lowercased()
            let negated = entry.hasPrefix("~")
            if negated { entry.removeFirst() }
            guard let domain = normalizedDomain(entry) else { return nil }
            if negated { domains.excluded.append("*" + domain) } else { domains.included.append("*" + domain) }
        }
        if !domains.included.isEmpty && !domains.excluded.isEmpty { return nil }
        return domains
    }

    /// A lowercase ASCII host usable in `if-domain`, or nil.
    private static func normalizedDomain(_ raw: String) -> String? {
        let host = raw.lowercased()
        guard !host.isEmpty, host.count <= 253, !host.hasPrefix("."), !host.hasSuffix("."),
              !host.contains(".."),
              host.allSatisfy({ ($0.isASCII && ($0.isLetter || $0.isNumber)) || $0 == "-" || $0 == "." })
        else { return nil }
        return host
    }

    private static func isBareHost(_ line: String) -> Bool {
        line.contains(".") && normalizedDomain(line) != nil
    }
}
