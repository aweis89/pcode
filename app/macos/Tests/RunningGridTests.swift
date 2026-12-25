import AppKit
import Foundation
import Testing
@testable import Pcode

struct RunningGridTests {
    private let ids = (0..<8).map { _ in UUID() }

    private func grid(_ running: [UUID], replaceable: Set<UUID> = []) -> RunningGrid {
        var grid = RunningGrid(returnSplit: SessionSplit())
        grid.update(running: running, replaceable: replaceable, exists: { _ in true })
        return grid
    }

    @Test func fillsColumnsBeforeAddingASecondRow() {
        let wide = CGSize(width: 1500, height: 900)
        #expect((0...6).map { RunningGrid.rows($0, in: wide) } == [[], [1], [2], [3], [2, 2], [3, 2], [3, 3]])
        #expect(RunningGrid.rows(6, in: CGSize(width: 800, height: 900)) == [2, 2])
        #expect(RunningGrid.rows(3, in: CGSize(width: 800, height: 900)) == [2, 1])
        // Too short for two rows, or too narrow for two columns.
        #expect(RunningGrid.rows(6, in: CGSize(width: 1500, height: 400)) == [3])
        #expect(RunningGrid.rows(6, in: CGSize(width: 300, height: 900)) == [1, 1])
    }

    @Test func framesFillTheSpaceWithoutOverlapping() {
        let size = CGSize(width: 1510, height: 910)
        let frames = RunningGrid.frames(5, in: size, gap: 10)
        #expect(frames.count == 5)
        #expect(frames[2].maxX == size.width && frames[4].maxX == size.width && frames[4].maxY == size.height)
        for (index, frame) in frames.enumerated() {
            #expect(!frames.dropFirst(index + 1).contains { $0.intersects(frame) })
        }
    }

    @Test func aFinishedSessionKeepsItsPlaceUntilOneIsNeeded() {
        var grid = grid(Array(ids[0..<6]))
        #expect(grid.tiles == Array(ids[0..<6]) && grid.waitingCount == 0)

        // Finished but unread: it stays, and the new session waits.
        let running = [ids[0], ids[1], ids[3], ids[4], ids[5], ids[6]]
        grid.update(running: running, replaceable: [], exists: { _ in true })
        #expect(grid.tiles == Array(ids[0..<6]) && grid.waitingCount == 1)

        grid.update(running: running, replaceable: [ids[2]], exists: { _ in true })
        #expect(grid.tiles == [ids[0], ids[1], ids[6], ids[3], ids[4], ids[5]] && grid.waitingCount == 0)

        // A running session never gives up its place.
        grid.update(running: running + [ids[7]], replaceable: Set(ids), exists: { _ in true })
        #expect(!grid.contains(ids[7]) && grid.waitingCount == 1)
    }

    @Test func aRemovedTileStaysOut() {
        var grid = grid(Array(ids[0..<3]))
        #expect(grid.remove(ids[2]) == ids[1])
        grid.update(running: Array(ids[0..<3]), replaceable: [], exists: { _ in true })
        #expect(grid.tiles == [ids[0], ids[1]] && grid.waitingCount == 0)
        #expect(grid.neighbour(of: ids[0], 1) == ids[1] && grid.neighbour(of: ids[1], 1) == nil)

        // Running sessions with no pane here count as waiting.
        grid.update(running: Array(ids[0..<2]), unattached: 2, replaceable: [], exists: { _ in true })
        #expect(grid.waitingCount == 2)

        // A closed session leaves too.
        grid.update(running: [], replaceable: [], exists: { $0 != ids[0] })
        #expect(grid.tiles == [ids[1]])
        #expect(grid.remove(ids[1]) == nil)
    }

    @Test func theFocusedTileAlwaysShows() {
        let grid = grid(Array(ids[0..<6]))
        let small = CGSize(width: 800, height: 900)
        #expect(grid.visible(in: small, focused: ids[5]) == [ids[0], ids[1], ids[2], ids[5]])
    }

    @Test @MainActor func leavingPutsTheSplitBack() throws {
        let ghostty = try #require((NSApp.delegate as? AppDelegate)?.ghostty)
        let workspace = Workspace(ghostty: ghostty)
        let root = Paths.normalize("/tmp/grid-\(UUID())")
        let panes = (0..<5).map { index in
            let hostID = "c02b000\(index)"
            let session = ComposerSession(
                directory: root, resumeSessionID: nil, launchHostID: hostID, existingHostID: hostID)
            return SessionPane(composer: session, directory: root, projectPath: root, sessionID: "grid-\(index)")
        }
        defer {
            workspace.browserRegistry.stop()
            for pane in panes { pane.browserStore.teardown(); pane.composer.stop() }
        }
        workspace.presentedSpaceID = workspace.browserRegistry.activeSpaceID
        workspace.resources.panes = panes
        workspace.selected = panes[0].id
        workspace.detailSize = CGSize(width: 1400, height: 900)
        workspace.addSessionColumn(panes[1])
        let split = workspace.sessionSplit

        // Nothing is running: there is nothing to show.
        workspace.openRunningGrid()
        #expect(workspace.runningGrid == nil && workspace.sessionSplit == split)

        func open() {
            var grid = RunningGrid(returnSplit: split)
            grid.update(running: [panes[2].id, panes[3].id], replaceable: [], exists: { _ in true })
            workspace.runningGrid = grid
            var single = SessionSplit()
            single.select(panes[2].id)
            workspace.sessionSplit = single
            workspace.select(panes[2], recordHistory: false)
        }

        open()
        #expect(workspace.runningGrid != nil && workspace.hasSessionPlace(panes[3].id))
        #expect(workspace.sessionNeighbour(1) == panes[3].id)
        workspace.focusSessionColumn(panes[3])
        #expect(workspace.selectedPane === panes[3] && workspace.runningGrid != nil)
        workspace.closeRunningGrid()
        #expect(workspace.sessionSplit == split && workspace.selectedPane === panes[0])

        // Choosing a session that isn't a tile leaves the grid, and lands where it would have.
        open()
        workspace.select(panes[4], recordHistory: false)
        #expect(workspace.runningGrid == nil && workspace.splitPanes.map(\.id) == [panes[4].id, panes[1].id])
        workspace.select(panes[0], recordHistory: false)

        // Taking tiles out moves focus on, and the last one out closes the grid.
        open()
        workspace.removeFromRunningGrid(panes[2])
        #expect(workspace.selectedPane === panes[3] && workspace.runningGrid?.tiles == [panes[3].id])
        workspace.removeFromRunningGrid(panes[3])
        #expect(workspace.runningGrid == nil && workspace.splitPanes.map(\.id) == [panes[0].id, panes[1].id])

        // The split underneath still belongs to this window, so it can't hibernate or be taken.
        open()
        #expect(workspace.holdsSession(panes[1].id) && !workspace.hasSessionPlace(panes[1].id))

        // Leaving it for another surface's sake doesn't bring Sessions forward.
        workspace.spaceLayout.activate(.browser)
        workspace.closeRunningGrid(showingSessions: false)
        #expect(workspace.spaceLayout.focused == .browser && workspace.sessionSplit == split)
        workspace.spaceLayout.activate(.sessions)

        // Closing the last tile's session goes back to the split as it was.
        open()
        workspace.removeFromRunningGrid(panes[3])
        workspace.close(panes[2])
        #expect(workspace.runningGrid == nil && workspace.splitPanes.map(\.id) == [panes[0].id, panes[1].id])
        #expect(workspace.selectedPane === panes[0])
    }
}
