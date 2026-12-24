import AppIntents
import AppKit
import Foundation

// Pcode's actions for Shortcuts, Spotlight and Siri. They read and act through
// `AgentStatusStore`, like the menu bar item. macOS runs them inside the app, starting it
// in the background if it isn't open.

/// Why an action could not be done, worded for the person who ran it.
enum PcodeIntentError: Error, CustomLocalizedStringResourceConvertible {
    case notReady
    case emptyText
    case projectMissing(String)
    case nothingToApprove
    case nothingToAnswer
    case changed
    case notSent
    case sessionMissing

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .notReady: "Pcode is still starting. Try again in a moment."
        case .emptyText: "There is nothing to send."
        case .projectMissing(let path): "The project folder \(path) is not available."
        case .nothingToApprove: "No session is waiting for an approval."
        case .nothingToAnswer: "That session has no open question."
        case .changed: "That request was already answered or replaced, so nothing was done."
        case .notSent: "Couldn't send the answer. Open the session in Pcode."
        case .sessionMissing: "That session couldn't be opened."
        }
    }
}

@MainActor
enum PcodeIntentSupport {
    /// The root workspace with its sessions loaded. A background launch opens no window, so
    /// nothing else would have made one.
    static func workspace(timeout: Duration = .seconds(15)) async throws -> Workspace {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if let workspace = WorkspaceController.existing?.workspace {
                if workspace.resources.hostsKnown,
                   workspace.resources.sessionHistory.hasLoaded { return workspace }
            } else if WorkspaceMode.enabled, NSApp.isRunning,
                      let ghostty = (NSApp.delegate as? AppDelegate)?.ghostty {
                _ = WorkspaceController.shared(ghostty)
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw PcodeIntentError.notReady
    }

    static func items() async throws -> [AgentStatusItem] {
        _ = try await workspace()
        AgentStatusStore.shared.refresh()
        return AgentStatusStore.shared.items
    }

    static func text(_ raw: String) throws -> String {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw PcodeIntentError.emptyText }
        return text
    }

    /// What "What needs me?" says.
    nonisolated static func needsMeText(_ items: [AgentStatusItem]) -> String {
        let waiting = items.filter { $0.state == .needsYou }
        guard !waiting.isEmpty else {
            return "Nothing needs you. \(AgentStatusSummary(items).text)."
        }
        let head = waiting.count == 1 ? "1 session needs you" : "\(waiting.count) sessions need you"
        let named = waiting.prefix(3).map { "\($0.title): \($0.detail)" }.joined(separator: "; ")
        let more = waiting.count > 3 ? "; and \(waiting.count - 3) more" : ""
        return "\(head). \(named)\(more)"
    }
}

// MARK: Entities

struct SessionEntity: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Pcode Session")
    static let defaultQuery = SessionQuery()

    let id: String
    @Property(title: "Title") var title: String
    @Property(title: "Project") var project: String
    @Property(title: "Status") var status: String
    @Property(title: "Detail") var detail: String

    init(_ item: AgentStatusItem) {
        id = item.id
        title = item.title
        project = item.project
        status = item.state.title
        detail = item.detail
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(title)", subtitle: "\(project) · \(detail)")
    }
}

struct SessionQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [SessionEntity] {
        try await PcodeIntentSupport.items().filter { identifiers.contains($0.id) }.map(SessionEntity.init)
    }

    func entities(matching string: String) async throws -> [SessionEntity] {
        try await PcodeIntentSupport.items()
            .filter { $0.title.localizedCaseInsensitiveContains(string) || $0.project.localizedCaseInsensitiveContains(string) }
            .map(SessionEntity.init)
    }

    func suggestedEntities() async throws -> [SessionEntity] {
        try await PcodeIntentSupport.items().map(SessionEntity.init)
    }
}

struct ProjectEntity: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Pcode Project")
    static let defaultQuery = ProjectQuery()

    /// The project folder.
    let id: String
    let name: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", subtitle: "\(Paths.abbreviate(id))")
    }
}

struct ProjectQuery: EntityStringQuery {
    @MainActor
    private func projects() async throws -> [ProjectEntity] {
        try await PcodeIntentSupport.workspace().sidebarList.allProjectGroups
            .filter { !$0.isHidden }
            .map { ProjectEntity(id: $0.path, name: $0.name) }
    }

    func entities(for identifiers: [String]) async throws -> [ProjectEntity] {
        try await projects().filter { identifiers.contains($0.id) }
    }

    func entities(matching string: String) async throws -> [ProjectEntity] {
        try await projects().filter {
            $0.name.localizedCaseInsensitiveContains(string) || $0.id.localizedCaseInsensitiveContains(string)
        }
    }

    func suggestedEntities() async throws -> [ProjectEntity] { try await projects() }
}

// MARK: Actions

struct WhatNeedsMeIntent: AppIntent {
    static let title: LocalizedStringResource = "What Needs Me?"
    static let description = IntentDescription("Lists the Pcode sessions waiting for an approval or an answer.")
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<[SessionEntity]> & ProvidesDialog {
        let items = try await PcodeIntentSupport.items()
        return .result(
            value: items.filter { $0.state == .needsYou }.map(SessionEntity.init),
            dialog: "\(PcodeIntentSupport.needsMeText(items))")
    }
}

