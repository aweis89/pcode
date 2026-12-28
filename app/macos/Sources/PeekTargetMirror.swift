import Combine
import Foundation

/// Publishes only `peek.target` changes so sidebar rows can outline the peeked item
/// without invalidating `Workspace` or re-rendering on Peek load-state updates.
final class PeekTargetMirror: ObservableObject {
    @Published private(set) var target: PeekTarget?
    private var subscription: AnyCancellable?

    static let inactive = PeekTargetMirror()
    private init() {}

    init(peek: PeekController) {
        self.target = peek.target
        self.subscription = peek.$target
            .removeDuplicates { $0 == $1 && $0?.searchMatch == $1?.searchMatch }
            .dropFirst()
            .sink { [weak self] target in
                self?.target = target
            }
    }

    /// True when Peek is previewing this session's row (never the selected row, which has its own fill).
    func isPeeked(paneID: UUID?, sessionID: String?, selectedPaneID: UUID?) -> Bool {
        if let paneID, paneID == selectedPaneID { return false }
        return target?.matches(paneID: paneID, sessionID: sessionID) == true
    }

    /// True when Peek is previewing this backlog task.
    func isPeeked(taskID: String, projectPath: String) -> Bool {
        guard let taskTarget = target?.taskTarget else { return false }
        return taskTarget.task.id == taskID && taskTarget.projectPath == projectPath
    }
}
