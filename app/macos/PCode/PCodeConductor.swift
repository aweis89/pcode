import AppKit
import Combine
import Foundation
import SwiftUI

// MARK: - Global Conductor Configuration & Scope

/// Active scope selected in the Conductor header.
enum PCodeConductorScope: String {
    case all
    case currentProject
}

/// Persistent preferences and paths for the global Conductor agent.
///
/// Conductor keeps its own model (`conductor_model`) and reasoning effort (`conductor_effort`)
/// in `preferences.json` so changing them never mutates regular project session defaults.
/// Its host runs in a dedicated state directory (`~/.local/state/pcode/conductor`) and is
/// excluded from project sidebar folders and unread badges.
enum PCodeConductor {
    static let scopeDefaultsKey = "PCodeConductorScope"
    static let sessionIDDefaultsKey = "PCodeConductorSessionID"
    static let sessionIDsByProfileDefaultsKey = "PCodeConductorSessionIDsByProfile"
    static let windowAutosaveName = "PCodeConductorWindow"

    /// SF Symbol for Conductor itself (titlebar toggle, sidebar button, header badge).
    /// Kept distinct from the Browser assistant's `sparkles` icon so both read clearly in one bar.
    static let systemImage = "wand.and.stars"
    /// SF Symbol for every Summarize Inbox control, kept distinct from Conductor's own.
    static let summarizeInboxSystemImage = "text.badge.checkmark"
    /// One-line description shown in the empty state and Settings.
    static let summary =
        "Ask what your agents are up to, have sessions opened or started for you, "
        + "mark them read or done, and steer work across projects."
    /// Short form for tooltips.
    static let shortSummary = "ask about, open, start, and steer sessions"
    static let composerPlaceholder = "Ask about, open, or start sessions… (⇧↩ for newline)"

    /// Root state directory for all Conductor profiles (`~/.local/state/pcode/conductor`).
    static func baseDirectoryPath(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        let base = environment["XDG_STATE_HOME"]
            .flatMap { $0.isEmpty ? nil : ($0 as NSString).expandingTildeInPath }
            ?? (NSHomeDirectory() as NSString).appendingPathComponent(".local/state")
        let raw = (base as NSString).appendingPathComponent("pcode/conductor")
        return PCodePaths.normalize(raw)
    }

    /// Dedicated workspace directory for Conductor's host for `profileID` (never `~` or a project repo).
    ///
    /// Default profile uses `~/.local/state/pcode/conductor`; non-default profiles get isolated
    /// subdirectories under `profiles/<uuid>` so Conductor sessions and `/resume` history never cross profiles.
    static func directoryPath(
        profileID: UUID = PCodeProfile.defaultID,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        let base = baseDirectoryPath(environment: environment)
        guard profileID != PCodeProfile.defaultID else { return base }
        let raw = ((base as NSString).appendingPathComponent("profiles") as NSString)
            .appendingPathComponent(profileID.uuidString.lowercased())
        return PCodePaths.normalize(raw)
    }

