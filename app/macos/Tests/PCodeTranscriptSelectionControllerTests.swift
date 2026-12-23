import AppKit
import Testing
@testable import Pcode

/// The transcript's selection and find index over plain values, with no view: rows are IDs
/// ten characters long unless a test says otherwise.
struct PCodeTranscriptSelectionControllerTests {
    @MainActor private final class Fixture {
        private(set) var shown = 0
        private(set) var textChanges = 0
        private(set) lazy var controller = PCodeTranscriptSelectionController(view: .init(
            showSelection: { [unowned self] in shown += 1 },
            selectedTextChanged: { [unowned self] in textChanges += 1 }))
    }

    private static func selection(_ anchor: (Int, Int), _ focus: (Int, Int)) -> PCodeTranscriptSelection {
        PCodeTranscriptSelection(
            anchor: .init(itemIndex: anchor.0, utf16Offset: anchor.1),
            focus: .init(itemIndex: focus.0, utf16Offset: focus.1))
    }

    private static func rows(_ ids: String) -> [PCodeTranscriptItem] {
        ids.map {
            PCodeTranscriptItem(
                id: String($0), payload: .prose(markdown: "", referenceDefinitions: "", copyMarkdown: nil))
        }
    }

    /// `selection` over the rows `old`, once they have become `new`.
    private static func remapped(
        _ selection: PCodeTranscriptSelection, from old: String, to new: String, length: Int = 10
    ) -> PCodeTranscriptSelection? {
        let ids = new.map(String.init)
        return PCodeTranscriptSelection.Endpoints(of: selection, in: rows(old))?
            .selection(rowIndex: { ids.firstIndex(of: $0) }, textLength: { _ in length })
    }

    // MARK: Values

    @Test func aSelectionIsFoundAgainByItsRows() {
        let backwards = Self.selection((2, 4), (1, 3))
        #expect(Self.remapped(backwards, from: "abc", to: "abc") == backwards)
        #expect(Self.remapped(backwards, from: "abc", to: "xabc") == Self.selection((3, 4), (2, 3)))
        #expect(Self.remapped(backwards, from: "abc", to: "bc") == Self.selection((1, 4), (0, 3)))
        #expect(Self.remapped(backwards, from: "abc", to: "ab") == nil)
        #expect(Self.remapped(backwards, from: "abc", to: "ac") == nil)
        // Shorter text pulls an end in; nothing left between the ends is an empty selection.
        #expect(Self.remapped(Self.selection((0, 1), (0, 9)), from: "a", to: "a", length: 5)
            == Self.selection((0, 1), (0, 5)))
        #expect(Self.remapped(Self.selection((0, 6), (0, 9)), from: "a", to: "a", length: 5)?.isEmpty == true)
        #expect(PCodeTranscriptSelection.Endpoints(of: Self.selection((0, 0), (3, 1)), in: Self.rows("abc")) == nil)
    }

    @Test func aSelectionIsKeptInsideTheRowsThereAre() {
        func clamped(_ selection: PCodeTranscriptSelection, rowCount: Int) -> PCodeTranscriptSelection? {
            selection.clamped(rowCount: rowCount, textLength: { _ in 10 })
        }
        #expect(clamped(Self.selection((0, 2), (1, 5)), rowCount: 2) == Self.selection((0, 2), (1, 5)))
        #expect(clamped(Self.selection((0, 2), (4, 5)), rowCount: 2) == Self.selection((0, 2), (1, 10)))
        #expect(clamped(Self.selection((0, 2), (1, 50)), rowCount: 2) == Self.selection((0, 2), (1, 10)))
        #expect(clamped(Self.selection((3, 1), (4, 5)), rowCount: 2)?.isEmpty == true)
        #expect(clamped(Self.selection((0, 2), (1, 5)), rowCount: 0) == nil)
    }

    @Test func everythingRunsFromTheFirstRowToTheEndOfTheLast() {
        #expect(PCodeTranscriptSelection.all(rowCount: 3, textLength: { $0 * 4 }) == Self.selection((0, 0), (2, 8)))
        #expect(PCodeTranscriptSelection.all(rowCount: 0, textLength: { _ in 10 }) == nil)
    }

    // MARK: Pressing and dragging

    @Test @MainActor func aClickSelectsNothingAndADragDoes() {
        let fixture = Fixture()
        let controller = fixture.controller
        controller.press(at: .init(itemIndex: 1, utf16Offset: 3))
        #expect(controller.isDragging && controller.pressIsClick && !controller.hasSelectedText)
        #expect(fixture.shown == 1)
        #expect(fixture.textChanges == 0)

        #expect(controller.dragMoved())
        controller.extend(to: .init(itemIndex: 0, utf16Offset: 2))
        #expect(!controller.pressIsClick)
        #expect(controller.selection == Self.selection((1, 3), (0, 2)))
        #expect(fixture.shown == 2)
        #expect(fixture.textChanges == 1)

        controller.release()
        #expect(!controller.isDragging)
        #expect(!controller.dragMoved())
        controller.select(nil)
        #expect(fixture.textChanges == 2)
    }

    @Test @MainActor func aPressThatOpenedAPreviewNeitherClicksNorDrags() {
        let fixture = Fixture()
        let controller = fixture.controller
        controller.press(at: .init(itemIndex: 0, utf16Offset: 0))
        controller.previewOpened()
        #expect(!controller.pressIsClick)
        #expect(!controller.dragMoved())
        controller.press(at: .init(itemIndex: 0, utf16Offset: 0))
        #expect(controller.pressIsClick)
    }

    @Test @MainActor func onlyAPressKeepsAnEmptySelectionAsRowsChange() {
        let fixture = Fixture()
        let controller = fixture.controller
        controller.press(at: .init(itemIndex: 0, utf16Offset: 9))
        controller.clamp(rowCount: 1, textLength: { _ in 5 })
        #expect(controller.selection == Self.selection((0, 5), (0, 5)))
        controller.release()
        controller.clamp(rowCount: 1, textLength: { _ in 5 })
        #expect(controller.selection == nil)
    }

    // MARK: Find index

    @Test @MainActor func theFindIndexIsBuiltOnlyWhenAskedForAndOncePerChange() {
        let find = PCodeTranscriptFind()
        var reads = 0
        func length() -> Int {
            find.index(rowCount: 3, textLength: { _ in reads += 1; return 4 }).totalUTF16Length
        }
        find.contentWillChange()
        find.contentDidChange()
        #expect(reads == 0)
        #expect(length() == 14)
        #expect(length() == 14)
        #expect(reads == 3)
        find.contentDidChange()
        #expect(reads == 3)
        #expect(length() == 14)
        #expect(reads == 6)
    }
}
