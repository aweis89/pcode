import AppKit
import Foundation
import UniformTypeIdentifiers

extension PCodeBrowserRegistry {
    /// Favourites, then each space's pinned tabs (open or closed) in sidebar order, for export.
    /// A pinned tab's folder nests under its space's folder.
    func exportableBookmarks() -> [PCodeBrowserBookmark] {
        refresh()
        var result = allFavorites.map { fav in
            let live = entries.first { $0.favoriteID == fav.id }
            let title = fav.customTitle.flatMap { $0.isEmpty ? nil : $0 } ?? live?.title ?? fav.host
            return PCodeBrowserBookmark(title: title, url: fav.url, folderPath: ["Favourites"])
        }
        for space in spaces {
            let live = entries.filter { $0.pinned && $0.favoriteID == nil && $0.sessionID == nil && $0.spaceID == space.id }
            let closed = dormant.filter { $0.spaceID == space.id }
            for item in PCodeBrowserPinnedItem.merge(live, closed) {
                let url: String?
                let title: String
                let folder: String?
                switch item {
                case .live(let entry):
                    url = Self.safeURL(entry.url)
                    title = entry.title
                    folder = entry.folder
                case .dormant(let tab):
                    url = tab.url
                    title = tab.title
                    folder = tab.folder
                }
                guard let url else { continue }
                result.append(PCodeBrowserBookmark(title: title, url: url, folderPath: [space.name] + [folder].compactMap { $0 }))
            }
        }
        // Project paths and profile assignments are local, not portable folder names.
        for bookmark in libraryBookmarks {
            result.append(PCodeBrowserBookmark(title: bookmark.title, url: bookmark.url,
                folderPath: ["Bookmarks"] + [bookmark.folder].compactMap { $0 }))
        }
        return result
    }
}

/// Import and export of bookmarks from the Browser settings and the ⌘T palette.
@MainActor
enum PCodeBrowserBookmarksController {
    private static var registry: PCodeBrowserRegistry? {
        PCodeWorkspaceController.existing?.workspace.browserRegistry
    }

    /// New pinned tabs and favourites browse as the active space's profile, else the default.
    private static var importProfileID: UUID {
        registry?.activeSpaceProfileID ?? PCodeBrowserProfile.defaultID
    }

    /// Upper bound on imported bookmark files (Arc's sidebar JSON can reach tens of MB).
    private nonisolated static let maxImportFileBytes = 100 * 1024 * 1024

    private nonisolated static func readImportFile(_ url: URL) throws -> Data {
        if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
           size > maxImportFileBytes {
            throw PCodeBrowserBookmarkError.unreadable("The file is larger than 100 MB.")
        }
        return try Data(contentsOf: url)
    }

    static func importBookmarks(from location: PCodeBrowserBookmarkLocation) {
        Task.detached(priority: .userInitiated) {
            enum Outcome: Sendable {
                case loaded(PCodeBrowserBookmarkImport)
                case readFailed(any Error)
                case parseFailed(any Error)
            }
            let outcome: Outcome
            do {
                let data = try Self.readImportFile(location.file)
                do {
                    let imported: PCodeBrowserBookmarkImport
                    switch location.browser {
                    case .chrome, .brave, .edge:
                        imported = PCodeBrowserBookmarkImport(
                            bookmarks: try PCodeBrowserBookmarkParser.chromium(data, source: location.browser.name))
                    case .safari:
                        imported = PCodeBrowserBookmarkImport(bookmarks: try PCodeBrowserBookmarkParser.safari(data))
                    case .arc:
                        imported = try PCodeBrowserBookmarkParser.arc(data)
                    }
                    outcome = .loaded(imported)
                } catch {
                    outcome = .parseFailed(error)
                }
            } catch {
                outcome = .readFailed(error)
            }
            await MainActor.run {
                switch outcome {
                case .loaded(let imported):
                    finish(imported, sourceName: location.displayName)
                case .readFailed(let error):
                    showReadError(error, location: location)
                case .parseFailed(let error):
                    alert("Couldn\u{2019}t Import from \(location.displayName)", error.localizedDescription)
                }
            }
        }
    }

    /// A Netscape bookmarks HTML file chosen by the user (what every browser's export writes).
    static func importHTMLFile() {
        let panel = NSOpenPanel()
        panel.title = "Import Bookmarks"
        panel.message = "Choose a bookmarks HTML file exported from any browser."
        panel.allowedContentTypes = [.html]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let fileName = url.lastPathComponent
        let sourceName = url.deletingPathExtension().lastPathComponent
        Task.detached(priority: .userInitiated) {
            let result: Result<[PCodeBrowserBookmark], any Error> = Result {
                let data = try Self.readImportFile(url)
                let html = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
                return PCodeBrowserBookmarkParser.netscapeHTML(html)
            }
            await MainActor.run {
                switch result {
                case .failure(let error):
                    let detail = (error as? PCodeBrowserBookmarkError)?.localizedDescription
                        ?? "\u{201C}\(fileName)\u{201D} couldn\u{2019}t be opened."
                    alert("Couldn\u{2019}t Read the File", detail)
                case .success(let bookmarks):
                    guard !bookmarks.isEmpty else {
                        alert("No Bookmarks Found", "\u{201C}\(fileName)\u{201D} has no web links in bookmarks HTML format.")
                        return
                    }
                    finish(PCodeBrowserBookmarkImport(bookmarks: bookmarks), sourceName: sourceName)
                }
            }
        }
    }

