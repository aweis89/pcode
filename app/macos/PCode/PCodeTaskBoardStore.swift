import Combine
import Foundation

/// Tasks, the board and scheduled prompts, shared by every window.
///
/// Main thread only. What a single window shows of them (its board's project, open sheets,
/// folded sections) stays on that window's `PCodeWorkspace`.
final class PCodeTaskBoardStore: ObservableObject {
    /// Tests build workspaces over the real state directories: they must never fire a schedule.
    static let firesSchedules = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil

    @Published private(set) var tasksByProject: [String: [PCodeTask]] = [:]
    @Published private(set) var trackedWorkIndex = PCodeTrackedWorkIndex()
    /// Scheduled prompts per project folder, as `pcode schedules` last wrote them.
    @Published private(set) var schedulesByProject: [String: [PCodeSchedule]] = [:]
    /// Unsent text in a backlog task's start box (Peek or popup), by task ID. Not published:
    /// each box reads it once when it appears.
    var taskStartDrafts: [String: String] = [:]
    /// Run sessions already handed to `--archive-session`, so a refusal is not retried all day.
    var archivedScheduleRuns = Set<String>()

    /// The schedule each run session (or a schedule's target session) belongs to, by session ID.
    private var scheduleTitlesBySession: [String: String] = [:]
    /// Tasks taken in a blank pane before its session ID was created; bound on first report.
    private var pendingTakenTasks: [UUID: [(project: String, taskID: String)]] = [:]
    private let taskWatcher = PCodeTaskWatcher()
    private let trackedWorkWatcher = PCodeTrackedWorkWatcher()
    private let scheduleWatcher = PCodeScheduleWatcher()
    private var watcherSubscriptions: Set<AnyCancellable> = []
    private lazy var scheduleTicker = PCodeScheduleTicker { project, done in
        DispatchQueue.global(qos: .utility).async {
            let dir = FileManager.default.fileExists(atPath: project) ? project : NSHomeDirectory()
            _ = PCodeNativeCommands.runPcode(["schedules", "run-due", "-C", project], directory: dir, timeout: 60)
            DispatchQueue.main.async(execute: done)
        }
    }
    private var isSettledRun: (String) -> Bool = { _ in false }
    private var archiveRun: (String) -> Void = { _ in }

    /// Follow the files on disk and fire due schedules. Called once, by the service owner:
    /// `isSettledRun` says whether a run's session may leave the sidebar, `archiveRun` archives it.
    func start(isSettledRun: @escaping (String) -> Bool, archiveRun: @escaping (String) -> Void) {
        self.isSettledRun = isSettledRun
        self.archiveRun = archiveRun
        taskWatcher.$itemsByProject
            .receive(on: DispatchQueue.main)
            .sink { [weak self] map in
                guard let self, self.tasksByProject != map else { return }
                self.tasksByProject = map
            }
            .store(in: &watcherSubscriptions)
        trackedWorkWatcher.$itemsByProject
            .receive(on: DispatchQueue.main)
            .sink { [weak self] snapshots in
                guard let self else { return }
                self.trackedWorkIndex = PCodeTrackedWorkIndex(snapshots: snapshots, previous: self.trackedWorkIndex)
            }
            .store(in: &watcherSubscriptions)
        scheduleWatcher.$itemsByProject
            .receive(on: DispatchQueue.main)
            .sink { [weak self] map in
                self?.schedulesChanged(map)
            }
            .store(in: &watcherSubscriptions)
        if Self.firesSchedules { scheduleTicker.start() }
    }

    /// Watch the sidebar's `projects`, and the tasks of `boards` opened on other folders.
    func watch(projects: [String], boards: [String]) {
        trackedWorkWatcher.setProjects(projects + boards)
        taskWatcher.setProjects(projects + boards)
        scheduleWatcher.setProjects(projects)
    }

    // MARK: Tasks

    func tasks(for projectPath: String) -> [PCodeTask] {
        let normalized = PCodePaths.normalize(projectPath)
        guard !normalized.isEmpty else { return [] }
        if let cached = tasksByProject[normalized] {
            return cached
        }
        // Never perform synchronous disk I/O inside SwiftUI body: trigger an async watch/load.
        trackedWorkWatcher.ensureWatched(normalized)
        taskWatcher.ensureWatched(normalized)
        return []
    }

    func taskPrerequisites(for projectPath: String) -> [String: PCodeTask] {
        let project = PCodePaths.normalize(projectPath)
        return PCodeTaskBoard.prerequisites(tasks(for: project), trackedWork: trackedWorkIndex.board[project] ?? [:])
    }

    func trackedWork(for sessionID: String) -> [PCodeTrackedWorkItem] {
        trackedWorkIndex.bySession[sessionID] ?? []
    }

    func reloadTasks(projectPath: String) {
        taskWatcher.reload(projectPath: projectPath)
    }

