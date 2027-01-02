import SwiftUI

/// What a session changed, beside its name. Opens the files.
struct ChangesButton: View {
    let changes: Changes
    let isWorking: Bool
    let open: () -> Void

    var body: some View {
        let status = changes.status(isWorking: isWorking)
        Button(action: open) {
            HStack(spacing: 5) {
                if changes.added > 0 || changes.removed > 0 {
                    // One above the other: the session's name needs the width.
                    VStack(alignment: .trailing, spacing: 0) {
                        if changes.added > 0 { Text("+\(Changes.compact(changes.added))").foregroundStyle(.green) }
                        if changes.removed > 0 { Text("−\(Changes.compact(changes.removed))").foregroundStyle(.red) }
                    }
                    .font(.caption2.weight(.medium).monospacedDigit())
                }
                if let status {
                    StatusIcon(status: status)
                } else if changes.count == 0 {
                    Image(systemName: "arrow.triangle.pull").foregroundStyle(.secondary)
                } else if changes.added == 0, changes.removed == 0 {
                    Image(systemName: "plus.forwardslash.minus").foregroundStyle(.secondary)
                }
            }
            .font(.footnote)
            .fixedSize()
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("changes")
        .accessibilityLabel("Changes")
        .accessibilityValue(
            ["\(changes.count) files, \(changes.added) lines added, \(changes.removed) removed", status?.text]
                .compactMap { $0 }.joined(separator: ", "))
    }
}

private struct StatusIcon: View {
    let status: ChangesStatus

    var body: some View {
        Image(systemName: status.symbol)
            .foregroundStyle(color)
            .accessibilityHidden(true)
    }

    private var color: Color {
        switch status.tone {
        case .good: .green
        case .neutral: .secondary
        case .attention: .orange
        case .bad: .red
        }
    }
}

/// Where the changes stand, the pull requests, and every changed file.
struct ChangesList: View {
    let changes: Changes
    let isWorking: Bool
    let open: (Changes.File) -> Void

    var body: some View {
        List {
            let status = changes.status(isWorking: isWorking)
            if status != nil || !changes.pulls.isEmpty {
                Section {
                    // The branch's pull request says it by itself, in its own row.
                    if let status, !changes.pulls.contains(where: { $0.own && ChangesStatus($0) == status }) {
                        Label { Text(status.text) } icon: { StatusIcon(status: status) }
                    }
                    ForEach(changes.pulls) { pull in PullRow(pull: pull) }
                }
            }
            Section {
                ForEach(changes.files) { file in
                    // Not a link: in the column there is no navigation, and the diff is a sheet.
                    Button { open(file) } label: { FileRow(file: file) }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("changed file")
                        .accessibilityHint("Shows the diff")
                }
            } footer: {
                if changes.count > changes.files.count {
                    Text("\(changes.count - changes.files.count) more files are on your Mac.")
                }
            }
        }
        .listStyle(.insetGrouped)
    }
}

private struct PullRow: View {
    let pull: Changes.Pull

    var body: some View {
        let status = ChangesStatus(pull)
        Link(destination: pull.url) {
            HStack(spacing: 12) {
                if let status {
                    StatusIcon(status: status)
                } else {
                    Image(systemName: "arrow.triangle.pull").foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(pull.title.isEmpty ? "\(pull.repo) #\(pull.number)" : pull.title)
                        .foregroundStyle(.primary).lineLimit(2)
                    Text(pull.title.isEmpty ? "Pull request" : "\(pull.repo) \(status?.text ?? "#\(pull.number)")")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Image(systemName: "arrow.up.right").font(.caption).foregroundStyle(.tertiary)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens GitHub")
    }
}

private struct FileRow: View {
    let file: Changes.File

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(file.name).strikethrough(file.kind == "deleted").lineLimit(1).truncationMode(.middle)
                if !file.folder.isEmpty {
                    Text(file.folder).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.head)
                }
            }
            Spacer(minLength: 0)
            if let word { Text(word).font(.caption).foregroundStyle(.secondary) }
            LineCounts(added: file.added, removed: file.removed)
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }

    private var word: String? {
        switch file.kind {
        case "added": "New"
        case "deleted": "Deleted"
        case "renamed": "Renamed"
        default: nil
        }
    }
}

private struct LineCounts: View {
    let added: Int
    let removed: Int

