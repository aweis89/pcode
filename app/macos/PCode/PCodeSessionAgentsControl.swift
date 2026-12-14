import AppKit
import Foundation
import SwiftUI

// MARK: - Policy & Settings Model

/// Sub-agent delegation usage mode (`agents.json` `"usage"` key).
enum PCodeAgentUsageMode: String, CaseIterable, Identifiable, Equatable, Hashable, Sendable {
    case off
    case auto
    case prefer

    var id: String { rawValue }

    var label: String {
        switch self {
        case .off: return "Off"
        case .auto: return "Auto"
        case .prefer: return "Prefer"
        }
    }

    var summary: String {
        switch self {
        case .off: return "Never delegate to sub-agents."
        case .auto: return "Delegate when helpful."
        case .prefer: return "Actively delegate parallelizable work."
        }
    }

    static func parse(_ raw: Any?) -> Self? {
        guard let string = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !string.isEmpty
        else { return nil }
        return Self(rawValue: string)
    }
}

/// Per-session usage selection in the Agents popover (`inherit` clears the session override).
enum PCodeAgentUsageOverride: Equatable, Hashable, Sendable {
    case inherit
    case mode(PCodeAgentUsageMode)

    var rawSettingValue: String? {
        switch self {
        case .inherit: return nil
        case .mode(let mode): return mode.rawValue
        }
    }

    static let allChoices: [Self] = [.inherit, .mode(.off), .mode(.auto), .mode(.prefer)]

    var label: String {
        switch self {
        case .inherit: return "Inherit"
        case .mode(let mode): return mode.label
        }
    }
}

/// Resolved worker model selection (`agents.json` `"model"` key).
enum PCodeAgentModelMode: Equatable, Hashable, Sendable {
    case same
    case auto
    case fixed(String)

    var rawSettingValue: String {
        switch self {
        case .same: return "same"
        case .auto: return "auto"
        case .fixed(let spec): return spec
        }
    }

    var shortLabel: String {
        switch self {
        case .same: return "Same"
        case .auto: return "Auto"
        case .fixed(let spec):
            let short = PCodeWorkerIdentity.shortName(spec)
            return short.isEmpty ? spec : short
        }
    }

    var fixedSpec: String? {
        if case .fixed(let spec) = self { return spec }
        return nil
    }

    static func parse(_ raw: Any?) -> Self? {
        guard let trimmed = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else { return nil }
        switch trimmed.lowercased() {
        case "same": return .same
        case "auto": return .auto
        default: return .fixed(trimmed)
        }
    }
}

/// Per-session worker model override (`inherit` clears the session override).
enum PCodeAgentModelOverride: Equatable, Hashable, Sendable {
    case inherit
    case same
    case auto
    case fixed(String)

    var rawSettingValue: String? {
        switch self {
        case .inherit: return nil
        case .same: return "same"
        case .auto: return "auto"
        case .fixed(let spec): return spec
        }
    }

    var kind: PCodeAgentModelChoiceKind {
        switch self {
        case .inherit: return .inherit
        case .same: return .same
        case .auto: return .auto
        case .fixed: return .fixed
        }
    }

    init(mode: PCodeAgentModelMode?) {
        guard let mode else {
            self = .inherit
            return
        }
        switch mode {
        case .same: self = .same
        case .auto: self = .auto
        case .fixed(let spec): self = .fixed(spec)
        }
    }
}

/// Segmented category for selecting session worker model mode.
enum PCodeAgentModelChoiceKind: String, CaseIterable, Identifiable, Equatable, Hashable, Sendable {
    case inherit
    case same
    case auto
    case fixed

    var id: String { rawValue }

    var label: String {
        switch self {
        case .inherit: return "Inherit"
        case .same: return "Same"
        case .auto: return "Auto"
        case .fixed: return "Fixed"
        }
    }
}

/// Resolved global + session sub-agent policy snapshot for one session pane.
struct PCodeSessionAgentPolicySnapshot: Equatable, Sendable {
    let globalUsage: PCodeAgentUsageMode
    let sessionUsageOverride: PCodeAgentUsageMode?
    let globalModel: PCodeAgentModelMode
    let sessionModelOverride: PCodeAgentModelMode?
    let allowedModels: [String]
    let maxConcurrent: Int
    let tokenBudget: Int

    static let `default` = Self(
        globalUsage: .auto,
        sessionUsageOverride: nil,
        globalModel: .same,
        sessionModelOverride: nil,
        allowedModels: [],
        maxConcurrent: 3,
        tokenBudget: 0
    )

    var effectiveUsage: PCodeAgentUsageMode {
        sessionUsageOverride ?? globalUsage
    }

    var effectiveModel: PCodeAgentModelMode {
        sessionModelOverride ?? globalModel
    }

    var usageOverride: PCodeAgentUsageOverride {
        sessionUsageOverride.map(PCodeAgentUsageOverride.mode) ?? .inherit
    }

    var modelOverride: PCodeAgentModelOverride {
        PCodeAgentModelOverride(mode: sessionModelOverride)
    }

    var hasSessionOverride: Bool {
        sessionUsageOverride != nil || sessionModelOverride != nil
    }