struct StartSessionIntent: AppIntent {
    static let title: LocalizedStringResource = "Start Session"
    static let description = IntentDescription("Starts a Pcode agent on a prompt in one of your projects.")
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "Prompt", inputOptions: .init(multiline: true)) var prompt: String
    @Parameter(title: "Project") var project: ProjectEntity
    @Parameter(title: "Show Pcode", default: false) var showPcode: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("Start a session in \(\.$project) with \(\.$prompt)") { \.$showPcode }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let text = try PcodeIntentSupport.text(prompt)
        let workspace = try await PcodeIntentSupport.workspace()
        // `newSession` would report a missing folder with an alert nobody is looking at.
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: project.id, isDirectory: &isDirectory), isDirectory.boolValue,
              let pane = workspace.newSession(directory: project.id, reuseDraft: false),
              pane.composer.submitPrompt(text)
        else { throw PcodeIntentError.projectMissing(project.id) }
        if showPcode { AgentStatusStore.frontWorkspace() }
        return .result(dialog: "Started a session in \(project.name).")
    }
}

struct AskPcodeIntent: AppIntent {
    static let title: LocalizedStringResource = "Ask Pcode"
    static let description = IntentDescription("Asks Conductor, which can see all your sessions, and shows its answer in Pcode.")
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    static let openAppWhenRun = true

    @Parameter(title: "Question", inputOptions: .init(multiline: true)) var question: String

    static var parameterSummary: some ParameterSummary { Summary("Ask Pcode \(\.$question)") }

    @MainActor
    func perform() async throws -> some IntentResult {
        let text = try PcodeIntentSupport.text(question)
        let workspace = try await PcodeIntentSupport.workspace()
        (AgentStatusStore.frontWorkspace() ?? workspace).submitConductorPrompt(text)
        return .result()
    }
}

struct OpenSessionIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Session"
    static let description = IntentDescription("Shows a session in Pcode.")
    static let openAppWhenRun = true

    @Parameter(title: "Session") var session: SessionEntity

    static var parameterSummary: some ParameterSummary { Summary("Open \(\.$session)") }

    @MainActor
    func perform() async throws -> some IntentResult {
        _ = try await PcodeIntentSupport.workspace()
        guard let item = AgentStatusStore.shared.current(session.id), AgentStatusStore.shared.open(item) else {
            throw PcodeIntentError.sessionMissing
        }
        return .result()
    }
}

struct AnswerSessionIntent: AppIntent {
    static let title: LocalizedStringResource = "Answer Session"
    static let description = IntentDescription("Answers the question a Pcode session is waiting on.")
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "Session") var session: SessionEntity
    @Parameter(title: "Answer", inputOptions: .init(multiline: true)) var answer: String

    static var parameterSummary: some ParameterSummary { Summary("Answer \(\.$session) with \(\.$answer)") }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let text = try PcodeIntentSupport.text(answer)
        _ = try await PcodeIntentSupport.workspace()
        guard let question = AgentStatusStore.shared.current(session.id)?.question else {
            throw PcodeIntentError.nothingToAnswer
        }
        guard await AgentStatusStore.shared.reply(text, to: question) else { throw PcodeIntentError.notSent }
        return .result(dialog: "Answered \(session.title).")
    }
}

/// Only sessions with an approval that can be answered from here.
struct ApprovalOptions: DynamicOptionsProvider {
    func results() async throws -> [SessionEntity] {
        try await PcodeIntentSupport.items().filter { $0.approval != nil }.map(SessionEntity.init)
    }
}

/// Allowing always shows the whole request and asks first, even in an unattended shortcut:
/// a phrase or a trigger must never run a command nobody has seen.
struct ApproveRequestIntent: AppIntent {
    static let title: LocalizedStringResource = "Approve Request"
    static let description = IntentDescription(
        "Shows what a Pcode session is asking to do, and allows it once you confirm.")
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "Session", optionsProvider: ApprovalOptions()) var session: SessionEntity?

    static var parameterSummary: some ParameterSummary { Summary("Approve the request from \(\.$session)") }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let waiting = try await PcodeIntentSupport.items().filter { $0.approval != nil }
        guard !waiting.isEmpty else { throw PcodeIntentError.nothingToApprove }
        let picked: AgentStatusItem
        if let session {
            guard let match = waiting.first(where: { $0.id == session.id }) else { throw PcodeIntentError.changed }
            picked = match
        } else if waiting.count == 1 {
            picked = waiting[0]
        } else {
            let choice = try await $session.requestDisambiguation(
                among: waiting.map(SessionEntity.init), dialog: "Which session?")
            guard let match = waiting.first(where: { $0.id == choice.id }) else { throw PcodeIntentError.changed }
            picked = match
        }
        guard let approval = picked.approval else { throw PcodeIntentError.nothingToApprove }
        try await requestConfirmation(
            actionName: .go, dialog: "\(picked.title) (\(picked.project))\n\n\(approval.fullText)")
        // By ID: if another request took its place while this one was on screen, do nothing.
        guard AgentStatusStore.shared.resolve(approval, of: picked, allow: true) else {
            throw PcodeIntentError.changed
        }
        return .result(dialog: "Approved for \(picked.title).")
    }
}

struct PcodeShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: WhatNeedsMeIntent(),
            phrases: ["What needs me in \(.applicationName)", "What is \(.applicationName) waiting for"],
            shortTitle: "What Needs Me?", systemImageName: "exclamationmark.bubble")
        AppShortcut(
            intent: StartSessionIntent(),
            phrases: ["Start a session in \(.applicationName)", "Start a \(.applicationName) session"],
            shortTitle: "Start Session", systemImageName: "plus.bubble")
        AppShortcut(
            intent: AskPcodeIntent(),
            phrases: ["Ask \(.applicationName)"],
            shortTitle: "Ask Pcode", systemImageName: "sparkles")
        AppShortcut(
            intent: ApproveRequestIntent(),
            phrases: ["Approve in \(.applicationName)", "Approve a \(.applicationName) request"],
            shortTitle: "Approve Request", systemImageName: "checkmark.shield")
    }
}
