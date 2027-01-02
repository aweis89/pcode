import AppKit
import SwiftUI

// MARK: - Index

/// Every searchable place in Settings: each pane, and the individual rows inside it. The ⌘K
/// palette and the Settings sidebar's search field both rank this one index and open a hit
/// through `SettingsNavigator`, so a row is findable from either once it is listed here.
///
/// A row entry's `anchor` is the string its pane tags the row with (`.settingsAnchor(_:)`).
/// Anchors are dotted, `<pane>.<row>`, so a disclosure can claim everything under a prefix
/// (`.settingsDisclosure(_:isExpanded:)`). `SettingsSearchTests` checks that every literal
/// anchor used in a pane is listed here and vice versa.
enum SettingsSearch {
    struct Entry: Hashable, Identifiable {
        let pane: SettingsPane
        /// The row's anchor; nil for the pane itself.
        let anchor: String?
        let title: String
        /// The form section the row sits in, shown as context.
        let section: String?
        /// Synonyms and words from the row's explanation that people search for.
        let keywords: [String]

        init(_ pane: SettingsPane, _ anchor: String?, _ title: String, in section: String? = nil,
             _ keywords: [String] = []) {
            self.pane = pane
            self.anchor = anchor
            self.title = title
            self.section = section
            self.keywords = keywords
        }

        /// The pane itself, matched by its title and pane-level synonyms.
        static func forPane(_ pane: SettingsPane) -> Entry {
            Entry(pane, nil, pane.title, ["settings", "preferences", pane.rawValue] + pane.searchKeywords)
        }

        var id: String { anchor ?? pane.rawValue }

        /// "General › Sessions": where the row lives.
        var location: String {
            ([pane.title] + [section].compactMap { $0 }).joined(separator: " › ")
        }

        /// What a search term may match besides the title.
        var details: [String] {
            anchor == nil ? keywords : [section ?? "", pane.title] + keywords
        }
    }

    /// The whole index: every pane, then every row, in search tie-break order. A pane outranks
    /// a row, and panes follow the sidebar. Built on demand: a few rows come from
    /// live lists (shortcut actions, language servers).
    @MainActor
    static var entries: [Entry] {
        paneEntries + SettingsPane.groups.flatMap { $0 }.flatMap(rows(in:))
    }

    /// Just the panes, which the palette lists before anything is typed.
    static let paneEntries: [Entry] = SettingsPane.groups.flatMap { $0 }.map(Entry.forPane)

    @MainActor
    static func entry(id: String) -> Entry? {
        entries.first { $0.id == id }
    }

    /// Whether `anchor` is `key` itself or sits under it (`agents.advanced.quota` under `agents.advanced`).
    static func anchor(_ anchor: String, isWithin key: String) -> Bool {
        anchor == key || anchor.hasPrefix(key + ".")
    }

    // MARK: Ranking

    /// Words that only say "in Settings" and would otherwise have to match a row.
    static let fillerWords: Set<String> = [
        "setting", "settings", "preference", "preferences", "prefs", "option", "options",
        "for", "the", "of", "to", "a", "an", "my", "change", "configure",
    ]

    /// The terms a Settings search matches: filler words dropped (unless that leaves nothing)
    /// and simple plurals reduced, so "font settings" and "fonts" both find "Code font".
    static func searchTerms(_ terms: [String]) -> [String] {
        let kept = terms.filter { !fillerWords.contains($0) }
        return (kept.isEmpty ? terms : kept).map { term in
            term.count > 3 && term.hasSuffix("s") && !term.hasSuffix("ss") ? String(term.dropLast()) : term
        }
    }

