import AppKit
import Foundation
import SwiftUI

// MARK: - Policy

/// Where a session's default worker model comes from (mirrors the Python core).
enum WorkerModelSource: Equatable, Sendable {
    /// Picked for this session (`<saved session dir>/agents.json`).
    case session
    /// The default for new sessions (global `agents.json`), where the session has no copy.
    case globalDefault
    /// Same as lead, with quota spill (`implementation-routing.json` mode `auto`) moving
    /// workers off a hot plan.
    case quotaSpill
    /// Same as lead.
    case lead
}

/// The workers a session, or the default for new ones, is set to.
struct WorkerChoice: Equatable, Sendable {
    var model: AgentWorkerModel = .same
    /// One of `AgentSettings.workerEffortLevels`.
    var effort = "default"
}

/// A session's default worker model and why.
struct EffectiveWorker: Equatable, Sendable {
    let spec: String
    let source: WorkerModelSource
}

/// Resolved global + session sub-agent policy snapshot for one session pane.
struct SessionAgentPolicySnapshot: Equatable, Sendable {
    let globalUsage: AgentUsageMode
    let sessionUsageOverride: AgentUsageMode?
    /// The session's workers: its own, else the default for new sessions.
    var workers = WorkerChoice()
    /// Whether the session's own file set them.
    var workersAreOwn = false
    let allowedModels: [String]
    let maxConcurrent: Int
    let tokenBudget: Int

    static let `default` = Self(
        globalUsage: AgentSettings.defaultUsage,
        sessionUsageOverride: nil,
        allowedModels: AgentSettings.defaultAllowedModels,
        maxConcurrent: AgentSettings.defaultMaxConcurrent,
        tokenBudget: AgentSettings.defaultTokenBudget
    )

    var effectiveUsage: AgentUsageMode {
        sessionUsageOverride ?? globalUsage
    }

    /// What new workers run on: the model picked, else quota spill (`spillRoute`, only ever
    /// non-nil in routing mode `auto`), else the lead.
    func effectiveWorker(lead rawLead: String, spillRoute: String? = nil) -> EffectiveWorker {
        let lead = rawLead.trimmingCharacters(in: .whitespacesAndNewlines)
        if case .fixed(let spec) = workers.model {
            return EffectiveWorker(spec: spec, source: workersAreOwn ? .session : .globalDefault)
        }
        if let spill = spillRoute?.trimmingCharacters(in: .whitespacesAndNewlines), !spill.isEmpty {
            return EffectiveWorker(spec: spill, source: .quotaSpill)
        }
        return EffectiveWorker(spec: lead, source: .lead)
    }

    /// This policy with workers just picked, which the host has yet to save.
    func with(_ workers: WorkerChoice?) -> Self {
        guard let workers else { return self }
        var next = self
        next.workers = workers
        next.workersAreOwn = true
        return next
    }

    static func resolve(globalRaw: [String: Any], sessionRaw: [String: Any]) -> Self {
        let global = AgentSettings(raw: globalRaw)
        let session = AgentSettings(raw: sessionRaw)
        // A model picked without an effort runs at its own, not at the default worker's.
        let own = session.hasExplicitModel
        let effort = own || sessionRaw[AgentSettings.Key.workerEffort] != nil
            ? session.workerEffort : global.workerEffort
        return Self(
            globalUsage: global.usage,
            sessionUsageOverride: session.hasExplicitUsage ? session.usage : nil,
            workers: WorkerChoice(model: own ? session.model : global.model, effort: effort),
            workersAreOwn: own,
            allowedModels: session.hasExplicitAllowedModels ? session.allowedModels : global.allowedModels,
            maxConcurrent: session.hasExplicitMaxConcurrent ? session.maxConcurrent : global.maxConcurrent,
            tokenBudget: session.hasExplicitTokenBudget ? session.tokenBudget : global.tokenBudget
        )
    }
}

// MARK: - Saved Session Directory

/// Resolves a session's actual saved directory on disk (`<sessions root>/<session_id>`),
/// never falling back to global config or the workspace checkout directory.
enum SavedSessionDirectory {
    static func resolve(
        reportedDirectory: String?,
        sessionID: String?,
        sessionsRoot: URL = SessionInfo.root,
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
        guard !SessionAttention.isSymlink(url) else { return false }
        var isDir: ObjCBool = false
        return fileManager.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }
}

/// Raw `agents.json` reader, injectable for deterministic tests (`nil` reads the global file).
struct SessionAgentSettingsIO {
    var read: (_ directory: URL?) -> [String: Any]

    static let live = Self(read: { directory in AgentSettings.read(directory: directory) })
}

/// Policy loading and worker-model presentation helpers shared by the composer and the Peek tray.
enum SessionAgents {
    /// Load global defaults and optional session overrides from `<saved session directory>/agents.json`.
    static func loadPolicy(
        sessionDirectory: URL?,
        io: SessionAgentSettingsIO = .live,
        fileManager: FileManager = .default
    ) -> SessionAgentPolicySnapshot {
        let globalRaw = io.read(nil)
        let sessionRaw: [String: Any]
        if let dir = sessionDirectory,
           SavedSessionDirectory.isExistingNonSymlinkDirectory(dir, fileManager: fileManager)
        {
            sessionRaw = io.read(dir)
        } else {
            sessionRaw = [:]
        }
        return SessionAgentPolicySnapshot.resolve(globalRaw: globalRaw, sessionRaw: sessionRaw)
    }

