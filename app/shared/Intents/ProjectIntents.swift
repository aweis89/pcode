import AppIntents

// What both apps offer Shortcuts, Spotlight and Siri. Shortcuts people made refer to these
// types by name, so renaming one breaks them.

struct ProjectEntity: AppEntity, Equatable {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Pcode Project")
    static let defaultQuery = ProjectQuery()

    /// On a Mac the project folder. On a phone also which Mac it is on.
    let id: String
    let name: String
    /// The folder as people read it.
    let location: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", subtitle: "\(location)")
    }
}

struct ProjectQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [ProjectEntity] {
        try await SiriPromptService.shared.projects(withIDs: identifiers)
    }

    func entities(matching string: String) async throws -> [ProjectEntity] {
        try await SiriPromptService.shared.projects(matching: string)
    }

    func suggestedEntities() async throws -> [ProjectEntity] {
        try await SiriPromptService.shared.projects()
    }
}

/// Siri asks for whichever of the two wasn't said. With the Siri AI preview (below) one
/// sentence can hold both.
struct StartSessionIntent: AppIntent {
    static let title: LocalizedStringResource = "Start Session"
    static let description = IntentDescription(
        "Starts a new Pcode coding agent session in a project, and has it work on a prompt right away. Use it to give, send or queue a task, a fix or a question about code for a project.")
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(
        title: "Prompt",
        description: "What the agent should do, in the person's own words and in full. Leave out the app's name and the project's.",
        inputOptions: .init(multiline: true), requestValueDialog: "What should it do?")
    var prompt: String
    @Parameter(
        title: "Project",
        description: "The code project to work in, by name. Usually the name of its folder or repository.",
        requestValueDialog: "Which project?")
    var project: ProjectEntity
    #if os(macOS)
    @Parameter(
        title: "Show Pcode",
        description: "Whether to bring Pcode to the front with the new session. Off unless the person asks to see it.",
        default: false)
    var showPcode: Bool
    #endif

    static var parameterSummary: some ParameterSummary {
        #if os(macOS)
        Summary("Start a session in \(\.$project) with \(\.$prompt)") { \.$showPcode }
        #else
        Summary("Start a session in \(\.$project) with \(\.$prompt)")
        #endif
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        #if os(macOS)
        let show = showPcode
        #else
        let show = false
        #endif
        let said = try await SiriPromptService.shared.start(prompt, in: project, show: show)
        return .result(dialog: "\(said)")
    }
}

/// For a follow-up. There is no session to name, so none to mix up.
struct MessageOpenSessionIntent: AppIntent {
    static let title: LocalizedStringResource = "Message Open Session"
    static let description = IntentDescription(
        "Sends a follow-up message to the Pcode coding agent session that is open now. Use it when the person names no project, or says this, the current or the open session. To begin new work in a project they name, start a session instead.")
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(
        title: "Message",
        description: "What to tell the agent, in the person's own words and in full. Leave out the app's name.",
        inputOptions: .init(multiline: true), requestValueDialog: "What do you want to tell it?")
    var message: String

    static var parameterSummary: some ParameterSummary { Summary("Send \(\.$message) to the open session") }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let said = try await SiriPromptService.shared.sendToOpenSession(message)
        return .result(dialog: "\(said)")
    }
}

// The Siri AI developer preview calls these itself, with what it took from a sentence. It is
// what `@AppIntent(.tool)` expands to: the macro can't be used on a type that older systems
// have too, and a second intent for 27.3 would show up twice in Shortcuts.
//
// The preview is only on for an app signed with a development profile or from internal
// TestFlight. There, one tool takes every App Shortcut away from Siri (not from Spotlight or
// the Action button), so whatever has a phrase in `PcodeShortcuts` has to be a tool as well.
#if canImport(AppIntents, _version: 301.2)
@available(macOS 27.3, iOS 27.3, *)
extension StartSessionIntent: ToolIntent {}
@available(macOS 27.3, iOS 27.3, *)
extension MessageOpenSessionIntent: ToolIntent {}
#endif
