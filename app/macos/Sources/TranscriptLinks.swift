import AppKit

/// Where a link in the transcript leads.
extension TranscriptDocumentView {
    func openLink(_ url: URL) {
        if let taskID = TaskLink.taskID(from: url) {
            onOpenTask?(taskID)
        } else if let hash = CommitLink.hash(from: url) {
            onOpenCommit?(hash)
        } else if let page = WebPage.linked(by: url) {
            WebPage.follow(page, from: self) { [weak self] in self?.openFile(url) }
        } else if url.scheme?.lowercased() == "file" {
            openFile(url)
        } else if SystemURLHandler.isSessionLink(url) {
            // Not through macOS, which would hand it to the installed app from a test build.
            SystemURLHandler.shared.open(url)
        } else {
            NSWorkspace.shared.open(url)
        }
    }

    /// Opens a page's HTML in the session's own editor, where there is one.
    var sourceOpener: ((URL) -> Void)? {
        guard onInspectFile != nil else { return nil }
        return { [weak self] in self?.openFile($0) }
    }

    private func openFile(_ url: URL) {
        if let onInspectFile,
           let target = ExternalEditor.inspectorFileTarget(for: url),
           ExternalEditor.canOpenInInspectorFiles(atPath: target.path)
        {
            onInspectFile(target.path, target.startLine, target.endLine)
        } else if !ExternalEditor.open(fileURL: url) {
            NSSound.beep()
        }
    }
}
