import AppKit

/// Keeps the user's pointer off the virtual display, where they can't see it.
///
/// macOS makes every display touch another, so a pointer flicked into the corner of the screen
/// can slip through to this one and be gone. Whoever owns the display holds one of these. Events
/// for the sandboxed apps are posted to them and don't move the pointer.
@MainActor
final class VirtualDisplayFence {
    private var monitors: [Any] = []

    init(around id: CGDirectDisplayID) {
        let moves: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        let global = NSEvent.addGlobalMonitorForEvents(matching: moves) { _ in Self.returnPointer(from: id) }
        let local = NSEvent.addLocalMonitorForEvents(matching: moves) { event in
            Self.returnPointer(from: id)
            return event
        }
        monitors = [global, local].compactMap { $0 }
    }

    isolated deinit { monitors.forEach(NSEvent.removeMonitor) }

    private static func returnPointer(from id: CGDirectDisplayID) {
        // The display may be gone, and its ID another's.
        guard let pointer = CGEvent(source: nil)?.location, CGDisplayBounds(id).contains(pointer),
              NSScreen.isPcodeVirtualDisplay(id) else { return }
        var ids = [CGDirectDisplayID](repeating: 0, count: 16), count: UInt32 = 0
        guard CGGetActiveDisplayList(UInt32(ids.count), &ids, &count) == .success else { return }
        let others = ids.prefix(Int(count)).filter { $0 != id && !NSScreen.isPcodeVirtualDisplay($0) }.map(CGDisplayBounds)
        guard let back = VirtualDisplayGeometry.nearest(to: pointer, on: others) else { return }
        CGWarpMouseCursorPosition(back)
        // Else the mouse does nothing for a quarter of a second after a warp.
        CGAssociateMouseAndMouseCursorPosition(1)
    }
}
