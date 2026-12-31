import AppKit

/// Clicking a box in a drawing quotes it above the editor, as a question in an answer does.
extension TranscriptDocumentView {
    struct BoxInDrawing: Equatable {
        let rowID: String
        let box: DrawingBox
    }

    private func drawing(inRow id: String) -> DrawingView? { (mountedViews[id] as? FigureRowView)?.drawing }

    func drawingBoxes(inRow id: String) -> [BoxInDrawing] {
        drawing(inRow: id)?.boxes.map { BoxInDrawing(rowID: id, box: $0) } ?? []
    }

    func drawingBox(at point: CGPoint) -> BoxInDrawing? {
        guard let index = rowIndex(under: point), let view = drawing(inRow: items[index].id),
              let box = view.box(at: view.convert(point, from: self)) else { return nil }
        return BoxInDrawing(rowID: items[index].id, box: box)
    }

    func hoverBox(_ found: BoxInDrawing?) {
        let view = found.flatMap { drawing(inRow: $0.rowID) }
        if boxHover !== view { boxHover?.hoveredBox = nil }
        boxHover = view
        view?.hoveredBox = found?.box
    }

    /// Nothing if its row has scrolled away or another drawing has taken its place.
    func ask(about found: BoxInDrawing) {
        guard let onAskAbout, let index = indexOfItem(id: found.rowID), let view = drawing(inRow: found.rowID),
              view.boxes.contains(found.box),
              let quote = view.quote(
                  found.box, turnPrompt: TranscriptRowTurn.owning(itemAt: index, in: items)?.promptText ?? "")
        else { return }
        onAskAbout(quote)
    }
}
