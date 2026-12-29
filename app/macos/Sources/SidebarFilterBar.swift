import SwiftUI

/// One readable chip in the active-filters bar below the sidebar header.
struct SidebarActiveFilterPill: Identifiable, Equatable {
    enum Kind: Hashable {
        case project(String)
        case unreadOnly
        case hideInactive
    }

    let kind: Kind
    let label: String
    let symbol: String?
    let accessibilityRemoveLabel: String

    var id: Kind { kind }

    /// Builds readable active filter pills in sidebar order. Empty when no filters are active.
    static func pills(
        projects: [ProjectGroup],
        filter: Set<String>,
        unreadOnly: Bool,
        hideInactive: Bool = false,
        groupMode: SidebarGroupMode = .status
    ) -> [SidebarActiveFilterPill] {
        var result: [SidebarActiveFilterPill] = []
        if !filter.isEmpty {
            for option in SidebarFilterControl.options(projects) where filter.contains(option.path) {
                result.append(SidebarActiveFilterPill(
                    kind: .project(option.path),
                    label: option.title,
                    symbol: "folder",
                    accessibilityRemoveLabel: "Remove \(option.title) filter"
                ))
            }
        }
        if unreadOnly {
            result.append(SidebarActiveFilterPill(
                kind: .unreadOnly,
                label: "Unread Only",
                symbol: "circle.fill",
                accessibilityRemoveLabel: "Remove Unread Only filter"
            ))
        }
        if groupMode == .project, !unreadOnly, hideInactive {
            result.append(SidebarActiveFilterPill(
                kind: .hideInactive,
                label: "Active Projects",
                symbol: "eye.slash",
                accessibilityRemoveLabel: "Show inactive projects"
            ))
        }
        return result
    }
}

/// Compact strip below the sidebar header showing readable active filter pills and a one-click Clear button.
struct SidebarActiveFilterBar: View {
    @ObservedObject var list: SidebarStore

    private var hasAnyFilter: Bool {
        !list.projectFilter.isEmpty
            || list.unreadFilterOn
            || (list.groupMode == .project && !list.unreadFilterOn && list.hideInactiveProjects)
    }

    var body: some View {
        if hasAnyFilter {
            let pills = SidebarActiveFilterPill.pills(
                projects: list.projectFilter.isEmpty ? [] : list.projectGroups,
                filter: list.activeProjectFilter,
                unreadOnly: list.unreadFilterOn,
                hideInactive: list.hideInactiveProjects,
                groupMode: list.groupMode
            )
            if !pills.isEmpty {
                HStack(spacing: 6) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 4) {
                            ForEach(pills) { pill in
                                pillButton(pill)
                            }
                        }
                        .padding(.vertical, 1)
                    }
                    Button("Clear") {
                        list.clearActiveFilters()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .fixedSize()
                    .help("Clear all active sidebar filters")
                    .accessibilityLabel("Clear Filters")
                }
                .padding(.horizontal, 10)
                .padding(.top, 2)
                .padding(.bottom, 5)
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Active Filters")
            }
        }
    }

    private func pillButton(_ pill: SidebarActiveFilterPill) -> some View {
        Button {
            remove(pill.kind)
        } label: {
            HStack(spacing: 4) {
                if let symbol = pill.symbol {
                    Image(systemName: symbol)
                        .font(.system(size: pill.kind == .unreadOnly ? 6 : 9, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                }
                Text(pill.label)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.primary.opacity(0.9))
                    .lineLimit(1)
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                Capsule(style: .continuous)
                    .fill(Color.accentColor.opacity(0.12))
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(0.24), lineWidth: 0.75)
            )
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
        .help(pill.accessibilityRemoveLabel)
        .accessibilityLabel(pill.accessibilityRemoveLabel)
    }

    private func remove(_ kind: SidebarActiveFilterPill.Kind) {
        switch kind {
        case .project(let path):
            list.setProjectFilter(list.activeProjectFilter.subtracting([path]))
        case .unreadOnly:
            list.unreadFilterOn = false
        case .hideInactive:
            list.hideInactiveProjects = false
        }
    }
}