    /// The worker the model pill should show next to `lead`, or nil when workers simply run
    /// on the lead (or a model team already names its own worker).
    static func pillWorker(
        policy: SessionAgentPolicySnapshot,
        lead: String,
        team: ModelTeamInfo?,
        spillRoute: String?
    ) -> EffectiveWorker? {
        let trimmed = lead.trimmingCharacters(in: .whitespacesAndNewlines)
        guard team == nil, !trimmed.isEmpty else { return nil }
        let worker = policy.effectiveWorker(lead: trimmed, spillRoute: spillRoute)
        return worker.spec == trimmed ? nil : worker
    }

    /// Quota spill's current route for `lead`: nil unless routing is `auto` with a fresh decision.
    @MainActor
    static func spillRoute(lead: String, profileID: UUID?, routing: ImplementationRouting = .shared) -> String? {
        guard !lead.isEmpty else { return nil }
        return routing.workerRoute(for: lead, profileID: profileID ?? Profile.defaultID)
    }

    /// Where `worker` came from, for the model pill's tooltip.
    static func sourceDescription(_ worker: EffectiveWorker) -> String {
        switch worker.source {
        case .session:
            return "set for this session (\(ShortcutAction.modelHint) → Workers)"
        case .globalDefault:
            return "your default for new sessions"
        case .quotaSpill:
            return "Quota spill: the lead's plan is running hot"
        case .lead:
            return "same as the lead"
        }
    }

    static func isWaiting(_ agent: InspectorAgentItem) -> Bool {
        agent.status == .waiting || (agent.isActive && !(agent.pendingQuestion ?? "").isEmpty)
    }

    static func shortModelName(_ spec: String) -> String {
        let trimmed = spec.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let short = WorkerIdentity.shortName(trimmed)
        return short.isEmpty ? trimmed : short
    }

    static func didChangeAffects(notification: Notification, sessionDirectory: URL?) -> Bool {
        guard let changed = (notification.object as? URL)?.standardizedFileURL else { return true }
        if changed == AgentSettings.url().standardizedFileURL { return true }
        if let dir = sessionDirectory,
           changed == AgentSettings.url(directory: dir).standardizedFileURL
        {
            return true
        }
        return false
    }
}

// MARK: - Composer Pill Presentation

/// Display model for the composer toolbar's status-only Agents pill: shown only while workers run.
struct SessionAgentsPillDisplay: Equatable, Sendable {
    enum Tone: Equatable, Sendable {
        case waiting
        case active
    }

    let icon: String
    let label: String
    let tone: Tone
    let activeCount: Int
    let waitingCount: Int
    let tooltip: String
    let accessibilityLabel: String

    /// nil when no workers are active: the pill is hidden.
    static func make(activeCount: Int, waitingCount: Int = 0, interactive: Bool = true) -> Self? {
        let active = max(0, activeCount)
        guard active > 0 else { return nil }
        let waiting = min(active, max(0, waitingCount))
        let noun = active == 1 ? "agent" : "agents"
        let summary = waiting > 0
            ? "\(active) active sub-\(noun) (\(waiting) waiting for answer)"
            : "\(active) active sub-\(noun)"
        return Self(
            icon: waiting > 0 ? "questionmark.circle.fill" : "person.2.fill",
            label: "\(active) \(noun)",
            tone: waiting > 0 ? .waiting : .active,
            activeCount: active,
            waitingCount: waiting,
            tooltip: interactive ? "\(summary) — click to open Sub-agent Overview" : summary,
            accessibilityLabel: summary
        )
    }
}

/// The Agents pill's label.
struct SessionAgentsPillLabel: View {
    let display: SessionAgentsPillDisplay
    let accent: NSColor
    let isDark: Bool
    @Environment(\.pcodeStripDensity) private var density

    private var tint: Color {
        display.tone == .waiting ? .orange : Color(nsColor: accent)
    }

    /// In a tight row, running agents get the plain capsule the jobs count beside them has.
    private var quiet: Bool { density.hasOverflow && display.tone == .active }

    var body: some View {
        HStack(spacing: 3.5) {
            Image(systemName: display.icon)
                .font(.system(size: 9.5, weight: .semibold))
            Text(density.showsLabels ? display.label : "\(display.activeCount)")
                .font(.system(size: Typography.secondarySize, weight: .medium).monospacedDigit())
                .lineLimit(1)
        }
        .foregroundStyle(tint.opacity(display.tone == .waiting ? 0.95 : 0.92))
        .fixedSize(horizontal: true, vertical: false)
        .padding(.horizontal, 7)
        .padding(.vertical, density.hasOverflow ? 1.5 : 3.5)
        .background(
            Capsule(style: .continuous)
                .fill(quiet ? Color.primary.opacity(0.06) : tint.opacity(isDark ? 0.14 : 0.10)))
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(
                    quiet ? .clear : tint.opacity(display.tone == .waiting ? (isDark ? 0.48 : 0.42) : (isDark ? 0.36 : 0.30)),
                    lineWidth: 0.75)
        )
        .contentShape(Capsule())
    }
}
