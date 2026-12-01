import Foundation

/// Classifies public domain suffixes into two categories:
///
/// - **Registry public suffixes**: bare single-label TLDs (e.g. `com`) and standard multi-label
///   ccTLDs/eTLDs (e.g. `co.uk`, `com.au`, `co.jp`) that are never owned by one site and are
///   rejected unconditionally as match roots in both vault autofill and browser site trust.
/// - **Shared hosting suffixes**: multi-tenant hosting domains (e.g. `vercel.app`, `github.io`,
///   `ts.net`) where unrelated tenants live on sibling subdomains. Bare shared-hosting suffixes
///   never silently autofill credentials (they downgrade to the picker for confirmation) and are
///   rejected in browser trusted domains unless explicitly opted in with a `*.` wildcard prefix.
enum PCodeDomainSuffix {
    /// Standard multi-label registry public suffixes (lowercased, no leading or trailing dots).
    static let registryPublicSuffixes: Set<String> = [
        // UK
        "co.uk", "org.uk", "ac.uk", "gov.uk", "me.uk", "net.uk",
        "ltd.uk", "plc.uk", "sch.uk", "nhs.uk", "mod.uk",
        // Australia
        "com.au", "net.au", "org.au", "edu.au", "gov.au", "asn.au", "id.au",
        // New Zealand
        "co.nz", "net.nz", "org.nz", "govt.nz", "ac.nz",
        // Japan
        "co.jp", "or.jp", "ne.jp", "ac.jp", "go.jp", "ed.jp", "gr.jp", "lg.jp", "ad.jp",
        // Brazil
        "com.br", "org.br", "net.br", "gov.br", "edu.br",
        // Singapore, China, Hong Kong, Taiwan
        "com.sg", "net.sg", "org.sg", "edu.sg", "gov.sg",
        "com.cn", "net.cn", "org.cn", "edu.cn", "gov.cn",
        "com.hk", "net.hk", "org.hk", "edu.hk", "gov.hk",
        "com.tw", "net.tw", "org.tw", "edu.tw", "gov.tw",
        // South Korea, India, South Africa, Israel
        "co.kr", "or.kr", "ne.kr", "go.kr", "ac.kr",
        "co.in", "net.in", "org.in", "gov.in", "ac.in", "edu.in",
        "co.za", "org.za", "gov.za", "ac.za", "net.za",
        "co.il", "org.il", "gov.il", "ac.il", "net.il",
        // Latin America
        "com.mx", "org.mx", "gob.mx", "edu.mx", "net.mx",
        "com.ar", "org.ar", "gob.ar", "edu.ar", "net.ar",
        "com.co", "org.co", "gov.co", "edu.co", "net.co",
        "com.pe", "org.pe", "gob.pe", "edu.pe", "net.pe",
        "com.ve", "com.ec", "com.uy", "com.py", "com.bo",
        "com.gt", "com.do", "com.sv", "com.ni", "com.hn", "com.cr", "com.pa", "co.cr",
        // Southeast Asia, Turkey, Middle East, South Asia
        "com.tr", "org.tr", "gov.tr", "edu.tr", "net.tr",
        "com.my", "net.my", "org.my", "gov.my", "edu.my",
        "com.ph", "org.ph", "gov.ph", "edu.ph", "net.ph",
        "com.vn", "org.vn", "gov.vn", "edu.vn", "net.vn",
        "co.id", "or.id", "go.id", "ac.id", "web.id",
        "co.th", "or.th", "go.th", "ac.th", "in.th",
        "com.eg", "com.sa", "com.pk", "com.bd",
        // Europe
        "com.ua", "org.ua", "gov.ua", "net.ua", "edu.ua",
        "com.pl", "net.pl", "org.pl", "gov.pl", "edu.pl",
        "com.es", "org.es", "gob.es", "edu.es", "nom.es",
        "com.pt", "org.pt", "gov.pt", "edu.pt", "net.pt",
        "com.cy", "com.gr", "com.mt", "com.ru",
        "co.at", "or.at", "co.im", "co.je", "co.gg",
        // Africa
        "co.ke", "or.ke", "com.ng", "org.ng", "co.tz", "co.ug", "co.zw", "co.ma",
        // CentralNic multi-label public suffixes
        "eu.com", "uk.com", "us.com", "de.com", "jpn.com", "gb.com",
        "cn.com", "br.com", "ru.com", "sa.com", "se.com", "za.com",
    ]

    /// Multi-tenant shared hosting suffixes (lowercased, no leading or trailing dots).
    static let sharedHostingSuffixes: Set<String> = [
        "github.io",
        "vercel.app",
        "pages.dev",
        "netlify.app",
        "workers.dev",
        "herokuapp.com",
        "onrender.com",
        "fly.dev",
        "ngrok-free.app",
        "ngrok.io",
        "ts.net",
        "amazonaws.com",
        "cloudfront.net",
        "web.app",
        "firebaseapp.com",
        "azurewebsites.net",
        "appspot.com",
        "gitlab.io",
        "bitbucket.io",
        "surge.sh",
        "repl.co",
        "railway.app",
        "deno.dev",
    ]

    /// Lowercased host with surrounding whitespace, IPv6 brackets, and trailing dots removed.
    static func normalize(_ host: String) -> String {
        var value = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if value.hasPrefix("["), value.hasSuffix("]") {
            value = String(value.dropFirst().dropLast())
        }
        while value.hasSuffix(".") {
            value.removeLast()
        }
        return value
    }

    /// True if `host` is a bare registry public suffix: either a single-label TLD (other than
    /// `localhost` and IP literals) or a known multi-label ccTLD/eTLD such as `co.uk`.
    static func isRegistryPublicSuffix(_ host: String) -> Bool {
        let normalized = normalize(host)
        guard !normalized.isEmpty else { return false }
        if normalized == "localhost" || isIPLiteral(normalized) { return false }
        if !normalized.contains(".") { return true }
        return registryPublicSuffixes.contains(normalized)
    }

    /// True if `host` is itself a bare shared hosting suffix (such as `vercel.app` or `github.io`).
    /// Returns false for specific tenant subdomains such as `myapp.vercel.app`.
    static func isSharedHostingSuffix(_ host: String) -> Bool {
        let normalized = normalize(host)
        guard !normalized.isEmpty else { return false }
        return sharedHostingSuffixes.contains(normalized)
    }

    /// True if `entry` is an explicit wildcard opt-in covering a shared hosting suffix
    /// (for example `*.vercel.app` or `*.ts.net`).
    static func isWildcardSharedHostingEntry(_ entry: String) -> Bool {
        let normalized = normalize(entry)
        guard normalized.hasPrefix("*.") else { return false }
        return sharedHostingSuffixes.contains(String(normalized.dropFirst(2)))
    }

    private static func isIPLiteral(_ host: String) -> Bool {
        host.contains(":") || host.allSatisfy { $0.isASCII && ($0.isNumber || $0 == ".") }
    }
}
