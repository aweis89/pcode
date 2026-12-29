import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Validates and extracts dropped directory URLs for the sidebar.
/// Non-directory files are rejected during drop validation so macOS shows the standard
/// no-drop cursor instead of highlighting the sidebar and silently ignoring the drop.
enum SidebarFolderDrop {
    /// Directory paths from `urls`, preserving order and deduplicating.
    static func directoryPaths(from urls: [URL], fileManager: FileManager = .default) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for url in urls where url.isFileURL {
            let path = url.standardizedFileURL.path
            var isDir: ObjCBool = false
            guard fileManager.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
                continue
            }
            if seen.insert(path).inserted {
                result.append(path)
            }
        }
        return result
    }

    /// File URLs exposed synchronously on `pasteboard`.
    static func fileURLs(on pasteboard: NSPasteboard) -> [URL] {
        pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] ?? []
    }

    /// Synchronously extract valid directory paths from `pasteboard`.
    static func directoryPaths(on pasteboard: NSPasteboard, fileManager: FileManager = .default) -> [String] {
        directoryPaths(from: fileURLs(on: pasteboard), fileManager: fileManager)
    }

    /// Returns true only when the drag carries at least one directory.
    /// When the pasteboard already exposes file URLs (standard Finder / app drags),
    /// non-directory files are rejected synchronously; if no URLs are readable yet,
    /// falls back to `UTType.folder` conformance.
    static func canAccept(
        pasteboard: NSPasteboard = NSPasteboard(name: .drag),
        hasFolderProvider: Bool = false,
        fileManager: FileManager = .default
    ) -> Bool {
        let urls = fileURLs(on: pasteboard)
        if !urls.isEmpty {
            return !directoryPaths(from: urls, fileManager: fileManager).isEmpty
        }
        return hasFolderProvider
    }
}

@MainActor
struct SidebarFolderDropDelegate: DropDelegate {
    @Binding var isTargeted: Bool
    let onAddFolder: @MainActor (String) -> Void

    func validateDrop(info: DropInfo) -> Bool {
        guard info.hasItemsConforming(to: [.fileURL]) else { return false }
        return SidebarFolderDrop.canAccept(
            hasFolderProvider: info.hasItemsConforming(to: [.folder])
        )
    }

    func dropEntered(info: DropInfo) {
        isTargeted = validateDrop(info: info)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        let valid = validateDrop(info: info)
        if isTargeted != valid { isTargeted = valid }
        return DropProposal(operation: valid ? .copy : .forbidden)
    }

    func dropExited(info: DropInfo) {
        isTargeted = false
    }

    func performDrop(info: DropInfo) -> Bool {
        isTargeted = false
        let pasteboard = NSPasteboard(name: .drag)
        let pasteboardURLs = SidebarFolderDrop.fileURLs(on: pasteboard)
        if !pasteboardURLs.isEmpty {
            let directories = SidebarFolderDrop.directoryPaths(from: pasteboardURLs)
            guard !directories.isEmpty else { return false }
            for path in directories {
                onAddFolder(path)
            }
            return true
        }
        guard info.hasItemsConforming(to: [.folder]) else { return false }
        let providers = info.itemProviders(for: [.fileURL])
        guard !providers.isEmpty else { return false }
        let addFolder = onAddFolder
        for provider in providers {
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                let url: URL?
                if let data = item as? Data {
                    url = URL(dataRepresentation: data, relativeTo: nil)
                } else if let direct = item as? URL {
                    url = direct
                } else {
                    url = nil
                }
                guard let url else { return }
                Task { @MainActor in
                    for path in SidebarFolderDrop.directoryPaths(from: [url]) {
                        addFolder(path)
                    }
                }
            }
        }
        return true
    }
}
