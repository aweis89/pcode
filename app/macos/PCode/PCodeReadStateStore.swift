import Combine
import Foundation

/// What the user has read, and which sessions want attention, shared by every window.
final class PCodeReadStateStore: ObservableObject {
    let objectWillChange = ObservableObjectPublisher()
}
