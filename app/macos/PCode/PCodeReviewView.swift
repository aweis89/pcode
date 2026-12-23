import AppKit
import SwiftUI

/// Keep the entire comparison available even when a narrower revision is selected.
/// A provider may fall back to the full patch if the checkpoint was rebased away.
struct PCodeReviewPatch: Sendable {
    let files: [PCodeFileDiff]
    let truncated: Bool
    let since: String

    init(_ detail: PCodeReviewDetail) {
        files = PCodeDiffParser.parseFiles(detail.patch, computeIntraline: detail.patch.utf8.count < 100_000)
        // Never enable completion if the viewer dropped a section it couldn't parse.
        let expected = detail.patch.split(separator: "\n").count { $0.hasPrefix("diff --git ") }
        truncated = detail.truncated || files.count != expected || files.contains { PCodeDiffParser.isBinaryPatch($0.rawPatch) }
        since = detail.since
    }

    var complete: Bool { !truncated && !files.isEmpty }

    func isDelta(from checkpoint: String) -> Bool {
        !checkpoint.isEmpty && since == checkpoint && complete
    }
}

struct PCodeReviewCheckpoint {
    private let defaults: UserDefaults
    private let key: String

    init(sessionID: String, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        key = "PCode.review.lastReviewed.\(sessionID)"
    }

    func previousHead(before head: String) -> String? {
        guard !head.isEmpty, let previous = defaults.string(forKey: key),
              !previous.isEmpty, previous != head else { return nil }
        return previous
    }

    func record(_ head: String) {
        if !head.isEmpty { defaults.set(head, forKey: key) }
    }
}

struct PCodeReviewSelection {
    let item: PCodeReviewItem
    var full: PCodeReviewPatch?
    var delta: PCodeReviewPatch?

    func isCurrent(_ latest: PCodeReviewItem?) -> Bool {
        // Rechecking the same target only advances checkedAt. A new base, head,
        // policy, or gate must not silently replace what the user inspected.
        latest?.project == item.project && latest?.snapshot == item.snapshot
    }

    /// The same reviewed patch can go from merged-but-blocked to delivered
    /// while the sheet is open. Never adopt a new decision or a different diff.
    func followingDelivery(_ latest: PCodeReviewItem?) -> Self? {
        guard let latest, latest.project == item.project, latest.id == item.id,
              let identity = item.snapshot.deliveryID, !identity.isEmpty,
              identity == latest.snapshot.deliveryID,
              [.waiting, .unverified, .blocked, .done].contains(latest.snapshot.status),
              !latest.snapshot.canMerge, !latest.snapshot.canAccept else { return nil }
        return Self(item: latest, full: full, delta: delta)
    }

    func canFinish(current: PCodeReviewItem?) -> Bool {
        guard isCurrent(current) else { return false }
        let work = item.snapshot
        return work.status == .review && (work.canAccept || work.canMerge) && !work.head.isEmpty
            && full?.since == "" && full?.complete == true
    }
}

struct PCodeReviewView: View {
    let workspace: PCodeWorkspace
    @State private var sessionID: String
    @Environment(\.dismiss) private var dismiss

    init(workspace: PCodeWorkspace, sessionID: String) {
        self.workspace = workspace
        _sessionID = State(initialValue: sessionID)
    }

    var body: some View {
        let screen = (workspace.window?.screen ?? NSScreen.main)?.visibleFrame.size ?? CGSize(width: 1200, height: 900)
        PCodeFocusedReview(workspace: workspace, sessionID: $sessionID, close: { dismiss() })
            .id(sessionID)
            .frame(minWidth: min(980, screen.width * 0.85), maxWidth: .infinity,
                   minHeight: min(680, screen.height * 0.76), maxHeight: .infinity)
            .background(Color(nsColor: .windowBackgroundColor))
    }
}

private struct PCodeFocusedReview: View {
    let workspace: PCodeWorkspace
    /// Publishes the review items this shows and queues.
    @ObservedObject private var resources: PCodeWorkspace.Resources
    @Binding var sessionID: String
    let close: () -> Void
    @State private var selection: PCodeReviewSelection?
    @State private var refreshID = 0
    @State private var loading = true
    @State private var submitting = false
    @State private var feedback = ""
    @State private var showDelta = false
    @State private var errorMessage: String?
    @State private var mustRefresh = false
    @State private var confirmDiscard = false

