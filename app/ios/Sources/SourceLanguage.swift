import Runestone
import TreeSitterBashRunestone
import TreeSitterCPPRunestone
import TreeSitterCRunestone
import TreeSitterCSharpRunestone
import TreeSitterCSSRunestone
import TreeSitterGoRunestone
import TreeSitterHTMLRunestone
import TreeSitterJavaRunestone
import TreeSitterJavaScriptRunestone
import TreeSitterJSONRunestone
import TreeSitterLuaRunestone
import TreeSitterMarkdownInlineRunestone
import TreeSitterMarkdownRunestone
import TreeSitterPHPRunestone
import TreeSitterPythonRunestone
import TreeSitterRubyRunestone
import TreeSitterRustRunestone
import TreeSitterSCSSRunestone
import TreeSitterSQLRunestone
import TreeSitterSwiftRunestone
import TreeSitterTOMLRunestone
import TreeSitterTSXRunestone
import TreeSitterTypeScriptRunestone
import TreeSitterYAMLRunestone
import Synchronization
import UIKit

/// The languages code is colored in. Each grammar adds to the app's size, SQL's the most at
/// 5 MB, so code in any other shows plain.
enum SourceLanguage: String, CaseIterable {
    case bash, c, cpp, cSharp, css, go, html, java, javaScript, json, lua, markdown, php, python, ruby, rust, scss, sql
    case swift, toml, tsx, typeScript, yaml

    init?(fileName: String) {
        let name = fileName.lowercased()
        if ["gemfile", "rakefile", "podfile", "fastfile"].contains(name) { self = .ruby; return }
        if [".zshrc", ".zprofile", ".bashrc", ".bash_profile", ".profile", ".envrc"].contains(name) { self = .bash; return }
        switch (name as NSString).pathExtension {
        case "sh", "bash", "zsh": self = .bash
        case "c": self = .c
        // C's headers too: most of C is C++, and nothing says which it is.
        case "cpp", "cc", "cxx", "h", "hpp", "hh", "hxx": self = .cpp
        case "cs", "csx": self = .cSharp
        case "css": self = .css
        case "go": self = .go
        case "html", "htm", "svg", "xml", "plist", "entitlements": self = .html
        case "java": self = .java
        case "js", "mjs", "cjs", "jsx": self = .javaScript
        case "json", "jsonl", "jsonc", "json5", "resolved": self = .json
        case "lua": self = .lua
        case "md", "markdown": self = .markdown
        case "php", "phtml": self = .php
        case "py", "pyi": self = .python
        case "rb", "rake", "gemspec", "ru": self = .ruby
        case "rs": self = .rust
        case "scss": self = .scss
        case "sql": self = .sql
        case "swift": self = .swift
        case "toml": self = .toml
        case "tsx": self = .tsx
        case "ts", "mts", "cts": self = .typeScript
        case "yaml", "yml": self = .yaml
        default: return nil
        }
    }

    /// A Markdown code block's.
    init?(fence: String) {
        switch fence.lowercased() {
        case "shell", "console", "shellsession", "shell-session": self = .bash
        case "c++": self = .cpp
        case "c#", "csharp": self = .cSharp
        case "golang": self = .go
        case "ruby": self = .ruby
        case "postgres", "postgresql", "mysql", "sqlite", "plsql", "psql": self = .sql
        case "javascript": self = .javaScript
        case "typescript": self = .typeScript
        case "python", "python3", "py3": self = .python
        case "rust": self = .rust
        default: self.init(fileName: "a." + fence)
        }
    }

    /// Nothing in one changes once it is prepared, so threads can share it.
    private struct Loaded: @unchecked Sendable { let language: TreeSitterLanguage }
    private static let loaded = Mutex<[SourceLanguage: Loaded]>([:])

    /// The first time, this reads the grammar's queries from disk, so not for the main thread.
    func load() -> TreeSitterLanguage {
        if let known = Self.loaded.withLock({ $0[self] }) { return known.language }
        let made = Loaded(language: make())
        // Else the first use would, which can be two at once.
        made.language.prepare()
        Self.loaded.withLock { $0[self] = made }
        return made.language
    }

    private static let inline: Loaded = {
        let language = TreeSitterLanguage.markdownInline
        language.prepare()
        return Loaded(language: language)
    }()

    /// What Markdown calls `name` inside it. Asked for again with each paragraph.
    fileprivate static func embedded(_ name: String) -> TreeSitterLanguage? {
        if name == "markdown_inline" { return inline.language }
        let language = SourceLanguage(fence: name)
        if language == .lua { resetLua() }
        return language?.load()
    }

    /// Lua's scanner keeps where it is in variables that all its parses share, also after one
    /// that ended inside a string.
    private static let luaLock = NSLock()

    private static func resetLua() {
        withUnsafeBytes(of: (UInt8(0), UInt8(0), UInt8(0))) { deserializeLua(nil, $0.baseAddress, 3) }
    }

