import AppKit
import SwiftUI

/// The browser assistant's side panel: a conversation about the tabs the user shares, with
/// the approval card for page-changing actions and Pause/Stop while a request runs.
/// Visibility is `workspace.browserAssistant.isPresented`; the host view decides placement.
struct BrowserAssistantPanel: View {
    @ObservedObject private var assistant: PCodeBrowserAssistant

    private let workspace: PCodeWorkspace?

    init(workspace: PCodeWorkspace) {
        self.workspace = workspace
        _assistant = ObservedObject(wrappedValue: workspace.browserAssistant)
    }

    init(assistant: PCodeBrowserAssistant) {
        workspace = nil
        _assistant = ObservedObject(wrappedValue: assistant)
    }

    @State private var showingHistory = false

    var body: some View {
        VStack(spacing: 0) {
            BrowserAssistantHeader(assistant: assistant, showingHistory: $showingHistory)
            Divider()
            if showingHistory {
                BrowserAssistantHistory(assistant: assistant, isShown: $showingHistory)
            } else {
                BrowserAssistantTranscript(assistant: assistant, workspace: workspace)
            }
            if let approval = assistant.pendingApproval, !assistant.isPaused {
                BrowserAssistantApprovalCard(approval: approval) { assistant.respond($0) }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            Divider()
            if let workspace {
                BrowserAssistantWorkspaceComposer(assistant: assistant, workspace: workspace)
            } else {
                BrowserAssistantComposer(
                    assistant: assistant,
                    scope: BrowserAssistantScopeSnapshot(assistant: assistant)
                )
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .animation(.easeOut(duration: 0.18), value: assistant.pendingApproval)
        .onAppear { assistant.warmUp() }
    }
}

// MARK: - Header

private struct BrowserAssistantHeader: View {
    @ObservedObject var assistant: PCodeBrowserAssistant
    @Binding var showingHistory: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "sparkles")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 1) {
                Text("Browser Assistant")
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(subtitle)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(minWidth: 0, alignment: .leading)
            Spacer(minLength: 4)
            HStack(spacing: 8) {
                Button {
                    showingHistory.toggle()
                } label: {
                    Image(systemName: "clock.arrow.circlepath")
                }
                .buttonStyle(.borderless)
                .help("Earlier conversations")
                .disabled(assistant.archive.isEmpty && !showingHistory)
                Button {
                    showingHistory = false
                    assistant.newConversation()
                } label: {
                    Image(systemName: "square.and.pencil")
                }
                .buttonStyle(.borderless)
                .help("New conversation")
                .disabled(assistant.turns.isEmpty)
                Button {
                    assistant.isPresented = false
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.borderless)
                .help("Close")
            }
            .layoutPriority(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var subtitle: String {
        switch assistant.connection {
        case .idle: return "Works only in the tabs you share"
        case .starting: return "Starting…"
        case .ready(let model): return model.map { Self.shortModel($0) } ?? "Ready"
        case .failed(let message): return message
        }
    }

    /// `anthropic:claude-sonnet-4-5` → `claude-sonnet-4-5`.
    static func shortModel(_ model: String) -> String {
        model.split(separator: ":", maxSplits: 1).last.map(String.init) ?? model
    }
}

// MARK: - Transcript

private struct BrowserAssistantTranscript: View {
    @ObservedObject var assistant: PCodeBrowserAssistant
    let workspace: PCodeWorkspace?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    if assistant.turns.isEmpty {
                        BrowserAssistantEmptyState(assistant: assistant)
                    }
                    ForEach(assistant.turns) { turn in
                        BrowserAssistantTurnView(turn: turn, isPaused: assistant.isPaused && turn.id == assistant.activeTurnID)
                            .id(turn.id)
                        if let workspace, turn.state == .done, !turn.answer.isEmpty, !workspace.panes.isEmpty {
                            BrowserBriefButton(workspace: workspace, text: turn.answer)
                                .controlSize(.small)
                        }
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(12)
            }
            .onChange(of: assistant.turns.last?.answer.count) { _, _ in
                proxy.scrollTo("bottom", anchor: .bottom)
            }
            .onChange(of: assistant.turns.count) { _, _ in
                withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo("bottom", anchor: .bottom) }
            }
        }
    }
}

private struct BrowserAssistantEmptyState: View {
    @ObservedObject var assistant: PCodeBrowserAssistant

