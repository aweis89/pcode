import Foundation
import SwiftUI

/// A picture, file or drawing of a session, as Pcode.app's attachments have them
/// (`app/macos/Sources/SessionAssets.swift`).
struct SessionAsset: Identifiable, Equatable, Sendable {
    enum Content: Equatable, Sendable {
        case file(MediaFile)
        case drawing(Drawing)

        var id: String {
            switch self {
            case .file(let file): file.path
            case .drawing(let drawing): drawing.source
            }
        }
    }

    var content: Content
    /// What the answer calls it, or empty.
    var caption: String

    var id: String { content.id }

    var title: String {
        if !caption.isEmpty { return caption }
        switch content {
        case .file(let file): return file.title.flatMap { $0.isEmpty ? nil : $0 } ?? file.name
        case .drawing(let drawing): return drawing.title ?? "Drawing"
        }
    }

    var file: MediaFile? { if case .file(let file) = content { file } else { nil } }

    /// What tells whether a row's assets are still the same, without reading its text.
    struct Source: Equatable {
        let id: String
        let length: Int
        let media: [MediaFile]?
    }

    static func sources(_ rows: [Row]) -> [Source] {
        rows.filter(canHold).map { Source(id: $0.id, length: $0.text.utf8.count, media: $0.media) }
    }

    /// Everything in `rows`, in the order it came. A file shown again keeps its first place.
    /// Any thread: it reads every answer that shows something.
    @concurrent static func all(in rows: [Row]) async -> [SessionAsset] { collect(rows) }

    static func collect(_ rows: [Row]) -> [SessionAsset] {
        var found: [SessionAsset] = [], places: [String: Int] = [:]
        func add(_ content: Content, _ caption: String) {
            if let place = places[content.id] {
                // As the Mac has it now, which is the only one it can send.
                found[place].content = content
                if found[place].caption.isEmpty { found[place].caption = caption }
            } else {
                places[content.id] = found.count
                found.append(SessionAsset(content: content, caption: caption))
            }
        }
        for row in rows where canHold(row) {
            let media = Dictionary((row.media ?? []).map { ($0.path, $0) }) { $1 }
            func addFile(_ path: String, _ caption: String) {
                if let file = media[path], file.pending != true, file.missing == nil { add(.file(file), caption) }
            }
            if row.kind == "prompt" {
                let message = SentMessage(PromptQuote.split(of: row.text)?.text ?? row.text, media: row.media)
                for file in message.files { file.media.map { addFile($0.path, file.name) } }
                continue
            }
            func read(_ blocks: [MarkdownBlock]) {
                for block in blocks {
                    switch block {
                    case .file(let reference, _): addFile(reference.path, reference.caption)
                    case .list(let items):
                        for item in items {
                            for file in MediaReference.split(item.text).files { addFile(file.path, file.caption) }
                        }
                    case .quote(_, let blocks): read(blocks)
                    case .code(let language, let code, let isOpen):
                        if language.lowercased() == "compare" {
                            for side in ComparisonSpec(lines: ChartSpec.lines(of: code))?.sides ?? [] {
                                addFile(side.path, side.label)
                            }
                        } else if !isOpen || language.lowercased() == "svg",
                                  let drawing = Drawing.of(language: language, code: code) {
                            add(.drawing(drawing), "")
                        }
                    case .text, .heading, .table, .rule: break
                    }
                }
            }
            read(MarkdownBlock.parse(row.text))
        }
        return found
    }

    private static func canHold(_ row: Row) -> Bool {
        row.kind == "prompt" ? row.media != nil : row.kind == "answer" && row.state != "running"
    }
}

/// The session's assets, opened at one of them.
struct Slideshow: Identifiable {
    let assets: [SessionAsset]
    let start: SessionAsset.ID
    var id: String { start }

    /// Nil when there is nothing to show.
    init?(_ assets: [SessionAsset]) {
        guard let first = assets.first else { return nil }
        (self.assets, start) = (assets, first.id)
    }

    /// From `content` on, or it alone when it isn't among `assets`, as one that was missing
    /// until just now.
    init(_ assets: [SessionAsset], at content: SessionAsset.Content) {
        let isKnown = assets.contains { $0.id == content.id }
        self.assets = isKnown ? assets : [SessionAsset(content: content, caption: "")]
        start = content.id
    }
}

extension EnvironmentValues {
    /// Set to what was tapped, to open the slideshow there. Nil where there is none.
    @Entry var openedAsset: Binding<SessionAsset.Content?>?
}
