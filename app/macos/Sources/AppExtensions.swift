import Combine
import SwiftUI

/// Pcode's built-in extensions: whole pages the user chooses to add to the sidebar. Each one
/// is backed by a `WorkspaceSurface`; Sessions is the app itself, so it isn't in the list.
///
/// These are separate from the Python extensions a session loads (`/extensions`), which give
/// the agent tools but have no page of their own.
enum AppExtension: String, CaseIterable, Identifiable {
    case board, browser, terminal

    init?(_ surface: WorkspaceSurface) { self.init(rawValue: surface.rawValue) }

    var id: String { rawValue }

    var surface: WorkspaceSurface {
        switch self {
        case .board: .board
        case .browser: .browser
        case .terminal: .terminal
        }
    }

    var title: String { surface.rawValue.capitalized }

    var summary: String {
        switch self {
        case .board:
            "A Kanban board for each project, plus /todo and a Backlog section in the sidebar."
        case .browser:
            "Web pages and tabs beside your sessions. Links still open here when it isn't added."
        case .terminal:
            "Shell tabs with their own page. The drawer under a session works either way."
        }
    }

    /// Words Settings search matches besides the title.
    var keywords: [String] {
        switch self {
        case .board: ["task board", "tasks", "kanban", "backlog", "todo"]
        case .browser: ["web", "tabs"]
        case .terminal: ["shell"]
        }
    }

    var settingsAnchor: String { "extensions.\(rawValue)" }
}

/// Which built-in extensions the user has added. A new install has none.
///
/// The Board is stored as the `task_board` preference, because adding it also turns on its
/// Backlog section, shortcuts and `/todo`. The others work whether or not they are added
/// (a link opens Browser, `⌘J` opens the shell), so for them this only decides what stays
/// in the sidebar.
@MainActor
final class ExtensionStore: ObservableObject {
    static let shared = ExtensionStore()
    nonisolated static let key = "PCodeExtensions"

    @Published private(set) var added: Set<AppExtension>

    private let defaults: UserDefaults
    private let board: TaskBoardVisibility
    private var boardObserver: AnyCancellable?

    init(defaults: UserDefaults = .standard, board: TaskBoardVisibility = .shared) {
        self.defaults = defaults
        self.board = board
        added = Self.decode(defaults.string(forKey: Self.key) ?? "", board: board.enabled)
        boardObserver = board.$enabled.removeDuplicates().dropFirst().sink { [weak self] enabled in
            MainActor.assumeIsolated { self?.update(.board, added: enabled) }
        }
    }

    func isAdded(_ item: AppExtension) -> Bool { added.contains(item) }

    func set(_ item: AppExtension, added isAdded: Bool) {
        guard isAdded != added.contains(item) else { return }
        if item == .board {
            board.set(isAdded)
        } else {
            update(item, added: isAdded)
            defaults.set(Self.encode(added), forKey: Self.key)
        }
    }

    private func update(_ item: AppExtension, added isAdded: Bool) {
        if isAdded { added.insert(item) } else { added.remove(item) }
    }

    /// Ids this version doesn't know drop out, and the Board follows its own preference.
    nonisolated static func decode(_ saved: String, board: Bool) -> Set<AppExtension> {
        var result = Set(saved.split(separator: ",").compactMap { AppExtension(rawValue: String($0)) })
        if board { result.insert(.board) } else { result.remove(.board) }
        return result
    }

    nonisolated static func encode(_ added: Set<AppExtension>) -> String {
        AppExtension.allCases.filter { $0 != .board && added.contains($0) }.map(\.rawValue).joined(separator: ",")
    }
}

/// One extension with its switch, as the sidebar's popover and Settings both list it.
struct ExtensionRow: View {
    let item: AppExtension
    @ObservedObject var store: ExtensionStore

    var body: some View {
        Toggle(isOn: Binding(get: { store.isAdded(item) }, set: { store.set(item, added: $0) })) {
            HStack(spacing: 10) {
                Image(systemName: item.surface.symbol)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 24)
                    .accessibilityHidden(true)
                SettingLabel(item.title, detail: item.summary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// The top of the sidebar: Sessions, the extensions the user added and any page that happens
/// to be open, then a button to add more. With nothing to switch between, only the button.
struct ExtensionStrip: View {
    let workspace: Workspace
    let spaces: [WorkspaceSurface]
    @State private var choosing = false

    var body: some View {
        HStack(spacing: DestinationLayout.sidebarSegmentGap) {
            if spaces.count > 1 {
                SpaceSwitcher(workspace: workspace, spaces: spaces, compact: false)
                Button { choosing.toggle() } label: {
                    Image(systemName: "plus")
                        .font(SidebarHeaderIcon.font)
                        .foregroundStyle(.secondary)
                        .sidebarHeaderIconFrame()
                }
                .buttonStyle(.plain)
                .help("Add or remove extensions")
                .accessibilityLabel("Add Extension")
            } else {
                Button { choosing.toggle() } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "plus").font(SidebarActionRow.iconFont)
                            .frame(width: SidebarActionRow.iconWidth)
                        Text("Add Extension").font(SidebarActionRow.labelFont).lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(SidebarActionRowStyle(active: false))
            }
        }
        // On the container: adding the first extension swaps the button that opened this.
        .popover(isPresented: $choosing, arrowEdge: .trailing) {
            ExtensionPicker { choosing = false }
        }
        .onChange(of: choosing) { _, shown in workspace.sidebar.isShowingPopover = shown }
    }
}

private struct ExtensionPicker: View {
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Extensions").font(.headline)
            ForEach(AppExtension.allCases) { ExtensionRow(item: $0, store: .shared) }
            Divider()
            Button("Extension Settings…") {
                dismiss()
                SettingsController.shared.show(tab: SettingsPane.extensions.rawValue)
            }
            .buttonStyle(.link)
        }
        .toggleStyle(.switch)
        .controlSize(.small)
        .padding(14)
        .frame(width: 320)
    }
}

/// Settings › Extensions: the built-in extensions, each with a switch.
struct ExtensionsSettingsPane: View {
    @ObservedObject private var store = ExtensionStore.shared

    var body: some View {
        Form {
            Section {
                ForEach(AppExtension.allCases) { item in
                    ExtensionRow(item: item, store: store)
                        .settingsAnchor(item.settingsAnchor)
                }
            } header: {
                Text("Built-in")
            } footer: {
                Text("Extensions you turn on appear at the top of the sidebar, where you can drag them "
                    + "into order. Turning one off keeps its data.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .formStyle(.grouped)
        .onAppear { TaskBoardVisibility.shared.reload() }
    }
}