    private static let suggestions = [
        ("doc.text.magnifyingglass", "Summarize this page"),
        ("list.bullet.rectangle", "Pull out the key facts as a list"),
        ("questionmark.bubble", "What should I know before acting on this?"),
        ("rectangle.and.pencil.and.ellipsis", "Help me fill in this form"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Ask about the page you're on")
                .font(.system(size: 15, weight: .semibold))
            Text("The assistant sees only the tabs shown below the prompt, captured when you send. It asks before clicking, typing or opening pages.")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Self.suggestions, id: \.1) { icon, text in
                    Button {
                        assistant.draft = text
                    } label: {
                        Label(text, systemImage: icon)
                            .font(.system(size: 12))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.top, 24)
    }
}

private struct BrowserAssistantTurnView: View {
    let turn: PCodeBrowserAssistant.Turn
    let isPaused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // The request, right-aligned like a sent message.
            HStack {
                Spacer(minLength: 28)
                VStack(alignment: .trailing, spacing: 5) {
                    Text(turn.prompt)
                        .font(.system(size: 12.5))
                        .textSelection(.enabled)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(RoundedRectangle(cornerRadius: 10).fill(Color.accentColor.opacity(0.14)))
                    if let selection = turn.selection {
                        Text("“\(selection)”")
                            .font(.system(size: 11))
                            .italic()
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    BrowserAssistantTabChips(tabs: turn.tabs)
                }
            }
            if !turn.steps.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(turn.steps) { step in
                        BrowserAssistantStepRow(step: step, running: turn.state == .running)
                    }
                }
                .padding(.leading, 2)
            }
            if !turn.answer.isEmpty {
                Text(Self.markdown(turn.answer))
                    .font(.system(size: 12.5))
                    .lineSpacing(2)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            status
        }
    }

    @ViewBuilder private var status: some View {
        switch turn.state {
        case .running:
            HStack(spacing: 6) {
                if isPaused {
                    Image(systemName: "pause.circle.fill").foregroundStyle(.orange)
                    Text("Paused. Page actions wait until you resume.")
                } else {
                    ProgressView().controlSize(.mini)
                    Text(turn.answer.isEmpty ? "Working…" : "Writing…")
                }
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
        case .done:
            EmptyView()
        case .cancelled:
            Label("Stopped", systemImage: "stop.circle")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(.red)
                .textSelection(.enabled)
        }
    }

    static func markdown(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }
}

private struct BrowserAssistantStepRow: View {
    let step: PCodeBrowserAssistant.Step
    let running: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Group {
                switch step.ok {
                case .some(true): Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                case .some(false): Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
                case .none:
                    if running { Image(systemName: "circle.dotted").foregroundStyle(.secondary) }
                    else { Image(systemName: "circle").foregroundStyle(.tertiary) }
                }
            }
            .font(.system(size: 9.5))
            Text(step.name)
                .font(.system(size: 11, weight: .medium))
            if let summary = step.summary {
                Text(summary)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
    }
}

private struct BrowserAssistantTabChips: View {
    let tabs: [PCodeBrowserAssistant.TabRef]
    var onRemove: ((UUID) -> Void)?
    var label: String?

    var body: some View {
        HStack(spacing: 4) {
            if let label {
                Text(label)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
            }
            if tabs.count <= 1 {
                chips
            } else {
                ViewThatFits(in: .horizontal) {
                    chips
                    ScrollView(.horizontal, showsIndicators: false) {
                        chips
                    }
                }
            }
        }
    }

    private var chips: some View {
        HStack(spacing: 4) {
            ForEach(tabs) { tab in
                HStack(spacing: 3) {
                    Image(systemName: "globe").font(.system(size: 9))
                    Text(tab.title).lineLimit(1).truncationMode(.tail)
                    if let onRemove {
                        Button {
                            onRemove(tab.id)
                        } label: {
                            Image(systemName: "xmark").font(.system(size: 8, weight: .bold))
                        }
                        .buttonStyle(.plain)
                        .help("Don't share this tab")
                    }
                }
                .font(.system(size: 10.5))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .frame(maxWidth: 160)
                .background(Capsule().fill(Color.primary.opacity(0.07)))
                .help(tab.host.isEmpty ? tab.title : "\(tab.title) — \(tab.host)")
            }
        }
    }
}

// MARK: - Approval

