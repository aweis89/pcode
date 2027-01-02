import SwiftUI

/// A file of the project that the conversation named, over it. The Mac sends it when it opens.
struct SourceSheet: View {
    private enum Content {
        case loading
        case ready(SourceFile, ParsedSource)
        case failed(String)
    }

    let session: String
    let reference: SourceReference

    @Environment(Gateway.self) private var gateway
    @Environment(\.quoteSelection) private var quoteSelection
    @Environment(\.dismiss) private var dismiss
    @AppStorage("wrapsSource") private var wraps = false
    @ScaledMetric(relativeTo: .footnote) private var size: CGFloat = 13
    @State private var content = Content.loading
    @State private var attempt = 0
    @State private var reader = SourceReaderModel()

    var body: some View {
        NavigationStack {
            Group {
                switch content {
                case .loading:
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                case .ready(let file, let source):
                    SourceReader(
                        source: source, lines: reference.lines(of: source.lineCount), wraps: wraps, model: reader)
                        .ignoresSafeArea(edges: .bottom)
                        .safeAreaInset(edge: .top, spacing: 0) {
                            if let caveat = file.caveat(for: reference) { Caveat(text: caveat) }
                        }
                        .overlay(alignment: .bottom) { quoteButton(for: source) }
                        // The reader makes room for it, and for Find above it.
                        .ignoresSafeArea(.keyboard)
                        .overlay {
                            if file.text.isEmpty { ContentUnavailableView("This file is empty", systemImage: "doc") }
                        }
                case .failed(let problem):
                    ContentUnavailableView {
                        Label("Couldn't open the file", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(problem)
                    } actions: {
                        Button("Try Again") { attempt += 1 }
                    }
                }
            }
            .navigationTitle(reference.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbar }
        }
        .presentationSizing(.page)
        .task(id: attempt) { await load() }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button("Close", systemImage: "xmark") { dismiss() }
        }
        ToolbarItem(placement: .principal) {
            VStack(spacing: 1) {
                Text(name).font(.headline).lineLimit(1).truncationMode(.middle)
                if !folder.isEmpty {
                    Text(folder).font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                }
            }
            .accessibilityElement(children: .combine)
        }
        if case .ready(_, let source) = content {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button("Find", systemImage: "magnifyingglass") { reader.find() }
                Button(
                    wraps ? "Don't Wrap Lines" : "Wrap Lines",
                    systemImage: wraps ? "arrow.left.and.right" : "text.append"
                ) { wraps.toggle() }
            }
        }
    }

    /// Not in the toolbar, which would only show its picture.
    @ViewBuilder private func quoteButton(for source: ParsedSource) -> some View {
        if quoteSelection != nil, let quotable = quotable(in: source) {
            QuoteLinesButton(source: quotable) { add(quotable) }
                .padding(.bottom, 12)
        }
    }

    private var path: String {
        if case .ready(let file, _) = content { file.info.name } else { reference.path }
    }
    private var name: String { (path as NSString).lastPathComponent }
    private var folder: String { (path as NSString).deletingLastPathComponent }

    /// What is selected, or else the lines it opened at.
    private func quotable(in source: ParsedSource) -> SourceQuote? {
        if let selection = reader.selection { return SourceQuote(path: path, lines: selection.lines) }
        return reference.lines(of: source.lineCount).map { SourceQuote(path: path, lines: $0) }
    }

    private func add(_ quotable: SourceQuote) {
        guard let text = reader.selection?.text ?? reader.text(of: quotable.lines),
              let quote = MessageQuote(quotable.text(around: text), from: .file) else { return }
        dismiss()
        quoteSelection?.wrappedValue = quote
    }

    private func load() async {
        if case .failed = content { content = .loading }
        switch await gateway.source(reference.path, in: session) {
        case .success(let file):
            let source = await ParsedSource.make(file.text, colors: file.colors, size: min(size, 22))
            guard !Task.isCancelled else { return }
            content = .ready(file, source)
        case .failure(let problem):
            guard !Task.isCancelled else { return }
            content = .failed(problem.message)
        }
    }

    private struct Caveat: View {
        let text: String

        var body: some View {
            Label(text, systemImage: "exclamationmark.triangle")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color(.secondarySystemBackground))
        }
    }
}

/// Lines of a file as a message quotes them: under where they are, so the agent can look.
struct SourceQuote: Equatable {
    let path: String
    let lines: ClosedRange<Int>

    private var isOne: Bool { lines.count == 1 }
    var label: String { isOne ? "Line \(lines.lowerBound)" : "Lines \(lines.lowerBound)–\(lines.upperBound)" }

    func text(around code: String) -> String {
        "\(path):\(lines.lowerBound)\(isOne ? "" : "-\(lines.upperBound)")\n\(code)"
    }
}

/// Puts lines of a file or a diff in the message.
struct QuoteLinesButton: View {
    let source: SourceQuote
    let add: () -> Void

    var body: some View {
        Button(action: add) {
            Label("Add \(source.label) to Message", systemImage: "text.quote")
                .font(.subheadline.weight(.medium)).monospacedDigit()
                .padding(.horizontal, 6)
                .frame(minHeight: 32)
        }
        .buttonStyle(.glass)
        .accessibilityIdentifier("quote lines")
    }
}

private struct OpensSources: ViewModifier {
    let session: String
    @Environment(\.openURL) private var openURL
    @State private var opened: SourceReference?

    func body(content: Content) -> some View {
        content
            .environment(\.openURL, OpenURLAction { url in
                guard let reference = SourceReference(url: url) else {
                    openURL(url)
                    return .handled
                }
                opened = reference
                return .handled
            })
            .sheet(item: $opened) { SourceSheet(session: session, reference: $0) }
    }
}

extension View {
    /// Open the project's files that are tapped in here, over it.
    func opensSources(of session: String) -> some View { modifier(OpensSources(session: session)) }
}
