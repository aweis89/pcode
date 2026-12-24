import AppKit
import CoreGraphics
import CoreImage
import CoreMedia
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
        config.showsCursor = false
        config.captureResolution = .best
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }

    /// The capture filter: only `onlyPIDs`' windows when given (agents), else the whole
    /// display minus Pcode (the user's preview). Also which of `onlyPIDs` it covers: the
    /// system may not list an app that has only just started.
    static func filter(for displayID: CGDirectDisplayID, onlyPIDs: Set<pid_t>? = nil) async throws -> (SCContentFilter, Set<pid_t>) {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw VirtualDisplayError(description: "The virtual display isn't available to screen capture yet.")
        }
        if let onlyPIDs {
            let apps = content.applications.filter { onlyPIDs.contains($0.processID) && $0.processID != getpid() }
            return (SCContentFilter(display: display, including: apps, exceptingWindows: []), Set(apps.map(\.processID)))
        }
        // Never show Pcode's own windows, even if one strays onto the display.
        let own = content.applications.filter { $0.processID == getpid() }
        return (SCContentFilter(display: display, excludingApplications: own, exceptingWindows: []), [])
    }
}

/// A live, low-rate stream of the virtual display for the Inspector preview. It runs
/// only while a preview is on screen (`start`/`stop` follow the view's lifetime).
@MainActor
final class VirtualDisplayPreview: NSObject, ObservableObject, SCStreamOutput {
    @Published private(set) var frame: CGImage?
    @Published private(set) var error: String?
    private var stream: SCStream?
    private var viewers = 0
    private let queue = DispatchQueue(label: "pcode.gui-sandbox.preview")

    func start() {
        viewers += 1
        guard viewers == 1 else { return }
        Task { await open() }
    }

    func stop() {
        viewers = max(0, viewers - 1)
        guard viewers == 0, let stream else { return }
        self.stream = nil
        frame = nil
        Task { try? await stream.stopCapture() }
    }

    private func open() async {
        guard let id = VirtualDisplay.shared.displayID else {
            error = "No apps on the GUI Sandbox."
            return
        }
        guard VirtualDisplayCapture.hasScreenRecording else {
            error = "Pcode needs Screen Recording permission to preview the GUI Sandbox."
            return
        }
        do {
            let (filter, _) = try await VirtualDisplayCapture.filter(for: id)
            let config = SCStreamConfiguration()
            config.width = Int(VirtualDisplayGeometry.agentSize.width)
            config.height = Int(VirtualDisplayGeometry.agentSize.height)
            config.minimumFrameInterval = CMTime(value: 1, timescale: 5)
            config.showsCursor = false
            config.queueDepth = 3
            let stream = SCStream(filter: filter, configuration: config, delegate: nil)
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            try await stream.startCapture()
            guard viewers > 0 else {
                try? await stream.stopCapture()
                return
            }
            self.stream = stream
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    nonisolated func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let pixels = buffer.imageBuffer else { return }
        let image = CIImage(cvPixelBuffer: pixels)
        guard let cg = CIContext(options: [.cacheIntermediates: false]).createCGImage(image, from: image.extent) else { return }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.frame = cg }
        }
    }
}