    /// Lower is better; nil is no match. The palette's substring scoring (no fuzzy matches, so
    /// stray letters never list a setting), over `searchTerms`.
    static func score(_ entry: Entry, terms: [String]) -> Int? {
        let terms = searchTerms(terms)
        guard let score = CommandPalette.score(terms, title: entry.title, details: entry.details, fuzzy: false)
        else { return nil }
        // The palette ties all word prefixes. Prefer whole words and the start of the title:
        // “fold” and “fol” should find “Fold finished work” before “… a call folds in”.
        // Reserve 1 for later prefixes, ahead of mid-word substrings and metadata.
        guard score == 0 else { return score + 1 }
        guard !terms.isEmpty else { return 0 }
        let title = PickMatch.casefold(entry.title)
        let words = title.split { !$0.isLetter && !$0.isNumber }
        return terms.allSatisfy { title.hasPrefix($0) || words.contains(Substring($0)) } ? 0 : 1
    }

    /// Matches for `query`, best first; ties keep index (sidebar) order. Empty for an empty query.
    static func results(for query: String, in entries: [Entry]) -> [Entry] {
        let terms = PickMatch.terms(query)
        guard !terms.isEmpty else { return [] }
        return entries.enumerated()
            .compactMap { offset, entry in score(entry, terms: terms).map { ($0, offset, entry) } }
            .sorted { ($0.0, $0.1) < ($1.0, $1.1) }
            .map(\.2)
    }

    // MARK: Rows

    /// Anchors built from a live list, shared by the index and the pane that draws the row.
    enum Anchor {
        static func shortcut(_ action: ShortcutAction) -> String { "shortcuts.\(action.rawValue)" }
        static func globalShortcut(_ action: GlobalAction) -> String { "shortcuts.global.\(action.id)" }
        static func quickKeys(_ setting: String) -> String { "shortcuts.quickKeys.\(setting)" }
        static func autoExpand(_ category: AutoExpand) -> String { "transcript.autoExpand.\(category.rawValue)" }
        static func languageServer(_ id: String) -> String { "languageServers.\(id)" }
        static func provider(_ id: String) -> String { "providers.provider.\(id)" }
        /// Prefixes of the anchors above, which pane source spells as interpolations.
        static let dynamicPrefixes = [
            "shortcuts.", "transcript.autoExpand.", "languageServers.", "providers.provider.", "extensions.",
        ]
    }