    static func ensureDirectoryExists(
        profileID: UUID = PCodeProfile.defaultID,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        let path = directoryPath(profileID: profileID, environment: environment)
        try? FileManager.default.createDirectory(
            atPath: path,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        return path
    }

    /// Dedicated prompt draft directory for a Conductor profile so unsent drafts and Up/Down
    /// recall history stay isolated per profile and separate from regular coding sessions.
    static func draftsDirectoryURL(
        profileID: UUID = PCodeProfile.defaultID,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        URL(fileURLWithPath: directoryPath(profileID: profileID, environment: environment), isDirectory: true)
            .appendingPathComponent("drafts", isDirectory: true)
    }

    /// Canonical default Conductor root (`~/.local/state/pcode/conductor`), independent of any
    /// `XDG_STATE_HOME` override in the current process environment.
    private static func defaultBaseDirectoryPath() -> String {
        let raw = (NSHomeDirectory() as NSString).appendingPathComponent(".local/state/pcode/conductor")
        return PCodePaths.normalize(raw)
    }

    /// Extract the Conductor profile UUID from `path` when it points at (or inside)
    /// `<conductorDir>/profiles/<uuid>` or canonical `.../pcode/conductor/profiles/<uuid>`.
    static func profileID(
        forWorkspace path: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> UUID? {
        let normalized = PCodePaths.normalize(path)
        guard !normalized.isEmpty else { return nil }
        let conductorDir = baseDirectoryPath(environment: environment)
        let profilesPrefix = conductorDir + "/profiles/"
        if normalized.hasPrefix(profilesPrefix) {
            let rest = normalized.dropFirst(profilesPrefix.count)
            if let first = rest.split(separator: "/", maxSplits: 1).first,
               let uuid = UUID(uuidString: String(first))
            {
                return uuid
            }
        }
        let parts = normalized.split(separator: "/")
        if parts.count >= 4 {
            for index in 0...(parts.count - 4) {
                if parts[index] == "pcode",
                   parts[index + 1] == "conductor",
                   parts[index + 2] == "profiles",
                   let uuid = UUID(uuidString: String(parts[index + 3]))
                {
                    return uuid
                }
            }
        }
        return nil
    }

    /// True when `path` belongs to any Conductor profile's state directory (the active
    /// `baseDirectoryPath`, canonical `~/.local/state/pcode/conductor`, any alternate
    /// `XDG_STATE_HOME` default-profile `.../pcode/conductor`, or any canonical
    /// `.../pcode/conductor/profiles/<uuid>` directory).
    static func isConductorWorkspace(
        _ path: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        let normalized = PCodePaths.normalize(path)
        guard !normalized.isEmpty else { return false }
        let conductorDir = baseDirectoryPath(environment: environment)
        if normalized == conductorDir || normalized.hasPrefix(conductorDir + "/") {
            return true
        }
        let defaultDir = defaultBaseDirectoryPath()
        if normalized == defaultDir || normalized.hasPrefix(defaultDir + "/") {
            return true
        }
        if normalized.hasSuffix("/pcode/conductor") {
            return true
        }
        return profileID(forWorkspace: normalized, environment: environment) != nil
    }

    static func isConductorSession(
        _ info: PCodeSessionInfo,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        isConductorWorkspace(info.workspace, environment: environment)
            || isConductorWorkspace(info.normalizedProjectPath, environment: environment)
    }

    /// Friendly display name for a Conductor workspace path (never a raw profile UUID):
    /// `"Conductor (<profileName>)"` when a profile name resolves, else `"Conductor"`,
    /// or `nil` for non-Conductor workspaces.
    static func displayName(
        forWorkspace path: String,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        profileName: (UUID) -> String? = { _ in nil }
    ) -> String? {
        let normalized = PCodePaths.normalize(path)
        guard !normalized.isEmpty else { return nil }
        if let profileID = profileID(forWorkspace: normalized, environment: environment) {
            if let rawName = profileName(profileID) {
                let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return "Conductor (\(trimmed))"
                }
            }
            return "Conductor"
        }
        if isConductorWorkspace(normalized, environment: environment) {
            return "Conductor"
        }
        return nil
    }

    static func loadModel(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        let prefs = PCodePreferences.load(environment: environment)
        if let configured = prefs["conductor_model"] as? String {
            let trimmed = configured.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return ""
    }

    static func saveModel(
        _ model: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        PCodePreferences.set(
            "conductor_model",
            value: trimmed.isEmpty ? "" : trimmed,
            environment: environment
        )
    }

    static func loadEffort(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        let prefs = PCodePreferences.load(environment: environment)
        if let raw = prefs["conductor_effort"] as? String {
            let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if PCodeComposerSession.effortLevels.contains(normalized) {
                return normalized
            }
        }
        return "default"
    }

    static func saveEffort(
        _ effort: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        let normalized = effort.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let value = PCodeComposerSession.effortLevels.contains(normalized) ? normalized : "default"
        PCodePreferences.set("conductor_effort", value: value, environment: environment)
    }

    static func loadProfileID(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> UUID {
        let prefs = PCodePreferences.load(environment: environment)
        if let raw = prefs["conductor_profile"] as? String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if let uuid = UUID(uuidString: trimmed) {
                return uuid
            }
        }
        return PCodeProfile.defaultID
    }

    static func saveProfileID(
        _ profileID: UUID,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        let value = profileID == PCodeProfile.defaultID ? "" : profileID.uuidString
        PCodePreferences.set("conductor_profile", value: value, environment: environment)
    }

    static func loadScope(defaults: UserDefaults = .standard) -> PCodeConductorScope {
        defaults.string(forKey: scopeDefaultsKey)
            .flatMap(PCodeConductorScope.init(rawValue:)) ?? .all
    }

    static func saveScope(_ scope: PCodeConductorScope, defaults: UserDefaults = .standard) {
        defaults.set(scope.rawValue, forKey: scopeDefaultsKey)
    }

    private static func profileSessionKey(_ profileID: UUID) -> String {
        profileID.uuidString.uppercased()
    }

    static func loadSessionID(
        forProfile profileID: UUID = PCodeProfile.defaultID,
        defaults: UserDefaults = .standard
    ) -> String? {
        let key = profileSessionKey(profileID)
        if let map = defaults.dictionary(forKey: sessionIDsByProfileDefaultsKey) as? [String: String] {
            let raw = (map[key] ?? map.first(where: { $0.key.caseInsensitiveCompare(key) == .orderedSame })?.value)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let raw, !raw.isEmpty, PCode.valid(raw, length: 1...64) {
                return raw
            }
            return nil
        }
        // Legacy single-session key only applies to the Default profile before migration.
        guard profileID == PCodeProfile.defaultID else { return nil }
        let raw = defaults.string(forKey: sessionIDDefaultsKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let raw, !raw.isEmpty, PCode.valid(raw, length: 1...64) else { return nil }
        return raw
    }

    static func saveSessionID(
        _ sessionID: String?,
        forProfile profileID: UUID = PCodeProfile.defaultID,
        defaults: UserDefaults = .standard
    ) {
        var map: [String: String]
        if let existing = defaults.dictionary(forKey: sessionIDsByProfileDefaultsKey) as? [String: String] {
            map = existing
        } else {
            map = [:]
            // Preserve a legacy Default session when migrating on first per-profile write.
            if profileID != PCodeProfile.defaultID,
               let legacy = defaults.string(forKey: sessionIDDefaultsKey)?
                   .trimmingCharacters(in: .whitespacesAndNewlines),
               !legacy.isEmpty, PCode.valid(legacy, length: 1...64)
            {
                map[profileSessionKey(PCodeProfile.defaultID)] = legacy
            }
        }
        let key = profileSessionKey(profileID)
        for existingKey in Array(map.keys) where existingKey.caseInsensitiveCompare(key) == .orderedSame {
            map.removeValue(forKey: existingKey)
        }
        let cleaned = sessionID?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let cleaned, !cleaned.isEmpty, PCode.valid(cleaned, length: 1...64) {
            map[key] = cleaned
        }
        defaults.set(map, forKey: sessionIDsByProfileDefaultsKey)
        if profileID == PCodeProfile.defaultID {
            if let cleaned, !cleaned.isEmpty, PCode.valid(cleaned, length: 1...64) {
                defaults.set(cleaned, forKey: sessionIDDefaultsKey)
            } else {
                defaults.removeObject(forKey: sessionIDDefaultsKey)
            }
        }
    }

    /// Remove persisted Conductor session pointer and state directory for a deleted profile.
    static func removeProfileData(
        _ profileID: UUID,
        defaults: UserDefaults = .standard,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        guard profileID != PCodeProfile.defaultID else { return }
        saveSessionID(nil, forProfile: profileID, defaults: defaults)
        let dir = directoryPath(profileID: profileID, environment: environment)
        try? FileManager.default.removeItem(atPath: dir)
    }

    /// Build the initial seed for Conductor's composer using its independent model and effort.
    static func makeSeed(
        profileID: UUID = PCodeProfile.defaultID,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> PCodeSessionSeed {
        let dir = ensureDirectoryExists(profileID: profileID, environment: environment)
        var seed = PCodeSessionSeed.load(directory: dir, projectPath: nil)
        // Conductor keeps its own single model; teams are for project sessions.
        seed.team = nil
        let ownModel = loadModel(environment: environment)
        if !ownModel.isEmpty {
            seed.model = ownModel
        }
        let ownEffort = loadEffort(environment: environment)
        if PCodeSessionSeed.supportsEffort(model: seed.model) {
            seed.effort = ownEffort
        } else {
            seed.effort = "n/a"
        }
        seed.sandbox = PCodeSandboxState()
        seed.mcp = PCodeMCPState()
        seed.context = ""
        return seed
    }

    /// Filter project groups to those whose resolved profile matches `profileID`.
    static func filterProjects(
        _ groups: [PCodeProjectGroup],
        forProfile profileID: UUID,
        config: PCodeProfilesConfig
    ) -> [PCodeProjectGroup] {
        let targetID = config.profile(id: profileID)?.id ?? PCodeProfile.defaultID
        return groups.filter { config.resolve(forPath: $0.path).profile.id == targetID }
    }

    /// Filter project groups using `profileStore`'s cached profile resolutions.
    @MainActor
    static func filterProjects(
        _ groups: [PCodeProjectGroup],
        forProfile profileID: UUID,
        profileStore: PCodeProfileStore
    ) -> [PCodeProjectGroup] {
        let targetID = profileStore.profile(id: profileID)?.id ?? PCodeProfile.defaultID
        return groups.filter { profileStore.profile(forProject: $0.path).id == targetID }
    }

    /// Choose the project currently displayed in the main window:
    /// open Board's project when the Board is visible, otherwise the selected session pane's project.
    static func resolveActiveWindowProject(
        showingBoard: Bool,
        boardPath: String?,
        selectedPanePath: String?
    ) -> String? {
        if showingBoard, let boardPath, !boardPath.isEmpty {
            return PCodePaths.normalize(boardPath)
        }
        if let selectedPanePath, !selectedPanePath.isEmpty {
            return PCodePaths.normalize(selectedPanePath)
        }
        return nil
    }

    struct GlobalOpenTarget: Equatable {
        /// Profile ID Conductor should use when opened globally.
        let profileID: UUID
        /// Whether Conductor should reset to `.all` (dropping any project pin): the global
        /// toggle opens a Conductor that is not scoped to any project.
        let scopeToAllProjects: Bool
    }

    /// Decide how Conductor opens from the global toggle/button (`⌥⌘K` / titlebar).
    ///
    /// When Conductor is idle it opens scoped to all projects, and if the main window has an
    /// active project (open Board or selected pane) it follows that project's profile. While a
    /// turn is running in Conductor, keep the current profile (falling back to Default only if
    /// deleted) and scope intact instead of changing an in-flight turn's context.
    static func resolveGlobalOpenTarget(
        currentProfileID: UUID,
        activeWindowProjectPath: String?,
        isConductorRunning: Bool,
        config: PCodeProfilesConfig
    ) -> GlobalOpenTarget {
        let fallbackProfileID = config.profile(id: currentProfileID)?.id ?? PCodeProfile.defaultID
        guard !isConductorRunning else {
            return GlobalOpenTarget(profileID: fallbackProfileID, scopeToAllProjects: false)
        }
        guard let activePath = activeWindowProjectPath, !activePath.isEmpty else {
            return GlobalOpenTarget(profileID: fallbackProfileID, scopeToAllProjects: true)
        }
        let targetProfileID = config.resolve(forPath: activePath).profile.id
        return GlobalOpenTarget(profileID: targetProfileID, scopeToAllProjects: true)
    }

    /// Resolve the Conductor scope after switching to `targetProfileID`.
    /// Keeps `.currentProject` only when the main window's active project belongs to the new profile.
    static func resolveScopeAfterProfileSwitch(
        currentScope: PCodeConductorScope,
        activeWindowProjectPath: String?,
        targetProfileID: UUID,
        config: PCodeProfilesConfig
    ) -> PCodeConductorScope {
        guard currentScope == .currentProject else { return currentScope }
        guard let activeWindowProjectPath, !activeWindowProjectPath.isEmpty else { return .all }
        return config.resolve(forPath: activeWindowProjectPath).profile.id == targetProfileID
            ? .currentProject
            : .all
    }

    /// Choose the active project path within a profile's eligible projects:
    /// explicit dropdown choice > open board > selected pane > first eligible project.
    static func resolveFocusedProject(
        eligible: [PCodeProjectGroup],
        explicitPath: String?,
        selectedPanePath: String?,
        boardPath: String?
    ) -> String? {
        let eligiblePaths = Set(eligible.map(\.path))
        if let explicitPath, !explicitPath.isEmpty {
            let norm = PCodePaths.normalize(explicitPath)
            if eligiblePaths.contains(norm) { return norm }
        }
        if let boardPath, !boardPath.isEmpty {
            let norm = PCodePaths.normalize(boardPath)
            if eligiblePaths.contains(norm) { return norm }
        }
        if let selectedPanePath, !selectedPanePath.isEmpty {
            let norm = PCodePaths.normalize(selectedPanePath)
            if eligiblePaths.contains(norm) { return norm }
        }
        return eligible.first?.path
    }

    /// Standard Inbox triage prompt sent by "Summarize Inbox" buttons in the Board and Conductor.
    static func summarizeInboxPrompt(projectName: String? = nil) -> String {
        let scopePhrase: String
        if let name = projectName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            scopePhrase = "for \(name)"
        } else {
            scopePhrase = "across my projects"
        }
        return "Summarize my Inbox \(scopePhrase) and tell me which sessions are actually done vs still need me. "
            + "Start with `list_workspace_sessions`, inspect any explicit `attention` flags, failed turns, and unread or open idle sessions using `read_session` (use parallel read-only workers if there are more than 3; only use a read-only `ask_host` if a session's last turn is ambiguous about whether its code/git/PR work finished). "
            + "Group the report into: (1) Needs you (questions, blockers, failures), (2) Not actually done (unfinished work or missed repo rules), and (3) Ready to mark read/done (genuinely completed). "
            + "Keep each item to 1-2 lines and offer to mark the done ones read/done or nudge any unfinished ones."
    }
}

// MARK: - Adaptive Side-Card Layout Geometry

/// Sizing rules for the docked Conductor side card, mirroring `PCodeBtwSideChatLayout`:
/// sits side-by-side on the right when `detailPane` is wide enough (keeping sessions
/// visible and interactive on the left), and falls back to a floating right-aligned card
/// with a light scrim on narrower windows.
enum PCodeConductorLayout {
    static let splitThreshold: CGFloat = 820
    static let minMainWidth: CGFloat = 440
    static let minCardWidth: CGFloat = 340
    static let maxCardWidth: CGFloat = 640
    static let defaultFraction: CGFloat = 0.42
    static let maxSplitFraction: CGFloat = 0.55
    static let maxOverlayFraction: CGFloat = 0.80
    static let trailingInset: CGFloat = 12
    /// Matches the Peek card so both cards share top and bottom edges side by side.
    static let verticalTopInset: CGFloat = PCodePeekOverlay.cardVerticalInset
    static let verticalBottomInset: CGFloat = PCodePeekOverlay.cardVerticalInset
    static let splitGap: CGFloat = 6
    static let fractionDefaultsKey = "PCodeConductorWidthFraction"

    static func shouldUseOverlay(totalWidth: CGFloat) -> Bool {
        totalWidth < splitThreshold
    }

    static func cardWidth(
        in totalWidth: CGFloat,
        fraction: CGFloat,
        isOverlay: Bool
    ) -> CGFloat {
        let usable = max(200, totalWidth - trailingInset - 12)
        let floor = min(usable, minCardWidth)
        if isOverlay {
            let ceiling = max(floor, min(maxCardWidth, totalWidth * maxOverlayFraction))
            return min(ceiling, max(floor, totalWidth * fraction))
        }
        let maxByMain = max(floor, totalWidth - minMainWidth - trailingInset - splitGap)
        let ceiling = max(floor, min(maxCardWidth, min(maxByMain, totalWidth * maxSplitFraction)))
        return min(ceiling, max(floor, totalWidth * fraction))
    }

    /// Width reserved beside the active session pane in side-by-side mode.
    static func reservedSplitWidth(cardWidth: CGFloat) -> CGFloat {
        cardWidth + trailingInset + splitGap
    }

    /// Clamp a dragged width fraction to the card's actual rendered `[min, max]` bounds so
    /// dragging past `maxCardWidth` on wide displays never creates a dead zone.
    static func clampedDragFraction(
        proposed: CGFloat,
        in totalWidth: CGFloat,
        isOverlay: Bool
    ) -> CGFloat {
        guard totalWidth > 0 else { return defaultFraction }
        let renderedWidth = cardWidth(in: totalWidth, fraction: proposed, isOverlay: isOverlay)
        return min(maxOverlayFraction, max(0.1, renderedWidth / totalWidth))
    }

    static func loadFraction(defaults: UserDefaults = .standard) -> CGFloat {
        let raw = defaults.double(forKey: fractionDefaultsKey)
        guard raw > 0.1 else { return defaultFraction }
        return min(maxOverlayFraction, max(0.2, CGFloat(raw)))
    }

    static func saveFraction(_ fraction: CGFloat, defaults: UserDefaults = .standard) {
        let clamped = min(maxOverlayFraction, max(0.2, fraction))
        defaults.set(Double(clamped), forKey: fractionDefaultsKey)
    }
}

/// Pure Escape-dismissal policy for docked Conductor so split vs narrow overlay rules
/// and sibling modal/focus guards can be verified directly in unit tests.
enum PCodeConductorEscapePolicy {
    static func shouldDismiss(
        showingConductor: Bool,
        isPoppedOut: Bool,
        isOverlay: Bool,
        requireConductorFocus: Bool,
        isConductorFocused: Bool,
        hasMarkedText: Bool = false,
        hasAttachedSheetOrChildWindow: Bool = false,
        hasBlockingWorkspaceOverlay: Bool = false,
        hasActiveConductorPopoverOrMenu: Bool = false,
        hasFindBarOrTranscriptSelection: Bool = false
    ) -> Bool {
        guard showingConductor, !isPoppedOut else { return false }
        if hasMarkedText
            || hasAttachedSheetOrChildWindow
            || hasBlockingWorkspaceOverlay
            || hasActiveConductorPopoverOrMenu
            || hasFindBarOrTranscriptSelection
        {
            return false
        }
        if requireConductorFocus && !isOverlay && !isConductorFocused {
            return false
        }
        return true
    }
}

/// Docked Conductor and a pane's `/btw` side card share the right edge, so only one shows:
/// opening the side card yourself on the visible pane closes docked Conductor, while an
/// auto-opened answer (or a hidden pane's open) waits unread on the Side pill rather than
/// pulling Conductor away or marking the answer read unseen.
enum PCodeConductorBtwPolicy {
    enum Decision: Equatable {
        case open
        case dismissConductorThenOpen
        case skip
    }

    static func decision(conductorDocked: Bool, paneVisible: Bool, explicit: Bool) -> Decision {
        guard conductorDocked else { return .open }
        return (paneVisible && explicit) ? .dismissConductorThenOpen : .skip
    }
}

// MARK: - Live Fleet Summary

/// Live session counts across the workspace (matches what the sidebar renders).
struct PCodeConductorFleetSummary: Equatable {
    let unread: Int
    let running: Int
    let waiting: Int
    let attention: Int
    let failed: Int
    /// Unique sessions in Inbox (unread, waiting/attention, or failed) without double-counting.
    let inboxCount: Int
    let totalProjects: Int

    var needsAttention: Int { waiting + failed }

    @MainActor
    static func capture(
        from workspace: PCodeWorkspace,
        projectPath: String? = nil,
        profileStore: PCodeProfileStore = .shared
    ) -> PCodeConductorFleetSummary {
        capture(
            from: workspace,
            groups: workspace.conductorProjectGroups(profileStore: profileStore),
            projectPath: projectPath
        )
    }

    /// Counts over already-built Conductor project `groups` (see `PCodeConductorScopeSnapshot`).
    @MainActor
    static func capture(
        from workspace: PCodeWorkspace,
        groups: [PCodeProjectGroup],
        projectPath: String? = nil
    ) -> PCodeConductorFleetSummary {
        let filterPath = projectPath.map(PCodePaths.normalize)
        var seen = Set<String>()
        var unread = 0
        var running = 0
        var waiting = 0
        var attention = 0
        var failed = 0
        var inboxCount = 0

        for group in groups {
            if let filterPath, !filterPath.isEmpty, group.path != filterPath {
                continue
            }
            for row in group.visualRows {
                guard seen.insert(row.key).inserted else { continue }
                let rowUnread = workspace.isUnread(row)
                if rowUnread { unread += 1 }
                if workspace.attention(for: row.sessionID) != nil { attention += 1 }
                let activity = workspace.statusResolution(for: row).activity
                switch activity {
                case .running: running += 1
                case .waiting: waiting += 1
                case .failed: failed += 1
                case .idle: break
                }
                if rowUnread || activity == .waiting || activity == .failed {
                    inboxCount += 1
                }
            }
        }
        return PCodeConductorFleetSummary(
            unread: unread,
            running: running,
            waiting: waiting,
            attention: attention,
            failed: failed,
            inboxCount: inboxCount,
            totalProjects: groups.count
        )
    }
}

/// What Conductor's header, fleet sub-bar and empty state show about its scope,
/// derived from one `conductorProjectGroups` build. Each build regroups and
/// re-sorts the whole sidebar, and these views re-evaluate on every workspace
/// change, so they take one snapshot per body instead of asking for the
/// focused project, its name and the fleet counts separately.
struct PCodeConductorScopeSnapshot {
    /// Sidebar project groups in Conductor's active profile.
    let projects: [PCodeProjectGroup]
    let focusedProjectPath: String?
    let focusedProjectName: String?
    /// Scope is `.currentProject` (it still falls back to all projects with no focused project).
    let isProjectScope: Bool
    /// Fleet counts within `scopedProjectPath` (all projects when nil).
    let fleet: PCodeConductorFleetSummary

    var scopedProjectPath: String? { isProjectScope ? focusedProjectPath : nil }
    var scopedProjectName: String? { isProjectScope ? focusedProjectName : nil }
}

// MARK: - Workspace Control RPC Bridge

/// Narrow workspace surface used by Conductor session RPC actions (`list_sessions`,
/// `mark_read`, `mark_done`), enabling direct regression tests without a full `Ghostty.App`.
@MainActor
protocol PCodeConductorSessionStore: AnyObject {
    var conductorProjectGroups: [PCodeProjectGroup] { get }
    var unseenIDs: Set<String> { get }
    func isUnread(_ row: PCodeSidebarRow) -> Bool
    func setUnread(_ unread: Bool, row: PCodeSidebarRow)
    func tasks(for projectPath: String) -> [PCodeTask]
    func setTaskDone(_ done: Bool, id: String, projectPath: String)
    func statusResolution(for row: PCodeSidebarRow) -> PCodeSidebarStatus.Resolution
    func close(_ pane: PCodeSessionPane, stopHost: Bool)
    func info(for pane: PCodeSessionPane) -> PCodeSessionInfo?
    func displayTitle(for pane: PCodeSessionPane) -> String
    func isStarred(_ sessionID: String?) -> Bool
    func attention(for sessionID: String?) -> PCodeSessionAttention?
}

extension PCodeWorkspace: PCodeConductorSessionStore {
    func tasks(for projectPath: String) -> [PCodeTask] { resources.taskBoard.tasks(for: projectPath) }
    var unseenIDs: Set<String> { resources.readState.unseenIDs }
    func attention(for sessionID: String?) -> PCodeSessionAttention? { resources.attention.event(for: sessionID) }
}

/// Handles `workspace_action` requests sent by the Conductor host over `PCodeHostRPCClient`.
///
/// Only Conductor's own `PCodeComposerSession` wires `onWorkspaceAction`, so coding sessions
/// cannot query or mutate `PCodeWorkspace` through this channel.
enum PCodeConductorWorkspaceRPC {
    @MainActor
    static func handle(
        action: String,
        params: [String: Any],
        workspace: PCodeWorkspace
    ) -> [String: Any] {
        switch action {
        case "list_sessions":
            return listSessions(params: params, workspace: workspace)
        case "get_context":
            return getContext(workspace: workspace)
        case "list_tasks":
            return listTasks(params: params, workspace: workspace)
        case "mark_read":
            return markRead(params: params, workspace: workspace)
        case "mark_done":
            return markDone(params: params, workspace: workspace)
        case "star_sessions":
            return starSessions(params: params, workspace: workspace)
        case "close_panes":
            return closePanes(params: params, workspace: workspace)
        case "open_session":
            return openSession(params: params, workspace: workspace)
        case "open_host":
            return openHost(params: params, workspace: workspace)
        case "update_task":
            return updateTask(params: params, workspace: workspace)
        case "add_project":
            return addProject(params: params, workspace: workspace)
        default:
            return ["ok": false, "error": "Unknown workspace action: \(action)"]
        }
    }

    @MainActor
    static func contextPayload(
        for workspace: PCodeWorkspace,
        profileStore: PCodeProfileStore = .shared
    ) -> [String: Any] {
        let profileID = workspace.effectiveConductorProfileID(profileStore: profileStore)
        let profileName = profileStore.profile(id: profileID)?.name ?? PCodeProfile.defaultProfile.name
        let focusedProjectPath = workspace.conductorFocusedProjectPath(profileStore: profileStore) ?? ""
        let focusedProjectName = workspace.conductorFocusedProjectName(profileStore: profileStore) ?? ""
        let scopedProjectPath = (workspace.conductor.scope == .currentProject && !focusedProjectPath.isEmpty)
            ? focusedProjectPath
            : nil
        let fleet = PCodeConductorFleetSummary.capture(
            from: workspace,
            projectPath: scopedProjectPath,
            profileStore: profileStore
        )
        let selectedPane: PCodeSessionPane? = workspace.selectedPane.flatMap { pane in
            let paneProject = workspace.projectPath(for: pane)
            guard profileStore.profile(forProject: paneProject).id == profileID else { return nil }
            return pane
        }
        let selectedSessionID = selectedPane?.sessionID ?? ""
        let selectedTitle = selectedPane.map { workspace.displayTitle(for: $0) } ?? ""
        return [
            "profile_id": profileID.uuidString,
            "profile_name": profileName,
            "scope": scopedProjectPath != nil ? "project" : "all",
            "project_path": focusedProjectPath,
            "project_name": focusedProjectName,
            "selected_session_id": selectedSessionID,
            "selected_session_title": selectedTitle,
            "unread_count": fleet.unread,
            "running_count": fleet.running,
            "waiting_count": fleet.waiting,
            "attention_count": fleet.attention,
            "failed_count": fleet.failed,
        ]
    }

    // MARK: Actions

    /// Adds a project folder to the sidebar (`create_project`), like File > Add Project.
    @MainActor
    private static func addProject(
        params: [String: Any],
        workspace: PCodeWorkspace
    ) -> [String: Any] {
        let raw = ((params["path"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.hasPrefix("/") else {
            return ["ok": false, "error": "add_project needs an absolute directory path."]
        }
        let path = PCodePaths.normalize(raw)
        guard workspace.addFolder(path) else {
            return ["ok": false, "error": "Not a directory: \(path)"]
        }
        let name = workspace.conductorProjectGroups.first { $0.path == path }?.name
            ?? URL(fileURLWithPath: path).lastPathComponent
        return ["ok": true, "path": path, "name": name]
    }

    @MainActor
    private static func getContext(workspace: PCodeWorkspace) -> [String: Any] {
        var payload = contextPayload(for: workspace)
        let projects: [[String: Any]] = workspace.conductorProjectGroups.map { group in
            [
                "name": group.name,
                "path": group.path,
                "unread_count": group.unreadCount(workspace.resources.readState.unseenIDs),
                "session_count": group.visualRows.count,
            ]
        }
        payload["ok"] = true
        payload["projects"] = projects
        return payload
    }

    @MainActor
    static func listSessions(
        params: [String: Any],
        workspace: any PCodeConductorSessionStore
    ) -> [String: Any] {
        let exactProjectPath = ((params["project_path"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let exactNormPath = exactProjectPath.isEmpty ? "" : PCodePaths.normalize(exactProjectPath)
        let projectFilter = ((params["project"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let unreadOnly = (params["unread_only"] as? Bool) ?? false
        let stateFilter = ((params["state"] as? String) ?? "all").lowercased()
        let includeRecent = (params["include_recent"] as? Bool) ?? true

        var sessions: [[String: Any]] = []
        var seen = Set<String>()

        for group in workspace.conductorProjectGroups {
            if !exactNormPath.isEmpty {
                if group.path != exactNormPath { continue }
            } else if !projectFilter.isEmpty {
                let matchesProject = group.name.lowercased().contains(projectFilter)
                    || group.path.lowercased().contains(projectFilter)
                if !matchesProject { continue }
            }
            let projectTasks = workspace.tasks(for: group.path).filter { !$0.archived }
            let tasksBySession = Dictionary(grouping: projectTasks.filter { !$0.sessionID.isEmpty }, by: \.sessionID)

            for row in group.visualRows {
                if !includeRecent, case .recent = row { continue }
                guard seen.insert(row.key).inserted else { continue }
                let unread = workspace.isUnread(row)
                if unreadOnly && !unread { continue }

                let resolution = workspace.statusResolution(for: row)
                let activityName = Self.activityName(resolution.activity)
                if stateFilter != "all" && stateFilter != activityName { continue }

                let sid = row.sessionID ?? ""
                let linkedTasks = sid.isEmpty ? [] : (tasksBySession[sid] ?? [])
                let entry = serializeRow(
                    row,
                    group: group,
                    resolution: resolution,
                    unread: unread,
                    linkedTasks: linkedTasks,
                    workspace: workspace
                )
                sessions.append(entry)
            }
        }

        return [
            "ok": true,
            "count": sessions.count,
            "sessions": sessions,
        ]
    }

    @MainActor
    private static func listTasks(
        params: [String: Any],
        workspace: PCodeWorkspace
    ) -> [String: Any] {
        let exactProjectPath = ((params["project_path"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let exactNormPath = exactProjectPath.isEmpty ? "" : PCodePaths.normalize(exactProjectPath)
        let projectFilter = ((params["project"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let includeDone = (params["include_done"] as? Bool) ?? false

        var result: [[String: Any]] = []
        for group in workspace.conductorProjectGroups {
            if !exactNormPath.isEmpty {
                if group.path != exactNormPath { continue }
            } else if !projectFilter.isEmpty {
                let matches = group.name.lowercased().contains(projectFilter)
                    || group.path.lowercased().contains(projectFilter)
                if !matches { continue }
            }
            let tasks = workspace.tasks(for: group.path)
            for task in tasks where !task.archived && (includeDone || !task.done) {
                result.append(serializeTask(task, projectName: group.name, projectPath: group.path))
            }
        }
        return [
            "ok": true,
            "count": result.count,
            "tasks": result,
        ]
    }

    @MainActor
    static func markRead(
        params: [String: Any],
        workspace: any PCodeConductorSessionStore
    ) -> [String: Any] {
        let selectors = (params["session_ids"] as? [String]) ?? []
        let applyAll = (params["all"] as? Bool) ?? false
        let exactProjectPath = ((params["project_path"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let exactNormPath = exactProjectPath.isEmpty ? "" : PCodePaths.normalize(exactProjectPath)
        let projectFilter = ((params["project"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let markUnread = (params["unread"] as? Bool) ?? false

        var updated: [[String: Any]] = []
        var notFound: [String] = []

        if applyAll {
            var seen = Set<String>()
            for group in workspace.conductorProjectGroups {
                if !exactNormPath.isEmpty {
                    if group.path != exactNormPath { continue }
                } else if !projectFilter.isEmpty {
                    let matches = group.name.lowercased().contains(projectFilter)
                        || group.path.lowercased().contains(projectFilter)
                    if !matches { continue }
                }
                for row in group.visualRows where seen.insert(row.key).inserted {
                    let sid = row.sessionID ?? ""
                    let isCurrentlyUnread = workspace.isUnread(row) || (!sid.isEmpty && workspace.unseenIDs.contains(sid))
                    guard isCurrentlyUnread != markUnread else { continue }
                    workspace.setUnread(markUnread, row: row)
                    updated.append([
                        "session_id": row.sessionID ?? row.key,
                        "project": group.name,
                        "unread": markUnread,
                    ])
                }
            }
        } else {
            for raw in selectors {
                let selector = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !selector.isEmpty else { continue }
                if let match = resolveRow(selector: selector, in: workspace) {
                    workspace.setUnread(markUnread, row: match.row)
                    updated.append([
                        "session_id": match.row.sessionID ?? match.row.key,
                        "project": match.group.name,
                        "unread": markUnread,
                    ])
                } else {
                    notFound.append(selector)
                }
            }
        }

        return [
            "ok": true,
            "updated_count": updated.count,
            "updated": updated,
            "not_found": notFound,
        ]
    }

    @MainActor
    static func markDone(
        params: [String: Any],
        workspace: any PCodeConductorSessionStore
    ) -> [String: Any] {
        let selectors = (params["session_ids"] as? [String]) ?? []
        let done = (params["done"] as? Bool) ?? true
        let markRead = (params["mark_read"] as? Bool) ?? true
        let closePane = (params["close_pane"] as? Bool) ?? false

        var updatedTasks: [[String: Any]] = []
        var markedRead: [String] = []
        var closedPanes: [String] = []
        var noLinkedTask: [String] = []
        var notFound: [String] = []

        for raw in selectors {
            let selector = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !selector.isEmpty else { continue }
            guard let match = resolveRow(selector: selector, in: workspace) else {
                notFound.append(selector)
                continue
            }
            let sid = match.row.sessionID ?? ""
            var linkedCount = 0
            if !sid.isEmpty {
                let tasks = workspace.tasks(for: match.group.path).filter { !$0.archived && $0.sessionID == sid }
                for task in tasks {
                    workspace.setTaskDone(done, id: task.id, projectPath: match.group.path)
                    updatedTasks.append([
                        "task_id": task.id,
                        "title": task.title,
                        "session_id": sid,
                        "project": match.group.name,
                        "done": done,
                    ])
                    linkedCount += 1
                }
                if linkedCount == 0 {
                    noLinkedTask.append(sid)
                }
            }
            if done && markRead {
                let wasUnread = workspace.isUnread(match.row) || (!sid.isEmpty && workspace.unseenIDs.contains(sid))
                workspace.setUnread(false, row: match.row)
                if wasUnread {
                    markedRead.append(sid.isEmpty ? match.row.key : sid)
                }
            }
            if closePane, case .pane(let pane) = match.row {
                let isIdle = workspace.statusResolution(for: .pane(pane)).activity == .idle
                workspace.close(pane, stopHost: isIdle)
                closedPanes.append(sid.isEmpty ? pane.id.uuidString : sid)
            }
        }

        return [
            "ok": true,
            "updated_tasks": updatedTasks,
            "marked_read": markedRead,
            "closed_panes": closedPanes,
            "no_linked_task": noLinkedTask,
            "not_found": notFound,
        ]
    }

    @MainActor
    private static func starSessions(
        params: [String: Any],
        workspace: PCodeWorkspace
    ) -> [String: Any] {
        let selectors = (params["session_ids"] as? [String]) ?? []
        let starred = (params["starred"] as? Bool) ?? true
        var updated: [String] = []
        var notFound: [String] = []

        for raw in selectors {
            let selector = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !selector.isEmpty else { continue }
            guard let match = resolveRow(selector: selector, in: workspace),
                  let sid = match.row.sessionID, !sid.isEmpty
            else {
                notFound.append(selector)
                continue
            }
            workspace.setStarred(starred, sessionID: sid)
            updated.append(sid)
        }
        return [
            "ok": true,
            "starred": starred,
            "updated": updated,
            "not_found": notFound,
        ]
    }

    @MainActor
    private static func closePanes(
        params: [String: Any],
        workspace: PCodeWorkspace
    ) -> [String: Any] {
        let selectors = (params["session_ids"] as? [String]) ?? []
        let stopIdleHost = (params["stop_idle_host"] as? Bool) ?? false
        var closed: [String] = []
        var notOpen: [String] = []

        for raw in selectors {
            let selector = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !selector.isEmpty else { continue }
            guard let pane = resolveOpenPane(selector: selector, in: workspace) else {
                notOpen.append(selector)
                continue
            }
            let sid = pane.sessionID ?? pane.id.uuidString
            let isIdle = workspace.statusResolution(for: .pane(pane)).activity == .idle
            workspace.close(pane, stopHost: stopIdleHost && isIdle)
            closed.append(sid)
        }

        return [
            "ok": true,
            "closed": closed,
            "not_open": notOpen,
        ]
    }

    @MainActor
    private static func openSession(
        params: [String: Any],
        workspace: PCodeWorkspace
    ) -> [String: Any] {
        let selector = ((params["session_id"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let dismissConductor = (params["dismiss_conductor"] as? Bool) ?? false
        guard !selector.isEmpty else {
            return ["ok": false, "error": "Provide a session_id."]
        }
        let preserveConductorFocus = !dismissConductor
            && workspace.conductor.isShowing
            && !workspace.conductor.isPoppedOut
        if let pane = resolveOpenPane(selector: selector, in: workspace) {
            workspace.withSelectFocusSuppressed(when: preserveConductorFocus) {
                workspace.select(pane)
            }
            if dismissConductor { workspace.dismissConductor(recordHistory: false) }
            return [
                "ok": true,
                "session_id": pane.sessionID ?? pane.id.uuidString,
                "host_id": pane.hostID ?? pane.launchHostID ?? "",
                "action": "selected_open_pane",
            ]
        }
        if let info = resolveSavedInfo(selector: selector, in: workspace) {
            workspace.withSelectFocusSuppressed(when: preserveConductorFocus) {
                _ = workspace.open(info, select: true)
            }
            if dismissConductor { workspace.dismissConductor(recordHistory: false) }
            return [
                "ok": true,
                "session_id": info.id,
                "action": "opened_session",
            ]
        }
        if let live = resolveLiveHost(selector: selector) {
            guard let pane = workspace.withSelectFocusSuppressed(when: preserveConductorFocus, {
                workspace.openHost(
                    hostID: live.hostID,
                    directory: live.workspace,
                    sessionID: live.sessionID.isEmpty ? nil : live.sessionID,
                    model: live.model,
                    title: live.title.isEmpty ? nil : live.title,
                    select: true
                )
            }) else {
                return ["ok": false, "error": "Could not attach to host '\(live.hostID)'."]
            }
            if dismissConductor { workspace.dismissConductor(recordHistory: false) }
            return [
                "ok": true,
                "host_id": live.hostID,
                "session_id": pane.sessionID ?? live.sessionID,
                "action": "opened_host_pane",
            ]
        }
        return ["ok": false, "error": "No session matching '\(selector)'."]
    }

    @MainActor
    private static func openHost(
        params: [String: Any],
        workspace: PCodeWorkspace
    ) -> [String: Any] {
        var hostID = ((params["host_id"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !hostID.isEmpty else {
            return ["ok": false, "error": "Provide a host_id."]
        }
        var sessionID = ((params["session_id"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var directory = ((params["directory"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let projectPath = ((params["project_path"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var model = ((params["model"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let effort = ((params["effort"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let taskID = ((params["task_id"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var title = ((params["title"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let shouldSelect = (params["select"] as? Bool) ?? true
        let dismissConductor = (params["dismiss_conductor"] as? Bool) ?? false

        if directory.isEmpty, let live = resolveLiveHost(selector: hostID) {
            hostID = live.hostID
            if sessionID.isEmpty { sessionID = live.sessionID }
            directory = live.workspace
            if model.isEmpty { model = live.model }
            if title.isEmpty { title = live.title }
        }
        guard !directory.isEmpty else {
            return ["ok": false, "error": "No running host or directory found for '\(hostID)'."]
        }
        if PCodeConductor.isConductorWorkspace(directory)
            || (!projectPath.isEmpty && PCodeConductor.isConductorWorkspace(projectPath))
            || workspace.conductorPane?.hostID == hostID
            || workspace.conductorPane?.launchHostID == hostID
        {
            return ["ok": false, "error": "Cannot open Conductor's own host as a project pane."]
        }
        let preserveConductorFocus = !dismissConductor
            && workspace.conductor.isShowing
            && !workspace.conductor.isPoppedOut
        guard let pane = workspace.withSelectFocusSuppressed(when: preserveConductorFocus, {
            workspace.openHost(
                hostID: hostID,
                directory: directory,
                projectPath: projectPath.isEmpty ? nil : projectPath,
                sessionID: sessionID.isEmpty ? nil : sessionID,
                model: model,
                effort: effort,
                taskID: taskID.isEmpty ? nil : taskID,
                title: title.isEmpty ? nil : title,
                select: shouldSelect
            )
        }) else {
            return ["ok": false, "error": "Could not open pane for host '\(hostID)'."]
        }
        if dismissConductor { workspace.dismissConductor(recordHistory: false) }
        return [
            "ok": true,
            "host_id": hostID,
            "session_id": pane.sessionID ?? sessionID,
            "action": "opened_host_pane",
        ]
    }

    @MainActor
    private static func updateTask(
        params: [String: Any],
        workspace: PCodeWorkspace
    ) -> [String: Any] {
        let projectQuery = ((params["project"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let taskID = ((params["task_id"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !projectQuery.isEmpty, !taskID.isEmpty else {
            return ["ok": false, "error": "Provide both project and task_id."]
        }
        guard let projectPath = resolveProjectPath(query: projectQuery, in: workspace) else {
            return ["ok": false, "error": "No known project matching '\(projectQuery)'."]
        }
        guard workspace.tasks(for: projectPath).contains(where: { $0.id == taskID }) else {
            return ["ok": false, "error": "No task '\(taskID)' found in project '\(projectPath)'."]
        }
        if let done = params["done"] as? Bool {
            workspace.setTaskDone(done, id: taskID, projectPath: projectPath)
        }
        return [
            "ok": true,
            "project_path": projectPath,
            "task_id": taskID,
        ]
    }

    // MARK: Helpers

    @MainActor
    private static func resolveRow(
        selector: String,
        in workspace: any PCodeConductorSessionStore
    ) -> (row: PCodeSidebarRow, group: PCodeProjectGroup)? {
        var prefixMatches: [(PCodeSidebarRow, PCodeProjectGroup)] = []
        for group in workspace.conductorProjectGroups {
            for row in group.visualRows {
                guard let sid = row.sessionID, !sid.isEmpty else { continue }
                if sid == selector { return (row, group) }
                if sid.hasPrefix(selector) { prefixMatches.append((row, group)) }
            }
        }
        return prefixMatches.count == 1 ? prefixMatches.first : nil
    }

    @MainActor
    private static func resolveOpenPane(
        selector: String,
        in workspace: PCodeWorkspace
    ) -> PCodeSessionPane? {
        let targetProfile = workspace.effectiveConductorProfileID()
        let profilePanes = workspace.panes.filter { pane in
            PCodeProfileStore.shared.profile(forProject: workspace.projectPath(for: pane)).id == targetProfile
        }
        if let exact = profilePanes.first(where: {
            $0.sessionID == selector
                || $0.hostID == selector
                || $0.launchHostID == selector
                || $0.id.uuidString == selector
        }) {
            return exact
        }
        let matches = profilePanes.filter {
            $0.sessionID?.hasPrefix(selector) == true
                || $0.hostID?.hasPrefix(selector) == true
                || $0.launchHostID?.hasPrefix(selector) == true
        }
        return matches.count == 1 ? matches.first : nil
    }

    struct LiveHostRecord: Equatable {
        let hostID: String
        let sessionID: String
        let workspace: String
        let model: String
        let title: String
    }

    /// Look up a live non-Conductor host by host ID or session ID (exact match or unique prefix)
    /// directly from `hosts/<id>.json` so `open_session` / `open_host` work even before
    /// `PCodeHistoryWatcher` indexes a newly started session.
    static func resolveLiveHost(
        selector: String,
        in directory: URL = PCodeSessionInfo.hostRoot,
        isAlive: (Int32) -> Bool = { kill($0, 0) == 0 && PCodeProcess.isPCodeOrHost($0) }
    ) -> LiveHostRecord? {
        let needle = selector.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return nil }
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
            return nil
        }
        let uid = Darwin.getuid()
        var exactMatches: [LiveHostRecord] = []
        var prefixMatches: [LiveHostRecord] = []
        for file in files where file.pathExtension == "json" {
            var st = stat()
            guard Darwin.lstat(file.path, &st) == 0,
                  (st.st_mode & S_IFMT) == S_IFREG,
                  st.st_uid == uid,
                  let data = try? Data(contentsOf: file),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let hostID = obj["id"] as? String, PCode.valid(hostID, length: 1...64),
                  hostID == file.deletingPathExtension().lastPathComponent,
                  let pid = (obj["pid"] as? NSNumber)?.int32Value, pid > 0,
                  isAlive(pid),
                  (obj["state"] as? String) != "stopped",
                  (obj["conductor"] as? Bool) != true,
                  let ws = obj["workspace"] as? String, !ws.isEmpty,
                  !PCodeConductor.isConductorWorkspace(ws)
            else { continue }
            let sid = (obj["session_id"] as? String) ?? ""
            let record = LiveHostRecord(
                hostID: hostID,
                sessionID: sid,
                workspace: ws,
                model: (obj["model"] as? String) ?? "",
                title: (obj["title"] as? String) ?? ""
            )
            if hostID == needle || (!sid.isEmpty && sid == needle) {
                exactMatches.append(record)
            } else if hostID.hasPrefix(needle) || (!sid.isEmpty && sid.hasPrefix(needle)) {
                prefixMatches.append(record)
            }
        }
        if exactMatches.count == 1 { return exactMatches[0] }
        if exactMatches.isEmpty, prefixMatches.count == 1 { return prefixMatches[0] }
        return nil
    }

    @MainActor
    private static func resolveSavedInfo(
        selector: String,
        in workspace: PCodeWorkspace
    ) -> PCodeSessionInfo? {
        let targetProfile = workspace.effectiveConductorProfileID()
        let profileHistory = workspace.resources.sessionHistory.allHistory.filter { info in
            PCodeProfileStore.shared.profile(forProject: info.normalizedProjectPath).id == targetProfile
        }
        if let exact = profileHistory.first(where: { $0.id == selector }) {
            return exact
        }
        let matches = profileHistory.filter { $0.id.hasPrefix(selector) }
        return matches.count == 1 ? matches.first : nil
    }

    @MainActor
    private static func resolveProjectPath(
        query: String,
        in workspace: PCodeWorkspace
    ) -> String? {
        let groups = workspace.conductorProjectGroups
        let normalized = PCodePaths.normalize(query)
        if let exact = groups.first(where: { $0.path == normalized }) {
            return exact.path
        }
        let lower = query.lowercased()
        if let exactName = groups.first(where: { $0.name.lowercased() == lower }) {
            return exactName.path
        }
        let partial = groups.filter {
            $0.name.lowercased().contains(lower) || $0.path.lowercased().contains(lower)
        }
        if partial.count == 1 { return partial.first?.path }
        let targetProfile = workspace.effectiveConductorProfileID()
        if FileManager.default.fileExists(atPath: normalized),
           PCodeProfileStore.shared.profile(forProject: normalized).id == targetProfile
        {
            return normalized
        }
        return nil
    }

    private static func activityName(_ activity: PCodeSessionPane.Activity) -> String {
        switch activity {
        case .running: return "running"
        case .waiting: return "waiting"
        case .failed: return "failed"
        case .idle: return "idle"
        }
    }

    @MainActor
    private static func serializeRow(
        _ row: PCodeSidebarRow,
        group: PCodeProjectGroup,
        resolution: PCodeSidebarStatus.Resolution,
        unread: Bool,
        linkedTasks: [PCodeTask],
        workspace: any PCodeConductorSessionStore
    ) -> [String: Any] {
        let sid = row.sessionID ?? ""
        let title: String
        let isOpenPane: Bool
        let isHosted: Bool
        let hostID: String
        let turns: Int
        let updated: Double
        let worktreeName: String

        switch row {
        case .pane(let pane):
            let saved = workspace.info(for: pane)
            title = workspace.displayTitle(for: pane)
            isOpenPane = true
            isHosted = pane.hostStatus != nil || pane.hostID != nil
            hostID = pane.hostID ?? pane.hostStatus?.hostID ?? ""
            turns = pane.hostStatus?.turns ?? saved?.turns ?? 0
            updated = pane.lastResponseDate(saved: saved)?.timeIntervalSince1970 ?? 0
            worktreeName = saved?.worktreeName ?? pane.worktreeName ?? ""
        case .dormant(let info), .recent(let info):
            title = info.label
            isOpenPane = false
            isHosted = false
            hostID = ""
            turns = info.turns
            updated = info.updatedDate?.timeIntervalSince1970 ?? 0
            worktreeName = info.worktreeName ?? ""
        case .hosted(let hosted):
            title = hosted.title
            isOpenPane = false
            isHosted = true
            hostID = hosted.host.hostID
            turns = hosted.info.turns
            updated = hosted.updatedDate?.timeIntervalSince1970 ?? 0
            worktreeName = hosted.info.worktreeName ?? ""
        }

        var payload: [String: Any] = [
            "session_id": sid,
            "host_id": hostID,
            "project_name": group.name,
            "project_path": group.path,
            "title": title,
            "activity": activityName(resolution.activity),
            "failure_reason": resolution.failureReason ?? "",
            "unread": unread,
            "starred": !sid.isEmpty && workspace.isStarred(sid),
            "is_open_pane": isOpenPane,
            "is_hosted": isHosted,
            "turns": turns,
            "updated": updated,
            "worktree": worktreeName,
            "tasks": linkedTasks.map { serializeTask($0, projectName: group.name, projectPath: group.path) },
        ]
        if let attn = workspace.attention(for: sid) {
            payload["attention"] = attn.serializedPayload()
        }
        return payload
    }

    private static func serializeTask(
        _ task: PCodeTask,
        projectName: String,
        projectPath: String
    ) -> [String: Any] {
        [
            "id": task.id,
            "title": task.title,
            "body_preview": task.bodyPreview ?? "",
            "project_name": projectName,
            "project_path": projectPath,
            "done": task.done,
            "session_id": task.sessionID,
        ]
    }
}

// MARK: - Conductor Header

/// Header inside the Conductor side card (compact, `/btw`-styled) and pop-out window.
struct PCodeConductorHeader: View {
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var pane: PCodeSessionPane
    @ObservedObject private var profileStore = PCodeProfileStore.shared
    let isPoppedOut: Bool
    let isDark: Bool
    let cardBackground: Color

    private var foreground: Color { surfaceColors.foreground }

    private var activeProfileName: String {
        profileStore.profile(id: workspace.conductorProfileID)?.name
            ?? PCodeProfile.defaultProfile.name
    }

    private var isRunning: Bool {
        pane.activity == .running || pane.composer.isBusy == true
    }

    var body: some View {
        let scope = workspace.conductorScopeSnapshot(profileStore: profileStore)
        let profileProjects = scope.projects
        let activeProjectPath = scope.focusedProjectPath
        let fleet = scope.fleet
        let scopedProjectForInbox = scope.scopedProjectName
        let scopeLabel = scope.scopedProjectName ?? "All projects"
        HStack(spacing: 6) {
            // Subtle accent Conductor badge (sibling to /btw's warm badge)
            HStack(spacing: 4) {
                Image(systemName: PCodeConductor.systemImage)
                    .font(.system(size: 10, weight: .semibold))
                Text("Conductor")
                    .font(.system(size: 10.5, weight: .semibold, design: .rounded))
            }
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, 6.5)
            .padding(.vertical, 2.5)
            .background(
                RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                    .fill(Color.accentColor.opacity(isDark ? 0.18 : 0.13))
            )
            .fixedSize()

            // Scope chip ("All projects ▾" / specific project in the active profile)
            let effectivelyAll = workspace.conductor.scope == .all || activeProjectPath == nil
            Menu {
                Button {
                    workspace.selectConductorProject(nil)
                } label: {
                    Label("All projects", systemImage: effectivelyAll ? "checkmark" : "")
                }
                if !profileProjects.isEmpty {
                    Divider()
                    ForEach(profileProjects) { group in
                        let isSelected = workspace.conductor.scope == .currentProject
                            && activeProjectPath == group.path
                        Button {
                            workspace.selectConductorProject(group.path)
                        } label: {
                            Label(
                                group.name,
                                systemImage: isSelected ? "checkmark" : ""
                            )
                        }
                    }
                } else if profileStore.profiles.count > 1 {
                    Divider()
                    Text("No projects in \(activeProfileName)")
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: scope.scopedProjectName != nil
                        ? "folder"
                        : "square.grid.2x2")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text(scopeLabel)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(foreground.opacity(0.86))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: isPoppedOut ? 180 : 115, alignment: .leading)
                }
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                Capsule(style: .continuous)
                    .fill(foreground.opacity(isDark ? 0.075 : 0.055))
            )
            .help("Scope for Conductor queries (\(activeProfileName) profile)")

            if isPoppedOut && profileStore.profiles.count > 1 {
                Menu {
                    ForEach(profileStore.profiles) { profile in
                        Button {
                            workspace.setConductorProfile(profile.id, recordHistory: true)
                        } label: {
                            Label(
                                profile.name,
                                systemImage: profile.id == workspace.conductorProfileID ? "checkmark" : ""
                            )
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "person.crop.circle")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.secondary)
                        Text(activeProfileName)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .background(
                    Capsule(style: .continuous)
                        .fill(foreground.opacity(isDark ? 0.075 : 0.055))
                )
                .help("Account profile for Conductor (each profile keeps its own projects and conversation history)")
            }

            Spacer(minLength: 4)

            if isPoppedOut {
                PCodeConductorFleetStrip(
                    workspace: workspace,
                    fleet: fleet,
                    scopedProjectName: scopedProjectForInbox
                )
                    .padding(.trailing, 4)

                // Full one-click Inbox triage pill in detached window
                Button {
                    workspace.summarizeInbox(projectName: scopedProjectForInbox)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: PCodeConductor.summarizeInboxSystemImage)
                            .font(.system(size: 10, weight: .semibold))
                        Text("Summarize Inbox")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(
                        Capsule(style: .continuous)
                            .fill(foreground.opacity(isDark ? 0.075 : 0.055))
                    )
                }
                .buttonStyle(.plain)
                .disabled(isRunning)
                .help("Check Inbox sessions and report what is done vs needs your attention")

                HStack(spacing: 4) {
                    if canStartNewConversation {
                        headerIconButton(
                            systemImage: "eraser",
                            help: "Clear Conductor conversation"
                        ) {
                            workspace.newConductorConversation()
                        }
                    }

                    headerIconButton(
                        systemImage: "dock.rectangle",
                        help: "Dock Conductor into main window"
                    ) {
                        workspace.dockConductor()
                    }
                }
            } else {
                // Compact side-card controls (matching /btw header density)
                PCodeConductorCompactIconButton(
                    systemImage: PCodeConductor.summarizeInboxSystemImage,
                    tint: fleet.needsAttention > 0
                        ? .orange
                        : (fleet.unread > 0 ? .accentColor : foreground.opacity(0.55)),
                    foreground: foreground,
                    isDark: isDark,
                    help: "Summarize Inbox — check what's done vs needs your attention"
                ) {
                    workspace.summarizeInbox(projectName: scopedProjectForInbox)
                }
                .disabled(isRunning)
                .opacity(isRunning ? 0.4 : 1)

                sideCardActionsMenu(scopedProjectForInbox: scopedProjectForInbox)

                PCodeConductorCollapseButton(color: foreground, isDark: isDark) {
                    workspace.dismissConductor()
                }
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, isPoppedOut ? 12 : 8)
        .frame(height: 40)
        .background(cardBackground)
    }

    private var canStartNewConversation: Bool {
        let isFailed: Bool = {
            if case .failed = pane.composer.connection { return true }
            return false
        }()
        return (!pane.isBlank || isFailed) && (!isRunning || isFailed)
    }

    private func sideCardActionsMenu(scopedProjectForInbox: String?) -> some View {
        Menu {
            Button {
                workspace.summarizeInbox(projectName: scopedProjectForInbox)
            } label: {
                Label("Summarize Inbox", systemImage: PCodeConductor.summarizeInboxSystemImage)
            }
            .disabled(isRunning)

            Button {
                workspace.newConductorConversation()
            } label: {
                Label("Clear conversation", systemImage: "eraser")
            }
            .disabled(!canStartNewConversation)

            if profileStore.profiles.count > 1 {
                Divider()
                Menu {
                    ForEach(profileStore.profiles) { profile in
                        Button {
                            workspace.setConductorProfile(profile.id, recordHistory: true)
                        } label: {
                            Label(
                                profile.name,
                                systemImage: profile.id == workspace.conductorProfileID ? "checkmark" : ""
                            )
                        }
                    }
                } label: {
                    Label("Profile: \(activeProfileName)", systemImage: "person.crop.circle")
                }
            }

            Divider()

            Button {
                workspace.popOutConductor()
            } label: {
                Label("Pop out into window", systemImage: "macwindow")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(foreground.opacity(0.52))
                .frame(width: 22, height: 20)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Conductor actions")
    }

    private func headerIconButton(
        systemImage: String,
        iconSize: CGFloat = 11.5,
        iconWeight: Font.Weight = .medium,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: iconSize, weight: iconWeight))
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }
}

private struct PCodeConductorCompactIconButton: View {
    let systemImage: String
    let tint: Color
    let foreground: Color
    let isDark: Bool
    let help: String
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 22, height: 20)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(foreground.opacity(hovered ? (isDark ? 0.10 : 0.07) : 0))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}

/// Subtle double-chevron dismiss button matching `PCodeBtwCloseButton`.
private struct PCodeConductorCollapseButton: View {
    let color: Color
    let isDark: Bool
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "chevron.right.2")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(color.opacity(hovered ? 0.85 : 0.42))
                .frame(width: 22, height: 20)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(color.opacity(hovered ? (isDark ? 0.10 : 0.07) : 0))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help("Close Conductor (Esc)")
        .accessibilityLabel("Close Conductor")
    }
}

/// Live fleet counts (`N unread · N running · N needs you`) rendered inline in the
/// detached window header or as a slim sub-strip in the docked side card.
private struct PCodeConductorFleetStrip: View {
    @ObservedObject var workspace: PCodeWorkspace
    let fleet: PCodeConductorFleetSummary
    let scopedProjectName: String?

    private struct FleetChip {
        let text: String
        let tint: Color
        let help: String?
        let action: (() -> Void)?
    }

    private var fleetItems: [FleetChip] {
        var result: [FleetChip] = []
        let scopePhrase = scopedProjectName.map { " in \($0)" } ?? ""
        if fleet.unread > 0 {
            result.append(
                FleetChip(
                    text: "\(fleet.unread) unread",
                    tint: .accentColor,
                    help: "Ask Conductor to summarize unread sessions\(scopePhrase)",
                    action: {
                        workspace.submitConductorPrompt(
                            "Summarize all unread sessions\(scopePhrase), highlight anything waiting on me or failed, and suggest which ones can be marked read or done."
                        )
                    }
                )
            )
        }
        if fleet.running > 0 {
            result.append(
                FleetChip(
                    text: "\(fleet.running) running",
                    tint: .secondary,
                    help: nil,
                    action: nil
                )
            )
        }
        if fleet.needsAttention > 0 {
            result.append(
                FleetChip(
                    text: "\(fleet.needsAttention) needs you",
                    tint: .orange,
                    help: "Ask Conductor what is waiting or failed\(scopePhrase)",
                    action: {
                        workspace.submitConductorPrompt(
                            "What sessions\(scopePhrase) are currently blocked, waiting for input, or failed? Give me the short lowdown on each."
                        )
                    }
                )
            )
        }
        return result
    }

    var body: some View {
        let items = fleetItems
        if !items.isEmpty {
            HStack(spacing: 6) {
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    if index > 0 {
                        Text("·")
                            .font(.system(size: 11))
                            .foregroundStyle(.quaternary)
                    }
                    if let action = item.action {
                        Button(action: action) {
                            Text(item.text)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(item.tint)
                                .monospacedDigit()
                        }
                        .buttonStyle(.plain)
                        .help(item.help ?? item.text)
                    } else {
                        Text(item.text)
                            .font(.system(size: 11, weight: .regular))
                            .foregroundStyle(item.tint)
                            .monospacedDigit()
                    }
                }
            }
            .lineLimit(1)
        }
    }
}

/// Slim live status sub-bar inside the docked side card when any sessions are unread,
/// running, or waiting/failed. Collapses completely when the fleet is quiet.
private struct PCodeConductorFleetSubBar: View {
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject private var profileStore = PCodeProfileStore.shared
    let dividerColor: Color

    var body: some View {
        let scope = workspace.conductorScopeSnapshot(profileStore: profileStore)
        let fleet = scope.fleet
        if fleet.unread > 0 || fleet.running > 0 || fleet.needsAttention > 0 {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    PCodeConductorFleetStrip(
                        workspace: workspace,
                        fleet: fleet,
                        scopedProjectName: scope.scopedProjectName
                    )
                    Spacer(minLength: 4)
                }
                .padding(.horizontal, 12)
                .frame(height: 26)

                Rectangle()
                    .fill(dividerColor)
                    .frame(height: 1)
                    .allowsHitTesting(false)
            }
        }
    }
}

// MARK: - Conductor Empty State

/// Quiet empty-state column shown inside Conductor before the first turn, matching
/// `PCodeEmptyPaneView`'s column measure and typography with live quick-action chips.
struct PCodeConductorEmptyView: View {
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var transcript: PCodeLiveTranscriptController
    let theme: PCodeTranscriptTheme
    @ObservedObject private var typography = PCodeTypography.shared
    @ObservedObject private var profileStore = PCodeProfileStore.shared

    static let columnWidth: CGFloat = 440
    static var keyHints: String {
        [PCodeShortcutAction.toggleConductor.chip("toggle"), PCodeShortcutAction.modelPicker.chip("model"),
         PCodeShortcutAction.effortHint.map { "\($0) effort" }]
            .compactMap { $0 }.joined(separator: "  ·  ")
    }

    private var primary: Color {
        Color(nsColor: theme.foreground).opacity(theme.isDark ? 0.72 : 0.78)
    }

    private var muted: Color {
        Color(nsColor: theme.secondaryForeground).opacity(theme.isDark ? 0.78 : 0.85)
    }

    private var faint: Color {
        Color(nsColor: theme.secondaryForeground).opacity(theme.isDark ? 0.58 : 0.66)
    }

    private var chipFill: Color {
        Color(nsColor: theme.foreground).opacity(theme.isDark ? 0.065 : 0.055)
    }

    private var chipHoverFill: Color {
        Color(nsColor: theme.foreground).opacity(theme.isDark ? 0.11 : 0.09)
    }

    private struct QuickAction: Identifiable {
        let id: String
        let icon: String
        let title: String
        let badge: String?
        let tint: Color?
        let action: () -> Void
    }

    private var actions: [QuickAction] {
        var list: [QuickAction] = []
        let scope = workspace.conductorScopeSnapshot(profileStore: profileStore)
        let focusedProjectName = scope.focusedProjectName
        let scopedProjectPath = scope.scopedProjectPath
        let scopedProject = scope.scopedProjectName
        let scopedFleet = scope.fleet
        list.append(
            QuickAction(
                id: "summarize-inbox",
                icon: PCodeConductor.summarizeInboxSystemImage,
                title: scopedProject.map { "Summarize Inbox for \($0)" } ?? "Summarize Inbox (check what's done)",
                badge: scopedFleet.inboxCount > 0 ? "\(scopedFleet.inboxCount)" : nil,
                tint: scopedFleet.needsAttention > 0 ? .orange : .accentColor
            ) {
                workspace.summarizeInbox(projectName: scopedProject)
            }
        )
        if let projectName = focusedProjectName, scopedProject == nil {
            list.append(
                QuickAction(
                    id: "summarize-project",
                    icon: "folder",
                    title: "Give me the lowdown for \(projectName)",
                    badge: nil,
                    tint: nil
                ) {
                    workspace.submitConductorPrompt(
                        "Give me the summary of all active and recent sessions for \(projectName) — what's running, what's unread, and what needs attention."
                    )
                }
            )
        }
        if scopedFleet.needsAttention > 0 {
            list.append(
                QuickAction(
                    id: "whats-blocked",
                    icon: "exclamationmark.bubble",
                    title: "What's blocked or waiting on me?",
                    badge: "\(scopedFleet.needsAttention)",
                    tint: .orange
                ) {
                    let scopePhrase = scopedProject.map { " in \($0)" } ?? ""
                    workspace.submitConductorPrompt(
                        "List every session\(scopePhrase) that has a `notify_user` attention flag, is waiting for input, or failed, and explain what each one needs from me."
                    )
                }
            )
        }
        if list.count < 2 {
            list.append(
                QuickAction(
                    id: "overview",
                    icon: "rectangle.stack",
                    title: scopedProject.map { "Overview of active agents in \($0)" } ?? "Overview of active agents",
                    badge: scopedFleet.running > 0 ? "\(scopedFleet.running)" : nil,
                    tint: nil
                ) {
                    let scopePhrase = scopedProject.map { "in \($0)" } ?? "across my projects"
                    workspace.submitConductorPrompt(
                        "Give me a concise overview of all open and running agents \(scopePhrase)."
                    )
                }
            )
        }
        if scopedFleet.unread > 0 {
            list.append(
                QuickAction(
                    id: "mark-all-read",
                    icon: "checkmark.circle",
                    title: scopedProject.map { "Mark all \(scopedFleet.unread) unread in \($0) as read" }
                        ?? "Mark all \(scopedFleet.unread) unread as read",
                    badge: nil,
                    tint: nil
                ) {
                    workspace.markAllSessionsReadFromConductor(projectPath: scopedProjectPath)
                }
            )
        }
        return list
    }

    var body: some View {
        if !transcript.connectionState.showsAction {
            // Once per body: `actions` builds the sidebar's project groups.
            let actions = actions
            ViewThatFits(in: .vertical) {
                column(actions: actions)
                column(actions: [])
                Color.clear.frame(width: 0, height: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func column(actions: [QuickAction]) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: PCodeConductor.systemImage)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(muted)
                    Text("Conductor")
                        .font(Font(typography.snapshot.proseNSFont(scale: 1.15, weight: .semibold)))
                        .foregroundStyle(primary)
                }
                Text(PCodeConductor.summary)
                    .font(Font(typography.snapshot.proseNSFont(scale: 0.88)))
                    .foregroundStyle(muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .allowsHitTesting(false)

            if !actions.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(actions) { item in
                        PCodeConductorQuickActionRow(
                            icon: item.icon,
                            title: item.title,
                            badge: item.badge,
                            tint: item.tint,
                            font: Font(typography.snapshot.proseNSFont(scale: 0.9)),
                            titleColor: primary,
                            iconColor: item.tint ?? muted,
                            fill: chipFill,
                            hoverFill: chipHoverFill,
                            action: item.action
                        )
                    }
                }
                .padding(.horizontal, -8)
            }

            Text(Self.keyHints)
                .font(Font(typography.snapshot.proseNSFont(scale: 0.8)))
                .foregroundStyle(faint)
                .lineLimit(1)
                .truncationMode(.tail)
                .allowsHitTesting(false)
        }
        .frame(maxWidth: Self.columnWidth, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
    }
}

private struct PCodeConductorQuickActionRow: View {
    let icon: String
    let title: String
    let badge: String?
    let tint: Color?
    let font: Font
    let titleColor: Color
    let iconColor: Color
    let fill: Color
    let hoverFill: Color
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(iconColor)
                    .frame(width: 16, alignment: .center)
                Text(title)
                    .font(font)
                    .foregroundStyle(titleColor)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 8)
                if let badge {
                    Text(badge)
                        .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(tint ?? .secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(
                            Capsule(style: .continuous)
                                .fill((tint ?? Color.secondary).opacity(0.14))
                        )
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(hovering ? hoverFill : fill)
            )
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

// MARK: - Side Card Panel (Inside detailPane, /btw-styled)

/// Adaptive right-hand Conductor card layered over `detailPane`:
/// sits side-by-side without a scrim when `detailPane` is wide enough (so you can browse
/// and interact with sessions on the left while Conductor stays open), and falls back to
/// a floating right-aligned card with a light dismiss scrim on narrower windows.
struct PCodeConductorSidePanel: View {
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    @ObservedObject var workspace: PCodeWorkspace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let totalWidth: CGFloat
    let cardWidth: CGFloat
    let isOverlay: Bool

    @State private var dragStart: CGFloat?
    /// Drives the card's slide, trailing `visible` by one main-queue hop so a freshly
    /// mounted card gets laid out off-screen before it moves (see `syncCardShown`).
    @State private var cardShown = false

    private var isDark: Bool {
        !NSColor(surfaceColors.background).isLightColor
    }

    private var colorScheme: ColorScheme {
        isDark ? .dark : .light
    }

    private var isVisible: Bool {
        workspace.conductor.isDockedVisible
    }

    /// Far enough past the trailing edge that the card and its shadow are fully clipped.
    private var parkedOffset: CGFloat {
        cardWidth + PCodeConductorLayout.trailingInset + 40
    }

    /// Slide toward the current visibility on the next main-queue turn. Deferring lets a
    /// card mounted in this same update (first open, re-dock after pop-out) pay its
    /// layout cost while parked, instead of inside the first animation frames.
    private func syncCardShown() {
        DispatchQueue.main.async {
            // Only slide in once there is a card to slide: a pane created later (pending
            // stop, profile switch) mounts parked and animates in from `onAppear`.
            let target = isVisible && workspace.conductorPane != nil
            guard cardShown != target else { return }
            cardShown = target
        }
    }

    /// Surface slightly lifted from the main window background (matching `PCodeBtwSideChatCard`),
    /// shared by both the card chrome and the transcript/composer so there is no seam.
    private var cardSurfaceNSColor: NSColor {
        let base = NSColor(surfaceColors.background)
        return base.blended(withFraction: isDark ? 0.04 : 0.02, of: isDark ? .white : .black) ?? base
    }

    private var cardSurface: Color {
        Color(nsColor: cardSurfaceNSColor)
    }

    /// Evaluated dynamically at Escape keypress time so non-@Published composer popover
    /// and completion/drawer state is never stale.
    private func canDismissOnEscape(in window: NSWindow?) -> Bool {
        workspace.canDismissConductorOnEscape(in: window, isOverlay: isOverlay)
    }

    var body: some View {
        let visible = isVisible
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let panelAnimation = PCodeMotion.panel(reduceMotion: reduceMotion)

        ZStack(alignment: .trailing) {
            ZStack {
                if visible && isOverlay {
                    Color.black.opacity(isDark ? 0.24 : 0.10)
                        .ignoresSafeArea()
                        .contentShape(Rectangle())
                        .onTapGesture { workspace.dismissConductor() }
                        .transition(.opacity)
                }
            }
            .animation(panelAnimation, value: visible && isOverlay)

            // Stays mounted (parked off-screen) while hidden, like the `/btw` drawer, so
            // reopening only moves an already laid-out layer. Only the offset and opacity are
            // animated; the card's own content never inherits the slide's transaction.
            // Unmounted while popped out, since the detached window hosts the same pane.
            if !workspace.conductor.isPoppedOut, let pane = workspace.conductorPane {
                PCodeConductorCardBody(
                    workspace: workspace,
                    pane: pane,
                    isPoppedOut: false,
                    isDark: isDark,
                    cardBackground: cardSurface,
                    surfaceBackground: cardSurfaceNSColor
                )
                .frame(width: cardWidth)
                .frame(maxHeight: .infinity)
                .background(cardSurface)
                .background(
                    PCodeConductorCardBoundsTracker { view in
                        workspace.conductor.cardBoundsView = view
                    }
                    .allowsHitTesting(false)
                )
                .clipShape(shape)
                .overlay(
                    PCodeConductorCardBorder(pane: pane, isDark: isDark)
                        .allowsHitTesting(false)
                )
                .background(
                    shape
                        .fill(cardSurface)
                        .shadow(
                            color: Color.black.opacity(isOverlay ? (isDark ? 0.44 : 0.22) : (isDark ? 0.26 : 0.10)),
                            radius: isOverlay ? 22 : 12,
                            x: -2,
                            y: isOverlay ? 8 : 3
                        )
                )
                .overlay(alignment: .leading) {
                    resizeStrip
                }
                .padding(.top, PCodeConductorLayout.verticalTopInset)
                .padding(.bottom, PCodeConductorLayout.verticalBottomInset)
                .padding(.trailing, PCodeConductorLayout.trailingInset)
                .animation(panelAnimation) { content in
                    content
                        .offset(x: cardShown ? 0 : parkedOffset)
                        .opacity(cardShown ? 1 : 0)
                }
                .allowsHitTesting(visible)
                // Keeps the parked card's SwiftUI controls out of Full Keyboard Access, but
                // not while it is still sliding out, so its buttons don't dim mid-slide.
                .disabled(!visible && !cardShown)
                .accessibilityHidden(!visible)
                .onAppear { syncCardShown() }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
        .clipped()
        .allowsHitTesting(visible)
        .onChange(of: visible) { _, _ in syncCardShown() }
        .onChange(of: workspace.conductorPane.map(ObjectIdentifier.init)) { _, _ in syncCardShown() }
        .background(
            PCodeConductorEscapeMonitor(
                shouldDismiss: { window in canDismissOnEscape(in: window) },
                onEscape: { workspace.dismissConductor() }
            )
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
        )
        .environment(\.colorScheme, colorScheme)
    }

    private var resizeStrip: some View {
        func saveWidth(_ width: CGFloat) {
            workspace.conductor.widthFraction = PCodeConductorLayout.clampedDragFraction(
                proposed: width / max(1, totalWidth), in: totalWidth, isOverlay: isOverlay
            )
            PCodeConductorLayout.saveFraction(workspace.conductor.widthFraction)
        }
        return PCodeResizeStrip(dragging: dragStart != nil)
            .modifier(PCodeDividerControls(
                label: "Conductor divider", size: cardWidth, growth: .left,
                action: { saveWidth(PCodeConductorLayout.defaultFraction * totalWidth) }, resize: saveWidth
            ))
            .frame(width: 10)
            .onHover { inside in
                if #available(macOS 15, *) { return }
                if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
            }
            .gesture(
                DragGesture(coordinateSpace: .global)
                    .onChanged { gesture in
                        guard totalWidth > 0 else { return }
                        let start = dragStart ?? (cardWidth / totalWidth)
                        dragStart = start
                        let next = start - gesture.translation.width / totalWidth
                        workspace.conductor.widthFraction = PCodeConductorLayout.clampedDragFraction(
                            proposed: next,
                            in: totalWidth,
                            isOverlay: isOverlay
                        )
                    }
                    .onEnded { _ in
                        dragStart = nil
                        PCodeConductorLayout.saveFraction(workspace.conductor.widthFraction)
                    }
            )
            .offset(x: -5)
    }
}

/// Passthrough NSView sized to the docked Conductor card so focus checks can recognize
/// header buttons and quick-action controls inside the card under Full Keyboard Access.
private struct PCodeConductorCardBoundsTracker: NSViewRepresentable {
    let onBind: (NSView?) -> Void

    func makeNSView(context: Context) -> PassthroughView {
        let view = PassthroughView()
        view.onTeardown = { onBind(nil) }
        onBind(view)
        return view
    }

    func updateNSView(_ view: PassthroughView, context: Context) {
        view.onTeardown = { onBind(nil) }
        onBind(view)
    }

    static func dismantleNSView(_ view: PassthroughView, coordinator: ()) {
        view.onTeardown?()
        view.onTeardown = nil
    }

    final class PassthroughView: NSView {
        var onTeardown: (() -> Void)?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

/// Local Escape key monitor that evaluates `shouldDismiss` dynamically at event time so
/// opening composer popovers, completion menus, or `/btw` drawers takes Esc first.
private struct PCodeConductorEscapeMonitor: NSViewRepresentable {
    let shouldDismiss: (NSWindow?) -> Bool
    let onEscape: () -> Void

    func makeNSView(context: Context) -> MonitorView {
        let view = MonitorView()
        view.shouldDismiss = shouldDismiss
        view.onEscape = onEscape
        return view
    }

    func updateNSView(_ view: MonitorView, context: Context) {
        view.shouldDismiss = shouldDismiss
        view.onEscape = onEscape
    }

    static func dismantleNSView(_ view: MonitorView, coordinator: ()) {
        view.teardown()
    }

    final class MonitorView: NSView {
        var shouldDismiss: ((NSWindow?) -> Bool)?
        var onEscape: (() -> Void)?
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil, monitor == nil {
                monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                    guard let self,
                          event.keyCode == 53,
                          event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
                          let window = self.window,
                          event.window === window,
                          self.shouldDismiss?(window) == true
                    else { return event }
                    self.onEscape?()
                    return nil
                }
            } else if window == nil {
                teardown()
            }
        }

        func teardown() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }

        deinit {
            teardown()
        }
    }
}

private struct PCodeConductorCardBorder: View {
    @ObservedObject var pane: PCodeSessionPane
    let isDark: Bool

    private var isLive: Bool {
        pane.activity == .running || pane.composer.isBusy == true
    }

    var body: some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(
                isLive
                    ? Color.accentColor.opacity(0.75)
                    : (isDark ? Color.white.opacity(0.12) : Color.black.opacity(0.12)),
                lineWidth: 1
            )
    }
}

private struct PCodeConductorCardBody: View {
    @ObservedObject private var profileStore = PCodeProfileStore.shared
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var pane: PCodeSessionPane
    let isPoppedOut: Bool
    let isDark: Bool
    let cardBackground: Color
    var surfaceBackground: NSColor? = nil

    private var dividerColor: Color {
        isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.08)
    }

    var body: some View {
        VStack(spacing: 0) {
            PCodeConductorHeader(
                workspace: workspace,
                pane: pane,
                isPoppedOut: isPoppedOut,
                isDark: isDark,
                cardBackground: cardBackground
            )
            Rectangle()
                .fill(isPoppedOut ? surfaceColors.divider.opacity(0.7) : dividerColor)
                .frame(height: 1)
                .allowsHitTesting(false)

            if !isPoppedOut {
                PCodeConductorFleetSubBar(
                    workspace: workspace,
                    dividerColor: dividerColor
                )
            }

            if (isPoppedOut || workspace.conductor.isShowing), workspace.conductor.scope == .currentProject,
               let path = workspace.conductorFocusedProjectPath,
               profileStore.profile(forProject: path).id == workspace.effectiveConductorProfileID() {
                let profileID = workspace.effectiveConductorProfileID()
                PCodeCoordinationView(workspace: workspace, path: path, profileID: profileID, detail: true)
                    .id("\(profileID):\(path)")
            }

            PCodeSessionPaneView(
                pane: pane,
                showInspector: false,
                interactive: true,
                surfaceBackground: surfaceBackground
            )
            .environment(\.pcodeWorkspace, workspace)
            .id(pane.id)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(cardBackground)
    }
}

// MARK: - Pop-Out Window

private struct PCodeConductorWindowView: View {
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject private var shortcuts = PCodeShortcutStore.shared

    private var isDark: Bool {
        !NSColor(surfaceColors.background).isLightColor
    }

    var body: some View {
        Group {
            if let pane = workspace.conductorPane {
                PCodeConductorCardBody(
                    workspace: workspace,
                    pane: pane,
                    isPoppedOut: true,
                    isDark: isDark,
                    cardBackground: surfaceColors.background
                )
            } else {
                Color.clear
            }
        }
        .background(
            Group {
                Button("") { workspace.conductorPane?.composer.openModelPicker() }
                    .pcodeShortcut(.modelPicker, store: shortcuts)
                Button("") { workspace.conductorPane?.composer.adjustEffort(1) }
                    .pcodeShortcut(.effortUp, store: shortcuts)
                Button("") { workspace.conductorPane?.composer.adjustEffort(-1) }
                    .pcodeShortcut(.effortDown, store: shortcuts)
                Button("") { workspace.toggleConductor() }
                    .pcodeShortcut(.toggleConductor, store: shortcuts)
                Button("") { workspace.conductorPane?.composer.togglePlan() }
                    .pcodeShortcut(.togglePlan, store: shortcuts)
            }
            .opacity(0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        )
        .environment(\.colorScheme, isDark ? .dark : .light)
    }
}

/// Separate macOS window hosting Conductor when popped out from the main window.
@MainActor
final class PCodeConductorWindowController: NSWindowController, NSWindowDelegate {
    private let workspace: PCodeWorkspace
    private let onClose: () -> Void
    private let windowVisibility = PCodeWindowVisibility()
    private var configSub: AnyCancellable?
    private weak var windowActivityMonitor: PCodeWindowActivityMonitor?
    private var windowActivityToken: UUID?
    private var didNotifyClose = false

    init(
        workspace: PCodeWorkspace,
        ghostty: Ghostty.App,
        onClose: @escaping () -> Void
    ) {
        self.workspace = workspace
        self.onClose = onClose

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 780, height: 680),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        let bg = NSColor(ghostty.config.backgroundColor).withAlphaComponent(1)
        window.backgroundColor = bg
        window.appearance = NSAppearance(named: bg.isLightColor ? .aqua : .darkAqua)
        window.minSize = NSSize(width: 520, height: 420)
        window.isReleasedWhenClosed = false
        window.title = "Conductor"

        let rootView = PCodeWindowVisibilityReader(
            visibility: windowVisibility,
            content: PCodeConductorWindowView(workspace: workspace)
                .frame(minWidth: 520, minHeight: 420)
                .pcodeGhostty(ghostty)
        )
        let hosting = NSHostingController(rootView: rootView)
        hosting.sizingOptions = [.minSize]
        window.contentViewController = hosting
        window.setContentSize(NSSize(width: 780, height: 680))
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            window.setFrameAutosaveName(PCodeConductor.windowAutosaveName)
            if !window.setFrameUsingName(PCodeConductor.windowAutosaveName) || window.frame.width < 520 {
                window.setContentSize(NSSize(width: 780, height: 680))
                window.center()
            }
        } else {
            window.center()
        }

        super.init(window: window)
        window.delegate = self

        let activityMonitor = PCodeWindowActivityMonitor.forWindow(window)
        windowActivityMonitor = activityMonitor
        windowActivityToken = activityMonitor.addObserver(owner: self) { [weak self] state in
            self?.windowVisibility.update(activityState: state)
        }

        configSub = ghostty.$config
            .receive(on: DispatchQueue.main)
            .sink { [weak window] config in
                guard let window else { return }
                let nextBG = NSColor(config.backgroundColor).withAlphaComponent(1)
                window.backgroundColor = nextBG
                window.appearance = NSAppearance(named: nextBG.isLightColor ? .aqua : .darkAqua)
            }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func present() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        DispatchQueue.main.async { [weak workspace] in
            workspace?.conductorPane?.composer.focus()
        }
    }

    func closeProgrammatically() {
        configSub = nil
        if let monitor = windowActivityMonitor, let token = windowActivityToken {
            monitor.removeObserver(token)
        }
        windowActivityMonitor = nil
        windowActivityToken = nil
        windowVisibility.update(activityState: .hidden)
        didNotifyClose = true
        window?.delegate = nil
        window?.contentViewController = nil
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        configSub = nil
        if let monitor = windowActivityMonitor, let token = windowActivityToken {
            monitor.removeObserver(token)
        }
        windowActivityMonitor = nil
        windowActivityToken = nil
        windowVisibility.update(activityState: .hidden)
        window?.contentViewController = nil
        guard !didNotifyClose else { return }
        didNotifyClose = true
        onClose()
    }

    @IBAction func close(_ sender: Any) {
        window?.performClose(sender)
    }

    @IBAction func closeWindow(_ sender: Any) {
        window?.performClose(sender)
    }
}

// MARK: - App Menu Integration

/// Installs `Conductor` (`⌥⌘K`) in the `View` menu.
final class PCodeConductorMenu: NSObject, NSMenuItemValidation {
    static let shared = PCodeConductorMenu()

    static let title = "Conductor"

    func installInViewMenu(_ viewMenu: NSMenu) {
        guard !viewMenu.items.contains(where: { $0.action == #selector(toggleConductor(_:)) }) else {
            return
        }
        let item = NSMenuItem(title: Self.title, action: #selector(toggleConductor(_:)), keyEquivalent: "")
        PCodeShortcutStore.shared.bind(item, to: .toggleConductor)
        item.toolTip = "Conductor: \(PCodeConductor.shortSummary)"
        item.target = self
        if let browserIndex = viewMenu.items.firstIndex(where: { $0.title == PCodeGlobalBrowserMenu.title }) {
            viewMenu.insertItem(item, at: browserIndex + 1)
        } else if let boardIndex = viewMenu.items.firstIndex(where: { $0.title == PCodeBoardMenu.boardTitle }) {
            viewMenu.insertItem(item, at: boardIndex + 1)
        } else {
            viewMenu.insertItem(item, at: 0)
        }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        MainActor.assumeIsolated {
            guard let workspace = PCodeWorkspaceController.existing?.workspace else {
                menuItem.state = .off
                return false
            }
            menuItem.state = (workspace.conductor.isShowing || workspace.conductor.isPoppedOut) ? .on : .off
            return true
        }
    }

    @objc private func toggleConductor(_ sender: Any?) {
        MainActor.assumeIsolated {
            PCodeWorkspaceController.existing?.workspace.toggleConductor()
        }
    }
}
