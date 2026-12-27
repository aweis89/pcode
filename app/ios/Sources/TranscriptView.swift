import SwiftUI

struct TranscriptView: View {
    let session: String

    @Environment(Gateway.self) private var gateway
    @State private var isPicking = false

    private var transcript: Transcript? {
        gateway.transcript?.session == session ? gateway.transcript : nil
    }

    var body: some View {
        ScrollView {
            // Not lazy: guessed row heights make the bottom anchor open past the end. The
            // Mac sends 200 rows at most to begin with.
            VStack(alignment: .leading, spacing: 14) {
                if transcript?.truncated == true {
                    Text("Earlier messages are on your Mac.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                }
                ForEach(transcript?.rows ?? []) { RowView(row: $0) }
                ForEach(Array((transcript?.queued ?? []).enumerated()), id: \.offset) { _, text in
                    VStack(alignment: .trailing, spacing: 4) {
                        PromptBubble(text: text).opacity(0.6)
                        Text("Waiting").font(.caption2).foregroundStyle(.secondary)
                    }
                }
                if let ended = transcript?.ended {
                    Label(ended, systemImage: "moon.zzz")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            // Full width even with no rows, or the overlay below is squeezed into none.
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        }
        // Opens at the newest message, and stays there while a reply streams in.
        .defaultScrollAnchor(.bottom)
        .overlay {
            if let transcript, transcript.rows.isEmpty, transcript.ended == nil {
                if transcript.isLoaded {
                    ContentUnavailableView("No messages yet", systemImage: "text.bubble")
                } else {
                    ProgressView()
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if let transcript, transcript.isLoaded {
                Composer(
                    session: session, isWorking: transcript.isWorking,
                    hasEnded: transcript.ended != nil, choice: transcript.choice,
                    isPicking: $isPicking)
            }
        }
        .navigationTitle(gateway.sessions.first { $0.isNamed(session) }?.title ?? "Session")
        .navigationBarTitleDisplayMode(.inline)
        .modelPicker(isPresented: $isPicking, choice: transcript?.choice ?? ModelChoice()) { new in
            // Only what differs: naming the model again would drop a team it came from.
            await gateway.tune(session, to: ModelChoice(
                model: new.model == transcript?.choice?.model ? "" : new.model, effort: new.effort))
        }
        .onAppear { gateway.open(session) }
        .onDisappear { gateway.close(session) }
    }
}

private struct PromptBubble: View {
    let text: String

    var body: some View {
        Text(text)
            .textSelection(.enabled)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 18))
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.leading, 40)
    }
}

private struct RowView: View {
    let row: Row

    var body: some View {
        switch row.kind {
        case "prompt":
            PromptBubble(text: row.text)
        case "answer":
            MarkdownText(markdown: row.text)
        case "tool":
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: toolSymbol)
                    .foregroundStyle(row.state == "failed" ? .red : .secondary)
                    .symbolEffect(.pulse, isActive: row.state == "running")
                Text(row.title ?? "").fontWeight(.medium)
                Text(row.text).foregroundStyle(.secondary)
            }
            .font(.footnote)
            .lineLimit(1)
        default:
            Text(row.text)
                .font(.footnote)
                .foregroundStyle(row.state == "failed" ? .red : .secondary)
                .textSelection(.enabled)
        }
    }

    private var toolSymbol: String {
        switch row.state {
        case "running": "circle.dotted"
        case "failed": "xmark.circle"
        case "stopped": "stop.circle"
        default: "checkmark.circle"
        }
    }
}

/// Markdown split into paragraphs, headings and code blocks, with inline styles.
/// Tables and nested lists show as their source text for now.
struct MarkdownText: View {
    let markdown: String

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(MarkdownBlock.parse(markdown).enumerated()), id: \.offset) { _, block in
                switch block {
                case .text(let text):
                    Text(Self.inline(text))
                case .heading(let text):
                    Text(Self.inline(text)).font(.headline)
                case .code(let code):
                    ScrollView(.horizontal) {
                        Text(code).font(.footnote.monospaced()).padding(10)
                    }
                    .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 10))
                }
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private static func inline(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }
}

enum MarkdownBlock: Equatable {
    case text(String)
    case heading(String)
    case code(String)

    static func parse(_ markdown: String) -> [MarkdownBlock] {
        var blocks: [MarkdownBlock] = []
        var lines: [String] = []
        var fence: String?

        func flushText() {
            if !lines.isEmpty { blocks.append(.text(lines.joined(separator: "\n"))) }
            lines = []
        }

        for line in markdown.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let open = fence {
                // Closed by a line of at least as many of the same mark, and nothing else.
                if trimmed.hasPrefix(open), trimmed.allSatisfy({ $0 == open.first }) {
                    blocks.append(.code(lines.joined(separator: "\n")))
                    lines = []
                    fence = nil
                } else {
                    lines.append(line)
                }
            } else if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                flushText()
                fence = String(trimmed.prefix { $0 == trimmed.first })
            } else if trimmed.isEmpty {
                flushText()
            } else if let heading = trimmed.firstMatch(of: /^#{1,6}\s+(.+)$/) {
                flushText()
                blocks.append(.heading(String(heading.1)))
            } else {
                lines.append(line)
            }
        }
        // A fence still open is a code block still streaming in.
        if fence != nil { blocks.append(.code(lines.joined(separator: "\n"))) } else { flushText() }
        return blocks
    }
}