    @MainActor
    // swiftlint:disable:next function_body_length
    static func rows(in pane: SettingsPane) -> [Entry] {
        switch pane {
        case .browser:
            return [
                Entry(.browser, "browser.app", "Browser", ["chrome", "edge", "default browser", "automatic", "managed"]),
                Entry(.browser, "browser.other", "Another browser", ["brave", "chromium", "vivaldi", "custom"]),
            ]
        case .general:
            return [
                Entry(.general, "general.sandbox", "Sandbox new sessions", in: "Sessions",
                      ["sandbox", "seatbelt", "isolation", "isolate", "restrict writes", "credentials", "security",
                       "safe mode", "composer toolbar"]),
                Entry(.general, "general.menuBar", "Show in menu bar", in: "Sessions",
                      ["menu bar", "status item", "menubar", "running", "waiting", "approve"]),
                Entry(.general, "general.doneAfter", "Move to Done after", in: "Sessions",
                      ["to do", "todo", "done", "days", "inactive", "sidebar"]),
                Entry(.general, "general.doneWhenDelivered", "Mark done when delivered", in: "Sessions",
                      ["to do", "todo", "done", "merged", "pull request", "automatic", "sidebar"]),
                Entry(.general, "general.doneAfterReading", "Mark done after reading", in: "Sessions",
                      ["to do", "todo", "done", "read", "unread", "automatic", "sidebar"]),
                Entry(.general, "general.conductorModel", "Conductor model", in: "Conductor",
                      ["model", "default model", "llm", "conductor profile", "global conductor"]),
                Entry(.general, "general.conductorEffort", "Conductor effort", in: "Conductor",
                      ["effort", "reasoning", "thinking"]),
                Entry(.general, "general.conductorProfile", "Conductor profile", in: "Conductor",
                      ["profile", "account", "conductor", "global conductor"]),
                Entry(.general, "general.modelAccess", "Model access to Pcode", in: "Automation",
                      ["model access", "automation", "app-ui", "screenshots", "control the app", "permission",
                       "screen recording", "drive", "debugging"]),
                Entry(.general, "general.keepAwake", "Keep Mac awake", in: "Power",
                      ["sleep", "caffeinate", "awake", "power", "prevent sleep"]),
                Entry(.general, "general.keepAwakeOnAC", "Only while plugged in", in: "Power",
                      ["battery", "ac power", "charger", "plugged"]),
            ]
        case .appearance:
            return [
                Entry(.appearance, "appearance.style", "Font style", in: "Text",
                      ["style", "sans", "mono", "monospace everywhere", "typography", "fonts"]),
                Entry(.appearance, "appearance.codeFont", "Code font", in: "Text",
                      ["fonts", "monospace", "typeface", "font family", "jetbrains mono"]),
                Entry(.appearance, "appearance.proseFont", "Prose font", in: "Text",
                      ["fonts", "typeface", "font family", "text font", "avenir", "sf pro"]),
                Entry(.appearance, "appearance.weight", "Font weight", in: "Text", ["bold", "light", "fonts"]),
                Entry(.appearance, "appearance.size", "Text size", in: "Text",
                      ["font size", "zoom", "bigger", "larger", "smaller", "scale", "fonts"]),
                Entry(.appearance, "appearance.lineWidth", "Line width", in: "Text",
                      ["column", "wrap", "measure", "characters", "prose width"]),
                Entry(.appearance, "appearance.windowAppearance", "Appearance", in: "Theme",
                      ["dark mode", "light mode", "system appearance", "theme", "terminal theme", "soft dark", "hard dark", "black", "oled", "dim"]),
                Entry(.appearance, "appearance.lightColors", "Light colors", in: "Theme",
                      ["colours", "palette", "accent", "ember", "highlight", "buttons", "spinner"]),
                Entry(.appearance, "appearance.darkColors", "Dark colors", in: "Theme",
                      ["colours", "palette", "accent", "purple", "violet", "blue", "highlight", "buttons", "spinner",
                       "dark background"]),
                Entry(.appearance, "appearance.matchesModel", "Match model", in: "Theme",
                      ["claude", "gpt", "gemini", "grok", "per model", "palette", "colors", "automatic", "logo"]),
                Entry(.appearance, "appearance.proseColor", "Agent prose", in: "Theme",
                      ["prose color", "text color", "answer color", "contrast", "foreground"]),
                Entry(.appearance, "appearance.ghosttyConfig", "Open Ghostty Config…", in: "Terminal",
                      ["terminal", "keybindings", "scrollback", "cursor style"]),
            ]
        case .transcript:
            var rows: [Entry] = [
                Entry(.transcript, "transcript.promptStyle", "Prompt style", in: "Layout", ["user message", "bubble"]),
                Entry(.transcript, "transcript.activitySpinner", "Activity spinner", in: "Layout",
                      ["animation", "working", "live"]),
                Entry(.transcript, "transcript.groupTools", "Group tool calls", in: "Layout",
                      ["fold", "collapse", "tool calls"]),
                Entry(.transcript, "transcript.foldSummaryFade", "Cross-fade the summary as a call folds in",
                      in: "Layout", ["animation", "fade"]),
                Entry(.transcript, "transcript.demoteNotes", "Shorten progress notes", in: "Layout",
                      ["dim", "notes", "commentary", "fold", "quiet", "activity", "results"]),
                Entry(.transcript, "transcript.foldThoughts", "Collapse finished thoughts", in: "Layout",
                      ["thinking", "reasoning", "fold", "auto-collapse", "show-thinking", "quiet"]),
                Entry(.transcript, "transcript.foldFinishedWork", "Fold finished work", in: "Layout",
                      ["collapse", "worked for", "turn", "tool calls", "notes", "quiet"]),
                Entry(.transcript, "transcript.foldSections", "Fold earlier steps while working", in: "Layout",
                      ["collapse", "sections", "running turn", "headline", "notes", "tool calls", "quiet"]),
            ]
            rows += AutoExpand.allCases.map { category in
                Entry(.transcript, Anchor.autoExpand(category), category.title, in: "Auto-expand tool groups",
                      ["auto-expand", "expand", "unfold", "tool groups"])
            }
            rows += [
                Entry(.transcript, "transcript.pace", "Streaming pace", in: "Streaming",
                      ["streaming", "typing", "typewriter", "speed", "rows", "typed", "animation"]),
                Entry(.transcript, "transcript.blurRise", "Blur and rise", in: "Streaming",
                      ["reveal", "effect", "animation", "edge width", "effect tuning"]),
                Entry(.transcript, "transcript.accentTint", "Accent tint", in: "Streaming",
                      ["reveal", "effect", "glow", "colour", "color"]),
                Entry(.transcript, "transcript.effectOnBlocks", "Also on diffs, code and tool output", in: "Streaming",
                      ["reveal", "effect", "blocks"]),
                Entry(.transcript, "transcript.effectEdgeWidth", "Edge width", in: "Effect Tuning",
                      ["effect tuning", "reveal", "feather", "band", "streaming", "animation"]),
                Entry(.transcript, "transcript.effectBlur", "Blur", in: "Effect Tuning",
                      ["effect tuning", "reveal", "blur radius", "streaming", "animation"]),
                Entry(.transcript, "transcript.effectRise", "Rise", in: "Effect Tuning",
                      ["effect tuning", "reveal", "lift", "streaming", "animation"]),
                Entry(.transcript, "transcript.effectTint", "Tint", in: "Effect Tuning",
                      ["effect tuning", "reveal", "accent tint", "glow", "strength", "streaming"]),
            ]
            return rows
        case .editor:
            return [
                Entry(.editor, "editor.keyBindings", "Key bindings", in: "Editing",
                      ["vi", "vim", "emacs", "keymap", "modal editing", "editing mode", "composer"]),
                Entry(.editor, "editor.composerStyle", "Style", in: "Composer",
                      ["composer", "look", "theme", "classic", "slim", "pill", "studio", "line", "minimal", "compact"]),
                Entry(.editor, "editor.modelPlacement", "Model and effort", in: "Composer",
                      ["placement", "above editor", "title bar", "provider", "reasoning", "composer"]),
                Entry(.editor, "editor.leader", "Leader key", in: "Vi Mode", ["vi", "vim", "prefix", "bind"]),
                Entry(.editor, "editor.escape", "Leave insert mode", in: "Vi Mode",
                      ["vi", "vim", "escape sequence", "jj", "jk", "insert mode"]),
                Entry(.editor, "editor.wrappedRows", "j and k move by wrapped row", in: "Vi Mode",
                      ["vi", "vim", "gj", "gk", "wrap", "soft wrap"]),
            ]
        case .speech:
            let words = ["speech", "dictation", "voice", "microphone", "mic", "transcribe", "talk"]
            return [
                Entry(.speech, "speech.enabled", "Dictation", in: "Dictation", words + ["push to talk", "hold to talk"]),
                Entry(.speech, "speech.provider", "Transcribe with", in: "Dictation",
                      words + ["provider", "apple", "assemblyai", "assembly", "api key", "cloud", "stt", "speech to text"]),
                Entry(.speech, "speech.livePreview", "Show text while you talk", in: "Dictation",
                      words + ["live", "preview", "draft", "assemblyai"]),
                Entry(.speech, "speech.maxMinutes", "Longest dictation", in: "Dictation",
                      words + ["limit", "length", "minutes", "maximum", "cost", "assemblyai"]),
                Entry(.speech, "speech.cleanup", "Fix names and filler words", in: "Dictation",
                      words + ["apple intelligence", "cleanup", "filler", "punctuation"]),
                Entry(.speech, "speech.waveformStyle", "Level display", in: "Dictation",
                      words + ["waveform", "wave", "bars", "siri", "meter", "level"]),
                Entry(.speech, "speech.holdKey", "Hold to talk", in: "Hold to talk",
                      words + ["push to talk", "hold key", "option", "control", "fn", "globe", "hotkey", "shortcut"]),
                Entry(.speech, "speech.holdKeyEverywhere", "Use it in any app", in: "Hold to talk",
                      words + ["global", "everywhere", "input monitoring", "panel", "hotkey", "conductor"]),
                Entry(.speech, "speech.customTerms", "Custom terms", in: "Custom terms",
                      words + ["vocabulary", "words", "names", "spelling", "dictionary"]),
                Entry(.speech, "speech.builtInTerms", "Include common developer terms", in: "Custom terms",
                      words + ["vocabulary", "built-in"]),
                Entry(.speech, "speech.corrections", "Learned corrections", in: "Learned corrections",
                      words + ["fix", "remember", "misheard", "teach", "alias"]),
                Entry(.speech, "speech.keepDictations", "Keep my dictations", in: "Dictation log",
                      words + ["log", "recording", "audio", "save", "history", "privacy", "delete"]),
            ]
        case .shortcuts:
            let shortcutWords = ["shortcut", "keyboard", "hotkey", "key binding", "rebind", "chord"]
            // “Show Terminal” and the other spaces have identical local and global titles.
            // Prefer in-app actions on a tie; “global” or “any app” still finds the hotkey.
            var rows = ShortcutAction.allCases.filter(\.isOffered).map { action in
                Entry(.shortcuts, Anchor.shortcut(action), action.title, in: action.group.rawValue,
                      shortcutWords + [action.defaultShortcut.label])
            }
            let quickWords = shortcutWords + ["quick keys", "leader", "prefix", "which-key", "modifier tap", "sequence"]
            rows += [
                Entry(.shortcuts, Anchor.quickKeys("trigger"), "Tap to start", in: "Quick Keys",
                      quickWords + ["control", "command", "option"]),
                Entry(.shortcuts, Anchor.quickKeys("delay"), "Show the panel", in: "Quick Keys", quickWords + ["delay", "popup"]),
                Entry(.shortcuts, Anchor.quickKeys("hints"), "Show key hints", in: "Quick Keys", quickWords + ["title bar"]),
                Entry(.shortcuts, Anchor.quickKeys("bindings"), "Change keys", in: "Quick Keys", quickWords),
            ]
            // Global hotkeys open workspace spaces, so the pane lists them only in workspace mode.
            if WorkspaceMode.enabled {
                rows += GlobalAction.allCases.filter(\.isOffered).map { action in
                    Entry(.shortcuts, Anchor.globalShortcut(action), action.title, in: "Global",
                          shortcutWords + ["global", "system-wide", "any app"])
                }
            }
            return rows
        case .providers:
            let words = ["login", "sign in", "sign out", "account", "auth", "subscription", "plan", "provider"]
            // The plans by name; API providers are found through the pane's own filter.
            let plans = [("claude", "Claude"), ("openai-codex", "ChatGPT"), ("antigravity", "Antigravity"),
                         ("grok", "Grok Build")]
            return plans.map { id, label in
                Entry(.providers, Anchor.provider(id), "\(label) login", in: "Plans", words + [id])
            } + [
                Entry(.providers, "providers.apiKeys", "API keys", in: "Providers",
                      ["api key", "token", "anthropic", "openai", "google", "gemini", "openrouter", "xai", "groq",
                       "deepseek", "azure", "bedrock", "aws", "vertex", "ollama", "vllm", "local", "cloud"]),
                Entry(.providers, "providers.defaultModel", "Default model for new sessions", in: "Providers",
                      ["default model", "new sessions", "starting model"]),
            ]
        case .extensions:
            return AppExtension.allCases.map { item in
                Entry(.extensions, item.settingsAnchor, item.title, in: "Built-in",
                      ["add", "extension", "plugin"] + item.keywords)
            }
        case .profiles:
            return [
                Entry(.profiles, "profiles.profile", "Editing profile", in: "Profile",
                      ["profile", "account", "accounts", "add profile", "delete profile", "rename", "switch profile"]),
                Entry(.profiles, "profiles.folders", "Profile folders", in: "Folders",
                      ["folder", "directories", "projects", "add folder", "work"]),
                Entry(.profiles, "profiles.providers", "AI logins for this profile", in: "AI Providers",
                      ["logins", "accounts"]),
                Entry(.profiles, "profiles.fallbacks", "Rate-limit backups", in: "Rate-Limit Backups",
                      ["fallback", "backup model", "model", "rate limit", "quota", "chains"]),
                Entry(.profiles, "profiles.mcp", "MCP servers", in: "MCP Servers",
                      ["mcp", "tools", "remote server", "mcp.json", "oauth"]),
                Entry(.profiles, "profiles.env", "Environment & secrets", in: "Environment & Secrets",
                      ["environment variables", "env", "api key", "token", "secret", "credentials"]),
            ]
        case .phone:
            return [
                Entry(.phone, "phone.access", "Phone access", in: nil,
                      ["iphone", "mobile", "remote", "tailscale", "background"]),
                Entry(.phone, "phone.relay", "Relay for phones", in: "Relay",
                      ["iphone", "remote", "vpn", "cloudflare", "cellular", "without tailscale"]),
                Entry(.phone, "phone.connect", "Connect a phone", in: "Connect",
                      ["qr code", "pair", "scan", "iphone"]),
                Entry(.phone, "phone.devices", "Connected phones", in: "Phones",
                      ["remove", "revoke", "lost phone", "iphone", "device"]),
                Entry(.phone, "phone.reset", "Disconnect every phone", in: nil,
                      ["reset", "revoke", "lost phone"]),
            ]
        case .memory:
            return [
                Entry(.memory, "memory.saving", "When agents save", in: "Saving",
                      ["memory", "approve", "ask", "global", "shared", "profile"]),
                Entry(.memory, "memory.lessons", "Saved lessons", in: "Saved Lessons",
                      ["memory", "remember", "edit", "delete", "forget"]),
            ]
        case .agents:
            return [
                Entry(.agents, "agents.usage", "Delegation", in: "Usage", ["usage", "delegate", "sub-agent", "automatic"]),
                Entry(.agents, "agents.workerModels", "Default workers", in: "New Sessions",
                      ["worker models", "lead", "sub-agent model", "worker effort"]),
                Entry(.agents, "agents.concurrency", "Max concurrent workers", in: "Limits", ["parallel", "sub-agent limit"]),
                Entry(.agents, "agents.tokens", "Token budget", in: "Limits", ["worker tokens", "cap"]),
                Entry(.agents, "agents.advanced.spill", "Quota Spill", in: "Advanced", ["quota routing", "pool"]),
                Entry(.agents, "agents.advanced.allowed", "Allowed Worker Models", in: "Advanced", ["restriction", "allowlist"]),
                Entry(.agents, "agents.advanced.teams", "Legacy Model Teams", in: "Advanced", ["team", "profile"]),
                Entry(.agents, "agents.guiSandbox.access", "Let agents use the GUI Sandbox", in: "GUI Sandbox",
                      ["gui sandbox", "sandbox", "virtual display", "launch apps", "click", "type", "screenshots",
                       "accessibility", "screen recording", "permission", "ask for each app", "allow without asking"]),
                Entry(.agents, "agents.guiSandbox.apps", "Apps", in: "GUI Sandbox",
                      ["gui sandbox apps", "allow app", "deny app", "always allow", "app permission", "block app"]),
                Entry(.agents, "agents.guiSandbox.simulator", "Allow iOS Simulator", in: "GUI Sandbox",
                      ["simulator", "ios", "iphone", "gui sandbox"]),
                Entry(.agents, "agents.guiSandbox.rescue", "Stranded windows", in: "GUI Sandbox",
                      ["rescue windows", "off-screen", "lost windows", "gui sandbox"]),
            ]
        case .notifications:
            let section = "Notify me about"
            return [
                Entry(.notifications, "notifications.inApp", "Show in-app notifications",
                      ["banners", "alerts", "in-app"]),
                Entry(.notifications, "notifications.questionPanel", "Show questions over any app",
                      ["question", "ask", "answer", "popup", "floating", "global"]),
                Entry(.notifications, "notifications.questionPosition", "Question position",
                      ["question", "top right", "top center", "corner", "position"]),
                Entry(.notifications, "notifications.native", "Send macOS notifications",
                      ["system notifications", "notification center", "alerts"]),
                Entry(.notifications, "notifications.backgroundOnly", "Only when Pcode is in the background",
                      ["focus", "background", "while working"]),
                Entry(.notifications, "notifications.sounds", "Play sounds", ["sound", "audio", "chime", "mute"]),
                Entry(.notifications, "notifications.badge", "Show Dock badge", ["dock", "unread count", "badge"]),
                Entry(.notifications, "notifications.questions", "Questions and approvals", in: section,
                      ["notify", "approval", "permission request"]),
                Entry(.notifications, "notifications.issues", "Blocked, failed or incomplete turns", in: section,
                      ["notify", "errors", "failures"]),
                Entry(.notifications, "notifications.completions", "Completions", in: section,
                      ["notify", "done", "finished", "turn complete"]),
                Entry(.notifications, "notifications.info", "Informational updates", in: section, ["notify", "info"]),
                Entry(.notifications, "notifications.position", "Banner position", in: "In-app banners",
                      ["corner", "top right", "bottom left", "position"]),
                Entry(.notifications, "notifications.duration", "Banner duration", in: "In-app banners",
                      ["timeout", "seconds", "how long"]),
                Entry(.notifications, "notifications.previews", "Notification previews", in: "macOS notifications",
                      ["privacy", "hide content", "previews"]),
                Entry(.notifications, "notifications.groupBySession", "Group by session", in: "macOS notifications",
                      ["group", "stack"]),
                Entry(.notifications, "notifications.permission", "Notification permission", in: "macOS notifications",
                      ["permission", "allow notifications", "authorization", "system settings"]),
            ]
        case .languageServers:
            return LSPRegistry.builtIn.servers.map { server in
                Entry(.languageServers, Anchor.languageServer(server.id), server.displayName, in: "Servers",
                      ["lsp", "language server", "command", "go to definition", "completions", server.id])
            }
        }
    }
}

