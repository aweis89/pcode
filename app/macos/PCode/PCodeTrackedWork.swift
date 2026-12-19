import Foundation
import SwiftUI

/// Python owns work-items.json. In particular, displaying a request doesn't acknowledge it,
/// and neither the phase nor the suggested answers are commands.
struct PCodeTrackedWorkItem: Decodable, Equatable, Identifiable, Sendable {
    enum Status: String, Decodable, Sendable {
        case active, waiting, needsInput = "needs_input", done

        var label: String {
            switch self {
            case .active: return "Active"
            case .waiting: return "Waiting"
            case .needsInput: return "Needs input"
            case .done: return "Agent reported done"
            }
        }
    }

    struct Artifact: Decodable, Equatable, Sendable {
        let kind, value, label: String

        var link: URL? {
            guard let url = URL(string: value), ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
                  url.host?.isEmpty == false, url.user == nil, url.password == nil else { return nil }
            return url
        }
    }

    let id, sessionID, workType, title, state: String
    var status: Status
    let summary, nextStep, question, updatedAt, wakeEvent, wakeToken: String
    let actions: [String]
    let artifacts: [Artifact]
    var board, inbox: Bool
    let revision: Int

    enum CodingKeys: String, CodingKey {
        case id, sessionID = "session_id", workType = "work_type", title, state, status, summary
        case nextStep = "next_step", question, updatedAt = "updated_at", wakeEvent = "wake_event"
        case wakeToken = "wake_token", actions, artifacts, board, inbox, revision
    }

    var statusLine: String {
        let phase = state == status.label ? "" : state
        return [workType, phase, status.label].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    var needsInput: Bool { status == .needsInput && !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    func matches(_ query: String) -> Bool {
        query.isEmpty || ([workType, title, state, status.label, summary, nextStep, question] + actions)
            .contains { $0.localizedCaseInsensitiveContains(query) }
            || artifacts.contains { ($0.label + " " + $0.value).localizedCaseInsensitiveContains(query) }
    }
}

enum PCodeTrackedWorkSnapshot: Equatable {
    case loaded([PCodeTrackedWorkItem])
    case unavailable

    static func read(in directory: URL) -> Self {
        do {
            let data = try Data(contentsOf: directory.appendingPathComponent("work-items.json"))
            return .loaded(try JSONDecoder().decode([PCodeTrackedWorkItem].self, from: data))
        } catch CocoaError.fileReadNoSuchFile {
            return .loaded([])
        } catch {
            return .unavailable
        }
    }
}

final class PCodeTrackedWorkWatcher: PCodeProjectSnapshotWatcher<PCodeTrackedWorkSnapshot> {
    init(root: URL? = nil) {
        super.init(
            label: "pcode.tracked-work.watcher",
            root: root ?? PCodeTaskStore.tasksRoot(),
            directory: { PCodeTaskStore.projectDirectory(for: $0, root: root) },
            list: PCodeTrackedWorkSnapshot.read(in:)
        )
    }
}

/// Build once on publication, not on each bell, Board or transcript redraw. Project aliases
/// (worktrees) can resolve to the same directory. Session IDs are global across projects.
struct PCodeTrackedWorkIndex {
    private let lastGood: [String: [PCodeTrackedWorkItem]]
    let loadedProjects: Set<String>
    let bySession: [String: [PCodeTrackedWorkItem]]
    let board: [String: [String: [PCodeTrackedWorkItem]]]
    let inbox: [PCodeTrackedWorkItem]
    let requests: [PCodeTrackedWorkItem]

    init(_ map: [String: [PCodeTrackedWorkItem]] = [:]) {
        self.init(snapshots: map.mapValues(PCodeTrackedWorkSnapshot.loaded), previous: nil)
    }

    /// Keep known obligations visible on failure, but only a current successful read
    /// can confirm that no outcome is outstanding. Drop projects no longer watched.
    init(snapshots: [String: PCodeTrackedWorkSnapshot], previous: Self?) {
        var map: [String: [PCodeTrackedWorkItem]] = [:]
        var loaded = Set<String>()
        for (project, snapshot) in snapshots {
            switch snapshot {
            case .loaded(let items):
                loaded.insert(project)
                map[project] = items
            case .unavailable:
                map[project] = previous?.lastGood[project]
            }
        }
        lastGood = map
        loadedProjects = loaded
        board = map.mapValues { Dictionary(grouping: $0.filter(\.board), by: \.sessionID) }
        var sessions: [String: [PCodeTrackedWorkItem]] = [:]
        for items in map.values {
            sessions.merge(Dictionary(grouping: items, by: \.sessionID)) { first, _ in first }
        }
        bySession = sessions
        inbox = sessions.values.flatMap { $0.filter(\.inbox) }.sorted { $0.updatedAt > $1.updatedAt }
        requests = inbox.filter(\.needsInput)
    }
}

struct PCodeTrackedWorkList: View {
    let items: [PCodeTrackedWorkItem]
    var openSession: ((String) -> Void)? = nil

    var body: some View {
        ForEach(items) { item in
            VStack(alignment: .leading, spacing: 6) {
                Text(item.title).font(.headline)
                Text(item.statusLine)
                    .font(.callout).foregroundStyle(.secondary)
                if !item.summary.isEmpty { Text(item.summary) }
                if !item.nextStep.isEmpty { Text("Next: \(item.nextStep)") }
                if item.needsInput {
                    Text("Question · \(item.id.prefix(8))").font(.caption.monospaced()).foregroundStyle(.secondary)
                        .help(item.id)
                    Text(item.question).fontWeight(.semibold)
                    ForEach(item.actions.indices, id: \.self) { index in
                        Text("• \(item.actions[index])")
                    }
                }
                ForEach(item.artifacts.indices, id: \.self) { index in
                    let artifact = item.artifacts[index]
                    Text(artifact.label.isEmpty ? artifact.kind : artifact.label).font(.caption).foregroundStyle(.secondary)
                    if let link = artifact.link {
                        Link(destination: link) { Text(artifact.value) }
                    } else {
                        Text(artifact.value)
                    }
                }
                if let openSession {
                    Button(item.needsInput ? "Answer in session" : "Open session") { openSession(item.sessionID) }
                        .buttonStyle(.bordered).controlSize(.small)
                }
            }
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        }
    }
}
