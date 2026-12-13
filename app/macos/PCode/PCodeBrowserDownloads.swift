import AppKit
import WebKit

@MainActor
final class PCodeBrowserDownloads: NSObject, WKDownloadDelegate, NSOpenSavePanelDelegate {
    // WKDownload holds its delegate weakly. Keep each transfer and its destination
    // together until WebKit finishes, even if the user switches tabs.
    @MainActor private final class Transfer {
        let id = UUID().uuidString
        let download: WKDownload
        var panel: NSSavePanel?
        var destination: URL?
        var staging: URL?

        init(_ download: WKDownload) { self.download = download }

        func cleanUp() {
            panel?.cancel(nil)
            if let staging { try? FileManager.default.removeItem(at: staging) }
        }
    }

    private var transfers: [ObjectIdentifier: Transfer] = [:]
    var isActive: Bool { !transfers.isEmpty }

    // This ledger belongs to the tab, including its popups. Keep no file paths,
    // suggested names, response URLs or WebKit objects after a transfer ends.
    private enum Outcome: String { case completed, cancelled, failed }
    private var recent: [String] = []
    private var completed = 0

    private func record(_ transfer: Transfer, _ outcome: Outcome) {
        if outcome == .completed { completed += 1 }
        list.finished(id: transfer.id, state: {
            switch outcome {
            case .completed: return .completed
            case .cancelled: return .cancelled
            case .failed: return .failed
            }
        }())
        recent.insert("\(transfer.id): \(outcome.rawValue)", at: 0)
        if recent.count > 20 { recent.removeLast() }
    }

    func status() -> [String: Any] {
        let active = transfers.values.map { transfer in
            guard transfer.destination != nil else { return "\(transfer.id): awaiting save approval" }
            let progress = transfer.download.progress
            let total = progress.totalUnitCount > 0 ? " of \(progress.totalUnitCount)" : ""
            return "\(transfer.id): downloading (\(progress.completedUnitCount)\(total) bytes)"
        }
        let lines = active + recent
        return ["ok": true, "completed": completed,
                "message": lines.isEmpty ? "No downloads in this tab." : lines.joined(separator: "\n")]
    }

    var chooseDestination: (NSSavePanel, NSWindow?) async -> URL? = { panel, window in
        // Never let a hidden tab or a burst of scripted clicks spawn standalone panels.
        guard let window, window.isVisible, window.attachedSheet == nil else { return nil }
        let result = await panel.beginSheetModal(for: window)
        return result == .OK ? panel.url : nil
    }
    var reportFailure: (String) -> Void = { message in
        let alert = NSAlert()
        alert.messageText = "Download failed"
        alert.informativeText = message
        alert.runModal()
    }

    static func policy(for response: WKNavigationResponse) -> WKNavigationResponsePolicy {
        let disposition = (response.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")
        let type = disposition?.components(separatedBy: ";").first?.trimmingCharacters(in: .whitespacesAndNewlines)
        return type?.lowercased() == "attachment" || !response.canShowMIMEType ? .download : .allow
    }

    func panel(_ sender: Any, validate url: URL) throws {
        if FileManager.default.fileExists(atPath: url.path) {
            throw CocoaError(.fileWriteFileExists, userInfo: [
                NSLocalizedDescriptionKey: "A file already exists there. Choose a different name."
            ])
        }
    }

    /// The toolbar's downloads popover (`PCodeBrowserDownloadList`); tests pass their own.
    var list = PCodeBrowserDownloadList.shared

    func start(_ download: WKDownload) {
        let transfer = Transfer(download)
        transfers[ObjectIdentifier(download)] = transfer
        download.delegate = self
        list.started(id: transfer.id, progress: download.progress) { [weak self, weak download] in
            guard let download else { return }
            self?.cancel(download)
        }
    }

    /// Cancel from the downloads popover. WebKit reports nothing after an explicit cancel,
    /// so this settles the transfer itself, as `cancelAll` does.
    func cancel(_ download: WKDownload) {
        guard let transfer = transfers.removeValue(forKey: ObjectIdentifier(download)) else { return }
        record(transfer, .cancelled)
        download.cancel { _ in }
        transfer.cleanUp()
    }

    func cancelAll() {
        let pending = transfers.values
        transfers.removeAll()
        for transfer in pending {
            record(transfer, .cancelled)
            transfer.download.cancel { _ in }
            transfer.cleanUp()
        }
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String) async -> URL? {
        let key = ObjectIdentifier(download)
        guard let transfer = transfers[key] else { return nil }
        let panel = NSSavePanel()
        panel.delegate = self
        panel.title = "Save Download"
        panel.message = "Choose a new filename. Existing files won’t be replaced."
        panel.isExtensionHidden = false
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        let name = (suggestedFilename as NSString).lastPathComponent
        panel.nameFieldStringValue = name.isEmpty || name.hasPrefix(".") ? "Download" : name
        transfer.panel = panel
        let destination = await chooseDestination(panel, download.webView?.window)
        transfer.panel = nil
        guard transfers[key] != nil else { return nil }
        guard let destination else {
            transfers[key] = nil
            record(transfer, .cancelled)
            return nil
        }
        // WebKit requires a nonexistent file. Never delete an existing file to
        // satisfy that requirement or expose partial bytes at the selected path.
        do {
            guard !FileManager.default.fileExists(atPath: destination.path) else {
                transfers[key] = nil
                record(transfer, .failed)
                reportFailure("A file already exists there. Download again and choose a different name.")
                return nil
            }
            let directory = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                       appropriateFor: destination, create: true)
            transfer.staging = directory
            transfer.destination = destination
            list.destinationChosen(id: transfer.id, destination: destination)
            return directory.appendingPathComponent("download")
        } catch {
            transfers[key] = nil
            record(transfer, .failed)
            reportFailure("Could not prepare the download. Choose another folder and try again.")
            return nil
        }
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let transfer = transfers.removeValue(forKey: ObjectIdentifier(download)) else { return }
        defer { transfer.cleanUp() }
        guard let directory = transfer.staging, let destination = transfer.destination else {
            record(transfer, .failed)
            return
        }
        do {
            let file = directory.appendingPathComponent("download")
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            try FileManager.default.moveItem(at: file, to: destination)
            record(transfer, .completed)
        } catch {
            record(transfer, .failed)
            reportFailure("Could not save the download. Choose a different name or folder and try again.")
        }
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        guard let transfer = transfers.removeValue(forKey: ObjectIdentifier(download)) else { return }
        transfer.cleanUp()
        if (error as? URLError)?.code == .cancelled {
            record(transfer, .cancelled)
            return
        }
        record(transfer, .failed)
        // Network error descriptions can contain sensitive URLs.
        reportFailure("The transfer failed. Check your connection and try again.")
    }
}