extension SettingsPane {
    /// Pane-level synonyms, for searches that name an area rather than a control.
    var searchKeywords: [String] {
        switch self {
        case .general: ["sessions", "conductor", "automation", "power"]
        case .appearance: ["fonts", "theme", "colors", "colours", "typography"]
        case .transcript: ["tool calls", "streaming", "layout", "reveal"]
        case .editor: ["vi", "vim", "emacs", "key bindings", "composer"]
        case .speech: ["dictation", "voice", "microphone", "transcription", "vocabulary"]
        case .shortcuts: ["keyboard", "hotkeys", "key bindings", "rebind"]
        case .providers: ["ai", "models", "accounts", "logins", "api keys", "subscriptions", "setup"]
        case .profiles: ["accounts", "mcp", "environment", "secrets", "folders"]
        case .agents: ["workers", "sub-agents", "subagents", "delegation", "worker models", "limits", "quota",
                       "usage", "model teams", "advanced", "gui sandbox"]
        case .memory: ["remember", "lessons", "gotchas", "knowledge"]
        case .browser: ["chrome", "edge", "chromium", "web", "live browser"]
        case .extensions: ["plugins", "add-ons", "pages", "sidebar"]
        case .notifications: ["alerts", "banners", "sounds", "badge"]
        case .phone: ["iphone", "mobile", "ios", "remote", "tailscale", "qr code"]
        case .languageServers: ["lsp", "completions", "go to definition"]
        }
    }
}

