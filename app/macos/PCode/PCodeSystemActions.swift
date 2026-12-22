import AppKit

/// Small hand-offs to Finder and the clipboard, shared by menus.
enum PCodeSystemActions {
    static func reveal(_ directory: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: directory)])
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
