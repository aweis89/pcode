import Combine
import Foundation

/// One memory shared between sessions, as `src/pcode/memory.py` wrote it.
///
/// The app only reads these files. Every change is a `pcode memory ...` command, so the
/// rules for requests, history and undo exist once, in Python.
struct MemoryEntry: Identifiable, Equatable, Sendable {
    enum Status: String { case active, pending, declined }
    enum Action: String { case add, update, remove }
    enum Scope: Equatable, Sendable {
        /// Every project, for profiles that share memory.
        case shared
        /// Every project of one profile that keeps its own (its ID, lowercase).
        case profile(String)
        /// One repository, by its main checkout's path.
        case project(String)
    }

    var id: String
    var title: String
    var body: String
    var status: Status
    var action: Action
    /// The entry a pending `update` or `remove` is about.
    var target: String
    var updatedAt: String
    var sourceSession: String
    var sourceProject: String
    var scope: Scope

    /// Nil for a file pcode would not read either: an unknown status is never shown as active.
    init?(text: String, id: String, scope: Scope) {
        guard TaskStore.isValidTaskID(id),
              let (pairs, body) = try? TaskStore.splitFrontmatter(text, what: "Memory") else { return nil }
        let fields = Dictionary(pairs.map { ($0.key, $0.value) }, uniquingKeysWith: { _, last in last })
        func value(_ key: String, default fallback: String) -> String {
            let text = fields[key] ?? ""
            return text.isEmpty ? fallback : text
        }
        let title = value("title", default: "")
        guard !title.isEmpty,
              let status = Status(rawValue: value("status", default: "active").lowercased()),
              let action = Action(rawValue: value("action", default: "add").lowercased()) else { return nil }
        self.id = id
        self.title = title
        self.body = body.trimmingCharacters(in: .newlines)
        self.status = status
        self.action = action
        target = value("target", default: "")
        updatedAt = value("updated_at", default: "")
        sourceSession = value("source_session", default: "")
        sourceProject = value("source_project", default: "")
        self.scope = scope
    }

    func matches(_ query: String) -> Bool {
        query.isEmpty || title.localizedCaseInsensitiveContains(query) || body.localizedCaseInsensitiveContains(query)
    }
}

enum MemoryFiles {
    static func root(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let dir = environment["PCODE_MEMORY_DIR"], !dir.isEmpty {
            return URL(fileURLWithPath: (dir as NSString).expandingTildeInPath)
        }
        let state = environment["XDG_STATE_HOME"].flatMap { $0.isEmpty ? nil : ($0 as NSString).expandingTildeInPath }
            ?? (NSHomeDirectory() as NSString).appendingPathComponent(".local/state")
        return URL(fileURLWithPath: state).appendingPathComponent("pcode/memory")
    }

    static func folders(in root: URL) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return names.filter { $0 == "global" || $0.hasPrefix("profile-") || $0.hasPrefix("project-") }
            .map { root.appendingPathComponent($0).path }
    }

    static func scope(of folder: URL) -> MemoryEntry.Scope {
        let name = folder.lastPathComponent
        if name.hasPrefix("profile-") { return .profile(String(name.dropFirst("profile-".count))) }
        guard name.hasPrefix("project-") else { return .shared }
        let marker = try? String(contentsOf: folder.appendingPathComponent(".project"), encoding: .utf8)
        return .project(marker?.trimmingCharacters(in: .whitespacesAndNewlines) ?? name)
    }

    /// The folder's readable entries, newest change first.
    static func list(in folder: URL) -> [MemoryEntry] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])) ?? []
        let scope = scope(of: folder)
        return files.compactMap { file -> MemoryEntry? in
            guard file.pathExtension == "md",
                  (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
            return MemoryEntry(text: text, id: file.deletingPathExtension().lastPathComponent, scope: scope)
        }
        .sorted { ($0.updatedAt, $0.id) > ($1.updatedAt, $1.id) }
    }
}

