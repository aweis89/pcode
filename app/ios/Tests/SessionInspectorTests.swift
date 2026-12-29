import Foundation
import Testing

@testable import PcodeMobile

struct SessionInspectorTests {
    private let file = Changes.File(id: "f", path: "Sources/A.swift", kind: "modified", added: 1, removed: 0)

    private func opened(inColumn: Bool, file: Changes.File? = nil) -> SessionInspector {
        var inspector = SessionInspector()
        inspector.place(inColumn: inColumn)
        inspector.show(.changes)
        if let file { inspector.open(file) }
        return inspector
    }

    @Test(arguments: [true, false]) func resizingMovesThePanel(startsInColumn: Bool) {
        var inspector = opened(inColumn: startsInColumn)
        for inColumn in [!startsInColumn, startsInColumn] {
            inspector.place(inColumn: inColumn)
            // The one that had it reports that it closed.
            if inColumn { inspector.showsSheet = false }
            inspector.sheetClosed()
            #expect(inspector.panel == .changes)
            #expect(inspector.showsColumn == inColumn)
            #expect(inspector.showsSheet == !inColumn)
        }
    }

    @Test(arguments: [true, false]) func aDiffStaysUpThroughResizing(startsInColumn: Bool) {
        var inspector = opened(inColumn: startsInColumn, file: file)
        for inColumn in [startsInColumn, !startsInColumn, startsInColumn] {
            inspector.place(inColumn: inColumn)
            #expect(inspector.showsSheet)
            #expect(inspector.path == [file])
            #expect(inspector.showsColumn == inColumn)
        }
    }

    @Test func closingADiffOverTheColumnReturnsToIt() {
        var inspector = opened(inColumn: true, file: file)
        inspector.showsSheet = false
        #expect(!inspector.showsSheet)
        #expect(inspector.showsColumn)
        #expect(inspector.path == [file], "It still shows while the sheet slides away")
        inspector.sheetClosed()
        #expect(inspector.path.isEmpty)
    }

    @Test func goingBackInTheSheetReturnsToTheList() {
        var inspector = opened(inColumn: false, file: file)
        inspector.path = []
        #expect(inspector.showsSheet)
        #expect(inspector.file == nil)
    }

    @Test func closingTheSheetReturnsToTheConversation() {
        var inspector = opened(inColumn: false, file: file)
        inspector.showsSheet = false
        inspector.sheetClosed()
        #expect(!inspector.showsSheet)
        inspector.place(inColumn: true)
        #expect(!inspector.showsColumn)
        inspector.show(.changes)
        #expect(!inspector.showsSheet, "The last diff doesn't come back")
    }

    @Test func aClosingDiffDoesNotComeBackWhenResized() {
        var inspector = opened(inColumn: true, file: file)
        inspector.showsSheet = false
        inspector.place(inColumn: false)
        #expect(inspector.showsSheet)
        #expect(inspector.path.isEmpty)
    }

    @Test func aFileOpenedWhileTheLastDiffClosesStays() {
        var inspector = opened(inColumn: true, file: file)
        inspector.showsSheet = false
        inspector.open(file)
        inspector.sheetClosed()
        #expect(inspector.showsSheet)
        #expect(inspector.path == [file])
    }
}
