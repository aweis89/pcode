import Runestone
import TreeSitterBashRunestone
import TreeSitterCSSRunestone
import TreeSitterGoRunestone
import TreeSitterHTMLRunestone
import TreeSitterJavaScriptRunestone
import TreeSitterJSONRunestone
import TreeSitterMarkdownInlineRunestone
import TreeSitterMarkdownRunestone
import TreeSitterPythonRunestone
import TreeSitterRustRunestone
import TreeSitterSwiftRunestone
import TreeSitterTOMLRunestone
import TreeSitterTSXRunestone
import TreeSitterTypeScriptRunestone
import TreeSitterYAMLRunestone
import UIKit

/// The languages source files are colored in. Each grammar adds to the app's size, up to
/// 2.5 MB, so files in any other show plain.
enum SourceLanguage: String, CaseIterable {
    case bash, css, go, html, javaScript, json, markdown, python, rust, swift, toml, tsx, typeScript, yaml

    init?(fileName: String) {
        let name = fileName.lowercased()
        switch (name as NSString).pathExtension {
        case "sh", "bash", "zsh": self = .bash
        case "css": self = .css
        case "go": self = .go
        case "html", "htm", "svg", "xml": self = .html
        case "js", "mjs", "cjs", "jsx": self = .javaScript
        case "json", "jsonl", "resolved": self = .json
        case "md", "markdown": self = .markdown
        case "py", "pyi": self = .python
        case "rs": self = .rust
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
        case "shell", "console": self = .bash
        case "javascript": self = .javaScript
        case "typescript": self = .typeScript
        case "python": self = .python
        case "rust": self = .rust
        default: self.init(fileName: "a." + fence)
        }
    }

    /// Reads the grammar's queries from disk, so not for the main thread.
    func load() -> TreeSitterLanguage {
        switch self {
        case .bash: .bash
        case .css: .css
        case .go: .go
        case .html: .html
        case .javaScript: .javaScript
        case .json: .json
        case .markdown: .markdown
        case .python: .python
        case .rust: .rust
        case .swift: .swift
        case .toml: .toml
        case .tsx: .tsx
        case .typeScript: .typeScript
        case .yaml: .yaml
        }
    }
}

/// The languages inside a Markdown file.
private final class EmbeddedLanguages: TreeSitterLanguageProvider {
    func treeSitterLanguage(named name: String) -> TreeSitterLanguage? {
        name == "markdown_inline" ? .markdownInline : SourceLanguage(fence: name)?.load()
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
            let state = if let language = SourceLanguage(fileName: fileName)?.load() {
                TextViewState(text: text, theme: theme, language: language, languageProvider: EmbeddedLanguages())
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