/// Every memory on this Mac, live. Main thread only.
final class MemoryCenter: ObservableObject {
    static let shared = MemoryCenter(
        // Tests must not depend on what the developer's own sessions remember.
        root: ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
            ? MemoryFiles.root()
            : FileManager.default.temporaryDirectory.appendingPathComponent("pcode-memory-\(UUID().uuidString)"))

    struct Change: Equatable {
        let id: String
        let text: String
    }

    @Published private(set) var entries: [MemoryEntry] = []
    /// The window whose title bar shows the requests popover. It keeps the button there
    /// once the last request is settled, so its Undo can still be reached.
    @Published var presenter: ObjectIdentifier?
    /// The last change made here, which Undo takes back.
    @Published private(set) var lastChange: Change?
    @Published private(set) var failure: String?
    @Published private(set) var busy: Set<String> = []

    let root: URL
    private let watcher: ProjectFilesWatcher<MemoryEntry>
    private var subscription: AnyCancellable?

    init(root: URL) {
        self.root = root
        watcher = ProjectFilesWatcher<MemoryEntry>(
            label: "pcode.memory.watcher",
            root: root,
            directory: { URL(fileURLWithPath: $0) },
            list: { MemoryFiles.list(in: $0) },
            discoverProjects: { MemoryFiles.folders(in: root) })
        subscription = watcher.$itemsByProject
            .receive(on: DispatchQueue.main)
            .sink { [weak self] map in
                let all = map.values.joined().sorted { ($0.updatedAt, $0.id) > ($1.updatedAt, $1.id) }
                guard let self, self.entries != all else { return }
                self.entries = all
            }
    }

    var pending: [MemoryEntry] { entries.filter { $0.status == .pending } }

    func showsButton(in window: AnyObject) -> Bool {
        presenter == ObjectIdentifier(window) || entries.contains { $0.status == .pending }
    }

    /// What a request would change or remove, to show beside it.
    func target(of entry: MemoryEntry) -> MemoryEntry? {
        guard !entry.target.isEmpty else { return nil }
        return entries.first { $0.id == entry.target && $0.scope == entry.scope }
    }

    func approve(_ entry: MemoryEntry) {
        // An approved change or removal is undone on the entry it was about.
        run("approve", entry.id, change: Change(
            id: entry.action == .add ? entry.id : entry.target, text: "Approved “\(entry.title)”"))
    }

    func decline(_ entry: MemoryEntry) {
        run("decline", entry.id, change: Change(id: entry.id, text: "Declined “\(entry.title)”"))
    }

    func delete(_ entry: MemoryEntry) {
        run("delete", entry.id, change: Change(id: entry.id, text: "Deleted “\(entry.title)”"))
    }

    func undo() {
        guard let change = lastChange else { return }
        run("undo", change.id, change: nil)
    }

    func edit(_ entry: MemoryEntry, title: String, body: String) {
        run("edit", entry.id, arguments: ["--title=\(title)", "--body=\(body)"],
            change: Change(id: entry.id, text: "Edited “\(title)”"))
    }

    func clearNotice() {
        lastChange = nil
        failure = nil
    }

    private func run(_ verb: String, _ id: String, arguments: [String] = [], change: Change?) {
        guard busy.insert(id).inserted else { return }
        failure = nil
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = NativeCommands.runPcode(["memory", verb, id] + arguments, directory: NSHomeDirectory())
            DispatchQueue.main.async {
                guard let self else { return }
                self.busy.remove(id)
                if result.status == 0 {
                    self.lastChange = change
                } else {
                    self.failure = Self.reason(result.output)
                }
            }
        }
    }

    /// The reason in a failed command's output (`pcode memory: <reason>`).
    static func reason(_ output: String) -> String {
        let lines = output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        let prefix = "pcode memory: "
        if let line = lines.last(where: { $0.hasPrefix(prefix) }) { return String(line.dropFirst(prefix.count)) }
        return lines.last(where: { !$0.isEmpty }) ?? "The change failed."
    }
}
