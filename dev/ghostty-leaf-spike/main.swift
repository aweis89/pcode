// Spike (run.sh leaf): a window Pcode owns, hosting one Ghostty surface.
import AppKit
import SwiftUI
import GhosttyKit

if ghostty_init(UInt(CommandLine.argc), CommandLine.unsafeArgv) != GHOSTTY_SUCCESS { exit(1) }

/// Our own app delegate: a plain window whose content is one Ghostty surface.
final class SpikeDelegate: AppDelegate, GhosttyAppDelegate {
    var window: NSWindow!
    var surface: Ghostty.SurfaceView!

    func applicationDidFinishLaunching(_ notification: Notification) {
        ghostty.delegate = self
        guard let app = ghostty.app else { fatalError("ghostty app not ready: \(ghostty.readiness)") }
        surface = Ghostty.SurfaceView(app)
        let root = VStack(spacing: 0) {
            Text("Pcode-owned window chrome").padding(6)
            Ghostty.SurfaceWrapper(surfaceView: surface).environmentObject(ghostty)
        }
        window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 800, height: 500),
                          styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "leaf spike"
        window.contentView = NSHostingView(rootView: root)
        if ProcessInfo.processInfo.environment["SPIKE_TYPE"] == nil { window.makeKeyAndOrderFront(nil) } else { window.orderBack(nil) }
        window.makeFirstResponder(surface)
        if let text = ProcessInfo.processInfo.environment["SPIKE_TYPE"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [self] in
                surface.surfaceModel?.sendText(text)
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [self] in
                    print("SCREEN>>>\n\(surface.cachedScreenContents.get())\n<<<SCREEN")
                    if let rep = window.contentView?.bitmapImageRepForCachingDisplay(in: window.contentView!.bounds) {
                        window.contentView!.cacheDisplay(in: window.contentView!.bounds, to: rep)
                        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: ProcessInfo.processInfo.environment["SPIKE_SHOT"] ?? "/tmp/leaf-shot.png"))
                    }
                    NSApp.terminate(nil)
                }
            }
        }
    }
    func findSurface(forUUID uuid: UUID) -> Ghostty.SurfaceView? { surface?.id == uuid ? surface : nil }
}

let app = NSApplication.shared
let delegate = SpikeDelegate()
app.delegate = delegate
app.setActivationPolicy(ProcessInfo.processInfo.environment["SPIKE_TYPE"] == nil ? .regular : .accessory)
app.run()
