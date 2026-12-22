import Combine
import Foundation

/// Tasks, the board and scheduled prompts, shared by every window.
final class PCodeTaskBoardStore: ObservableObject {
    let objectWillChange = ObservableObjectPublisher()
}
