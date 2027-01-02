import Foundation

/// Why a prompt handed over by Siri or Shortcuts could not go out, worded for the person who ran it.
enum SiriPromptError: Error, Equatable, CustomLocalizedStringResourceConvertible {
    case emptyText
    case projectMissing(String)
    /// Only on a phone, which starts sessions on a Mac.
    case noComputer
    case unreachable
    case notStarted(String)
    case noOpenSession
    case notSent(String)

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .emptyText: "There is nothing to send."
        case .projectMissing(let name): "The project \(name) is not available."
        case .noComputer: "Open Pcode and connect it to your Mac first."
        case .unreachable: "Couldn't reach your Mac."
        case .notStarted(let problem): "Couldn't start it. \(problem) Your prompt is kept in Pcode, to try again."
        case .noOpenSession: "No session is open. Open one in Pcode first, or start a new one in a project."
        case .notSent(let problem): "Couldn't send it. \(problem)"
        }
    }
}

/// What an app does for `SiriPromptService`. Each has one, called `AppPromptBackend`.
@MainActor
protocol SiriPromptBackend {
    /// The one used last first.
    func projects() async throws -> [ProjectEntity]
    /// Them as they are now, if `projects` can be behind. Nil when there is nothing newer.
    func refreshedProjects() async throws -> [ProjectEntity]?
    /// Start an agent on `prompt`, and return what to tell the person. `show` brings it to the front.
    func start(_ prompt: String, in project: ProjectEntity, show: Bool) async throws -> String
    /// Send `prompt` to the session on screen, or the one that was when the app was left, and
    /// return what to tell the person. That names the session, as they may have another in mind.
    func sendToOpenSession(_ prompt: String) async throws -> String
}

extension SiriPromptBackend {
    func refreshedProjects() async throws -> [ProjectEntity]? { nil }
}

/// The projects Siri and Shortcuts can name, and the way in for a prompt to one of them. The
/// intents only ask it, so every way of running them does the same.
@MainActor
struct SiriPromptService {
    static let shared = SiriPromptService(backend: AppPromptBackend())

    let backend: any SiriPromptBackend

    func projects() async throws -> [ProjectEntity] { try await backend.projects() }

    func projects(withIDs ids: [String]) async throws -> [ProjectEntity] {
        let known = try await backend.projects()
        return ids.compactMap { id in known.first { $0.id == id } }
    }

    func projects(matching spoken: String) async throws -> [ProjectEntity] {
        let known = try await backend.projects()
        if let named = Self.named(spoken, in: known) { return named }
        // It can be a new one, and must not be taken for an older one that sounds a bit like it.
        let projects = try await backend.refreshedProjects() ?? known
        return Self.matches(for: spoken, in: projects)
    }

    func start(_ prompt: String, in project: ProjectEntity, show: Bool = false) async throws -> String {
        try await backend.start(Self.text(prompt), in: project, show: show)
    }

    func sendToOpenSession(_ prompt: String) async throws -> String {
        try await backend.sendToOpenSession(Self.text(prompt))
    }

    nonisolated static func text(_ raw: String) throws -> String {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw SiriPromptError.emptyText }
        return text
    }

    /// The projects with just this name or folder, or nil.
    private nonisolated static func named(_ spoken: String, in projects: [ProjectEntity]) -> [ProjectEntity]? {
        let path = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
        let inFolder = projects.filter { $0.id == path || $0.location == path }
        if !inFolder.isEmpty { return inFolder }
        // Joined, as "my app" is how Siri hears both "my-app" and "MyApp".
        let joined = words(spoken).joined()
        let named = projects.filter { !joined.isEmpty && words($0.name).joined() == joined }
        return named.isEmpty ? nil : named
    }

    /// The projects `spoken` can mean, the likeliest first. One whose whole name was said is
    /// not up against longer names that start with it, so Siri has nothing to ask.
    nonisolated static func matches(for spoken: String, in projects: [ProjectEntity]) -> [ProjectEntity] {
        if let named = named(spoken, in: projects) { return named }
        let wanted = words(spoken)
        guard !wanted.isEmpty else { return projects }
        let joined = wanted.joined()
        // From the start of a word on: "go" is not a name for "mongo-tools", and a lone match
        // gets the prompt without a question.
        func contains(_ words: [String]) -> Bool {
            words.indices.contains { words[$0...].joined().hasPrefix(joined) }
        }
        func rank(_ project: ProjectEntity) -> Int? {
            let name = words(project.name)
            if name.joined().hasPrefix(joined) { return 1 }
            if contains(name) { return 2 }
            if wanted.allSatisfy({ word in name.contains { $0.hasPrefix(word) } }) { return 3 }
            if contains(words(project.location)) { return 4 }
            // On a Mac the ID is the whole path, where the location starts with "~". Only for what
            // is a path itself: on a phone the ID has letters that nobody said.
            return spoken.contains("/") && project.id.localizedCaseInsensitiveContains(spoken) ? 5 : nil
        }
        // By rank alone: the order they came in says which was used last.
        return projects.compactMap { project in rank(project).map { (rank: $0, project: project) } }
            .enumerated()
            .sorted { ($0.element.rank, $0.offset) < ($1.element.rank, $1.offset) }
            .map(\.element.project)
    }

    private nonisolated static func words(_ text: String) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }
}
