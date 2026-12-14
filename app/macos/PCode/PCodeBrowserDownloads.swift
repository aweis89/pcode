import AppKit
import WebKit

@MainActor
final class PCodeBrowserDownloads: NSObject, WKDownloadDelegate, NSOpenSavePanelDelegate {
    // WKDownload holds its delegate weakly. Keep each transfer and its destination
    // together until WebKit finishes, even if the user switches tabs.
    @MainActor private final class Transfer {
        let id = UUID().uuidString
        let download: WKDownload
        let triggeredByAgent: Bool
        var panel: NSSavePanel?
        var suggestedName: String?
        var destination: URL?
        var staging: URL?
        var allowOverwrite = false

        init(_ download: WKDownload, triggeredByAgent: Bool) {
            self.download = download
            self.triggeredByAgent = triggeredByAgent
        }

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

    private func record(_ transfer: Transfer, _ outcome: Outcome, byteCount: Int64? = nil) {
        if outcome == .completed { completed += 1 }
        list.finished(
            id: transfer.id,
            state: {
                switch outcome {
                case .completed: return .completed
                case .cancelled: return .cancelled
                case .failed: return .failed
                }
            }(),
            destination: outcome == .completed ? transfer.destination : nil,
            byteCount: byteCount
        )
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

    /// Whether human-initiated downloads save straight to `downloadsDirectory` without prompting.
    /// Agent-triggered downloads always use the save panel regardless of this setting.
    var autoSaveEnabled: () -> Bool = { PCodeBrowserSettingsStore.shared.autoSaveDownloads }
    var downloadsDirectory: () -> URL? = {
        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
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

    /// Reduces a server-supplied filename to a safe single path component.
    nonisolated static func sanitizedFilename(_ suggested: String) -> String {
        let component = (suggested as NSString).lastPathComponent
        guard component != "/", component != ".", component != ".." else { return "Download" }
        let stripped = component
            .components(separatedBy: .controlCharacters)
            .joined()
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stripped.isEmpty, !stripped.hasPrefix(".") else { return "Download" }
        return stripped
    }

    /// Finder-style unique destination in `directory` (`file.pdf`, `file (1).pdf`, `file (2).pdf`, …),
    /// skipping both existing items on disk (including dangling symlinks) and any paths in `excluding`.
    nonisolated static func uniqueDestination(
        for filename: String,
        in directory: URL,
        excluding: Set<URL> = []
    ) -> URL {
        let clean = sanitizedFilename(filename)
        let first = directory.appendingPathComponent(clean)
        let fm = FileManager.default
        let isTaken: (URL) -> Bool = { url in
            if excluding.contains(url.standardizedFileURL) { return true }
            if fm.fileExists(atPath: url.path) { return true }
            var st = stat()
            return lstat(url.path, &st) == 0
        }
        if !isTaken(first) { return first }
        let ext = first.pathExtension
        let stem = ext.isEmpty ? clean : first.deletingPathExtension().lastPathComponent
        let suffix = ext.isEmpty ? "" : ".\(ext)"
        for index in 1...10_000 {
            let candidate = directory.appendingPathComponent("\(stem) (\(index))\(suffix)")
            if !isTaken(candidate) { return candidate }
        }
        return directory.appendingPathComponent("\(stem) (\(UUID().uuidString))\(suffix)")
    }

    func panel(_ sender: Any, validate url: URL) throws {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
            throw CocoaError(.fileWriteFileExists, userInfo: [
                NSLocalizedDescriptionKey: "A folder already exists there. Choose a file name."
            ])
        }
    }

    /// The toolbar's downloads popover (`PCodeBrowserDownloadList`); tests pass their own.
    var list = PCodeBrowserDownloadList.shared

    func start(_ download: WKDownload, triggeredByAgent: Bool = false) {
        let transfer = Transfer(download, triggeredByAgent: triggeredByAgent)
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
        let name = Self.sanitizedFilename(suggestedFilename)
        transfer.suggestedName = name

        let useSavePanel = transfer.triggeredByAgent || !autoSaveEnabled()
        let destination: URL
        if useSavePanel {
            let panel = NSSavePanel()
            panel.delegate = self
            panel.title = "Save Download"
            panel.message = transfer.triggeredByAgent
                ? "An agent requested this download. Choose where to save it."
                : "Choose where to save this download."
            panel.isExtensionHidden = false
            panel.directoryURL = downloadsDirectory()
            panel.nameFieldStringValue = name
            transfer.panel = panel
            let chosen = await chooseDestination(panel, download.webView?.window)
            transfer.panel = nil
            guard transfers[key] != nil else { return nil }
            guard let chosen else {
                transfers[key] = nil
                record(transfer, .cancelled)
                return nil
            }
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: chosen.path, isDirectory: &isDirectory), isDirectory.boolValue {
                transfers[key] = nil
                record(transfer, .failed)
                reportFailure("A folder already exists there. Download again and choose a file name.")
                return nil
            }
            transfer.allowOverwrite = true
            destination = chosen
        } else {
            guard let dir = downloadsDirectory() else {
                transfers[key] = nil
                record(transfer, .failed)
                reportFailure("Could not locate your Downloads folder.")
                return nil
            }
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            } catch {
                transfers[key] = nil
                record(transfer, .failed)
                reportFailure("Could not prepare your Downloads folder.")
                return nil
            }
            let reserved = Set(transfers.values.compactMap { $0.destination?.standardizedFileURL })
            transfer.allowOverwrite = false
            destination = Self.uniqueDestination(for: name, in: dir, excluding: reserved)
        }