private struct BrowserAssistantApprovalCard: View {
    let approval: PCodeBrowserAssistant.Approval
    let respond: (PCodeBrowserAssistant.ApprovalChoice) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
                Text("Allow this action?").font(.system(size: 12, weight: .semibold))
            }
            Text(approval.detail)
                .font(.system(size: 12))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if let tab = approval.tab {
                Text("in \(tab.title)\(tab.host.isEmpty ? "" : " · \(tab.host)")")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    Button("Deny") { respond(.deny) }
                        .keyboardShortcut(.cancelAction)
                        .fixedSize()
                    Spacer(minLength: 4)
                    Button("Allow for This Request") { respond(.request) }
                        .fixedSize()
                    Button("Allow") { respond(.once) }
                        .keyboardShortcut(.defaultAction)
                        .fixedSize()
                }
                VStack(alignment: .trailing, spacing: 6) {
                    HStack(spacing: 6) {
                        Button("Deny") { respond(.deny) }
                            .keyboardShortcut(.cancelAction)
                        Spacer(minLength: 4)
                        Button("Allow") { respond(.once) }
                            .keyboardShortcut(.defaultAction)
                    }
                    Button("Allow for This Request") { respond(.request) }
                }
            }
            .controlSize(.small)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color.orange.opacity(0.08))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.orange.opacity(0.35)))
        )
    }
}

// MARK: - Composer

/// Captures the live tab scope the next Send will share so SwiftUI re-renders the scope
/// chips, blocked-profile notice, `+` menu, and Send button whenever the active store,
/// active tab, tab metadata, registry, or profile permissions change.
struct BrowserAssistantScopeSnapshot: Equatable {
    let nextScope: [PCodeBrowserAssistant.TabRef]
    let blockedScope: [PCodeBrowserAssistant.TabRef]
    let shareableTabs: [PCodeBrowserAssistant.TabRef]
    let isFollowingCurrentTab: Bool
    let canSend: Bool

    @MainActor
    init(assistant: PCodeBrowserAssistant) {
        nextScope = assistant.nextScope
        blockedScope = assistant.blockedScope
        shareableTabs = assistant.shareableTabs
        isFollowingCurrentTab = assistant.isFollowingCurrentTab
        canSend = assistant.canSend
    }
}

private struct BrowserAssistantWorkspaceComposer: View {
    let assistant: PCodeBrowserAssistant
    @ObservedObject var workspace: PCodeWorkspace

    var body: some View {
        BrowserAssistantStoreComposer(
            assistant: assistant,
            registry: workspace.browserRegistry,
            store: workspace.displayedBrowserStore
        )
    }
}

private struct BrowserAssistantStoreComposer: View {
    let assistant: PCodeBrowserAssistant
    let registry: PCodeBrowserRegistry
    @ObservedObject var store: PCodeInspectorBrowserStore

    var body: some View {
        BrowserAssistantLiveComposer(
            assistant: assistant,
            registry: registry,
            store: store,
            tab: store.activeTab,
            settings: store.settings
        )
    }
}

private struct BrowserAssistantLiveComposer: View {
    @ObservedObject var assistant: PCodeBrowserAssistant
    @ObservedObject var registry: PCodeBrowserRegistry
    @ObservedObject var store: PCodeInspectorBrowserStore
    @ObservedObject var tab: PCodeBrowserTab
    @ObservedObject var settings: PCodeBrowserSettingsStore

    var body: some View {
        BrowserAssistantComposer(
            assistant: assistant,
            scope: BrowserAssistantScopeSnapshot(assistant: assistant)
        )
    }
}