    static func resolve(globalRaw: [String: Any], sessionRaw: [String: Any]) -> Self {
        let globalUsage = PCodeAgentUsageMode.parse(globalRaw["usage"]) ?? .auto
        let sessionUsageOverride = PCodeAgentUsageMode.parse(sessionRaw["usage"])
        let globalModel = PCodeAgentModelMode.parse(globalRaw["model"]) ?? .same
        let sessionModelOverride = PCodeAgentModelMode.parse(sessionRaw["model"])
        let allowedModels = parseStringList(sessionRaw["allowed_models"])
            ?? parseStringList(globalRaw["allowed_models"])
            ?? []
        let maxConcurrent = parseNonNegativeInt(sessionRaw["max_concurrent"])
            ?? parseNonNegativeInt(globalRaw["max_concurrent"])
            ?? 3
        let tokenBudget = parseNonNegativeInt(sessionRaw["token_budget"])
            ?? parseNonNegativeInt(globalRaw["token_budget"])
            ?? 0
        return Self(
            globalUsage: globalUsage,
            sessionUsageOverride: sessionUsageOverride,
            globalModel: globalModel,
            sessionModelOverride: sessionModelOverride,
            allowedModels: allowedModels,
            maxConcurrent: maxConcurrent,
            tokenBudget: tokenBudget
        )
    }

    private static func parseStringList(_ raw: Any?) -> [String]? {
        guard let list = raw as? [Any] else { return nil }
        var seen = Set<String>()
        var result: [String] = []
        for entry in list {
            guard let string = entry as? String else { continue }
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }

    private static func parseNonNegativeInt(_ raw: Any?) -> Int? {
        if let number = raw as? NSNumber {
            // Avoid treating JSON booleans as 0/1.
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
            let value = number.intValue
            return value >= 0 ? value : nil
        }
        if let int = raw as? Int, int >= 0 {
            return int
        }
        return nil
    }
}

// MARK: - Saved Session Directory & Settings IO

/// Resolves a session's actual saved directory on disk (`<sessions root>/<session_id>`),
/// never falling back to global config or the workspace checkout directory.
enum PCodeSavedSessionDirectory {
    static func resolve(
        reportedDirectory: String?,
        sessionID: String?,
        sessionsRoot: URL = PCodeSessionInfo.root,
        fileManager: FileManager = .default
    ) -> URL? {
        if let raw = reportedDirectory?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            let expanded = (raw as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
            if isExistingNonSymlinkDirectory(url, fileManager: fileManager) {
                return url
            }
        }
        if let sid = sessionID?.trimmingCharacters(in: .whitespacesAndNewlines),
           PCode.valid(sid, length: 1...64)
        {
            let url = sessionsRoot.appendingPathComponent(sid, isDirectory: true).standardizedFileURL
            if isExistingNonSymlinkDirectory(url, fileManager: fileManager) {
                return url
            }
        }
        return nil
    }

    static func isExistingNonSymlinkDirectory(_ url: URL, fileManager: FileManager = .default) -> Bool {
        guard !PCodeSessionAttention.isSymlink(url) else { return false }
        var isDir: ObjCBool = false
        return fileManager.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }
}

/// Raw `PCodeAgentSettings` accessors, injectable for deterministic tests.
struct PCodeSessionAgentSettingsIO {
    var read: (_ directory: URL?) -> [String: Any]
    var set: (_ key: String, _ value: Any?, _ directory: URL?) throws -> Void

    static let live = Self(
        read: { directory in
            PCodeAgentSettings.read(directory: directory)
        },
        set: { key, value, directory in
            try PCodeAgentSettings.set(key, value: value, directory: directory)
        }
    )
}

enum PCodeSessionAgentWriteError: LocalizedError, Equatable {
    case noSavedSessionDirectory
    case invalidModelSpec(String)
    case disallowedModel(String)

    var errorDescription: String? {
        switch self {
        case .noSavedSessionDirectory:
            return "Start this session before saving per-session agent overrides."
        case .invalidModelSpec(let spec):
            return "Enter a worker model as provider:model (got “\(spec)”)."
        case .disallowedModel(let spec):
            return "“\(spec)” is not in the allowed worker models list."
        }
    }
}

/// Policy IO, validation, pill formatting, and worker-control helpers for the composer Agents control.
enum PCodeSessionAgents {
    /// Tab tag in `PCodeSettingsView` for global sub-agent settings.
    static let settingsTab = "agents"

    /// Load global defaults and optional session overrides from `<saved session directory>/agents.json`.
    static func loadPolicy(
        sessionDirectory: URL?,
        io: PCodeSessionAgentSettingsIO = .live,
        fileManager: FileManager = .default
    ) -> PCodeSessionAgentPolicySnapshot {
        let globalRaw = io.read(nil)
        let sessionRaw: [String: Any]
        if let dir = sessionDirectory,
           PCodeSavedSessionDirectory.isExistingNonSymlinkDirectory(dir, fileManager: fileManager)
        {
            sessionRaw = io.read(dir)
        } else {
            sessionRaw = [:]
        }
        return PCodeSessionAgentPolicySnapshot.resolve(globalRaw: globalRaw, sessionRaw: sessionRaw)
    }

    /// Persist (or clear when `.inherit`) the session's `"usage"` override in `<saved session directory>/agents.json`.
    /// Never writes to global settings (`directory: nil`).
    static func writeUsage(
        _ override: PCodeAgentUsageOverride,
        sessionDirectory: URL?,
        io: PCodeSessionAgentSettingsIO = .live,
        fileManager: FileManager = .default
    ) throws {
        try writeSessionKey(
            "usage",
            value: override.rawSettingValue,
            sessionDirectory: sessionDirectory,
            io: io,
            fileManager: fileManager
        )
    }

