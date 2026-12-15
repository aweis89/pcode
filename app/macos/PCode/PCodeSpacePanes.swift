import AppKit
import SwiftUI

struct PCodeSpacePanes<Content: View>: View {
    @ObservedObject var workspace: PCodeWorkspace
    @ViewBuilder let content: (PCodeSpace) -> Content
    @State private var hovered = false
    @State private var dragStart: CGFloat?
    @State private var dropLeft: Bool?

    var body: some View {
        GeometryReader { proxy in
            let layout = workspace.spaceLayout
            let width = max(0, proxy.size.width - (layout.isSplit ? PCodeChromeStyle.panelChannelWidth : 0))
            let left = PCodeSpaceLayout.leftWidth(width, fraction: workspace.spaceFraction)
            HStack(spacing: 0) {
                ForEach(layout.visible, id: \.self) { space in
                    VStack(spacing: 0) {
                        if layout.isSplit { header(space) }
                        content(space).frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    .frame(width: !layout.isSplit ? width : space == layout.left ? left : width - left)
                    .clipped()
                    .background(PCodeSpaceClick {
                        guard workspace.spaceLayout.focused != space else { return }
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
            .onDrop(of: [PCodeSpace.dragType], delegate: PCodeSpaceDrop(workspace: workspace, width: proxy.size.width, left: $dropLeft))
        }
    }

    private func header(_ space: PCodeSpace) -> some View {
        HStack {
            Text(space.rawValue.capitalized).font(.system(size: 12, weight: .medium))
            Spacer()
            Button {
                workspace.spaceLayout.activate(space)
                workspace.toggleSpaceMaximize()
            } label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }.help("Maximize \(space.rawValue.capitalized)")
            Button { workspace.spaceLayout.remove(space) } label: { Image(systemName: "xmark") }
                .help("Close \(space.rawValue.capitalized) pane")
        }
        .buttonStyle(.borderless).padding(.horizontal, 10).frame(height: 26)
        .foregroundStyle(workspace.spaceLayout.focused == space ? Color.primary : Color.secondary)
    }

    private func divider(width: CGFloat, left: CGFloat) -> some View {
        PCodeResizeHandle(
            orientation: .horizontal,
            onHover: { hovered = $0 },
            onDoubleClick: { workspace.equalizeSpaces() },
            onDragStart: { dragStart = left },
            onDragChanged: { delta in
                guard width > 0 else { return }
                let proposed = ((dragStart ?? left) + delta) / width
                workspace.spaceFraction = PCodeSpaceLayout.leftWidth(width, fraction: proposed) / width
            },
            onDragEnded: { dragStart = nil }
        )
        .frame(width: 12)
        .frame(width: PCodeChromeStyle.panelChannelWidth)
        .overlay { PCodeResizeGrip(hovered: hovered, dragging: dragStart != nil) }
        .zIndex(1)
        .accessibilityLabel("Workspace divider")
    }
}

/// SwiftUI tap gestures miss clicks consumed by the web view and terminal.
private struct PCodeSpaceClick: NSViewRepresentable {
    let focus: () -> Void
    func makeNSView(context: Context) -> Observer { Observer() }
    func updateNSView(_ view: Observer, context: Context) { view.focus = focus }
    final class Observer: NSView {
        var focus: (() -> Void)?
        private var monitor: Any?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                if let self, event.window === self.window, self.bounds.contains(self.convert(event.locationInWindow, from: nil)) {
                    self.focus?()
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
        guard let item = info.itemProviders(for: [PCodeSpace.dragType]).first else { return false }
        item.loadDataRepresentation(forTypeIdentifier: PCodeSpace.dragType) { data, _ in
            guard let data, let space = PCodeSpace(rawValue: String(decoding: data, as: UTF8.self)) else { return }
            DispatchQueue.main.async { workspace.splitWith(space, onLeft: onLeft) }
        }
        return true
    }
}