    var body: some View {
        HStack(spacing: 5) {
            if added > 0 { Text("+\(added)").foregroundStyle(.green).accessibilityLabel("\(added) added") }
            if removed > 0 { Text("−\(removed)").foregroundStyle(.red).accessibilityLabel("\(removed) removed") }
        }
        .font(.footnote.monospacedDigit())
        .fixedSize()
    }
}

/// Every changed file's diff, one after the other, from the one that was tapped.
struct DiffPager: View {
    let session: String
    /// Goes back to the conversation, and the message in it.
    let close: () -> Void
    @Environment(Gateway.self) private var gateway
    @AppStorage("wrapsDiffs") private var wraps = false
    /// The file being read, and its place among the others. It stays there if it is no longer
    /// changed: an edit elsewhere must not turn the page.
    @State private var shown: Changes.File
    @State private var place = 0

    init(session: String, file: Changes.File, close: @escaping () -> Void) {
        self.session = session
        self.close = close
        _shown = State(initialValue: file)
    }

    private var listed: [Changes.File] { gateway.transcript?.changes?.files ?? [] }

    var body: some View {
        let files = Changes.File.pages(listed, keeping: shown, at: place)
        let current = Binding { shown.id } set: { id in
            guard let index = files.firstIndex(where: { $0.id == id }) else { return }
            (shown, place) = (files[index], index)
        }
        Pager(items: files, current: current) { file, isCurrent in
            FileDiffView(session: session, file: file, isCurrent: isCurrent, close: close)
        }
            .navigationTitle(shown.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 1) {
                        Text(shown.name).font(.headline).lineLimit(1).truncationMode(.middle)
                        LineCounts(added: shown.added, removed: shown.removed)
                    }
                    .accessibilityElement(children: .combine)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(
                        wraps ? "Don't Wrap Lines" : "Wrap Lines",
                        systemImage: wraps ? "arrow.left.and.right" : "text.append"
                    ) { wraps.toggle() }
                }
                PagerControls(items: files, current: current)
            }
            // Its counts change with each edit.
            .onChange(of: listed, initial: true) { old, listed in
                guard let index = listed.firstIndex(where: { $0.id == shown.id }) else {
                    // Where it was until now: others may have gone from before it.
                    place = old.firstIndex { $0.id == shown.id } ?? place
                    return
                }
                (shown, place) = (listed[index], index)
            }
    }
}

/// One file's diff. Long lines run off the side, to be scrolled to, or wrap if asked to. Tapped
/// lines can go in the message.
private struct FileDiffView: View {
    let session: String
    let file: Changes.File
    /// The page being read, not one beside it.
    let isCurrent: Bool
    /// Goes back to the conversation, and the message in it.
    let close: () -> Void

    @Environment(\.quoteSelection) private var quoteSelection
    @Environment(Gateway.self) private var gateway
    @AppStorage("wrapsDiffs") private var wraps = false
    @ScaledMetric(relativeTo: .footnote) private var size: CGFloat = 12.5
    @State private var lines: [DiffLine]?
    /// Lines with their colors, by `id`.
    @State private var colored: [Int: AttributedString] = [:]
    @State private var picked: DiffLine.Picked?
    @State private var isCut = false
    @State private var problem: String?