    /// Persist (or clear when `.inherit`) the session's `"model"` override in `<saved session directory>/agents.json`.
    /// Never writes to global settings (`directory: nil`).
    static func writeModel(
        _ override: PCodeAgentModelOverride,
        allowedModels: [String] = [],
        sessionDirectory: URL?,
        io: PCodeSessionAgentSettingsIO = .live,
        fileManager: FileManager = .default
    ) throws {
        let value: String?
        switch override {
        case .inherit:
            value = nil
        case .same:
            value = "same"
        case .auto:
            value = "auto"
        case .fixed(let raw):
            let spec = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isValidFixedModelSpec(spec) else {
                throw PCodeSessionAgentWriteError.invalidModelSpec(spec)
            }
            if !allowedModels.isEmpty, !allowedModels.contains(spec) {
                throw PCodeSessionAgentWriteError.disallowedModel(spec)
            }
            value = spec
        }
        try writeSessionKey(
            "model",
            value: value,
            sessionDirectory: sessionDirectory,
            io: io,
            fileManager: fileManager
        )
    }

    /// Clear both `"usage"` and `"model"` session overrides back to global inheritance.
    /// Never writes to global settings (`directory: nil`).
    static func resetSessionOverrides(
        sessionDirectory: URL?,
        io: PCodeSessionAgentSettingsIO = .live,
        fileManager: FileManager = .default
    ) throws {
        try writeSessionKey("usage", value: nil, sessionDirectory: sessionDirectory, io: io, fileManager: fileManager)
        try writeSessionKey("model", value: nil, sessionDirectory: sessionDirectory, io: io, fileManager: fileManager)
    }

    private static func writeSessionKey(
        _ key: String,
        value: String?,
        sessionDirectory: URL?,
        io: PCodeSessionAgentSettingsIO,
        fileManager: FileManager
    ) throws {
        guard let dir = sessionDirectory,
              PCodeSavedSessionDirectory.isExistingNonSymlinkDirectory(dir, fileManager: fileManager)
        else {
            throw PCodeSessionAgentWriteError.noSavedSessionDirectory
        }
        try io.set(key, value, dir)
    }

    /// Fixed worker model specs must be `provider:model` (never `same`, `auto`, `inherit`, `team:`, `chain:`, or whitespace).
    static func isValidFixedModelSpec(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed == raw,
              trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
        else { return false }
        let lowered = trimmed.lowercased()
        if lowered == "same" || lowered == "auto" || lowered == "inherit" { return false }
        if lowered.hasPrefix("team:") || lowered.hasPrefix("chain:") { return false }
        guard let colon = trimmed.firstIndex(of: ":") else { return false }
        let provider = trimmed[..<colon]
        let model = trimmed[trimmed.index(after: colon)...]
        return !provider.isEmpty && !model.isEmpty
    }

    /// Ordered, deduplicated fixed worker model candidates for the popover selector.
    /// When `allowedModels` is non-empty, it acts as a hard restriction and supplies the selectable list.
    static func candidateFixedModels(
        cachedModels: [String],
        routingModels: [String],
        allowedModels: [String],
        currentFixed: String?
    ) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        func appendIfValid(_ raw: String) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isValidFixedModelSpec(trimmed), seen.insert(trimmed).inserted else { return }
            result.append(trimmed)
        }
        if !allowedModels.isEmpty {
            for model in allowedModels { appendIfValid(model) }
            return result
        }
        if let currentFixed { appendIfValid(currentFixed) }
        for model in routingModels { appendIfValid(model) }
        for model in cachedModels { appendIfValid(model) }
        return result
    }

    /// Whether `agent` can be steered or stopped directly over host RPC (`manage_worker`).
    /// Nested workers (`w1.1`) live inside child hubs and route via composer prefill instead.
    static func canManageDirectly(_ agent: PCodeInspectorAgentItem, hostAttached: Bool) -> Bool {
        guard hostAttached else { return false }
        let workerID = agent.workerID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return !workerID.isEmpty && !workerID.contains(".")
    }

    static func isWaiting(_ agent: PCodeInspectorAgentItem) -> Bool {
        agent.status == .waiting || (agent.isActive && !(agent.pendingQuestion ?? "").isEmpty)
    }

    static func workerSteerAction(for agent: PCodeInspectorAgentItem) -> String {
        isWaiting(agent) ? "answer" : "message"
    }

    static func shortModelName(_ spec: String) -> String {
        let trimmed = spec.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let short = PCodeWorkerIdentity.shortName(trimmed)
        return short.isEmpty ? trimmed : short
    }
}

// MARK: - Composer Pill Presentation

/// Display model for the composer toolbar's Agents pill (active worker count when active, usage mode when idle).
struct PCodeSessionAgentsPillDisplay: Equatable, Sendable {
    enum Tone: Equatable, Sendable {
        case waiting
        case active
        case emphasized
        case normal
        case muted
    }

    let icon: String
    let label: String
    let tone: Tone
    let activeCount: Int
    let waitingCount: Int
    let hasSessionOverride: Bool
    let tooltip: String
    let accessibilityLabel: String

