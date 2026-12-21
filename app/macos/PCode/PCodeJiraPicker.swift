import AppKit
import SwiftUI

struct PCodeJiraChip: View {
    @Environment(\.openURL) private var openURL
    let jira: PCodeJiraIssue
    var showStatus = false

    var body: some View {
        let label = HStack(spacing: 3) {
            Text(jira.key.isEmpty ? "Jira" : jira.key)
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
            if showStatus, !jira.status.isEmpty {
                Text("· \(jira.status)").font(.system(size: 10, weight: .medium))
            }
            if jira.link != nil {
                Image(systemName: "arrow.up.right").font(.system(size: 8, weight: .semibold))
            }
        }
        .foregroundStyle(.blue)
        .padding(.horizontal, 6).padding(.vertical, 2)
        .background(Color.blue.opacity(0.12), in: Capsule())
        .lineLimit(1).fixedSize(horizontal: true, vertical: false)

        if let url = jira.link {
            Button { openURL(url) } label: { label }
                .buttonStyle(.plain).help("Open \(jira.key) in Jira")
        } else {
            label.help(jira.status.isEmpty ? jira.key : "\(jira.key) · \(jira.status)")
        }
    }
}

enum PCodeJiraMode: String, CaseIterable, Identifiable {
    case assigned, sprint, recent, keys, text, jql
    var id: String { rawValue }
    var needsQuery: Bool { self == .keys || self == .text || self == .jql }
    var label: String { self == .jql ? "JQL" : rawValue.capitalized }
    var placeholder: String {
        switch self {
        case .assigned, .sprint, .recent: return "Filter loaded issues…"
        case .keys: return "Paste Jira URLs or keys (EX-1, EX-2)…"
        case .text: return "Search Jira text…"
        case .jql: return "JQL query…"
        }
    }
    private static func key(_ project: String) -> String { "pcode.jiraMode." + PCodeTaskStore.projectKey(for: project) }
    static func load(_ project: String) -> Self {
        (!project.isEmpty ? UserDefaults.standard.string(forKey: key(project)).flatMap(Self.init) : nil) ?? .assigned
    }
    func save(_ project: String) {
        if !project.isEmpty { UserDefaults.standard.set(rawValue, forKey: Self.key(project)) }
    }
}

struct PCodeJiraPicker: View {
    let projectPath: String
    let onImported: () -> Void
    let onDismiss: () -> Void

    @State private var mode: PCodeJiraMode
    @State private var query = ""
    @State private var activeQuery = ""
    @State private var issues: [PCodeJiraIssue] = []
    @State private var cursor = ""
    @State private var focusedID: String?
    @State private var selected: [PCodeJiraIssue] = []
    @State private var loading = false
    @State private var importing = false
    @State private var errorMessage: String?
    @State private var generation = 0
    @State private var searchTask: Task<Void, Never>?

    init(projectPath: String, onImported: @escaping () -> Void, onDismiss: @escaping () -> Void) {
        self.projectPath = projectPath; self.onImported = onImported; self.onDismiss = onDismiss
        _mode = State(initialValue: .load(projectPath))
    }