private struct BrowserAssistantComposer: View {
    @ObservedObject var assistant: PCodeBrowserAssistant
    let scope: BrowserAssistantScopeSnapshot
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            scopeRow
            if let selection = assistant.selection {
                HStack(alignment: .top, spacing: 6) {
                    Rectangle().fill(Color.accentColor.opacity(0.6)).frame(width: 2)
                    Text(selection)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                    Spacer(minLength: 0)
                    Button {
                        assistant.clearSelection()
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                    .help("Don't include the selection")
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            HStack(alignment: .bottom, spacing: 6) {
                TextField(assistant.isBusy ? "Working…" : "Ask about these tabs", text: $assistant.draft, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .lineLimit(1...8)
                    .focused($focused)
                    .onKeyPress(.return, phases: .down) { press in
                        // Shift+Return keeps typing on a new line.
                        guard !press.modifiers.contains(.shift) else { return .ignored }
                        assistant.submit()
                        return .handled
                    }
                    .padding(.vertical, 6)
                if assistant.isBusy {
                    Button {
                        assistant.isPaused ? assistant.resume() : assistant.pause()
                    } label: {
                        Image(systemName: assistant.isPaused ? "play.fill" : "pause.fill")
                    }
                    .buttonStyle(.borderless)
                    .help(assistant.isPaused ? "Resume page actions" : "Pause page actions")
                    Button {
                        assistant.cancel()
                    } label: {
                        Image(systemName: "stop.circle.fill").font(.system(size: 18))
                    }
                    .buttonStyle(.borderless)
                    .keyboardShortcut(".", modifiers: .command)
                    .help("Stop (⌘.)")
                } else {
                    Button {
                        assistant.submit()
                    } label: {
                        Image(systemName: "arrow.up.circle.fill").font(.system(size: 18))
                    }
                    .buttonStyle(.borderless)
                    .disabled(!scope.canSend)
                    .help("Send (Return)")
                }
            }
            .padding(.horizontal, 8)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .textBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(focused ? 0.25 : 0.1)))
        }
        .padding(10)
        .onChange(of: assistant.focusToken, initial: true) { _, _ in focused = true }
    }

    private var scopeRow: some View {
        HStack(spacing: 4) {
            let nextScope = scope.nextScope
            let blocked = scope.blockedScope
            if nextScope.isEmpty && !blocked.isEmpty {
                Label("This tab's profile doesn't allow agents", systemImage: "lock.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .help("Turn on agent control for the profile in Settings › Browser, or share another tab.")
            } else if nextScope.isEmpty {
                Text(scope.isFollowingCurrentTab ? "No tab to share. Open a page first." : "No tabs shared. Add one.")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            } else if scope.isFollowingCurrentTab {
                BrowserAssistantTabChips(tabs: nextScope, label: "Current tab")
            } else {
                BrowserAssistantTabChips(tabs: nextScope, onRemove: { assistant.removeFromScope($0) }, label: "Sharing")
            }
            Menu {
                let shared = Set(nextScope.map(\.id))
                ForEach(scope.shareableTabs.filter { !shared.contains($0.id) && $0.agentAllowed }) { tab in
                    Button(tab.title) { assistant.addToScope(tab.id) }
                }
                if !scope.isFollowingCurrentTab {
                    Divider()
                    Button("Use Current Tab Only") { assistant.followCurrentTab() }
                }
            } label: {
                Image(systemName: "plus.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .layoutPriority(1)
            .help("Share another tab")
            Spacer(minLength: 0)
        }
    }
}

// MARK: - History

private struct BrowserAssistantHistory: View {
    @ObservedObject var assistant: PCodeBrowserAssistant
    @Binding var isShown: Bool
    @State private var expanded: Int?

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Earlier conversations").font(.system(size: 12, weight: .semibold))
                    Spacer()
                    if !assistant.archive.isEmpty {
                        Button("Clear") { assistant.clearArchive() }
                            .buttonStyle(.borderless)
                            .font(.system(size: 11))
                    }
                }
                Text("Kept until the app quits. Read-only: the assistant has forgotten them.")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                if assistant.archive.isEmpty {
                    Text("Nothing yet.").font(.system(size: 11)).foregroundStyle(.secondary).padding(.top, 8)
                }
                ForEach(Array(assistant.archive.enumerated()), id: \.offset) { index, conversation in
                    VStack(alignment: .leading, spacing: 8) {
                        Button {
                            expanded = expanded == index ? nil : index
                        } label: {
                            HStack {
                                Image(systemName: expanded == index ? "chevron.down" : "chevron.right")
                                    .font(.system(size: 9, weight: .semibold))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(conversation.first?.prompt ?? "Conversation")
                                        .font(.system(size: 12, weight: .medium))
                                        .lineLimit(1)
                                    Text(Self.caption(conversation))
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        if expanded == index {
                            ForEach(conversation) { turn in
                                BrowserAssistantTurnView(turn: turn, isPaused: false)
                            }
                            .padding(.leading, 14)
                        }
                    }
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
                }
            }
            .padding(12)
        }
    }

    static func caption(_ conversation: [PCodeBrowserAssistant.Turn]) -> String {
        let count = conversation.count
        let when = conversation.first.map { RelativeDateTimeFormatter().localizedString(for: $0.startedAt, relativeTo: Date()) } ?? ""
        return "\(count) message\(count == 1 ? "" : "s") · \(when)"
    }
}
