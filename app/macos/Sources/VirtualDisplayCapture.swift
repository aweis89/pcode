import AppKit
import CoreGraphics
import ScreenCaptureKit

/// Whose windows a picture of the shared display shows.
struct GUICaptureScope: Hashable {
    var pids: Set<pid_t>
    /// Only these windows, when one of the apps has others the session may not see.
    var windows: Set<CGWindowID>?

    var isEmpty: Bool { pids.isEmpty || windows?.isEmpty == true }
}

/// Frames of the virtual display, through ScreenCaptureKit.
///
/// Only the virtual display is ever captured: the filter names its `SCDisplay`, so no
/// pixel from the user's own screens can reach a screenshot.
enum VirtualDisplayCapture {
    /// Whether Pcode may capture the screen (System Settings > Privacy & Security >
    /// Screen Recording). Checking never prompts.
    static var hasScreenRecording: Bool { CGPreflightScreenCaptureAccess() }

    /// A PNG of `displayID` at `VirtualDisplayGeometry.agentSize`, showing only the
    /// windows in `scope`: the display is shared, so one session's screenshot must not
    /// show another session's apps, or anything else that strays onto it.
    ///
    /// With `part`, only that much of it, in points from its top left, at `size`.
    static func png(
        of displayID: CGDirectDisplayID, scope: GUICaptureScope, part: CGRect? = nil,
        size: CGSize = VirtualDisplayGeometry.agentSize
    ) async throws -> Data {
        let image = try await image(of: displayID, size: size, scope: scope, part: part)
        let rep = NSBitmapImageRep(cgImage: image)
        guard let data = rep.representation(using: .png, properties: [:]) else {
            throw VirtualDisplayError(description: "Could not encode the screenshot as PNG.")
        }
        return data
    }

    static func image(of displayID: CGDirectDisplayID, size: CGSize, scope: GUICaptureScope, part: CGRect? = nil) async throws -> CGImage {
        let (filter, _) = try await filter(for: displayID, scope: scope)
        let config = SCStreamConfiguration()
        config.width = Int(size.width)
        config.height = Int(size.height)
        config.scalesToFit = true
        config.sourceRect = part ?? wholeDisplay(displayID)
        config.showsCursor = false
        config.captureResolution = .best
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }

    /// The `sourceRect` for all of a display. Without one, a filter that names apps is cropped
    /// to their windows, and a point in the picture isn't where the agent's click lands.
    static func wholeDisplay(_ displayID: CGDirectDisplayID) -> CGRect {
        CGRect(origin: .zero, size: CGDisplayBounds(displayID).size)
    }

    /// The capture filter for `scope`. Also how much of it that covers: the system may not
    /// list an app that has only just started.
    static func filter(for displayID: CGDirectDisplayID, scope: GUICaptureScope) async throws -> (SCContentFilter, GUICaptureScope) {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw VirtualDisplayError(description: "The virtual display isn't available to screen capture yet.")
        }
        // Never Pcode's own windows, even if one strays onto the display.
        let apps = content.applications.filter { scope.pids.contains($0.processID) && $0.processID != getpid() }
        let pids = Set(apps.map(\.processID))
        guard let wanted = scope.windows else {
            return (SCContentFilter(display: display, including: apps, exceptingWindows: []), GUICaptureScope(pids: pids))
        }
        let windows = content.windows.filter { wanted.contains($0.windowID) && pids.contains($0.owningApplication?.processID ?? 0) }
        return (SCContentFilter(display: display, including: windows), GUICaptureScope(pids: pids, windows: Set(windows.map(\.windowID))))
    }
}