    var body: some View {
        Group {
            if let lines, !lines.isEmpty {
                diff(lines)
                    .safeAreaInset(edge: .bottom, spacing: 0) { quoteBar(for: lines) }
            } else if lines != nil {
                ContentUnavailableView(
                    "No diff to show", systemImage: "doc.text",
                    description: Text(isCut ? "It is too large. Open it on your Mac." : "This file has no text changes."))
            } else if let problem {
                ContentUnavailableView {
                    Label("Couldn't load the diff", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(problem)
                } actions: {
                    Button("Try Again") { Task { await load() } }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        // Its counts change with each edit, and then its diff has too.
        .task(id: file) { await load() }
        // The next file starts with none, and so does this one on the way back.
        .onChange(of: isCurrent) { picked = nil }
    }

    private func diff(_ lines: [DiffLine]) -> some View {
        GeometryReader { room in
            // Known from the longest line, as lazy rows only know their own width.
            let columns = lines.lazy.filter { $0.kind != .hunk }.map(\.columns).max() ?? 0
            let column = UIFont.monospacedSystemFont(ofSize: size, weight: .regular).advance
            let width = wraps ? room.size.width : max(room.size.width, CGFloat(columns) * column + 24)
            ScrollView(wraps ? .vertical : [.horizontal, .vertical]) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(lines) { line in
                        let isPicked = picked?.ids.contains(line.id) == true
                        LineView(line: line, colored: colored[line.id], size: size, wraps: wraps, isPicked: isPicked)
                            .contentShape(.rect)
                            .onTapGesture { pick(line, in: lines) }
                            .accessibilityIdentifier("diff line")
                            .accessibilityAddTraits(canPick(line) ? .isButton : [])
                            .accessibilityAddTraits(isPicked ? .isSelected : [])
                    }
                    if isCut {
                        Text("The rest of this diff is on your Mac.")
                            .font(.footnote).foregroundStyle(.secondary).padding(12)
                    }
                }
                .frame(width: width, alignment: .leading)
                // Short ones start at the top, not in the middle.
                .frame(minHeight: room.size.height, alignment: .topLeading)
            }
            .defaultScrollAnchor(.topLeading)
            // With nothing to the side, a sideways swipe is for the next file.
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .accessibilityIdentifier("diff")
        }
    }

    @ViewBuilder private func quoteBar(for lines: [DiffLine]) -> some View {
        if quoteSelection != nil, let quote = picked?.quote(from: lines, path: file.path) {
            HStack(spacing: 8) {
                QuoteLinesButton(source: quote.source) {
                    guard let message = MessageQuote(quote.source.text(around: quote.code), from: .file) else { return }
                    picked = nil
                    close()
                    quoteSelection?.wrappedValue = message
                }
                Button("Clear Selection", systemImage: "xmark") { picked = nil }
                    .labelStyle(.iconOnly)
                    .frame(minHeight: 32)
                    .buttonStyle(.glass)
            }
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity)
        }
    }

    private func canPick(_ line: DiffLine) -> Bool { quoteSelection != nil && line.number != nil }

    private func pick(_ line: DiffLine, in lines: [DiffLine]) {
        guard canPick(line) else { return }
        picked = DiffLine.picking(line, after: picked, in: lines)
    }

    private func load() async {
        // What is there stays until the new one is.
        let reply = await gateway.diff(of: file.id, in: session)
        guard !Task.isCancelled else { return }
        if let error = reply.error {
            if lines == nil { problem = error }
        } else {
            let new = DiffLine.lines(reply.patch ?? "")
            // Other lines may have their places now.
            if new != lines { picked = nil }
            let colors = zip(new, reply.colors).compactMap { line, colors in line.colored(colors).map { (line.id, $0) } }
            (lines, colored, isCut, problem) = (new, Dictionary(uniqueKeysWithValues: colors), reply.cut, nil)
        }
    }
}

private struct LineView: View {
    let line: DiffLine
    let colored: AttributedString?
    let size: CGFloat
    let wraps: Bool
    let isPicked: Bool

    var body: some View {
        if line.kind == .hunk {
            Text(line.text)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(.secondarySystemBackground))
        } else {
            Text(colored ?? AttributedString(line.text.isEmpty ? " " : line.text))
                .font(.system(size: size, design: .monospaced))
                .foregroundStyle(line.kind == .note ? .secondary : .primary)
                .lineLimit(wraps ? nil : 1)
                .fixedSize(horizontal: !wraps, vertical: true)
                .padding(.vertical, 1)
                .padding(.leading, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(isPicked ? Color.accentColor.opacity(0.28) : tint?.opacity(0.14))
                .overlay(alignment: .leading) { tint?.frame(width: 3) }
        }
    }

    private var tint: Color? {
        switch line.kind {
        case .added: .green
        case .removed: .red
        default: nil
        }
    }
}

private extension UIFont {
    /// The width of each character in a fixed-width font.
    var advance: CGFloat { ("0" as NSString).size(withAttributes: [.font: self]).width }
}