    /// Everything that parses text in this language goes in `parse`.
    func whileParsing<Result>(_ parse: () -> Result) -> Result {
        // Markdown can have Lua in it.
        guard self == .lua || self == .markdown else { return parse() }
        return Self.luaLock.withLock {
            Self.resetLua()
            return parse()
        }
    }

    private func make() -> TreeSitterLanguage {
        switch self {
        case .bash: .bash
        case .c: .c
        case .cpp: .cpp
        case .cSharp: .cSharp
        case .css: .css
        case .go: .go
        case .html: .html
        case .java: .java
        case .javaScript: .javaScript
        case .json: .json
        case .lua: .lua
        case .markdown: .markdown
        case .php: .php
        case .python: .python
        case .ruby: .ruby
        case .rust: .rust
        case .scss: .scss
        case .sql: .sql
        case .swift: .swift
        case .toml: .toml
        case .tsx: .tsx
        case .typeScript: .typeScript
        case .yaml: .yaml
        }
    }
}

@_silgen_name("tree_sitter_lua_external_scanner_deserialize")
private func deserializeLua(_ payload: UnsafeMutableRawPointer?, _ buffer: UnsafeRawPointer?, _ length: UInt32)

/// The languages inside a Markdown file.
final class EmbeddedLanguages: TreeSitterLanguageProvider {
    func treeSitterLanguage(named name: String) -> TreeSitterLanguage? {
        SourceLanguage.embedded(name)
    }
}

/// A file's text, laid out and parsed for a `TextView`. Made once, off the main thread, and
/// used only on it after that.
struct ParsedSource: @unchecked Sendable {
    let state: TextViewState
    let lineCount: Int

    static func make(_ text: String, fileName: String, size: CGFloat) async -> ParsedSource {
        await Task.detached(priority: .userInitiated) {
            let theme = SourceTheme(size: size)
            let state = if let language = SourceLanguage(fileName: fileName) {
                language.whileParsing {
                    TextViewState(
                        text: text, theme: theme, language: language.load(), languageProvider: EmbeddedLanguages())
                }
            } else {
                TextViewState(text: text, theme: theme)
            }
            return ParsedSource(state: state, lineCount: text.utf8.count { $0 == UInt8(ascii: "\n") } + 1)
        }.value
    }
}

final class SourceTheme: Theme {
    let font: UIFont
    let lineNumberFont: UIFont
    let textColor = UIColor.label
    let gutterBackgroundColor = UIColor.systemBackground
    let gutterHairlineColor = UIColor.separator
    let lineNumberColor = UIColor.secondaryLabel
    let selectedLineBackgroundColor = UIColor.clear
    let selectedLinesLineNumberColor = UIColor.label
    let selectedLinesGutterBackgroundColor = UIColor.clear
    let invisibleCharactersColor = UIColor.tertiaryLabel
    let pageGuideHairlineColor = UIColor.separator
    let pageGuideBackgroundColor = UIColor.secondarySystemBackground
    let markedTextBackgroundColor = UIColor.systemFill

    init(size: CGFloat) {
        font = .monospacedSystemFont(ofSize: size, weight: .regular)
        lineNumberFont = .monospacedSystemFont(ofSize: size - 2, weight: .regular)
    }

    func textColor(for highlightName: String) -> UIColor? {
        switch highlightName.split(separator: ".").first {
        case "keyword", "include", "conditional", "repeat", "exception", "tag": Self.keyword
        case "string", "character": Self.string
        case "comment": .secondaryLabel
        case "number", "float", "boolean", "constant": Self.number
        case "type", "constructor", "namespace", "module": Self.type
        case "function", "method": Self.function
        case "property", "attribute", "label": Self.property
        // Markdown's own.
        case "text" where highlightName.contains("title"): Self.keyword
        case "text" where highlightName.contains("literal"): Self.string
        case "text" where highlightName.contains("uri") || highlightName.contains("reference"): Self.function
        default: nil
        }
    }

    func fontTraits(for highlightName: String) -> FontTraits {
        switch highlightName {
        case "text.title", "text.strong": .bold
        case "text.emphasis": .italic
        default: []
        }
    }

    // Xcode's, which are dark enough to read on white where the system's are not.
    private static let keyword = color(dark: 0xFF7AB2, light: 0x9B2393)
    private static let string = color(dark: 0xFC6A5D, light: 0xC41A16)
    private static let number = color(dark: 0xD0BF69, light: 0x1C00CF)
    private static let type = color(dark: 0x5DD8FF, light: 0x0B4F79)
    private static let function = color(dark: 0x67B7A4, light: 0x326D74)
    private static let property = color(dark: 0xB281EB, light: 0x6C36A9)

    private static func color(dark: UInt32, light: UInt32) -> UIColor {
        UIColor { traits in
            let hex = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(
                red: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        }
    }
}
