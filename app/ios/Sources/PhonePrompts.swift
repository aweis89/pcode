import AppIntents
import Foundation

/// `SiriPromptService` on a phone: the projects are on the Mac it is connected to, and so is
/// the session it starts.
struct AppPromptBackend: SiriPromptBackend {
    var store = AppModel.store
    var gateway = AppModel.gateway
    /// iOS gives an action about 30 seconds.
    var patience = 24.0

    func projects() async throws -> [ProjectEntity] {
        let server = try server()
        var projects = gateway.knownProjects(of: server)
        if projects.isEmpty {
            guard let found = await gateway.loadProjects(of: server, within: patience / 2) else {
                throw SiriPromptError.unreachable
            }
            projects = found
        }
        return projects.map { Self.entity($0, on: server) }
    }

    func start(_ prompt: String, in project: ProjectEntity, show: Bool) async throws -> String {
        let server = try server()
        // A saved shortcut can name one on another Mac, which may have the same folder.
        guard let path = Self.path(of: project.id, on: server) else {
            throw SiriPromptError.projectMissing(project.name)
        }
        let launch = Launch(source: .new(Project(path: path, name: project.name)), text: prompt)
        switch await gateway.start(launch, on: server, within: patience) {
        case .started: return "Started a session in \(project.name)."
        case .starting: return "Sent to your Mac. The session in \(project.name) is still starting."
        case .failed(let problem): throw SiriPromptError.notStarted(problem)
        }
    }

    private func server() throws -> Server {
        store.readKeychain()
        guard let server = store.selected else { throw SiriPromptError.noComputer }
        return server
    }

    static func entity(_ project: Project, on server: Server) -> ProjectEntity {
        ProjectEntity(id: "\(server.id.uuidString):\(project.path)", name: project.name, location: project.path)
    }

    static func path(of id: String, on server: Server) -> String? {
        let prefix = "\(server.id.uuidString):"
        return id.hasPrefix(prefix) ? String(id.dropFirst(prefix.count)) : nil
    }
}

struct PcodeShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartSessionIntent(),
            phrases: [
                "Start a session in \(.applicationName)", "Start a \(.applicationName) session",
                "Start a \(.applicationName) session in \(\.$project)",
                "New prompt in \(.applicationName)", "New prompt in \(.applicationName) for \(\.$project)",
            ],
            shortTitle: "Start Session", systemImageName: "plus.bubble")
    }
}
