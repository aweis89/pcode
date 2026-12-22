import AppKit
import SwiftUI

struct PCodeSpacePanes<Content: View>: View {
    @ObservedObject var workspace: PCodeWorkspace
    @Environment(\.pcodeDetailCovered) private var searchFloats
    @ViewBuilder let content: (PCodeSurface) -> Content
    @State private var hovered = false
    @State private var dragStart: CGFloat?
    @State private var dropLeft: Bool?

    var body: some View {
        GeometryReader { proxy in
            let layout = workspace.spaceLayout
            let width = max(0, proxy.size.width - (layout.isSplit ? PCodeChromeStyle.panelChannelWidth : 0))
            let left = layout.width(of: layout.left, in: proxy.size.width, fraction: workspace.spaceFraction)
            HStack(spacing: 0) {
                ForEach(layout.visible, id: \.self) { space in
                    content(space)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .frame(width: !layout.isSplit ? width : space == layout.left ? left : width - left)
                        .clippedBesideSidebar(space == layout.visible.first)
                        .background(PCodeSpaceClick { _ in
                            // This monitor sees clicks *through* the search scrim and its
                            // preview. Don't activate a space that didn't receive the click.
                            guard !searchFloats, !(workspace.sessionSearch.isActive && workspace.peek.isShowing),
                                  workspace.spaceLayout.focused != space else { return }
                            workspace.spaceLayout.activate(space)
                        })
                    if layout.isSplit && space == layout.left { divider(width: width, left: left) }
                }
            }
            .overlay {
                if let dropLeft {
                    RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.17))
                        .overlay(Text(dropLeft ? "Split Left" : "Split Right").padding().background(.regularMaterial, in: Capsule()))
                        .frame(width: proxy.size.width / 2)
                        .frame(maxWidth: .infinity, alignment: dropLeft ? .leading : .trailing)
                        .allowsHitTesting(false)
                }
            }
            .onDrop(of: [PCodeSurface.dragType], delegate: PCodeSpaceDrop(workspace: workspace, width: proxy.size.width, left: $dropLeft))
        }
    }

    private func divider(width: CGFloat, left: CGFloat) -> some View {
        func resize(_ newWidth: CGFloat) {
            guard width > 0 else { return }
            workspace.spaceFraction = PCodeSpaceLayout.leftWidth(width, fraction: newWidth / width) / width
        }
        return PCodeResizeHandle(
            orientation: .horizontal,
            onHover: { hovered = $0 },
            onDoubleClick: { workspace.equalizeSpaces() },
            onDragStart: { dragStart = left },
            onDragChanged: { delta in resize((dragStart ?? left) + delta) },
            onDragEnded: { dragStart = nil }
        )
        .frame(width: 12)
        .frame(width: PCodeChromeStyle.panelChannelWidth)
        .overlay { PCodeResizeGrip(hovered: hovered, dragging: dragStart != nil) }
        .zIndex(1)
        .modifier(PCodeDividerControls(
            label: "Workspace divider, left pane", size: left, actionTitle: "Equal widths",
            action: { workspace.equalizeSpaces() }, resize: resize
        ))
    }
}

/// SwiftUI tap gestures miss clicks consumed by the web view and terminal.
struct PCodeSpaceClick: NSViewRepresentable {
    let focus: (NSEvent) -> Void
    func makeNSView(context: Context) -> Observer { Observer() }
    func updateNSView(_ view: Observer, context: Context) { view.focus = focus }
    final class Observer: NSView {
        var focus: ((NSEvent) -> Void)?
        private var monitor: Any?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                if let self, event.window === self.window,
                   !MainActor.assumeIsolated({ PCodeQuickKeys.shared.covers(event) }), self.bounds.contains(self.convert(event.locationInWindow, from: nil)) {
                    self.focus?(event)
                }
                return event
            }
        }
    }
}

private struct PCodeSpaceDrop: DropDelegate {
    let workspace: PCodeWorkspace
    let width: CGFloat
    @Binding var left: Bool?
    func dropUpdated(info: DropInfo) -> DropProposal? {
        left = info.location.x < width / 2
        return DropProposal(operation: .move)
    }
    func dropExited(info: DropInfo) { left = nil }
    func performDrop(info: DropInfo) -> Bool {
        left = nil
        let onLeft = info.location.x < width / 2
        guard let item = info.itemProviders(for: [PCodeSurface.dragType]).first else { return false }
        item.loadDataRepresentation(forTypeIdentifier: PCodeSurface.dragType) { data, _ in
            guard let data, let space = PCodeSurface(rawValue: String(decoding: data, as: UTF8.self)) else { return }
            DispatchQueue.main.async { workspace.splitWith(space, onLeft: onLeft) }
        }
        return true
    }
}