    static func make(
        policy: PCodeSessionAgentPolicySnapshot,
        activeCount: Int,
        waitingCount: Int = 0,
        interactive: Bool = true
    ) -> Self {
        let effectiveActive = max(0, activeCount)
        let effectiveWaiting = min(effectiveActive, max(0, waitingCount))
        let usageSource = policy.sessionUsageOverride != nil ? "session" : "inherited"
        let modelSource = policy.sessionModelOverride != nil ? "session" : "inherited"
        let policySummary = "Usage: \(policy.effectiveUsage.label) (\(usageSource)) · Worker model: \(policy.effectiveModel.shortLabel) (\(modelSource))"
        let actionSuffix = interactive ? " — click to inspect or configure (/agents)" : ""

        if effectiveActive > 0 {
            let noun = effectiveActive == 1 ? "agent" : "agents"
            let label = "\(effectiveActive) \(noun)"
            let icon = effectiveWaiting > 0 ? "questionmark.circle.fill" : "person.2.fill"
            let tone: Tone = effectiveWaiting > 0 ? .waiting : .active
            let waitingPrefix = effectiveWaiting > 0
                ? "\(effectiveActive) active sub-\(noun) (\(effectiveWaiting) waiting for answer)"
                : "\(effectiveActive) active sub-\(noun)"
            return Self(
                icon: icon,
                label: label,
                tone: tone,
                activeCount: effectiveActive,
                waitingCount: effectiveWaiting,
                hasSessionOverride: policy.hasSessionOverride,
                tooltip: "\(waitingPrefix) · \(policySummary)\(actionSuffix)",
                accessibilityLabel: "\(waitingPrefix), \(policy.effectiveUsage.label)"
            )
        }

        let icon: String
        let tone: Tone
        switch policy.effectiveUsage {
        case .off:
            icon = "person.2.slash"
            tone = .muted
        case .auto:
            icon = "person.2"
            tone = policy.hasSessionOverride ? .emphasized : .normal
        case .prefer:
            icon = "person.2.fill"
            tone = .emphasized
        }
        return Self(
            icon: icon,
            label: policy.effectiveUsage.label,
            tone: tone,
            activeCount: 0,
            waitingCount: 0,
            hasSessionOverride: policy.hasSessionOverride,
            tooltip: "Sub-agents: \(policySummary)\(actionSuffix)",
            accessibilityLabel: "Sub-agents \(policy.effectiveUsage.label)"
        )
    }
}

/// Shared Agents pill label used by both the live native composer toolbar and closed-session Peek tray.
struct PCodeSessionAgentsPillLabel: View {
    let display: PCodeSessionAgentsPillDisplay
    let accent: NSColor
    let isDark: Bool

    private var foregroundColor: Color {
        switch display.tone {
        case .waiting:
            return Color.orange.opacity(0.95)
        case .active, .emphasized:
            return Color(nsColor: accent).opacity(0.92)
        case .normal:
            return .secondary.opacity(0.82)
        case .muted:
            return .secondary.opacity(0.62)
        }
    }

    private var backgroundColor: Color {
        switch display.tone {
        case .waiting:
            return Color.orange.opacity(isDark ? 0.14 : 0.10)
        case .active:
            return Color(nsColor: accent).opacity(isDark ? 0.14 : 0.10)
        case .emphasized, .normal, .muted:
            return .clear
        }
    }

    private var borderColor: Color {
        switch display.tone {
        case .waiting:
            return Color.orange.opacity(isDark ? 0.48 : 0.42)
        case .active:
            return Color(nsColor: accent).opacity(isDark ? 0.36 : 0.30)
        case .emphasized, .normal, .muted:
            return .clear
        }
    }

    var body: some View {
        HStack(spacing: 3.5) {
            Image(systemName: display.icon)
                .font(.system(size: 9.5, weight: .semibold))
            Text(display.label)
                .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                .lineLimit(1)
        }
        .foregroundStyle(foregroundColor)
        .fixedSize(horizontal: true, vertical: false)
        .padding(.horizontal, 7)
        .padding(.vertical, 3.5)
        .background(Capsule(style: .continuous).fill(backgroundColor))
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(borderColor, lineWidth: borderColor == .clear ? 0 : 0.75)
        )
        .contentShape(Capsule())
    }
}

// MARK: - Popover

/// Popover anchored to the composer toolbar's Agents pill: live worker inspection,
/// direct/prefill steer & stop controls, per-session usage & worker model overrides,
/// and a link to global Agent Settings.
struct PCodeSessionAgentsPopover: View {
    @ObservedObject var session: PCodeComposerSession
    @ObservedObject var agentsStore: PCodeInspectorAgentsStore
    let savedSessionDirectory: URL?
    let activeSessionID: String?
    let policy: PCodeSessionAgentPolicySnapshot
    let canOpenInspector: Bool
    let onPolicyDidChange: () -> Void
    let onInspectAgent: (String?) -> Void
    let onPrefillComposer: (String) -> Void
    let onOpenSettings: () -> Void

    @Environment(\.pcodeCardStyle) private var cardStyle
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var routing = PCodeImplementationRouting.shared

    @State private var pickingFixedModel = false
    @State private var customModelInput = ""
    @State private var writeError: String?
    @State private var expandedSteerAgentID: String?
    @State private var steerDrafts: [String: String] = [:]
    @State private var inFlightWorkerIDs: Set<String> = []
    @State private var workerFeedback: [String: (token: UUID, text: String, isError: Bool)] = [:]

    private var isDark: Bool { colorScheme == .dark }
    private var isHostAttached: Bool { session.connection == .attached }
    private var canEditSession: Bool { savedSessionDirectory != nil }

    private var activeAgents: [PCodeInspectorAgentItem] {
        agentsStore.agents
            .filter(\.isActive)
            .sorted { $0.createdSequence < $1.createdSequence }
    }

    private var recentSettledAgents: [PCodeInspectorAgentItem] {
        Array(
            agentsStore.agents
                .filter { !$0.isActive }
                .sorted { $0.lastActivityAt > $1.lastActivityAt }
                .prefix(3)
        )
    }

    private var activeCount: Int {
        max(activeAgents.count, session.activeAgentCount)
    }

    private var hasWaitingAgent: Bool {
        activeAgents.contains { PCodeSessionAgents.isWaiting($0) }
    }

    private var activeModelChoiceKind: PCodeAgentModelChoiceKind {
        if pickingFixedModel { return .fixed }
        return policy.modelOverride.kind
    }

    private var fixedCandidates: [String] {
        PCodeSessionAgents.candidateFixedModels(
            cachedModels: session.cachedModelChoices(),
            routingModels: routing.models,
            allowedModels: policy.allowedModels,
            currentFixed: policy.sessionModelOverride?.fixedSpec
        )
    }