    private var visibleIssues: [PCodeJiraIssue] {
        guard !mode.needsQuery else { return issues }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return issues }
        return issues.filter {
            $0.key.lowercased().contains(q) || $0.title.lowercased().contains(q)
                || $0.status.lowercased().contains(q) || $0.description.lowercased().contains(q)
        }
    }

    private var focusedIssue: PCodeJiraIssue? {
        focusedID.flatMap { id in visibleIssues.first { $0.id == id } ?? selected.first { $0.id == id } }
            ?? visibleIssues.first
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Import from Jira").font(.headline)
                    Spacer()
                    Picker("Mode", selection: $mode) { ForEach(PCodeJiraMode.allCases) { Text($0.label).tag($0) } }
                        .pickerStyle(.segmented).labelsHidden().frame(maxWidth: 360)
                }
                HStack(spacing: 8) {
                    TextField(mode.placeholder, text: $query).textFieldStyle(.roundedBorder)
                        .onSubmit { if mode.needsQuery { fetch(reset: true) } }
                    Button(mode.needsQuery ? "Search" : "Reload") { fetch(reset: true) }
                        .disabled(loading || (mode.needsQuery && query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                }
            }
            .padding(14)

            Divider()
            HSplitView {
                listPane.frame(minWidth: 280, idealWidth: 380)
                previewPane.frame(minWidth: 240, idealWidth: 320)
            }

            if let errorMessage {
                Divider()
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(errorMessage).font(.caption).textSelection(.enabled)
                    Spacer()
                    Text("JIRA_URL, JIRA_EMAIL, JIRA_API_TOKEN").font(.caption2.monospaced()).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 14).padding(.vertical, 8)
            }

            Divider()
            HStack {
                Text(selected.isEmpty ? "Select issues to import" : "\(selected.count) selected")
                    .font(.callout).foregroundStyle(.secondary)
                if !selected.isEmpty { Button("Clear") { selected.removeAll() }.buttonStyle(.borderless).font(.caption) }
                Spacer()
                Button("Cancel") { searchTask?.cancel(); onDismiss() }.keyboardShortcut(.cancelAction)
                Button(importing ? "Importing…" : "Import\(selected.isEmpty ? "" : " (\(selected.count))")") { importSelected() }
                    .buttonStyle(.borderedProminent).disabled(selected.isEmpty || importing)
            }
            .padding(14)
        }
        .disabled(importing)
        .interactiveDismissDisabled(importing)
        .frame(width: 720, height: 500)
        .onAppear { if !mode.needsQuery { fetch(reset: true) } }
        .onDisappear { searchTask?.cancel() }
        .onChange(of: mode) { _, next in
            next.save(projectPath)
            searchTask?.cancel()
            errorMessage = nil
            loading = false
            activeQuery = ""
            query = ""
            focusedID = nil
            issues = []
            cursor = ""
            if !next.needsQuery { fetch(reset: true) }
        }
    }

    @ViewBuilder
    private var listPane: some View {
        if loading && issues.isEmpty {
            ProgressView("Loading Jira issues…").frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if visibleIssues.isEmpty {
            VStack(spacing: 8) {
                Text(mode.needsQuery && activeQuery.isEmpty ? "Enter a query and press Return." : "No Jira issues found.")
                    .font(.callout).foregroundStyle(.secondary)
                if errorMessage != nil { Button("Retry") { fetch(reset: true) }.controlSize(.small) }
                if !cursor.isEmpty { Button("Load more") { fetch(reset: false) }.disabled(loading) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List {
                ForEach(visibleIssues) { issue in
                    HStack(alignment: .top, spacing: 8) {
                        Toggle("", isOn: Binding(
                            get: { !issue.imported && selected.contains { $0.id == issue.id } },
                            set: { on in
                                guard !issue.imported else { return }
                                focusedID = issue.id; selected.removeAll { $0.id == issue.id }
                                if on { selected.append(issue) }
                            }
                        ))
                        .toggleStyle(.checkbox).labelsHidden().disabled(issue.imported)

                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(issue.key).font(.caption.monospaced().weight(.semibold))
                                if !issue.status.isEmpty { Text(issue.status).font(.caption2).foregroundStyle(.secondary) }
                                if issue.imported { Text("Imported").font(.caption2).foregroundStyle(.tertiary) }
                            }
                            Text(issue.title).font(.callout).lineLimit(2)
                        }
                        .opacity(issue.imported ? 0.55 : 1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    .listRowBackground(focusedID == issue.id ? Color.accentColor.opacity(0.14) : Color.clear)
                    .onTapGesture { focusedID = issue.id }
                }
                if !cursor.isEmpty {
                    HStack {
                        Spacer()
                        if loading { ProgressView().controlSize(.small) }
                        else { Button("Load more") { fetch(reset: false) }.controlSize(.small) }
                        Spacer()
                    }
                }
            }
            .listStyle(.inset)
        }
    }

    @ViewBuilder
    private var previewPane: some View {
        if let issue = focusedIssue {
            let desc = issue.description.trimmingCharacters(in: .whitespacesAndNewlines)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        PCodeJiraChip(jira: issue, showStatus: true)
                        if !issue.priority.isEmpty { Text(issue.priority).font(.caption).foregroundStyle(.secondary) }
                        Spacer()
                        if issue.imported { Text("Imported").font(.caption).foregroundStyle(.secondary) }
                    }
                    Text(issue.title).font(.headline).textSelection(.enabled)
                    if !issue.updated.isEmpty { Text("Updated \(issue.updated)").font(.caption).foregroundStyle(.secondary) }
                    Divider()
                    Text(desc.isEmpty ? "No description." : issue.description)
                        .foregroundStyle(desc.isEmpty ? .tertiary : .primary)
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(14)
            }
        } else {
            Text("Select an issue to preview").font(.callout).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func fetch(reset: Bool) {
        let q = reset ? (mode.needsQuery ? query.trimmingCharacters(in: .whitespacesAndNewlines) : "") : activeQuery
        if (mode.needsQuery && q.isEmpty) || (!reset && (loading || cursor.isEmpty)) { return }
        searchTask?.cancel(); generation += 1
        let gen = generation, targetMode = mode, nextCursor = reset ? "" : cursor
        if reset { activeQuery = q; issues = []; cursor = ""; focusedID = nil }
        loading = true; errorMessage = nil
        searchTask = Task { @MainActor in
            do {
                let page = try await PCodeJira.search(
                    project: projectPath, mode: targetMode.rawValue, query: q, cursor: nextCursor
                )
                guard !Task.isCancelled, gen == generation else { return }
                let seen = Set(issues.map(\.id))
                issues = reset ? page.issues : (issues + page.issues.filter { !seen.contains($0.id) })
                let importedIDs = Set(page.issues.filter(\.imported).map(\.id))
                if !importedIDs.isEmpty { selected.removeAll { importedIDs.contains($0.id) } }
                cursor = page.cursor
                if focusedID == nil { focusedID = issues.first?.id }
            } catch {
                guard !Task.isCancelled, gen == generation else { return }
                errorMessage = error.localizedDescription
            }
            loading = false
        }
    }

    private func importSelected() {
        guard !selected.isEmpty, !importing else { return }
        importing = true; errorMessage = nil
        let batch = selected
        Task { @MainActor in
            do {
                _ = try await PCodeJira.add(project: projectPath, issues: batch)
                onImported(); onDismiss()
            } catch { errorMessage = error.localizedDescription; importing = false }
        }
    }
}