        // WebKit requires a nonexistent file. Stage inside an item-replacement directory so
        // partial bytes never land at the destination and an existing file stays intact if
        // the transfer fails or is cancelled.
        do {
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
            let finalDestination = try moveCompletedFile(file, for: transfer, target: destination)
            transfer.destination = finalDestination
            let byteCount = (try? FileManager.default.attributesOfItem(atPath: finalDestination.path)[.size] as? NSNumber)?.int64Value
            record(transfer, .completed, byteCount: byteCount)
        } catch {
            record(transfer, .failed)
            reportFailure("Could not save the download. Choose a different name or folder and try again.")
        }
    }

    private func moveCompletedFile(_ file: URL, for transfer: Transfer, target: URL) throws -> URL {
        let fm = FileManager.default
        if transfer.allowOverwrite {
            var isDirectory: ObjCBool = false
            if fm.fileExists(atPath: target.path, isDirectory: &isDirectory) {
                guard !isDirectory.boolValue else { throw CocoaError(.fileWriteFileExists) }
                _ = try fm.replaceItemAt(target, withItemAt: file)
                return target
            }
            do {
                try fm.moveItem(at: file, to: target)
                return target
            } catch let error as CocoaError where error.code == .fileWriteFileExists {
                var isDirAfter: ObjCBool = false
                if fm.fileExists(atPath: target.path, isDirectory: &isDirAfter), isDirAfter.boolValue {
                    throw error
                }
                _ = try fm.replaceItemAt(target, withItemAt: file)
                return target
            }
        }
        var candidate = target
        var tried: Set<URL> = []
        var attempts = 0
        while true {
            do {
                try fm.moveItem(at: file, to: candidate)
                return candidate
            } catch let error as CocoaError where error.code == .fileWriteFileExists && attempts < 100 {
                attempts += 1
                tried.insert(candidate.standardizedFileURL)
                let reserved = tried.union(transfers.values.compactMap { $0.destination?.standardizedFileURL })
                candidate = Self.uniqueDestination(
                    for: transfer.suggestedName ?? candidate.lastPathComponent,
                    in: candidate.deletingLastPathComponent(),
                    excluding: reserved
                )
            }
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
