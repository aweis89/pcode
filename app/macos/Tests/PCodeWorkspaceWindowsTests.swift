import AppKit
import Testing
@testable import Ghostty

@Suite
struct PCodeWorkspaceWindowsTests {
    typealias State = PCodeWorkspaceWindowState
    private let main = NSRect(x: 0, y: 0, width: 1440, height: 900)
    private let external = NSRect(x: -1920, y: 0, width: 1920, height: 1080)

    @Test func restoreKeepsFocusOrderAndFramesAndSkipsDeletedOrRepeatedSpaces() throws {
        let first = State(spaceID: UUID(), frame: external)
        let second = State(spaceID: UUID(), frame: main)
        let removed = State(spaceID: UUID(), frame: main)
        let duplicate = State(spaceID: first.spaceID, frame: main)
        let data = try JSONEncoder().encode([removed, first, duplicate, second])
        let result = State.restored(from: data, available: [second.spaceID, first.spaceID, UUID()])
        #expect(result == [first, second])
        #expect(State.restored(from: data, available: [UUID()]).isEmpty)
        #expect(State.restored(from: nil, available: [first.spaceID]).isEmpty)
        #expect(State.restored(from: Data("broken".utf8), available: [first.spaceID]).isEmpty)
    }

    @Test func missingDisplayMakesFrameReachableWithoutMovingWindowsOnPresentDisplays() {
        let saved = external.insetBy(dx: 30, dy: 20)
        #expect(State.visibleFrame(saved, on: [main, external]) == saved)
        #expect(State.visibleFrame(saved, on: [main]) == main)
        let clipped = NSRect(x: 1200, y: 800, width: 900, height: 600)
        #expect(State.visibleFrame(clipped, on: [main]) == NSRect(x: 540, y: 300, width: 900, height: 600))
        #expect(State.visibleFrame(.zero, on: [main]) == nil)
        #expect(State.visibleFrame(saved, on: []) == nil)
    }

    @Test @MainActor func keyWindowAndItsChildrenOverrideMostRecentWindow() {
        func window() -> NSWindow {
            NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true)
        }
        let recent = window(), other = window(), child = window()
        let windows = [recent, other]
        #expect(PCodeWorkspaceWindows.target(for: nil, among: []) == nil)
        #expect(PCodeWorkspaceWindows.target(for: nil, among: windows) == 0)
        #expect(PCodeWorkspaceWindows.target(for: child, among: windows) == 0)
        #expect(PCodeWorkspaceWindows.target(for: other, among: windows) == 1)
        other.addChildWindow(child, ordered: .above)
        defer { other.removeChildWindow(child) }
        #expect(PCodeWorkspaceWindows.target(for: child, among: windows) == 1)
    }
}