    private var headerIconColor: Color? {
        if hasWaitingAgent { return .orange }
        if activeCount > 0 { return cardStyle?.palette.accent.color ?? Color.accentColor }
        if policy.effectiveUsage == .prefer { return cardStyle?.palette.accent.color ?? Color.accentColor }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            PCodeCardHeader(
                icon: policy.effectiveUsage == .off && activeCount == 0 ? "person.2.slash" : "person.2",
                iconColor: headerIconColor,
                title: "Agents"
            ) {
                if activeCount > 0 {
                    PCodeCardBadge(
                        text: "\(activeCount) active",
                        tint: hasWaitingAgent ? .orange : (cardStyle?.palette.accent.color ?? .accentColor)
                    )
                } else {
                    PCodeCardBadge(
                        text: policy.effectiveUsage.label,
                        tint: policy.effectiveUsage == .prefer
                            ? (cardStyle?.palette.accent.color ?? .accentColor)
                            : nil
                    )
                }
            }

            if !activeAgents.isEmpty {
                PCodeCardDivider()
                liveWorkersSection
            } else if !session.workerActivity.isEmpty {
                PCodeCardDivider()
                fallbackActivitySection
            } else if !recentSettledAgents.isEmpty {
                PCodeCardDivider()
                recentWorkersSection
            }

            PCodeCardDivider()
            sessionControlsSection

            PCodeCardDivider()
            footerSection
        }
        .padding(12)
        .frame(width: 344)
        .onAppear {
            if let fixed = policy.sessionModelOverride?.fixedSpec {
                customModelInput = fixed
            }
            if expandedSteerAgentID == nil,
               let waiting = activeAgents.first(where: { PCodeSessionAgents.isWaiting($0) })
            {
                expandedSteerAgentID = waiting.id
            }
        }
        .onChange(of: policy.sessionModelOverride) { _, newOverride in
            if let spec = newOverride?.fixedSpec {
                customModelInput = spec
                pickingFixedModel = false
            }
        }
    }

    // MARK: - Live Workers

    private var liveWorkersSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("Live Workers")
                    .cardFont(.detail, weight: .semibold)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                if policy.maxConcurrent > 0 {
                    Text("\(activeAgents.count)/\(policy.maxConcurrent) limit")
                        .cardFont(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                }
            }

            Group {
                if activeAgents.count > 3 {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(activeAgents) { agent in
                                liveWorkerRow(agent)
                            }
                        }
                    }
                    .frame(maxHeight: 220)
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(activeAgents) { agent in
                            liveWorkerRow(agent)
                        }
                    }
                }
            }
        }
    }

    private func liveWorkerRow(_ agent: PCodeInspectorAgentItem) -> some View {
        let isWaiting = PCodeSessionAgents.isWaiting(agent)
        let workerID = agent.workerID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let canSteerDirectly = PCodeSessionAgents.canManageDirectly(agent, hostAttached: isHostAttached)
        let isBusy = inFlightWorkerIDs.contains(agent.id)
        let showSteerField = expandedSteerAgentID == agent.id
        let title = agent.role.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? PCodeInspectorActivityView.targetLabel(for: agent)
            : agent.role.trimmingCharacters(in: .whitespacesAndNewlines)
        let presentation = PCodeAgentModelPresentation.parse(agent.model)
        let statusText: String = {
            if isWaiting { return "Waiting for answer" }
            let phase = agent.activityPhase.trimmingCharacters(in: .whitespacesAndNewlines)
            return phase.isEmpty ? "Running" : phase
        }()

        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 6) {
                if isWaiting {
                    Image(systemName: "questionmark.circle.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.orange)
                } else {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.55)
                        .frame(width: 11, height: 11)
                        .accessibilityHidden(true)
                }

                Text(title)
                    .cardFont(.body, weight: .medium)
                    .lineLimit(1)
                    .truncationMode(.tail)

                if !workerID.isEmpty, workerID != title {
                    Text(workerID)
                        .cardFont(.monoCaption, weight: .medium)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4.5)
                        .padding(.vertical, 1)
                        .background(
                            Capsule(style: .continuous)
                                .fill(Color.primary.opacity(0.07))
                        )
                }

                Spacer(minLength: 4)

                if let modelSpec = agent.model, !modelSpec.isEmpty {
                    let tint = presentation?.palette.tint(isDark: isDark) ?? .secondary
                    Text(PCodeSessionAgents.shortModelName(modelSpec))
                        .cardFont(.caption, weight: .medium)
                        .foregroundStyle(tint)
                        .lineLimit(1)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 1.5)
                        .background(
                            Capsule(style: .continuous)
                                .fill(tint.opacity(isDark ? 0.16 : 0.12))
                        )
                        .help(modelSpec)
                }
            }

            if let question = agent.pendingQuestion?.trimmingCharacters(in: .whitespacesAndNewlines),
               !question.isEmpty
            {
                VStack(alignment: .leading, spacing: 2) {
                    Text(question)
                        .cardFont(.detail)
                        .foregroundStyle(.primary)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                    if let fallback = agent.fallback?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !fallback.isEmpty
                    {
                        Text("If unanswered: \(fallback)")
                            .cardFont(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(Color.orange.opacity(isDark ? 0.14 : 0.09))
                )
            }

            HStack(spacing: 6) {
                Text(statusText)
                    .cardFont(.detail)
                    .foregroundStyle(isWaiting ? Color.orange : Color.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                if let startedAt = agent.startedAt {
                    PCodeAppKitElapsedLabel(
                        startedAt: startedAt,
                        minWidth: 0,
                        alignment: .left,
                        isLightOverride: !isDark
                    ) { elapsed in
                        guard elapsed >= 1 else { return nil }
                        return PCodeElapsedLabelStyle(
                            text: PCodePeekToolCall.formatDuration(elapsed),
                            fontSize: 10,
                            weight: .regular,
                            color: .tertiaryLabelColor
                        )
                    }
                    .fixedSize()
                }

                Spacer(minLength: 4)

                Button {
                    if expandedSteerAgentID == agent.id {
                        expandedSteerAgentID = nil
                    } else {
                        expandedSteerAgentID = agent.id
                    }
                } label: {
                    Text(isWaiting ? "Answer" : "Steer")
                        .cardFont(.caption, weight: .medium)
                        .foregroundStyle(isWaiting ? Color.orange : (cardStyle?.palette.accent.color ?? Color.accentColor))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            Capsule(style: .continuous)
                                .fill((isWaiting ? Color.orange : (cardStyle?.palette.accent.color ?? Color.accentColor))
                                    .opacity(showSteerField ? 0.22 : 0.11))
                        )
                }
                .buttonStyle(.plain)
                .disabled(isBusy)
                .help(
                    canSteerDirectly
                        ? (isWaiting ? "Answer \(workerID) directly" : "Send a steering message to \(workerID)")
                        : (isWaiting ? "Prefill answer in composer" : "Prefill steering message in composer")
                )

                Button {
                    stopWorker(agent)
                } label: {
                    Image(systemName: "stop.circle")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Color.red.opacity(isBusy ? 0.4 : 0.85))
                }
                .buttonStyle(.plain)
                .disabled(isBusy)
                .accessibilityLabel("Stop \(PCodeInspectorActivityView.targetLabel(for: agent))")
                .help(canSteerDirectly ? "Stop \(workerID) directly" : "Prefill stop command in composer")

                if canOpenInspector {
                    Button {
                        onInspectAgent(agent.id)
                    } label: {
                        Image(systemName: "arrow.up.forward.square")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Inspect \(PCodeInspectorActivityView.targetLabel(for: agent))")
                    .help("Inspect worker in Activity tab")
                }
            }

            if showSteerField {
                let draftBinding = Binding<String>(
                    get: { steerDrafts[agent.id] ?? "" },
                    set: { steerDrafts[agent.id] = $0 }
                )
                let trimmedDraft = (steerDrafts[agent.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                HStack(spacing: 6) {
                    TextField(
                        isWaiting
                            ? "Answer \(PCodeInspectorActivityView.targetLabel(for: agent))…"
                            : "Steer \(PCodeInspectorActivityView.targetLabel(for: agent))…",
                        text: draftBinding
                    )
                    .textFieldStyle(.roundedBorder)
                    .cardFont(.body)
                    .disabled(isBusy)
                    .onSubmit {
                        submitSteer(for: agent)
                    }

                    Button(isWaiting ? "Answer" : "Send") {
                        submitSteer(for: agent)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isBusy || (canSteerDirectly && trimmedDraft.isEmpty))
                }
            }

            if let feedback = workerFeedback[agent.id] {
                HStack(spacing: 4) {
                    Image(systemName: feedback.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .font(.system(size: 9.5))
                    Text(feedback.text)
                        .cardFont(.caption)
                        .lineLimit(2)
                }
                .foregroundStyle(feedback.isError ? Color.red : Color.green)
            }
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: PCodeFloatingCard.rowRadius, style: .continuous)
                .fill(cardStyle?.palette.field ?? Color.primary.opacity(0.06))
        )
        .overlay(
            RoundedRectangle(cornerRadius: PCodeFloatingCard.rowRadius, style: .continuous)
                .strokeBorder(isWaiting ? Color.orange.opacity(0.38) : Color.clear, lineWidth: 1)
        )
    }

    private var fallbackActivitySection: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Live Workers")
                .cardFont(.detail, weight: .semibold)
                .foregroundStyle(.secondary)
            ForEach(Array(session.workerActivity.enumerated()), id: \.offset) { _, worker in
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.55)
                        .frame(width: 11, height: 11)
                    Text(worker.purpose.isEmpty ? "Sub-agent" : worker.purpose)
                        .cardFont(.body, weight: .medium)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    let palette = PCodeAgentModelPresentation.parse(worker.identity.model)?.palette
                    let tint = palette?.tint(isDark: isDark) ?? .secondary
                    Text(worker.identity.shortName)
                        .cardFont(.caption, weight: .medium)
                        .foregroundStyle(tint)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: PCodeFloatingCard.rowRadius, style: .continuous)
                        .fill(cardStyle?.palette.field ?? Color.primary.opacity(0.06))
                )
            }
        }
    }

    private var recentWorkersSection: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Recent Workers")
                .cardFont(.detail, weight: .semibold)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 3) {
                ForEach(recentSettledAgents) { agent in
                    let row = HStack(spacing: 6) {
                        Image(systemName: settledIcon(for: agent.status))
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(settledColor(for: agent.status))
                        Text(agent.role.isEmpty ? PCodeInspectorActivityView.targetLabel(for: agent) : agent.role)
                            .cardFont(.detail, weight: .medium)
                            .foregroundStyle(Color.primary.opacity(0.85))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 4)
                        if let model = agent.model, !model.isEmpty {
                            Text(PCodeSessionAgents.shortModelName(model))
                                .cardFont(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(cardStyle?.palette.field ?? Color.primary.opacity(0.05))
                    )
                    .contentShape(Rectangle())

                    if canOpenInspector {
                        Button { onInspectAgent(agent.id) } label: { row }
                            .buttonStyle(.plain)
                            .help("Inspect worker in Activity tab")
                    } else {
                        row
                    }
                }
            }
        }
    }

    private func settledIcon(for status: PCodeInspectorAgentItem.Status) -> String {
        switch status {
        case .completed: return "checkmark.circle.fill"
        case .failed: return "xmark.circle.fill"
        case .cancelled: return "slash.circle"
        case .running, .waiting: return "circle"
        }
    }

    private func settledColor(for status: PCodeInspectorAgentItem.Status) -> Color {
        switch status {
        case .completed: return .green.opacity(0.85)
        case .failed: return .red.opacity(0.85)
        case .cancelled, .running, .waiting: return .secondary
        }
    }

    // MARK: - Session Policy Controls

    private var sessionControlsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Usage mode
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text("Session Usage")
                        .cardFont(.detail, weight: .semibold)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Text(policy.sessionUsageOverride != nil ? "Override" : "Global: \(policy.globalUsage.label)")
                        .cardFont(.caption, weight: .medium)
                        .foregroundStyle(
                            policy.sessionUsageOverride != nil
                                ? AnyShapeStyle(cardStyle?.palette.accent.color ?? Color.accentColor)
                                : AnyShapeStyle(.tertiary)
                        )
                }

                Picker("", selection: usageBinding) {
                    ForEach(PCodeAgentUsageOverride.allChoices, id: \.self) { choice in
                        Text(choice.label).tag(choice)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)
                .disabled(!canEditSession)
                .accessibilityLabel("Session sub-agent usage")

                Text(usageCaption)
                    .cardFont(.detail)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // Worker model
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text("Worker Model")
                        .cardFont(.detail, weight: .semibold)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Text(policy.sessionModelOverride != nil ? "Override" : "Global: \(policy.globalModel.shortLabel)")
                        .cardFont(.caption, weight: .medium)
                        .foregroundStyle(
                            policy.sessionModelOverride != nil
                                ? AnyShapeStyle(cardStyle?.palette.accent.color ?? Color.accentColor)
                                : AnyShapeStyle(.tertiary)
                        )
                }

                Picker("", selection: modelKindBinding) {
                    ForEach(PCodeAgentModelChoiceKind.allCases) { kind in
                        Text(kind.label).tag(kind)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)
                .disabled(!canEditSession)
                .accessibilityLabel("Session worker model mode")

                if activeModelChoiceKind == .fixed {
                    fixedModelSelector
                } else {
                    Text(modelCaption)
                        .cardFont(.detail)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if !policy.allowedModels.isEmpty {
                Text("Restricted to \(policy.allowedModels.count) allowed worker model\(policy.allowedModels.count == 1 ? "" : "s").")
                    .cardFont(.caption)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !canEditSession {
                Text(
                    isHostAttached && !session.state.saving
                        ? "Temporary sessions inherit global defaults. Edit defaults in Agent Settings."
                        : "Start this session to set per-session overrides, or change defaults in Agent Settings."
                )
                .cardFont(.detail)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }

            if let writeError, !writeError.isEmpty {
                Text(writeError)
                    .cardFont(.detail)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var fixedModelSelector: some View {
        let currentFixed = policy.sessionModelOverride?.fixedSpec
        let candidates = fixedCandidates
        let trimmedCustom = customModelInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let canApplyCustom = canEditSession
            && PCodeSessionAgents.isValidFixedModelSpec(trimmedCustom)
            && trimmedCustom != currentFixed

        return VStack(alignment: .leading, spacing: 6) {
            if !candidates.isEmpty {
                Menu {
                    ForEach(candidates, id: \.self) { spec in
                        Button {
                            applyModelOverride(.fixed(spec))
                        } label: {
                            if spec == currentFixed {
                                Label(spec, systemImage: "checkmark")
                            } else {
                                Text(spec)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text(currentFixed ?? "Choose worker model…")
                            .cardFont(.mono)
                            .foregroundStyle(currentFixed != nil ? Color.primary : Color.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: PCodeFloatingCard.rowRadius, style: .continuous)
                            .fill(cardStyle?.palette.field ?? Color.primary.opacity(0.06))
                    )
                    .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .disabled(!canEditSession)
            }

            if policy.allowedModels.isEmpty {
                HStack(spacing: 6) {
                    TextField("provider:model", text: $customModelInput)
                        .textFieldStyle(.roundedBorder)
                        .cardFont(.mono)
                        .disabled(!canEditSession)
                        .onSubmit {
                            if canApplyCustom {
                                applyModelOverride(.fixed(trimmedCustom))
                            }
                        }
                    Button("Set") {
                        applyModelOverride(.fixed(trimmedCustom))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!canApplyCustom)
                }
            } else if candidates.isEmpty {
                Text("No allowed worker models configured.")
                    .cardFont(.detail)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var usageCaption: String {
        if policy.sessionUsageOverride == nil {
            return "Inheriting \(policy.globalUsage.label) — \(policy.globalUsage.summary.lowercased())"
        }
        return policy.effectiveUsage.summary
    }

    private var modelCaption: String {
        switch policy.effectiveModel {
        case .same:
            let sessionModel = PCodeSessionAgents.shortModelName(session.state.model)
            if sessionModel.isEmpty {
                return "Workers use this session’s current model."
            }
            return "Workers use this session’s model (\(sessionModel))."
        case .auto:
            return "Uses implementation routing when available, falling back to same."
        case .fixed(let spec):
            return policy.sessionModelOverride == nil
                ? "Inheriting fixed worker model \(spec)."
                : "Fixed worker model: \(spec)."
        }
    }

    // MARK: - Footer

    private var footerSection: some View {
        HStack(spacing: 10) {
            if canOpenInspector && !agentsStore.agents.isEmpty {
                Button("Open Activity") {
                    onInspectAgent(nil)
                }
                .buttonStyle(.plain)
                .cardFont(.body, weight: .medium)
                .foregroundStyle(cardStyle?.palette.accent.color ?? Color.accentColor)
            }

            if canEditSession && policy.hasSessionOverride {
                Button(canOpenInspector && !agentsStore.agents.isEmpty ? "Reset" : "Reset to Inherit") {
                    resetOverrides()
                }
                .buttonStyle(.plain)
                .cardFont(.body)
                .foregroundStyle(.secondary)
                .help("Clear session usage and worker model overrides")
            }

            Spacer(minLength: 8)

            Button {
                onOpenSettings()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 10, weight: .medium))
                    Text("Agent Settings…")
                        .cardFont(.body)
                }
                .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Open global sub-agent settings")
        }
    }

    // MARK: - Bindings & Actions

    private var usageBinding: Binding<PCodeAgentUsageOverride> {
        Binding(
            get: { policy.usageOverride },
            set: { newValue in
                guard newValue != policy.usageOverride else { return }
                applyUsageOverride(newValue)
            }
        )
    }

    private var modelKindBinding: Binding<PCodeAgentModelChoiceKind> {
        Binding(
            get: { activeModelChoiceKind },
            set: { newKind in
                writeError = nil
                switch newKind {
                case .inherit:
                    pickingFixedModel = false
                    if policy.sessionModelOverride != nil {
                        applyModelOverride(.inherit)
                    }
                case .same:
                    pickingFixedModel = false
                    if policy.sessionModelOverride != .same {
                        applyModelOverride(.same)
                    }
                case .auto:
                    pickingFixedModel = false
                    if policy.sessionModelOverride != .auto {
                        applyModelOverride(.auto)
                    }
                case .fixed:
                    if policy.sessionModelOverride?.fixedSpec == nil {
                        pickingFixedModel = true
                        if customModelInput.isEmpty, let inheritedFixed = policy.globalModel.fixedSpec {
                            customModelInput = inheritedFixed
                        }
                    } else {
                        pickingFixedModel = false
                    }
                }
            }
        )
    }

    private func applyUsageOverride(_ override: PCodeAgentUsageOverride) {
        writeError = nil
        do {
            try PCodeSessionAgents.writeUsage(override, sessionDirectory: savedSessionDirectory)
            onPolicyDidChange()
        } catch {
            writeError = error.localizedDescription
        }
    }

    private func applyModelOverride(_ override: PCodeAgentModelOverride) {
        writeError = nil
        do {
            try PCodeSessionAgents.writeModel(
                override,
                allowedModels: policy.allowedModels,
                sessionDirectory: savedSessionDirectory
            )
            pickingFixedModel = false
            onPolicyDidChange()
        } catch {
            writeError = error.localizedDescription
        }
    }

    private func resetOverrides() {
        writeError = nil
        do {
            try PCodeSessionAgents.resetSessionOverrides(sessionDirectory: savedSessionDirectory)
            pickingFixedModel = false
            customModelInput = ""
            onPolicyDidChange()
        } catch {
            writeError = error.localizedDescription
        }
    }

    private func stopWorker(_ agent: PCodeInspectorAgentItem) {
        guard !inFlightWorkerIDs.contains(agent.id) else { return }
        if PCodeSessionAgents.canManageDirectly(agent, hostAttached: isHostAttached),
           let workerID = agent.workerID?.trimmingCharacters(in: .whitespacesAndNewlines)
        {
            sendDirectWorkerAction(for: agent, workerID: workerID, action: "stop", text: "")
        } else {
            onPrefillComposer(PCodeInspectorActivityView.stopActionPrompt(for: agent))
        }
    }

    private func submitSteer(for agent: PCodeInspectorAgentItem) {
        guard !inFlightWorkerIDs.contains(agent.id) else { return }
        let isWaiting = PCodeSessionAgents.isWaiting(agent)
        let body = (steerDrafts[agent.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if PCodeSessionAgents.canManageDirectly(agent, hostAttached: isHostAttached),
           let workerID = agent.workerID?.trimmingCharacters(in: .whitespacesAndNewlines)
        {
            guard !body.isEmpty else { return }
            let action = PCodeSessionAgents.workerSteerAction(for: agent)
            sendDirectWorkerAction(for: agent, workerID: workerID, action: action, text: body)
        } else {
            let prompt = isWaiting
                ? PCodeInspectorActivityView.answerActionPrompt(for: agent, body: body)
                : PCodeInspectorActivityView.messageActionPrompt(for: agent, body: body)
            steerDrafts[agent.id] = ""
            onPrefillComposer(prompt)
        }
    }

    private func sendDirectWorkerAction(
        for agent: PCodeInspectorAgentItem,
        workerID: String,
        action: String,
        text: String
    ) {
        inFlightWorkerIDs.insert(agent.id)
        workerFeedback.removeValue(forKey: agent.id)
        let token = UUID()
        PCodeHostControlRPC.manageWorker(
            action: action,
            workerID: workerID,
            text: text,
            sessionID: activeSessionID,
            hostID: session.hostID
        ) { result in
            inFlightWorkerIDs.remove(agent.id)
            switch result {
            case .success(let message):
                if action != "stop" {
                    let current = (steerDrafts[agent.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    if current == text {
                        steerDrafts[agent.id] = ""
                    }
                    if expandedSteerAgentID == agent.id {
                        expandedSteerAgentID = nil
                    }
                }
                workerFeedback[agent.id] = (token: token, text: message, isError: false)
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                    if workerFeedback[agent.id]?.token == token {
                        workerFeedback.removeValue(forKey: agent.id)
                    }
                }
            case .failure(let error):
                workerFeedback[agent.id] = (token: token, text: error.localizedDescription, isError: true)
            }
        }
    }
}