    init(workspace: PCodeWorkspace, sessionID: Binding<String>, close: @escaping () -> Void) {
        self.workspace = workspace
        resources = workspace.resources
        _sessionID = sessionID
        self.close = close
    }

    private var current: PCodeReviewItem? { resources.reviewItems[sessionID] }
    private var stale: Bool { selection.map { !$0.isCurrent(current) } ?? false }
    private var delivered: Bool { (selection?.item ?? current)?.snapshot.status == .done }
    private var unverified: Bool {
        selection?.item.snapshot.status == .unverified || current?.snapshot.status == .unverified
    }
    private var message: String { feedback.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func tryClose() {
        if message.isEmpty { close() } else { confirmDiscard = true }
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar.padding(.horizontal, 16).padding(.vertical, 10)
            Divider()
            if let selection {
                VStack(alignment: .leading, spacing: 8) {
                    summary(selection.item.snapshot)
                    PCodeHumanReviewControls(workspace: workspace, selection: selection, current: current,
                                             showingDelta: showDelta, unavailable: loading || mustRefresh || stale,
                                             submitting: $submitting)
                }.padding(.horizontal, 16).padding(.vertical, 10)
            }
            if let errorMessage {
                warning(errorMessage, refresh: mustRefresh || stale)
            } else if stale && !submitting {
                warning("This review changed. Check the latest version before deciding.", refresh: true)
            }
            Divider()
            patchArea.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            if unverified {
                if !message.isEmpty {
                    TextField("Unsent feedback", text: $feedback, axis: .vertical)
                        .lineLimit(2...4).textFieldStyle(.roundedBorder).padding(14)
                }
            } else if delivered && message.isEmpty {
                HStack {
                    Label("Delivery verified", systemImage: "checkmark.circle.fill").foregroundStyle(.secondary)
                    Spacer()
                    Button("Close", action: tryClose)
                }.padding(14)
            } else {
                decision.padding(14)
            }
        }
        .interactiveDismissDisabled(submitting || !message.isEmpty)
        .alert("Discard unsent feedback?", isPresented: $confirmDiscard) {
            Button("Keep Editing", role: .cancel) {}
            Button("Discard", role: .destructive, action: close)
        }
        .onChange(of: current) { latest in
            if let updated = selection?.followingDelivery(latest) {
                selection = updated
                if updated.item.snapshot.status == .done { errorMessage = nil }
            }
        }
        .task(id: refreshID) { await load(refresh: refreshID > 0) }
    }