// MARK: - Navigation

/// Opens Settings at a pane and row: switches the pane, asks the Settings view to scroll the
/// row into view, highlights it briefly, and tells disclosures holding it to expand. Never
/// activates the app; `SettingsController.show` decides whether the window comes forward.
@MainActor
final class SettingsNavigator: ObservableObject {
    static let shared = SettingsNavigator()

    /// A pending scroll to `anchor`; a fresh id re-reveals the same row.
    struct Request: Equatable {
        let id = UUID()
        let anchor: String
    }

    /// Consumed by the Settings view once it has scrolled.
    @Published private(set) var request: Request?
    /// The row drawn highlighted, until `highlightDuration` passes.
    @Published private(set) var highlighted: String?

    static let highlightDuration: Duration = .milliseconds(2500)
    private var clearHighlight: Task<Void, Never>?

    func open(_ entry: SettingsSearch.Entry, defaults: UserDefaults = .standard) {
        defaults.set(entry.pane.rawValue, forKey: SettingsPane.storageKey)
        clearHighlight?.cancel()
        guard let anchor = entry.anchor else {
            request = nil
            highlighted = nil
            return
        }
        request = Request(anchor: anchor)
        highlighted = anchor
        clearHighlight = Task { [weak self] in
            try? await Task.sleep(for: Self.highlightDuration)
            guard !Task.isCancelled else { return }
            self?.highlighted = nil
        }
        // The highlight is visual only; VoiceOver hears where the search landed.
        NSAccessibility.post(
            element: NSApp as Any, notification: .announcementRequested,
            userInfo: [
                .announcement: "\(entry.title), \(entry.location)",
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ])
    }