    @discardableResult
    func addTask(
        title: String,
        body: String = "",
        blockedBy: [String] = [],
        model: String = "",
        projectPath: String
    ) -> PCodeTask? {
        let normalized = PCodePaths.normalize(projectPath)
        guard let created = try? PCodeTaskStore.create(
            projectPath: normalized,
            title: title,
            body: body,
            blockedBy: blockedBy,
            model: model
        ) else {
            return nil
        }
        taskWatcher.reload(projectPath: normalized)
        return created
    }

    @discardableResult
    func saveTask(_ task: PCodeTask, projectPath: String) -> PCodeTask? {
        let normalized = PCodePaths.normalize(projectPath)
        let saved = try? PCodeTaskStore.save(task, projectPath: normalized)
        taskWatcher.reload(projectPath: normalized)
        return saved
    }

    /// Saves a task's launch options as soon as they're picked, so the Peek, the task
    /// popup and the board all show the same model and effort.
    func setTaskLaunchOptions(model: String, effort: String, id: String, projectPath: String) {
        let normalized = PCodePaths.normalize(projectPath)
        guard var latest = PCodeTaskStore.get(id: id, projectPath: normalized),
              latest.model != model || latest.effort != effort else { return }
        latest.model = model
        latest.effort = effort
        _ = saveTask(latest, projectPath: normalized)
    }

    func updateBoardTask(_ task: PCodeTask, done: Bool, project: String) -> Bool {
        guard PCodeTaskStore.get(id: task.id, projectPath: project) == task,
              (try? PCodeTaskStore.setDone(done, id: task.id, projectPath: project)) != nil else { return false }
        taskWatcher.reload(projectPath: project)
        return true
    }

    /// Link a task taken in `paneID` to its session, now or once `sessionID` is known.
    func takeTask(id: String, project: String, paneID: UUID, sessionID: String?) {
        if let sessionID, !sessionID.isEmpty {
            _ = try? PCodeTaskStore.bindSession(sessionID, id: id, projectPath: project)
            taskWatcher.reload(projectPath: project)
        } else {
            pendingTakenTasks[paneID, default: []].append((project: project, taskID: id))
        }
    }

    /// `paneID` reported its session: link the tasks taken there before it had one.
    func bindTakenTasks(paneID: UUID, sessionID: String) {
        guard let pendingList = pendingTakenTasks.removeValue(forKey: paneID) else { return }
        var reloaded = Set<String>()
        for pending in pendingList {
            _ = try? PCodeTaskStore.bindSession(sessionID, id: pending.taskID, projectPath: pending.project)
            if reloaded.insert(pending.project).inserted {
                taskWatcher.reload(projectPath: pending.project)
            }
        }
    }

    func forgetTakenTasks(paneID: UUID) {
        pendingTakenTasks.removeValue(forKey: paneID)
    }

    // MARK: Scheduled prompts

    func schedules(for projectPath: String) -> [PCodeSchedule] {
        let normalized = PCodePaths.normalize(projectPath)
        guard !normalized.isEmpty else { return [] }
        if let cached = schedulesByProject[normalized] {
            return cached
        }
        scheduleWatcher.ensureWatched(normalized)
        return []
    }

    private func schedulesChanged(_ map: [String: [PCodeSchedule]]) {
        guard schedulesByProject != map else { return }
        var titles: [String: String] = [:]
        for schedule in map.values.joined() {
            for id in schedule.badgeSessionIDs where !id.isEmpty && titles[id] == nil {
                titles[id] = schedule.title
            }
        }
        scheduleTitlesBySession = titles
        schedulesByProject = map
        guard Self.firesSchedules else { return }
        scheduleTicker.update(map)
        archiveSettledScheduleRuns()
    }

    /// The schedule `sessionID` is a run of (or the session a schedule sends to), if any.
    func scheduleTitle(forSession sessionID: String?) -> String? {
        sessionID.flatMap { scheduleTitlesBySession[$0] }
    }

    /// Run `pcode ARGUMENTS` (a `schedules` command) for `projectPath` off the main thread.
    /// The app never writes a schedule file itself; `completion` gets the exit status and output.
    func runScheduleCommand(
        _ arguments: [String], projectPath: String, completion: @escaping (Int32, String) -> Void
    ) {
        let project = PCodePaths.normalize(projectPath)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let dir = FileManager.default.fileExists(atPath: project) ? project : NSHomeDirectory()
            let result = PCodeNativeCommands.runPcode(arguments, directory: dir)
            DispatchQueue.main.async {
                self?.scheduleWatcher.reload(projectPath: project)
                completion(result.status, result.output)
            }
        }
    }

    /// Keep each schedule's newest runs in the sidebar and archive the older ones, the way
    /// "Archive Session" does. Only a run that is closed and settled goes.
    func archiveSettledScheduleRuns() {
        guard Self.firesSchedules, !schedulesByProject.isEmpty else { return }
        let old = PCodeScheduleStore.runsToArchive(Array(schedulesByProject.values.joined())) { id in
            !archivedScheduleRuns.contains(id) && isSettledRun(id)
        }
        for id in old {
            archivedScheduleRuns.insert(id)
            archiveRun(id)
        }
    }
}