    private var toolbar: some View {
        let item = selection?.item ?? current
        let queue = workspace.reviewQueue
        return HStack(spacing: 12) {
            Button(action: tryClose) { Image(systemName: "xmark.circle.fill") }
                .buttonStyle(.plain).foregroundStyle(.secondary).font(.title2)
                .keyboardShortcut(.cancelAction).disabled(submitting)
                .accessibilityLabel("Close review")
            VStack(alignment: .leading, spacing: 2) {
                Text(item.map { ($0.project as NSString).lastPathComponent } ?? "Review")
                    .font(.caption).foregroundStyle(.secondary).help(item?.project ?? "")
                Text(item?.title ?? "Session unavailable").font(.headline)
            }.lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 4)
            if queue.count > 1, let index = queue.firstIndex(where: { $0.id == sessionID }) {
                HStack(spacing: 6) {
                    Button { sessionID = queue[index - 1].id } label: { Image(systemName: "chevron.left") }
                        .disabled(index == 0).accessibilityLabel("Previous review").keyboardShortcut("[")
                    Text("\(index + 1) of \(queue.count)").font(.caption.monospacedDigit())
                    Button { sessionID = queue[index + 1].id } label: { Image(systemName: "chevron.right") }
                        .disabled(index + 1 == queue.count).accessibilityLabel("Next review").keyboardShortcut("]")
                }
                .disabled(submitting || !message.isEmpty)
            }
            Button(action: refreshReview) { Image(systemName: "arrow.clockwise") }
                .accessibilityLabel("Refresh review").help("Refresh review (⌘R)")
                .keyboardShortcut("r").disabled(loading || submitting || current == nil)
            Button("Open Session") {
                if workspace.openSessionForReview(sessionID: sessionID, allowWorkspaceFallback: false) != nil {
                    close()
                } else { errorMessage = "Could not open the original session." }
            }.disabled(submitting || !message.isEmpty)
        }
    }

    private func summary(_ work: PCodeWorkSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Label(work.status.label, systemImage: work.status.symbol)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(work.status.tint)
                    .fixedSize()
                Text(work.reason).lineLimit(2).help(work.reason).textSelection(.enabled)
                Spacer(minLength: 0)
            }
            HStack(spacing: 8) {
                if let link = work.prURL {
                    Link(destination: link) {
                        Label("PR #\(work.number)", systemImage: "arrow.up.right.square")
                    }.fixedSize()
                }
                if !work.title.isEmpty { Text(work.title).help(work.title) }
                if !work.branch.isEmpty {
                    let target = work.base.isEmpty ? work.branch : "\(work.branch) → \(work.base)"
                    Label(target, systemImage: "arrow.triangle.branch").truncationMode(.middle).help(target)
                }
                if !work.head.isEmpty {
                    Text(String(work.head.prefix(9))).monospaced().textSelection(.enabled).help(work.head).fixedSize()
                }
            }.lineLimit(1).font(.callout).foregroundStyle(.secondary)
            if !work.checks.isEmpty || !work.reviews.isEmpty || work.viewer?.isEmpty == false {
                HStack(spacing: 16) {
                    if let viewer = work.viewer, !viewer.isEmpty {
                        Label("Viewer: @\(viewer)", systemImage: "person.crop.circle").help("GitHub account for this project")
                    }
                    if let author = work.prAuthor, !author.isEmpty {
                        Text("Author: @\(author)")
                    }
                    if !work.checks.isEmpty { Label(work.checksLabel, systemImage: "checklist").help(work.checks) }
                    if !work.reviews.isEmpty { Label(work.githubReviewLabel, systemImage: "person.2").help(work.reviews) }
                }.font(.callout).lineLimit(2)
            }
        }
    }

    private func refreshReview() {
        loading = true
        refreshID += 1
    }

    private func warning(_ text: String, refresh: Bool = false) -> some View {
        HStack {
            Label(text, systemImage: "exclamationmark.triangle")
                .textSelection(.enabled).lineLimit(3).help(text)
                .frame(maxWidth: .infinity, alignment: .leading)
            if refresh, current != nil {
                Button("Refresh", action: refreshReview).disabled(loading || submitting)
            }
        }.padding(.horizontal, 16).padding(.vertical, 8).background(.orange.opacity(0.12))
    }

    @ViewBuilder private var patchArea: some View {
        if loading {
            ProgressView("Loading changes…").controlSize(.small)
        } else if let full = selection?.full, !full.files.isEmpty {
            let patch = showDelta ? selection?.delta ?? full : full
            VStack(spacing: 0) {
                if full.truncated { warning("Only part of this change can be displayed. Review the full patch outside Pcode.") }
                if let delta = selection?.delta {
                    Picker("Compare", selection: $showDelta) {
                        Text("All changes").tag(false)
                        Text("Since last review · \(delta.since.prefix(8))").tag(true)
                    }.pickerStyle(.segmented).labelsHidden().fixedSize().padding(8)
                }
                PCodeReviewFiles(files: patch.files) { reference in
                    // The AppKit diff also accepts ⌘L independently of SwiftUI's
                    // disabled controls. Freeze the draft until submission returns.
                    guard !submitting else { return }
                    if delivered || unverified { PCodeSystemActions.copy(reference); return }
                    if !feedback.isEmpty { feedback += "\n" }
                    feedback += reference
                }
                .disabled(submitting)
                .id(showDelta)
            }
        } else {
            VStack(spacing: 8) {
                Image(systemName: "doc.text.magnifyingglass").font(.title)
                Text(current == nil ? "Review no longer available" : "No verified diff to show").font(.headline)
                if current?.snapshot.status == .blocked {
                    Text("Send feedback below or open the original session to resolve the blocker.")
                }
            }.foregroundStyle(.secondary)
        }
    }

    private var decision: some View {
        let accept = selection?.item.snapshot.canAccept == true
        return VStack(spacing: 10) {
            TextField("Feedback for the original session…", text: $feedback, axis: .vertical)
                .lineLimit(2...4).textFieldStyle(.roundedBorder)
                .accessibilityLabel("Feedback for the original session")
                .disabled(submitting || selection == nil)
            HStack {
                if submitting { ProgressView().controlSize(.small) }
                if delivered { Text("Delivered. Copy or discard your unsent feedback.").foregroundStyle(.secondary) }
                Spacer()
                Button("Request Changes") { submit(feedback: message) }
                    .disabled(message.isEmpty)
                    .help("Send feedback to the original session, not GitHub")
                Button(accept ? "Mark Reviewed" : "Merge & Complete") { submit(feedback: nil) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: [.control, .command])
                    .help(accept ? "Acknowledge a change already delivered (⌃⌘↩)" : "Recheck and merge without deleting the worktree (⌃⌘↩)")
                    .disabled(!message.isEmpty || selection?.canFinish(current: current) != true)
            }.disabled(delivered || loading || submitting || mustRefresh || stale || selection == nil)
        }
    }

    private func load(refresh: Bool) async {
        loading = true
        errorMessage = nil
        mustRefresh = false
        showDelta = false
        selection = nil
        defer { if !Task.isCancelled { loading = false } }
        guard let item = current else { return }
        do {
            if refresh { try await workspace.refreshReview(item) }
            guard !Task.isCancelled, let target = current else { return }
            selection = PCodeReviewSelection(item: target)
            let head = target.snapshot.head
            guard target.snapshot.status != .unverified, !head.isEmpty else { return }
            let full = try await fetch(target, since: nil)
            guard !Task.isCancelled else { return }
            selection?.full = full
            loading = false
            let checkpoint = PCodeReviewCheckpoint(sessionID: target.id)
            guard full.complete, let previous = checkpoint.previousHead(before: head),
                  let delta = try? await fetch(target, since: previous),
                  !Task.isCancelled, delta.isDelta(from: previous) else { return }
            selection?.delta = delta
        } catch {
            if !Task.isCancelled { errorMessage = error.localizedDescription }
        }
    }

    private func fetch(_ item: PCodeReviewItem, since: String?) async throws -> PCodeReviewPatch {
        let detail = try await workspace.loadReview(item, since: since)
        try Task.checkCancellation()
        return await Task.detached(priority: .userInitiated) { PCodeReviewPatch(detail) }.value
    }

    private func submit(feedback: String?) {
        guard let selection, selection.isCurrent(current), !delivered, !loading, !submitting, !mustRefresh else { return }
        guard feedback != nil || (message.isEmpty && selection.canFinish(current: current)) else { return }
        submitting = true
        errorMessage = nil
        Task {
            defer { submitting = false }
            do {
                if let feedback {
                    try await workspace.requestChanges(selection.item, feedback: feedback)
                } else {
                    try await workspace.mergeAndComplete(selection.item)
                }
                PCodeReviewCheckpoint(sessionID: selection.item.id).record(selection.item.snapshot.head)
                if feedback == nil, let updated = selection.followingDelivery(current), updated.item.snapshot.status != .done {
                    // The merge landed but a push or check is outstanding.
                    self.selection = updated
                } else {
                    close()
                }
            } catch {
                mustRefresh = true
                errorMessage = error.localizedDescription
            }
        }
    }
}

