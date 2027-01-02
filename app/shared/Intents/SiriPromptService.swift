import Foundation

/// Why a prompt handed over by Siri or Shortcuts could not go out, worded for the person who ran it.
enum SiriPromptError: Error, Equatable, CustomLocalizedStringResourceConvertible {
    case emptyText
    case projectMissing(String)
    /// Only on a phone, which starts sessions on a Mac.
    case noComputer
    case unreachable
    case notStarted(String)

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .emptyText: "There is nothing to send."
        case .projectMissing(let name): "The project \(name) is not available."
        case .noComputer: "Open Pcode and connect it to your Mac first."
        case .unreachable: "Couldn't reach your Mac."
        case .notStarted(let problem): "Couldn't start it. \(problem) Your prompt is kept in Pcode, to try again."
        }
    }
}

/// What an app does for `SiriPromptService`. Each has one, called `AppPromptBackend`.
@MainActor
protocol SiriPromptBackend {
    /// The one used last first.
    func projects() async throws -> [ProjectEntity]
    /// Start an agent on `prompt`, and return what to tell the person. `show` brings it to the front.
    func start(_ prompt: String, in project: ProjectEntity, show: Bool) async throws -> String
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
        Self.matches(for: spoken, in: try await backend.projects())
    }

    func start(_ prompt: String, in project: ProjectEntity, show: Bool = false) async throws -> String {
        try await backend.start(Self.text(prompt), in: project, show: show)
    }

    nonisolated static func text(_ raw: String) throws -> String {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw SiriPromptError.emptyText }
        return text
    }

    /// The projects `spoken` can mean, the likeliest first. One whose whole name was said is
    /// not up against longer names that start with it, so Siri has nothing to ask.
    nonisolated static func matches(for spoken: String, in projects: [ProjectEntity]) -> [ProjectEntity] {
        let wanted = words(spoken)
        guard !wanted.isEmpty else { return projects }
        let joined = wanted.joined()
        func rank(_ project: ProjectEntity) -> Int? {
            let name = words(project.name)
            // Joined, as "my app" is how Siri hears both "my-app" and "MyApp".
            if name.joined() == joined { return 0 }
            if name.joined().hasPrefix(joined) { return 1 }
            if name.joined().contains(joined) { return 2 }
            if wanted.allSatisfy({ word in name.contains { $0.hasPrefix(word) } }) { return 3 }
            return words(project.location).joined().contains(joined) ? 4 : nil
        }
        let ranked = projects.compactMap { project in rank(project).map { (rank: $0, project: project) } }
        let exact = ranked.filter { $0.rank == 0 }
        // By rank alone: the order they came in says which was used last.
        return (exact.isEmpty ? ranked : exact).enumerated()
            .sorted { ($0.element.rank, $0.offset) < ($1.element.rank, $1.offset) }
            .map(\.element.project)
    }

    private nonisolated static func words(_ text: String) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }
}
