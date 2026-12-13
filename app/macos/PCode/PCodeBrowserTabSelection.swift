import AppKit
import Foundation
import UniformTypeIdentifiers

/// Finder-style multi-selection for the browser sidebar. The open tab is the implicit
/// selection; `ids` only fills once the user Command- or Shift-clicks.
struct PCodeBrowserTabSelection: Equatable {
    enum Click {
        case plain, toggle, extend

        init(_ flags: NSEvent.ModifierFlags) {
            if flags.contains(.shift) {
                self = .extend
            } else if flags.contains(.command) {
                self = .toggle
            } else {
                self = .plain
            }
        }
    }

    private(set) var ids: Set<UUID> = []
    private(set) var anchor: UUID?

    var isEmpty: Bool { ids.isEmpty }

    /// Returns whether the click should open the tab. `visible` is the sidebar's
    /// top-to-bottom order, so a Shift range never includes rows hidden in a collapsed group.
    mutating func click(_ id: UUID, _ kind: Click, current: UUID?, in visible: [UUID]) -> Bool {
        switch kind {
        case .plain:
            ids = []
            anchor = id
            return true
        case .toggle:
            if ids.isEmpty, let current, current != id, visible.contains(current) { ids = [current] }
            ids.formSymmetricDifference([id])
            anchor = id
            return false
        case .extend:
            let start = anchor ?? current
            guard let start, let from = visible.firstIndex(of: start), let to = visible.firstIndex(of: id) else {
                ids = [id]
                anchor = id
                return false
            }
            ids = Set(visible[min(from, to)...max(from, to)])
            return false
        }
    }

    mutating func clear() {
        ids = []
    }

    mutating func select(_ ids: [UUID]) {
        self.ids = Set(ids)
        anchor = ids.first
    }

    mutating func prune(keeping live: Set<UUID>) {
        ids.formIntersection(live)
        if let anchor, !live.contains(anchor) { self.anchor = nil }
    }

    /// A context menu or drag acts on the whole selection only when it starts inside it.
    func targets(for id: UUID, in order: [UUID]) -> [UUID] {
        ids.contains(id) ? ordered(in: order) : [id]
    }

    /// `order` may repeat IDs (visible rows, then every tab); the first position wins.
    func ordered(in order: [UUID]) -> [UUID] {
        var seen = Set<UUID>()
        return order.filter { ids.contains($0) && seen.insert($0).inserted }
    }
}

/// Sidebar drags carry every selected tab as one string so they stay plain-text droppable.
enum PCodeBrowserTabDrag {
    static let prefix = "pcode-tab:"

    static func payload(_ ids: [UUID]) -> String {
        prefix + ids.map(\.uuidString).joined(separator: ",")
    }

    static func ids(from item: String) -> [UUID] {
        guard item.hasPrefix(prefix) else { return [] }
        var seen = Set<UUID>()
        return item.dropFirst(prefix.count).split(separator: ",")
            .compactMap { UUID(uuidString: String($0)) }
            .filter { seen.insert($0).inserted }
    }

    /// Every still-open tab named by any dropped item, in drag order.
    static func ids(from items: [String], among live: Set<UUID>) -> [UUID] {
        var seen = Set<UUID>()
        return items.flatMap(ids(from:)).filter { live.contains($0) && seen.insert($0).inserted }
    }

    /// A web page link dragged out of a page or another app, as text or a URL.
    static func webLink(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.hasPrefix(prefix), !trimmed.contains(where: \.isNewline),
              let url = URL(string: trimmed), PCodeBrowserLinkTarget.isWebLink(url) else { return nil }
        return url
    }

    /// Reads dropped items: their text (tab payloads) and, when `links` is set, the web
    /// links among them. Calls back on the main actor once every item has loaded.
    static func load(_ providers: [NSItemProvider], links: Bool,
                     completion: @escaping @MainActor ([String], [URL]) -> Void) {
        let group = DispatchGroup()
        let found = Found()
        for provider in providers {
            // Tab payloads are plain text, so text goes first; a bare URL drag has none.
            let hasText = provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier)
            if links, !hasText, provider.canLoadObject(ofClass: URL.self) {
                group.enter()
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    if let url, PCodeBrowserLinkTarget.isWebLink(url) { found.add(url: url) }
                    group.leave()
                }
            } else if provider.canLoadObject(ofClass: String.self) {
                group.enter()
                _ = provider.loadObject(ofClass: String.self) { text, _ in
                    if let text { found.add(text: text, link: links ? webLink(text) : nil) }
                    group.leave()
                }
            }
        }
        group.notify(queue: .main) {
            let (texts, urls) = found.contents
            MainActor.assumeIsolated { completion(texts, urls) }
        }
    }

    /// Item providers call back on arbitrary queues.
    private final class Found: @unchecked Sendable {
        private let lock = NSLock()
        private var texts: [String] = []
        private var urls: [URL] = []

        func add(url: URL) {
            lock.lock()
            urls.append(url)
            lock.unlock()
        }

        func add(text: String, link: URL?) {
            lock.lock()
            texts.append(text)
            if let link { urls.append(link) }
            lock.unlock()
        }

        var contents: ([String], [URL]) {
            lock.lock()
            defer { lock.unlock() }
            return (texts, urls)
        }
    }
}
