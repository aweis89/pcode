// Linking this product builds every module below into the app, where pcode's
// Swift imports them by name. (Textual is here for its Prism resource bundle,
// which `SyntaxHighlighter` falls back to in unbranded test builds.)
@_exported import CodeEditLanguages
@_exported import CodeEditSourceEditor
@_exported import JSONRPC
@_exported import LanguageServerProtocol
@_exported import Markdown
@_exported import MermaidLayout
@_exported import Textual