    /// Whether the pending request targets a row under disclosure `key`.
    func targets(disclosure key: String) -> Bool {
        guard let anchor = request?.anchor else { return false }
        return SettingsSearch.anchor(anchor, isWithin: key)
    }

    func finish(_ done: Request) {
        if request == done { request = nil }
    }
}

@MainActor
extension View {
    /// Tags a Settings row so search can scroll to it and highlight it. `anchor` must be listed
    /// in `SettingsSearch`; use it once per pane.
    func settingsAnchor(_ anchor: String) -> some View {
        modifier(SettingsAnchorModifier(anchor: anchor))
    }

    /// Expands a disclosure when search opens a row whose anchor sits under `key`
    /// (see `SettingsSearch.anchor(_:isWithin:)`).
    func settingsDisclosure(_ key: String, isExpanded: Binding<Bool>) -> some View {
        modifier(SettingsDisclosureModifier(key: key, isExpanded: isExpanded))
    }
}

@MainActor
private struct SettingsAnchorModifier: ViewModifier {
    let anchor: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var navigator = SettingsNavigator.shared

    func body(content: Content) -> some View {
        let lit = navigator.highlighted == anchor
        content
            .background {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.accentColor.opacity(lit ? 0.22 : 0))
                    .padding(.horizontal, -6)
                    .padding(.vertical, -3)
                    .allowsHitTesting(false)
                    .animation(reduceMotion ? nil : .easeOut(duration: lit ? 0.15 : 0.8), value: lit)
            }
            .id(anchor)
    }
}

@MainActor
private struct SettingsDisclosureModifier: ViewModifier {
    let key: String
    @Binding var isExpanded: Bool
    @ObservedObject private var navigator = SettingsNavigator.shared

    func body(content: Content) -> some View {
        content
            .onAppear(perform: expandIfTargeted)
            .onChange(of: navigator.request) { _, _ in expandIfTargeted() }
    }

    private func expandIfTargeted() {
        if navigator.targets(disclosure: key) { isExpanded = true }
    }
}
