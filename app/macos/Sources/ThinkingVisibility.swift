import Foundation

/// What the reader sees of the model's thinking: `show_thinking` and, where it shows,
/// `TranscriptPreferences.foldThoughts`. Raw values are `/show-thinking`'s arguments.
enum ThinkingDisplay: String, CaseIterable {
    case shown = "on"
    case autoCollapsed = "auto"
    case hidden = "off"

    init(shown: Bool, folds: Bool) {
        self = !shown ? .hidden : folds ? .autoCollapsed : .shown
    }

    var title: String {
        switch self {
        case .shown: "Show"
        case .autoCollapsed: "Auto-collapse"
        case .hidden: "Hide"
        }
    }

    /// Where the thinking toggle goes from here, `before` being what it goes back to.
    func toggled(before: ThinkingDisplay) -> ThinkingDisplay { self == .shown ? before : .shown }

    /// What the thinking toggle does from here, `before` being what it goes back to.
    func toggleLabel(before: ThinkingDisplay) -> String {
        guard self == .shown else { return "Show thinking" }
        return before == .hidden ? "Hide thinking" : "Auto-collapse thinking"
    }
}

/// pcode's `show_thinking` preference as Pcode.app's transcript reads it: `off` hides
/// thinking rows, and any other mode (`scrollback`, or the terminal-only `activity-panel`)
/// shows them. A live session's host reports its own mode; this covers everything else.
enum ThinkingVisibility {
    private static let lock = NSLock()
    /// Last known visibility per running `hostID` (fallback for hosts started before
    /// `HostEntry.show_thinking` existed, so switching back never flashes).
    private static var rememberedByHostID: [String: Bool] = [:]

    static func isShown(mode: String) -> Bool { mode != "off" }

    static func isShown(optionalMode: String?) -> Bool? {
        guard let mode = optionalMode, !mode.isEmpty else { return nil }
        return isShown(mode: mode)
    }

    static func remember(_ shown: Bool, forHostID hostID: String?) {
        guard let hostID, !hostID.isEmpty else { return }
        lock.lock()
        rememberedByHostID[hostID] = shown
        lock.unlock()
    }

    static func rememberedVisibility(forHostID hostID: String?) -> Bool? {
        guard let hostID, !hostID.isEmpty else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return rememberedByHostID[hostID]
    }

    /// Pick the initial visibility before drawing a session's disk journal:
    /// 1. The running host's `HostEntry.show_thinking` (authoritative on-disk state).
    /// 2. Live RPC `thinkingMode` from an attached composer session (covers older hosts).
    /// 3. Remembered visibility for this `hostID` from a prior welcome/toggle (older hosts).
    /// 4. Global `preferences.json` default (stopped/new sessions, which boot with it).
    static func resolveInitialVisibility(
        hostEntryMode: String?,
        composerMode: String?,
        rememberedHostVisibility: Bool?,
        defaultVisibility: () -> Bool = loadDefaultFromPreferences
    ) -> Bool {
        if let shown = isShown(optionalMode: hostEntryMode) { return shown }
        if let shown = isShown(optionalMode: composerMode) { return shown }
        if let rememberedHostVisibility { return rememberedHostVisibility }
        return defaultVisibility()
    }

    static func initialVisibility(
        sessionID: String?,
        hostID: String?,
        composerMode: String? = nil,
        in directory: URL = SessionInfo.hostRoot,
        isAlive: (Int32) -> Bool = { kill($0, 0) == 0 && HostProcess.isPCodeOrHost($0) },
        defaultVisibility: () -> Bool = loadDefaultFromPreferences
    ) -> Bool {
        let target = SessionInfo.liveHostTarget(
            forSessionID: sessionID,
            hostID: hostID,
            in: directory,
            isAlive: isAlive)
        let resolvedHostID = target?.hostID ?? hostID
        return resolveInitialVisibility(
            hostEntryMode: target?.showThinking,
            composerMode: composerMode,
            rememberedHostVisibility: rememberedVisibility(forHostID: resolvedHostID),
            defaultVisibility: defaultVisibility)
    }

    static func loadDefaultFromPreferences() -> Bool {
        let url = Preferences.url()
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let mode = json["show_thinking"] as? String
        else { return false }
        return isShown(mode: mode)
    }
}
