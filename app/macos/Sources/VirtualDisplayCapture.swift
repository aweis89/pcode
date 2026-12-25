import AppKit
import CoreGraphics
import ScreenCaptureKit

/// Frames of the virtual display, through ScreenCaptureKit.
///
/// Only the virtual display is ever captured: the filter names its `SCDisplay`, so no
/// pixel from the user's own screens can reach a screenshot.
enum VirtualDisplayCapture {
    /// Whether Pcode may capture the screen (System Settings > Privacy & Security >
    /// Screen Recording). Checking never prompts.
    static var hasScreenRecording: Bool { CGPreflightScreenCaptureAccess() }

    /// A PNG of `displayID` at `VirtualDisplayGeometry.agentSize`, showing only the
    /// windows of `onlyPIDs`: the display is shared, so one session's screenshot must not
    /// show another session's apps, or anything else that strays onto it.
    static func png(of displayID: CGDirectDisplayID, onlyPIDs: Set<pid_t>) async throws -> Data {
        let image = try await image(of: displayID, size: VirtualDisplayGeometry.agentSize, onlyPIDs: onlyPIDs)
        let rep = NSBitmapImageRep(cgImage: image)
        guard let data = rep.representation(using: .png, properties: [:]) else {
            throw VirtualDisplayError(description: "Could not encode the screenshot as PNG.")
        }
        return data
    }

    static func image(of displayID: CGDirectDisplayID, size: CGSize, onlyPIDs: Set<pid_t>) async throws -> CGImage {
        let (filter, _) = try await filter(for: displayID, onlyPIDs: onlyPIDs)
        let config = SCStreamConfiguration()
        config.width = Int(size.width)
        config.height = Int(size.height)
        config.scalesToFit = true
        config.sourceRect = wholeDisplay(displayID)
        config.showsCursor = false
        config.captureResolution = .best
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }

    /// The `sourceRect` for all of a display. Without one, a filter that names apps is cropped
    /// to their windows, and a point in the picture isn't where the agent's click lands.
    static func wholeDisplay(_ displayID: CGDirectDisplayID) -> CGRect {
        CGRect(origin: .zero, size: CGDisplayBounds(displayID).size)
    }

    /// The capture filter: only `onlyPIDs`' windows. Also which of them it covers: the
    /// system may not list an app that has only just started.
    static func filter(for displayID: CGDirectDisplayID, onlyPIDs: Set<pid_t>) async throws -> (SCContentFilter, Set<pid_t>) {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw VirtualDisplayError(description: "The virtual display isn't available to screen capture yet.")
        }
        // Never Pcode's own windows, even if one strays onto the display.
        let apps = content.applications.filter { onlyPIDs.contains($0.processID) && $0.processID != getpid() }
        return (SCContentFilter(display: display, including: apps, exceptingWindows: []), Set(apps.map(\.processID)))
    }
}
