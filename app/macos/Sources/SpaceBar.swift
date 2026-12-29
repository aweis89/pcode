import SwiftUI

/// The space switcher at the foot of the sidebar.
@MainActor
struct SpaceBar: View {
    @ObservedObject var workspace: Workspace
    @ObservedObject var spaces: SpaceStore
    @Binding var editor: SpaceDraft?
    @State private var swipeStep: Int?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var previewSpace: Space? {
        guard let swipeStep else { return nil }
        return spaces.adjacent(swipeStep, from: workspace.activeSpaceID)
    }

    var body: some View {
        let active = workspace.activeSpace
        let preview = previewSpace
        let shown = preview ?? active
        let previewing = preview != nil && preview?.id != active.id
        HStack(spacing: 6) {
            Menu {
                ForEach(spaces.spaces) { space in
                    let unread = workspace.spaceUnreadCount(space.id)
                    Button { workspace.switchSpace(space.id) } label: {
                        Label(space.name + (unread > 0 ? " (\(unread) unread)" : ""),
                              systemImage: space.id == active.id ? "checkmark" : "circle")
                    }
                }
                if spaces.spaces.count > 1 {
                    Button("Previous Space") { workspace.switchToPreviousSpace() }
                }
                Divider()
                spaceMenu(active, chooseWindowTarget: true)
            } label: {
                Text(shown.name).lineLimit(1).truncationMode(.tail)
                    .foregroundStyle(previewing ? shown.tint : Color.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .menuStyle(.borderlessButton)
            .frame(minWidth: 58)
            .accessibilityLabel("Switch Space: \(active.name)")
            .help("Switch Space or manage projects")
            .contextMenu { spaceMenu(active) }
            Spacer(minLength: 0)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    ForEach(spaces.spaces) { space in dot(space, active: space.id == shown.id) }
                }.fixedSize()
                dot(shown, active: true)
            }
            Button { editor = SpaceDraft() } label: {
                Image(systemName: "plus").frame(width: 18, height: 18).contentShape(Rectangle())
            }
            .accessibilityLabel("New Space")
            .help("New Space")
        }
        .buttonStyle(.plain)
        .font(.system(size: 11, weight: .medium))
        .frame(height: 24)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(shown.tint.opacity(previewing ? 0.14 : 0))
                .padding(.horizontal, -4))
        .background(SwipeMarker.space(workspace))
        .onReceive(workspace.spaceSwipePreview.$step.removeDuplicates()) {
            swipeStep = $0
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: shown.id)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: previewing)
    }

    private func dot(_ space: Space, active: Bool) -> some View {
        let unread = workspace.spaceUnreadCount(space.id)
        return Button { workspace.switchSpace(space.id) } label: {
            Group {
                if let icon = space.icon, space.iconIsEmoji {
                    Text(icon).font(.system(size: active ? 13 : 11))
                } else if let icon = space.icon, !icon.isEmpty {
                    Image(systemName: icon).font(.system(size: active ? 12 : 10, weight: .semibold))
                        .foregroundStyle(active ? space.tint : Color.secondary)
                } else {
                    Circle().fill(active ? space.tint : Color.secondary.opacity(0.5))
                        .frame(width: active ? 8 : 6, height: active ? 8 : 6)
                }
            }
            .frame(width: 18, height: 18)
            .background(Circle().fill(space.tint.opacity(active ? 0.18 : 0)))
            .contentShape(Rectangle())
        }
        .overlay(alignment: .topTrailing) {
            if unread > 0 {
                Text(unread > 9 ? "9+" : String(unread))
                    .font(.system(size: 8, weight: .bold)).foregroundStyle(.white)
                    .padding(.horizontal, 2).frame(minWidth: 11, minHeight: 11)
                    .background(Color.red, in: Capsule()).offset(x: 4, y: -3)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .accessibilityLabel(space.name + (unread > 0 ? ", \(unread) unread" : ""))
        .accessibilityAddTraits(active ? .isSelected : [])
        .help(space.name)
        .contextMenu { spaceMenu(space) }
    }

    @ViewBuilder
    private func spaceMenu(_ space: Space, chooseWindowTarget: Bool = false) -> some View {
        Button("Edit Space and Projects…") { editor = SpaceDraft(space: space) }
        if chooseWindowTarget && spaces.spaces.count > 1 {
            Menu("Open in New Window") {
                ForEach(spaces.spaces) { target in
                    Button(target.name) { workspace.openSpaceInNewWindow(target.id) }
                }
            }
        } else {
            Button("Open in New Window") { workspace.openSpaceInNewWindow(space.id) }
        }
        if spaces.spaces.count > 1 {
            Divider()
            Button("Delete Space…") { delete(space) }
        }
    }

    private func delete(_ space: Space) {
        let alert = NSAlert()
        alert.messageText = "Delete \u{201C}\(space.name)\u{201D}?"
        alert.informativeText = "Its projects and sessions are not deleted."
        alert.addButton(withTitle: "Delete Space")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModalOnUserScreen() == .alertFirstButtonReturn else { return }
        workspace.deleteSpace(space.id)
    }
}