    static func exportBookmarks() {
        guard let registry else { return }
        let bookmarks = registry.exportableBookmarks()
        guard !bookmarks.isEmpty else {
            alert("Nothing to Export", "Save a bookmark, pin a tab or add a favourite first.")
            return
        }
        let panel = NSSavePanel()
        panel.title = "Export Bookmarks"
        panel.message = "Favourites and pinned tabs, as bookmarks HTML any browser can import."
        panel.nameFieldStringValue = "Pcode Bookmarks.html"
        panel.allowedContentTypes = [.html]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try PCodeBrowserBookmarkExporter.html(bookmarks).write(to: url, atomically: true, encoding: .utf8)
        } catch {
            alert("Couldn\u{2019}t Export Bookmarks", error.localizedDescription)
        }
    }

    private static func finish(_ imported: PCodeBrowserBookmarkImport, sourceName: String) {
        guard let registry else { return }
        guard !imported.isEmpty else {
            alert("No Bookmarks Found", "\(sourceName) has no web bookmarks to import.")
            return
        }
        let summary = registry.importBookmarks(imported, sourceName: sourceName, profileID: importProfileID)
        alert("Imported from \(sourceName)", message(for: summary), style: .informational)
    }

    static func message(for summary: PCodeBrowserRegistry.ImportSummary) -> String {
        var parts: [String] = []
        if summary.pinned > 0 {
            let tabs = summary.pinned == 1 ? "1 bookmark" : "\(summary.pinned) bookmarks"
            parts.append("\(tabs) became pinned tabs in the \u{201C}\(summary.spaceName ?? "")\u{201D} space.")
        }
        if summary.favorites > 0 {
            parts.append(summary.favorites == 1 ? "1 favourite was added." : "\(summary.favorites) favourites were added.")
        }
        if summary.duplicates > 0 {
            parts.append(summary.duplicates == 1
                ? "1 was already pinned or a favourite, so it was skipped."
                : "\(summary.duplicates) were already pinned or favourites, so they were skipped.")
        }
        return parts.isEmpty ? "Nothing new to import." : parts.joined(separator: " ")
    }

    /// Whether `error` is macOS refusing access (Safari's folder needs Full Disk Access).
    static func isPermissionError(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain, ns.code == NSFileReadNoPermissionError { return true }
        if ns.domain == NSPOSIXErrorDomain, ns.code == Int(EPERM) || ns.code == Int(EACCES) { return true }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? Error { return isPermissionError(underlying) }
        return false
    }

    private static func showReadError(_ error: Error, location: PCodeBrowserBookmarkLocation) {
        guard isPermissionError(error) else {
            alert("Couldn\u{2019}t Import from \(location.displayName)", error.localizedDescription)
            return
        }
        let panel = NSAlert()
        panel.messageText = "Pcode Can\u{2019}t Read \(location.browser.name)\u{2019}s Bookmarks"
        if location.browser == .safari {
            panel.informativeText = "macOS only lets apps with Full Disk Access read Safari\u{2019}s bookmarks. "
                + "Turn on Pcode in System Settings \u{203A} Privacy & Security \u{203A} Full Disk Access, then try again. "
                + "Or, in Safari, choose File \u{203A} Export \u{203A} Bookmarks\u{2026} and import that HTML file instead."
            panel.addButton(withTitle: "Open Privacy Settings")
            panel.addButton(withTitle: "Import HTML File\u{2026}")
            panel.addButton(withTitle: "Cancel")
            switch panel.runModal() {
            case .alertFirstButtonReturn:
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
                    NSWorkspace.shared.open(url)
                }
            case .alertSecondButtonReturn:
                importHTMLFile()
            default:
                break
            }
        } else {
            panel.informativeText = "macOS denied access to \(location.file.path). "
                + "Export bookmarks from \(location.browser.name) as an HTML file and import that instead."
            panel.addButton(withTitle: "Import HTML File\u{2026}")
            panel.addButton(withTitle: "Cancel")
            if panel.runModal() == .alertFirstButtonReturn { importHTMLFile() }
        }
    }

    private static func alert(_ title: String, _ message: String, style: NSAlert.Style = .warning) {
        let panel = NSAlert()
        panel.alertStyle = style
        panel.messageText = title
        panel.informativeText = message
        panel.runModal()
    }
}