struct PCodeReviewFiles: View {
    let files: [PCodeFileDiff]
    var selection: Binding<Int>? = nil
    let insertReference: @MainActor (String) -> Void
    @State private var localIndex = 0
    private var index: Int {
        get {
            let selected = selection?.wrappedValue ?? localIndex
            return files.indices.contains(selected) ? selected : 0
        }
        nonmutating set {
            if let selection { selection.wrappedValue = newValue } else { localIndex = newValue }
        }
    }
    @State private var raw = false
    @StateObject private var inspector = PCodeInspectorState()

    var body: some View {
        GeometryReader { geometry in
            let sidebar = geometry.size.width >= 800 && files.count > 1
            HStack(spacing: 0) {
                if sidebar {
                    fileList.frame(width: min(285, geometry.size.width * 0.27))
                    Divider()
                }
                detail(sidebar: sidebar, width: geometry.size.width - (sidebar ? min(285, geometry.size.width * 0.27) + 1 : 0))
            }
        }
    }

    private var fileList: some View {
        let selected = Binding<Int?>(get: { index }, set: { if let value = $0 { index = value } })
        return ScrollViewReader { proxy in
            List(files.indices, id: \.self, selection: selected) { i in
                let file = files[i]
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(file.basename).fontWeight(.medium).truncationMode(.middle)
                        if !file.parentDirectory.isEmpty {
                            Text(file.parentDirectory).font(.caption).foregroundStyle(.secondary)
                                .truncationMode(.head)
                        }
                    }.lineLimit(1)
                    Spacer(minLength: 3)
                    PCodeDiffStatText(added: file.added, removed: file.removed)
                }
                .padding(.vertical, 3).help(file.path)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(file.path), \(file.added) additions, \(file.removed) deletions")
            }
            .listStyle(.sidebar).accessibilityLabel("Changed files")
            .onAppear { if index > 0 { proxy.scrollTo(index) } }
            .onChange(of: index) { proxy.scrollTo(index) }
        }
    }

    private func detail(sidebar: Bool, width: CGFloat) -> some View {
        let file = files[index]
        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                if sidebar || files.count == 1 {
                    Text(file.path).lineLimit(1).truncationMode(.middle).help(file.path).textSelection(.enabled)
                } else {
                    Picker("Changed file", selection: selection ?? $localIndex) {
                        ForEach(files.indices, id: \.self) { i in
                            Text(files[i].path).tag(i)
                        }
                    }.labelsHidden().truncationMode(.middle).help(file.path)
                }
                if file.isStreaming { Text("Preview").foregroundStyle(.secondary) }
                if file.truncated { Text("Truncated").foregroundStyle(.orange) }
                PCodeDiffStatText(added: file.added, removed: file.removed)
                Spacer(minLength: 0)
                if files.count > 1 {
                    Button { index -= 1 } label: { Image(systemName: "chevron.up") }
                        .disabled(index == 0).accessibilityLabel("Previous file")
                    Text("\(index + 1) of \(files.count)").font(.caption.monospacedDigit()).fixedSize()
                    Button { index += 1 } label: { Image(systemName: "chevron.down") }
                        .disabled(index + 1 == files.count).accessibilityLabel("Next file")
                }
                if !raw && !file.hunks.isEmpty {
                    Toggle(isOn: $inspector.wrapDiffLines) { Image(systemName: "text.line.first.and.arrowtriangle.forward") }
                        .toggleStyle(.button).accessibilityLabel("Wrap lines").help("Wrap lines")
                    if width >= PCodeDiffViewer.sideBySideMinWidth {
                        Toggle(isOn: Binding(
                            get: { inspector.diffLayout == .sideBySide },
                            set: { inspector.diffLayout = $0 ? .sideBySide : .unified }
                        )) { Image(systemName: "rectangle.split.2x1") }
                        .toggleStyle(.button).accessibilityLabel("Side by side").help("Compare side by side")
                    }
                }
                Toggle("Raw", isOn: $raw).toggleStyle(.button).help("Show selectable patch text and file metadata")
            }.padding(.horizontal, 14).padding(.vertical, 8).controlSize(.small)
            Divider()
            if raw || file.hunks.isEmpty {
                ScrollView([.horizontal, .vertical]) {
                    Text(verbatim: file.rawPatch).font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled).padding(14)
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .background(Color(nsColor: .textBackgroundColor)).id(index)
            } else {
                PCodeDiffViewer(state: inspector, diffs: [file], actions: PCodeInspectorActions(
                    insertIntoComposer: insertReference
                ), showsFileHeaders: false).id(index)
            }
        }
    }
}
