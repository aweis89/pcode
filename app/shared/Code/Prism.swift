import Foundation
import JavaScriptCore

/// One syntax-highlighted token produced by a `SyntaxHighlighter`.
///
/// Token arrays (not colors) are cached so light/dark theme switches re-color
/// instantaneously without re-tokenizing.
struct SyntaxToken: Equatable, Hashable, Sendable {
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

enum PrismLanguage {
    /// What a file with a name of its own is in, and nil for those that go by their ending.
    static func ofFile(named name: String) -> String? {
        switch name.lowercased() {
        case "makefile", "gnumakefile", "justfile": "makefile"
        case "dockerfile", "containerfile": "docker"
        case "cmakelists.txt": "cmake"
        case "gemfile", "rakefile", "podfile", "fastfile": "ruby"
        case "jenkinsfile": "groovy"
        case "go.mod": "go-module"
        case ".bashrc", ".zshrc", ".zprofile", ".bash_profile", ".profile", ".envrc": "bash"
        case ".gitignore", ".dockerignore": "ignore"
        case ".editorconfig": "editorconfig"
        default: nil
        }
    }

    /// Normalize common Markdown fence language tags into Prism grammar names.
    static func named(_ raw: String?) -> String {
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
        case "sh", "shell", "zsh", "fish", "console", "shellsession", "shell-session": return "bash"
        case "yml": return "yaml"
        case "rb": return "ruby"
        case "rs": return "rust"
        case "golang": return "go"
        case "ex", "exs": return "elixir"
        case "hs": return "haskell"
        case "ps1", "pwsh": return "powershell"
        case "gql": return "graphql"
        case "jsonc", "json5", "jsonl": return "json"
        case "plist": return "xml"
        case "postgres", "postgresql", "psql", "mysql", "sqlite", "plsql": return "sql"
        case "md": return "markdown"
        case "c++", "cc", "cxx", "hpp", "hh": return "cpp"
        case "h": return "c"
        case "objc", "obj-c", "m", "mm": return "objectivec"
        case "cs", "c#": return "csharp"
        case "kt", "kts": return "kotlin"
        case "dockerfile": return "docker"
        case "patch": return "diff"
        case "tf", "tfvars", "terraform", "opentofu": return "hcl"
        case "cfg", "conf", "cnf", "env", "dotenv": return "ini"
        case "make", "mk": return "makefile"
        case "proto": return "protobuf"
        case "vue", "svelte", "astro": return "html"
        case "mdx": return "markdown"
        case "bzl", "bazel", "starlark": return "python"
        case "jinja", "j2": return "django"
        case "pl", "pm": return "perl"
        case "jl": return "julia"
        case "clj", "cljs", "edn": return "clojure"
        case "erl": return "erlang"
        case "fs", "fsx": return "fsharp"
        case "ml", "mli": return "ocaml"
        case "bat", "cmd": return "batch"
        case "asm": return "nasm"
        case "sv", "svh": return "verilog"
        case "vhd": return "vhdl"
        case "pas": return "pascal"
        case "f90", "f95": return "fortran"
        case "rst": return "rest"
        case "gd": return "gdscript"
        case "opencl", "cl", "metal": return "c"
        case "cu", "cuda": return "cpp"
        default: return cleaned
        }
    }
}

/// Actor isolating the `JSContext` running Prism.js off the main thread.
actor PrismJSRuntime {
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

    func tokenize(code: String, language: String) -> [SyntaxToken] {
        guard !Task.isCancelled,
              language != "plain",
              !code.isEmpty,
              code.utf8.count <= Self.maxInputBytes,
              let ctx = ensureLoaded(),
              let fn = ctx.objectForKeyedSubscript("tokenizeCode"),
              let result = fn.call(withArguments: [code, language]),
              let array = result.toArray() as? [[String: String]]
        else {
            return [SyntaxToken(content: code, kind: .plain)]
        }

        var tokens: [SyntaxToken] = []
        tokens.reserveCapacity(array.count)
        for item in array {
            guard let content = item["content"], !content.isEmpty else { continue }
            let kind = SyntaxToken.Kind(prismType: item["type"] ?? "plain")
            tokens.append(SyntaxToken(content: content, kind: kind))
        }
        return tokens.isEmpty ? [SyntaxToken(content: code, kind: .plain)] : tokens
    }
}
