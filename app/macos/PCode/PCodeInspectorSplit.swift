import AppKit
import Darwin
import Foundation
import SwiftUI
import WebKit

/// Short-lived protocol-2 host RPC helper for control intents (e.g., `stop_jobs`)
/// without calling `attach`, so it never affects `attached`, `_latest`, or `unseen`.
enum PCodeHostControlRPC {
    private static let queue = DispatchQueue(
        label: "com.pcode.host.control-rpc",
        qos: .userInitiated,
        attributes: .concurrent
    )

    static func stopJobs(_ jobIDs: [String]?, sessionID: String?, hostID: String?) {
        queue.async {
            guard let socketPath = PCodeSessionInfo.hostSocketPath(
                forSessionID: sessionID,
                hostID: hostID
            ), !socketPath.isEmpty else { return }
            _ = sendRequest(
                socketPath: socketPath,
                method: "stop_jobs",
                args: [jobIDs as Any]
            )
        }
    }

    static func stopJobs(_ jobIDs: [String]?, socketPath: String) {
        guard !socketPath.isEmpty else { return }
        queue.async {
            _ = sendRequest(
                socketPath: socketPath,
                method: "stop_jobs",
                args: [jobIDs as Any]
            )
        }
    }

    static func setBrowserPane(_ enabled: Bool, sessionID: String?, hostID: String?) {
        queue.async {
            guard let socketPath = PCodeSessionInfo.hostSocketPath(
                forSessionID: sessionID,
                hostID: hostID
            ), !socketPath.isEmpty else { return }
            _ = sendRequest(
                socketPath: socketPath,
                method: "set_browser_pane",
                args: [enabled],
                timeoutSeconds: 5.0
            )
        }
    }

    /// Ask the session's host to stop once its pane's terminal has gone and it
    /// is idle, keeping the worktree (`SessionHost.release`). False when the
    /// host is unreachable or too old to know `release`: then the pane must
    /// not be torn down, since a plain idle stop tidies the session away.
    /// With `cancel`, take a release back (the pane was shown again before it let go).
    static func release(
        sessionID: String,
        hostID: String?,
        cancel: Bool = false,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        queue.async {
            var ok = false
            if let socketPath = PCodeSessionInfo.hostSocketPath(forSessionID: sessionID, hostID: hostID),
               case .success(let value) = sendRequestWithReply(socketPath: socketPath, method: "release", args: cancel ? [true] : []) {
                ok = (value as? Bool) == true
            }
            Task { @MainActor in completion(ok) }
        }
    }

    struct ControlError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func manageWorker(
        action: String,
        workerID: String,
        text: String,
        sessionID: String?,
        hostID: String?,
        completion: @escaping @MainActor (Result<String, Error>) -> Void
    ) {
        queue.async {
            guard let socketPath = PCodeSessionInfo.hostSocketPath(
                forSessionID: sessionID,
                hostID: hostID
            ), !socketPath.isEmpty else {
                Task { @MainActor in
                    completion(.failure(ControlError(message: "Session host is not running.")))
                }
                return
            }
            let outcome = sendRequestWithReply(
                socketPath: socketPath,
                method: "manage_worker",
                args: [action, workerID, text]
            )
            Task { @MainActor in
                switch outcome {
                case .success(let value):
                    if let dict = value as? [String: Any] {
                        let ok = (dict["ok"] as? Bool) ?? false
                        let msg = (dict["message"] as? String) ?? (ok ? "Done." : "Request failed.")
                        completion(ok ? .success(msg) : .failure(ControlError(message: msg)))
                    } else {
                        completion(.failure(ControlError(message: "Unexpected reply from session host.")))
                    }
                case .failure(let error):
                    completion(.failure(error))
                }
            }
        }
    }

    static func navigateTree(
        nodeID: String?,
        edit: Bool,
        sessionID: String?,
        hostID: String?,
        completion: @escaping @MainActor (Result<String, Error>) -> Void
    ) {
        queue.async {
            guard let socketPath = PCodeSessionInfo.hostSocketPath(
                forSessionID: sessionID,
                hostID: hostID
            ), !socketPath.isEmpty else {
                Task { @MainActor in
                    completion(.failure(ControlError(message: "Session host is not running.")))
                }
                return
            }
            let outcome = sendRequestWithReply(
                socketPath: socketPath,
                method: "navigate_tree",
                args: [nodeID as Any, edit],
                timeoutSeconds: 5.0,
                maxReplyBytes: 1_048_576
            )
            Task { @MainActor in
                switch outcome {
                case .success(let value):
                    if let dict = value as? [String: Any] {
                        let ok = (dict["ok"] as? Bool) ?? false
                        if ok {
                            completion(.success((dict["draft"] as? String) ?? ""))
                        } else {
                            let msg = (dict["message"] as? String) ?? "Could not switch branch."
                            completion(.failure(ControlError(message: msg)))
                        }
                    } else {
                        completion(.failure(ControlError(message: "Unexpected reply from session host.")))
                    }
                case .failure(let error):
                    completion(.failure(error))
                }
            }
        }
    }

    @discardableResult
    static func sendRequest(
        socketPath: String,
        method: String,
        args: [Any],
        kwargs: [String: Any] = [:],
        timeoutSeconds: Double = 2.0
    ) -> Bool {
        if case .success = sendRequestWithReply(
            socketPath: socketPath,
            method: method,
            args: args,
            kwargs: kwargs,
            timeoutSeconds: timeoutSeconds
        ) {
            return true
        }
        return false
    }

    static func sendRequestWithReply(
        socketPath: String,
        method: String,
        args: [Any],
        kwargs: [String: Any] = [:],
        timeoutSeconds: Double = 2.0,
        maxReplyBytes: Int = 65_536
    ) -> Result<Any?, Error> {
        let clampedTimeout = max(0.2, timeoutSeconds)
        let deadline = CFAbsoluteTimeGetCurrent() + clampedTimeout

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return .failure(ControlError(message: "Failed to open socket.")) }
        defer { Darwin.close(fd) }

        var noSigPipe: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var tv = timeval(
            tv_sec: Int(clampedTimeout),
            tv_usec: Int32((clampedTimeout - floor(clampedTimeout)) * 1_000_000)
        )
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        let bytes = Array(socketPath.utf8)
        guard bytes.count < maxLen else {
            return .failure(ControlError(message: "Host socket path is too long."))
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for (idx, byte) in bytes.enumerated() {
                buf[idx] = byte
            }
            buf[bytes.count] = 0
        }

        let connectResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connectResult == 0 else {
            return .failure(ControlError(message: "Could not connect to session host."))
        }

        // Verify the peer socket belongs to our effective user.
        var peerUID: uid_t = 0
        var peerGID: gid_t = 0
        guard Darwin.getpeereid(fd, &peerUID, &peerGID) == 0, peerUID == Darwin.geteuid() else {
            return .failure(ControlError(message: "Host socket permission check failed."))
        }

        let hello = "{\"type\":\"hello\",\"protocol\":2}\n"
        guard writeAll(fd: fd, data: Data(hello.utf8)) else {
            return .failure(ControlError(message: "Failed to write handshake."))
        }

        var readBuffer = Data()
        guard let readyLine = readLine(fd: fd, buffer: &readBuffer, deadline: deadline),
              let readyObj = try? JSONSerialization.jsonObject(with: readyLine) as? [String: Any],
              readyObj["type"] as? String == "ready"
        else {
            return .failure(ControlError(message: "Session host did not respond to handshake."))
        }

        let sanitizedArgs: [Any] = args.map { value in
            if case Optional<Any>.none = value {
                return NSNull()
            }
            return value
        }
        let reqObj: [String: Any] = [
            "type": "request",
            "id": 1,
            "method": method,
            "args": sanitizedArgs,
            "kwargs": kwargs,
        ]
        guard JSONSerialization.isValidJSONObject(reqObj),
              var reqData = try? JSONSerialization.data(withJSONObject: reqObj)
        else { return .failure(ControlError(message: "Invalid RPC payload.")) }
        reqData.append(0x0A)
        guard writeAll(fd: fd, data: reqData) else {
            return .failure(ControlError(message: "Failed to send request to host."))
        }

        // Wait for reply and verify the host accepted the intent.
        guard let replyLine = readLine(
                fd: fd,
                buffer: &readBuffer,
                deadline: deadline,
                maxBytes: maxReplyBytes
              ),
              let replyObj = try? JSONSerialization.jsonObject(with: replyLine) as? [String: Any],
              replyObj["type"] as? String == "reply",
              (replyObj["id"] as? Int) == 1
        else {
            return .failure(ControlError(message: "No reply from session host."))
        }
        if let err = replyObj["error"], !(err is NSNull) {
            if let errDict = err as? [String: Any], let msg = errDict["message"] as? String {
                return .failure(ControlError(message: msg))
            }
            return .failure(ControlError(message: "\(err)"))
        }
        return .success(replyObj["result"])
    }

    private static func writeAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var sent = 0
            while sent < raw.count {
                let n = Darwin.write(fd, base.advanced(by: sent), raw.count - sent)
                if n <= 0 {
                    if errno == EINTR { continue }
                    return false
                }
                sent += n
            }
            return true
        }
    }

    private static func readLine(
        fd: Int32,
        buffer: inout Data,
        deadline: CFAbsoluteTime,
        maxBytes: Int = 65_536
    ) -> Data? {
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            if let nlIndex = buffer.firstIndex(of: 0x0A) {
                let line = buffer.prefix(upTo: nlIndex)
                buffer.removeSubrange(...nlIndex)
                return Data(line)
            }
            if buffer.count >= maxBytes { return nil }

            let remaining = deadline - CFAbsoluteTimeGetCurrent()
            if remaining <= 0 { return nil }

            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let timeoutMs = Int32(min(Double(Int32.max), ceil(remaining * 1000.0)))
            let ready = Darwin.poll(&pfd, 1, timeoutMs)
            if ready < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if ready == 0 { return nil }

            let n = Darwin.read(fd, &chunk, chunk.count)
            if n > 0 {
                buffer.append(contentsOf: chunk.prefix(n))
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                break
            }
        }
        return nil
    }
}

/// Full-height right-side Session Inspector split (or slide-over drawer on narrow windows)
/// wrapping a session pane's main content (transcript, docked composer, and optional bottom shell).
struct PCodeInspectorSplit<MainContent: View>: View {
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    @Environment(\.pcodeWorkspace) private var workspace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.pcodeDetailCovered) private var detailCovered
    @ObservedObject var pane: PCodeSessionPane
    @ObservedObject var inspectorState: PCodeInspectorState
    @ObservedObject var changesStore: PCodeSessionChangesStore
    @ObservedObject var filesStore: PCodeInspectorFilesStore
    @ObservedObject var agentsStore: PCodeInspectorAgentsStore
    @ObservedObject var commandsStore: PCodeInspectorCommandsStore
    @ObservedObject var browserStore: PCodeInspectorBrowserStore
    @ObservedObject var btwDrawer: PCodeDrawer
    @ObservedObject private var typography = PCodeTypography.shared
    /// Temporarily yields the right-hand slot to another workspace panel (e.g. docked Conductor)
    /// without mutating `inspectorState.isOpen`, so the session stays uncovered and the inspector
    /// returns automatically when that panel closes.
    let suppressInspector: Bool
    let sidebarPeek: PCodePeekOverlay?
    /// Drawn on the conversation panel's edge when the sidebar or Peek points this session out.
    let outline: PCodeColumnSpotlightOutline?
    @ObservedObject private var peekTarget: PCodePeekTargetMirror
    let mainContent: () -> MainContent

    @State private var dragStartFraction: CGFloat?
    @State private var dividerHovered = false
    @State private var pollingChangesStore: PCodeSessionChangesStore?
    @State private var lastPaneID: UUID
    @State private var overlayBottomInset: CGFloat = 0

    init(
        pane: PCodeSessionPane,
        suppressInspector: Bool = false,
        sidebarPeek: PCodePeekOverlay? = nil,
        outline: PCodeColumnSpotlightOutline? = nil,
        @ViewBuilder mainContent: @escaping () -> MainContent
    ) {
        self.pane = pane
        self.suppressInspector = suppressInspector
        self.sidebarPeek = sidebarPeek
        self.outline = outline
        self.peekTarget = sidebarPeek?.workspace.peekTargetMirror ?? .inactive
        self.inspectorState = pane.inspectorState
        self.changesStore = pane.changesStore
        self.filesStore = pane.filesStore
        self.agentsStore = pane.agentsStore
        self.commandsStore = pane.commandsStore
        self.browserStore = pane.browserStore
        self.btwDrawer = pane.composer.btwDrawer
        self.mainContent = mainContent
        self._lastPaneID = State(initialValue: pane.id)
    }

    private func closePanel() {
        inspectorState.close()
    }

    private var colorScheme: ColorScheme {
        NSColor(surfaceColors.background).isLightColor ? .light : .dark
    }

    private var inspectorBackground: Color {
        surfaceColors.background
    }

    private func actions(isOverlay: Bool) -> PCodeInspectorActions {
        let composer = pane.composer
        let directory = changesStore.sessionDirectory ?? pane.directory
        let sessionID = pane.sessionID
        let hostID = pane.controlHostID
        let state = inspectorState
        let openWorker: @MainActor (String) -> Void = { id in
            if state.isExpanded { state.isExpanded = false }
            if isOverlay { closePanel() }
            pane.showActiveAgent(id)
        }
        return PCodeInspectorActions(
            insertIntoComposer: { text in
                guard !text.isEmpty else { return }
                if pane.agentsStore.overview.mode == .expanded { pane.agentsStore.overview.toggleExpanded() }
                if state.isExpanded {
                    state.isExpanded = false
                }
                if isOverlay {
                    closePanel()
                }
                pane.showActivityForReveal()
                composer.insert(text)
            },
            openInEditor: { path, line in
                let resolved = Self.resolvePath(path, relativeTo: directory)
                if PCodeExternalEditor.prefersBuiltInEditor(atPath: resolved),
                   PCodeExternalEditor.canOpenInInspectorFiles(atPath: resolved)
                {
                    pane.filesStore.markdownReaderMode = false
                    pane.openFileInInspector(path: resolved, line: line, endLine: line)
                    return
                }
                PCodeExternalEditor.open(path: resolved, line: line)
            },
            openSource: { path, line, endLine in
                let resolved = Self.resolvePath(path, relativeTo: directory)
                pane.openFileInInspector(path: resolved, line: line, endLine: endLine)
            },
            copyToClipboard: { text in
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            },
            stopJob: { jobID in
                PCodeHostControlRPC.stopJobs([jobID], sessionID: sessionID, hostID: hostID)
            },
            openWorker: openWorker,
            prefillWorkerAction: pane.workerActions.prefillWorkerAction,
            manageWorker: { [weak pane] action, workerID, text, completion in
                guard let pane else { return }
                pane.manageWorker(action: action, workerID: workerID, text: text, completion: completion)
            },
            scrollToTurn: { turnID in
                if state.isExpanded {
                    state.isExpanded = false
                }
                if isOverlay {
                    closePanel()
                }
                pane.revealTurn(turnID)
            },
            revealInTranscript: { callID in
                if state.isExpanded {
                    state.isExpanded = false
                }
                if isOverlay {
                    closePanel()
                }
                pane.showActivityForReveal()
                _ = pane.onRevealTranscriptItem?(callID)
            }
        )
    }

    /// Width the split inspector takes from the trailing edge of a `totalWidth` container,
    /// including the channel before it; 0 when it is closed, suppressed, expanded or overlaid.
    static func reservedSplitWidth(
        state: PCodeInspectorState, in totalWidth: CGFloat, suppressInspector: Bool
    ) -> CGFloat {
        reservedSplitWidth(
            isOpen: state.isOpen, isExpanded: state.isExpanded, splitFraction: state.splitFraction,
            in: totalWidth, suppressInspector: suppressInspector)
    }

    static func reservedSplitWidth(
        isOpen: Bool, isExpanded: Bool, splitFraction: CGFloat,
        in totalWidth: CGFloat, suppressInspector: Bool
    ) -> CGFloat {
        guard isOpen, !suppressInspector, !isExpanded,
              !PCodeInspectorState.shouldUseOverlay(containerWidth: totalWidth)
        else { return 0 }
        return PCodeInspectorState.clampedWidth(in: totalWidth, fraction: splitFraction)
            + PCodeChromeStyle.panelChannelWidth
    }

    static func overlayDrawerWidth(in totalWidth: CGFloat, fraction: CGFloat) -> CGFloat {
        let minWidth = min(totalWidth, PCodeInspectorState.minSplitWidth)
        let maxWidth = max(minWidth, totalWidth * 0.85)
        return min(maxWidth, max(minWidth, totalWidth * fraction))
    }

    /// Minimum height preserved for the slide-over inspector overlay on short windows so
    /// reserving space for the lower composer tray never crushes the overlay itself.
    static var minOverlayHeight: CGFloat { 200 }

    /// Bottom inset applied to the slide-over inspector overlay (leaving the native composer
    /// tray, Side/Thinking toggles, notices, and any bottom shell interactive), clamped so
    /// the overlay keeps at least `minOverlayHeight`.
    static func overlayBottomInset(trayHeight: CGFloat, containerHeight: CGFloat) -> CGFloat {
        min(max(0, trayHeight), max(0, containerHeight - minOverlayHeight))
    }

    private static func resolvePath(_ path: String, relativeTo directory: String) -> String {
        guard !path.isEmpty else { return path }
        if (path as NSString).isAbsolutePath {
            return path
        }
        return URL(fileURLWithPath: directory, isDirectory: true)
            .appendingPathComponent(path)
            .standardizedFileURL
            .path
    }

    var body: some View {
        GeometryReader { geometry in
            let totalWidth = max(1, geometry.size.width)
            let totalHeight = max(1, geometry.size.height)
            let btwSession: PCodeComposerSession? = pane.composer
            let btwOpen = btwSession != nil && btwDrawer.isOpen && !suppressInspector
            let inspectorVisible = inspectorState.isOpen && !suppressInspector
            // An open `/btw` hides the inspector without closing it (`isOpen` is untouched), so
            // it comes back as it was when `/btw` closes. A split inspector keeps its column so
            // the transcript doesn't reflow; `/btw` sits in that column on a plain background
            // instead of over the panel, whose edges would otherwise show around the card.
            let panelShown = inspectorVisible && !btwOpen
            let useOverlay = PCodeInspectorState.shouldUseOverlay(containerWidth: totalWidth)
            let isSplit = inspectorVisible && !inspectorState.isExpanded && !useOverlay
            let isOverlay = panelShown && !inspectorState.isExpanded && useOverlay
            let isExpanded = panelShown && inspectorState.isExpanded
            let inspectorWidth = isSplit
                ? PCodeInspectorState.clampedWidth(in: totalWidth, fraction: inspectorState.splitFraction)
                : 0
            let drawerWidth = Self.overlayDrawerWidth(in: totalWidth, fraction: inspectorState.splitFraction)
            let effectiveBottomInset = Self.overlayBottomInset(
                trayHeight: overlayBottomInset,
                containerHeight: totalHeight
            )
            // Keep overlay bottom padding independent of `panelShown` so opening/closing the
            // overlay slides horizontally without stretching vertically across the composer tray.
            let overlayBottomPadding = (useOverlay && !inspectorState.isExpanded) ? effectiveBottomInset : 0

            // Keep `mainContent()` at a single invariant structural position across all states
            // so opening/closing/expanding or crossing the overlay width threshold never tears
            // down the live transcript controller or Ghostty terminal surfaces.
            let isQuickOpenActive = panelShown
                && inspectorState.activeTab == .files
                && inspectorState.isQuickOpenPresented
            let isFileListDropdownActive = panelShown
                && inspectorState.activeTab == .files
                && inspectorState.isFileListDropdownPresented
            // The panel itself also keeps one structural position for split, overlay, and
            // expanded, changing only its width. Rebuilding it elsewhere pulls hosted AppKit views
            // out of the window; a `WKWebView` (Browser tab) comes back black until it repaints.
            let panelWidth = isExpanded ? totalWidth : (isOverlay ? drawerWidth : inspectorWidth)
            let btwUseOverlay = PCodeBtwSideChatLayout.shouldUseOverlay(totalWidth: totalWidth)
            // Keep `/btw` all the way on the far right: in the split inspector's column when
            // there is one (leaving the main conversation unblocked), otherwise side-by-side
            // when there is room, or floating when narrow.
            let btwIsSplit = btwOpen && !isSplit && !btwUseOverlay
            let btwCoversInspector = btwOpen && isSplit
            let btwIsFloatingOverlay = btwOpen && !btwIsSplit && !btwCoversInspector
            let btwCardWidth = PCodeBtwSideChatLayout.cardWidth(
                in: totalWidth,
                fraction: btwDrawer.sideChatFraction,
                isOverlay: btwIsFloatingOverlay,
                inspectorWidth: btwCoversInspector ? inspectorWidth : nil
            )
            // Only animate inspector and `/btw` panel toggles within the same session pane;
            // switching between panes snaps directly without spurious slides.
            let panelAnimation: Animation? = pane.id == lastPaneID
                ? PCodeMotion.panel(reduceMotion: reduceMotion)
                : nil
            // Panels beside the transcript leave it following the bottom; ones over its text
            // (overlay or expanded inspector, floating `/btw` card) pause it.
            let covered = detailCovered || isOverlay || isExpanded || btwIsFloatingOverlay
            let searching = sidebarPeek?.workspace.sessionSearch.isActive == true
            let trailingReserve = isSplit ? inspectorWidth + PCodeChromeStyle.panelChannelWidth
                : (btwIsSplit ? PCodeBtwSideChatLayout.reservedSplitWidth(cardWidth: btwCardWidth) : 0)
            let placement = PCodePeekPlacement.sidebar(
                target: peekTarget.target, totalWidth: totalWidth, trailingReserve: trailingReserve,
                canSplit: !searching && !covered && sidebarPeek?.hasSessionCard == true,
                typography: typography.snapshot)
            let transcriptCovered = covered || (peekTarget.target != nil && placement.splitWidth == nil)
            // Promotion has its own reveal. Resize only on entry/exit, not target swaps.
            let slide = sidebarPeek?.peek.lastDismissStyle == .expandIntoActive ? nil : panelAnimation
            return ZStack(alignment: .trailing) {
                HStack(spacing: 0) {
                    PCodeAgentOverviewSplit(
                        pane: pane, state: agentsStore.overview, store: agentsStore,
                        actions: actions(isOverlay: isOverlay), background: inspectorBackground,
                        foreground: surfaceColors.foreground, inspectorOverlays: useOverlay, covered: transcriptCovered,
                        conversation: mainContent)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .pcodeInsetPanel(
                            background: surfaceColors.background,
                            isDark: colorScheme == .dark
                        )
                        .overlay { outline }
                        .allowsHitTesting(!isExpanded)
                        .accessibilityHidden(isExpanded)
                        .padding(.leading, placement.leadingReserve)
                        .animation(slide, value: placement.splitWidth != nil)

                    if isSplit {
                        Color.clear.frame(width: PCodeChromeStyle.panelChannelWidth)

                        // Reserves the split's space; the panel draws on top of it below.
                        Color.clear
                            .frame(width: inspectorWidth)
                            .frame(maxHeight: .infinity)
                    } else if btwIsSplit {
                        Color.clear
                            .frame(width: PCodeBtwSideChatLayout.reservedSplitWidth(cardWidth: btwCardWidth))
                            .frame(maxHeight: .infinity)
                            .allowsHitTesting(false)
                    }
                }

                ZStack(alignment: .trailing) {
                    if isOverlay {
                        Color.black.opacity(colorScheme == .dark ? 0.34 : 0.18)
                            .ignoresSafeArea()
                            .onTapGesture {
                                closePanel()
                                pane.focusInput()
                            }
                            .transition(.opacity)
                    }

                    if panelShown {
                        inspectorPanel(totalWidth: panelWidth, isOverlay: isOverlay)
                            .frame(width: panelWidth)
                            .frame(maxHeight: .infinity)
                            .pcodeInsetPanel(
                                background: inspectorBackground,
                                isDark: colorScheme == .dark,
                                shadowOpacity: isOverlay ? 0.28 : 0
                            )
                            // Expanded, it stands in for the conversation panel it covers.
                            .overlay { if isExpanded { outline } }
                            .transition(
                                inspectorState.activeTab == .browser
                                    ? .asymmetric(
                                        insertion: reduceMotion ? .opacity : .move(edge: .trailing),
                                        removal: .identity
                                    )
                                    : (reduceMotion ? .opacity : .move(edge: .trailing))
                            )
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                .clipped()
                .allowsHitTesting(panelShown)
                .padding(.bottom, overlayBottomPadding)
                .animation(panelAnimation, value: panelShown)

                if (isSplit || isOverlay) && !btwCoversInspector {
                    resizeHandle(
                        totalWidth: totalWidth,
                        displayedWidth: panelWidth,
                        isOverlay: isOverlay
                    )
                    .frame(width: 11)
                    .overlay { PCodeResizeGrip(hovered: dividerHovered, dragging: dragStartFraction != nil) }
                    .padding(.bottom, overlayBottomPadding)
                    .offset(x: -(panelWidth + (isSplit ? PCodeChromeStyle.panelChannelWidth * 0.5 : 0) - 5.5))
                    .zIndex(5)
                }

                ZStack(alignment: .trailing) {
                    if btwIsFloatingOverlay {
                        Color.black.opacity(colorScheme == .dark ? 0.24 : 0.10)
                            .ignoresSafeArea()
                            .onTapGesture {
                                btwSession?.closeBtw()
                                btwSession?.focus()
                            }
                            .transition(.opacity)
                    }

                    if btwOpen, let btwSession, let thread = btwDrawer.thread {
                        PCodeBtwSideChatCard(
                            session: btwSession,
                            drawer: btwDrawer,
                            model: thread,
                            input: btwSession.btwInput,
                            elevatedShadow: btwIsFloatingOverlay,
                            usesOverlayClamp: btwIsFloatingOverlay,
                            totalWidth: totalWidth,
                            cardWidth: btwCardWidth,
                            onResizeInspector: btwCoversInspector
                                ? { nextFraction in
                                    let clamped = min(
                                        PCodeInspectorState.maxSplitFraction,
                                        max(PCodeInspectorState.minSplitFraction, nextFraction)
                                    )
                                    inspectorState.splitFraction = clamped
                                }
                                : nil,
                            onInspectFile: PCodeDrawer.makeInspectFileHandler(
                                isSessionPane: true,
                                openInInspector: { [weak pane, weak btwSession] path, startLine, endLine in
                                    guard let pane else { return false }
                                    MainActor.assumeIsolated {
                                        btwSession?.closeBtw()
                                        pane.openFileInInspector(path: path, line: startLine, endLine: endLine)
                                    }
                                    return true
                                })
                        )
                        .id(ObjectIdentifier(thread))
                        .frame(width: btwCardWidth)
                        .frame(maxHeight: .infinity)
                        .padding(.top, PCodeBtwSideChatLayout.verticalTopInset)
                        .padding(.bottom, PCodeBtwSideChatLayout.verticalBottomInset)
                        .padding(.trailing, PCodeBtwSideChatLayout.trailingInset)
                        .transition(reduceMotion ? .opacity : .move(edge: .trailing))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                .clipped()
                .allowsHitTesting(btwOpen)
                .animation(panelAnimation, value: btwOpen)
                .zIndex(6)
            }
            .pcodeWebLinks(.session(pane))
            .overlay(alignment: .leading) {
                if !searching, let sidebarPeek { sidebarPeek.placed(placement) }
            }
            .background(
                PCodeInspectorEscapeMonitor(
                    enabled: btwOpen || isOverlay || isExpanded || isQuickOpenActive || isFileListDropdownActive,
                    allowInTextView: !btwOpen && isFileListDropdownActive,
                    paneID: pane.id
                ) {
                    if btwOpen {
                        if btwSession?.btwCompletion.isOpen == true {
                            btwSession?.btwCompletion.dismiss()
                        } else {
                            btwSession?.closeBtw()
                            btwSession?.focus()
                        }
                    } else if isQuickOpenActive {
                        inspectorState.isQuickOpenPresented = false
                    } else if isFileListDropdownActive {
                        inspectorState.isFileListDropdownPresented = false
                    } else if inspectorState.isExpanded {
                        inspectorState.isExpanded = false
                    } else {
                        closePanel()
                        pane.focusInput()
                    }
                }
            )
        }
        .onAppear {
            syncChangesStoreGitPolling()
        }
        .onChange(of: inspectorState.diffScope) { _ in
            syncChangesStoreGitPolling()
        }
        .onChange(of: inspectorState.isOpen) { _ in
            syncChangesStoreGitPolling()
        }
        .onChange(of: inspectorState.revealToken) { _ in
            // Asking for the inspector while `/btw` hides it closes `/btw`.
            if btwDrawer.isOpen { pane.composer.closeBtw() }
        }
        .onChange(of: suppressInspector) { _ in
            syncChangesStoreGitPolling()
        }
        .onChange(of: inspectorState.activeTab) { _ in
            syncChangesStoreGitPolling()
        }
        .onPreferenceChange(PCodeInspectorOverlayBottomInsetKey.self) { next in
            if abs(next - overlayBottomInset) > 0.5 {
                overlayBottomInset = next
            }
        }
        .onChange(of: pane.id) { newID in
            lastPaneID = newID
            dragStartFraction = nil
            syncChangesStoreGitPolling()
        }
    }

    private func syncChangesStoreGitPolling() {
        if let previous = pollingChangesStore, previous !== changesStore {
            previous.setActiveScope(.session, triggerRefresh: false)
            previous.cancelPendingGitRefresh()
            pollingChangesStore = nil
        }
        let shouldPollGit = !suppressInspector
            && inspectorState.isOpen
            && inspectorState.activeTab == .files
            && inspectorState.diffScope == .branch
        if shouldPollGit {
            pollingChangesStore = changesStore
            changesStore.setActiveScope(inspectorState.diffScope, triggerRefresh: true)
        } else {
            pollingChangesStore = nil
            changesStore.setActiveScope(.session, triggerRefresh: false)
            changesStore.cancelPendingGitRefresh()
        }
    }

    private func resizeHandle(totalWidth: CGFloat, displayedWidth: CGFloat, isOverlay: Bool) -> some View {
        func resize(_ width: CGFloat) {
            let maxFrac: CGFloat = isOverlay ? 0.85 : PCodeInspectorState.maxSplitFraction
            inspectorState.splitFraction = min(maxFrac, max(PCodeInspectorState.minSplitFraction, width / max(1, totalWidth)))
        }
        return PCodeResizeHandle(
            orientation: .horizontal,
            onHover: { dividerHovered = $0 },
            onDoubleClick: { inspectorState.toggleExpanded() },
            onDragStart: {
                dragStartFraction = displayedWidth / max(1, totalWidth)
            },
            onDragChanged: { delta in
                let base = dragStartFraction.map { $0 * totalWidth } ?? displayedWidth
                resize(base - delta)
            },
            onDragEnded: {
                dragStartFraction = nil
            }
        )
        .modifier(PCodeDividerControls(
            label: "Inspector divider", size: displayedWidth, growth: .left,
            actionTitle: "Expand inspector", action: { inspectorState.toggleExpanded() }, resize: resize
        ))
    }

    private func inspectorPanel(totalWidth: CGFloat, isOverlay: Bool) -> some View {
        VStack(spacing: 0) {
            inspectorHeader(totalWidth: totalWidth, isOverlay: isOverlay)

            Rectangle()
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.07 : 0.08))
                .frame(height: 1)

            inspectorBody(isOverlay: isOverlay)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(inspectorBackground)
        .environment(\.colorScheme, colorScheme)
    }

    private func inspectorHeader(totalWidth: CGFloat, isOverlay: Bool) -> some View {
        HStack(spacing: 6) {
            HStack(spacing: 2) {
                tabButton(.files, count: filesTabCount, running: filesTabIsLive)
                tabButton(
                    .activity,
                    count: activityRunningCount > 0 ? activityRunningCount : activitySettledCount,
                    running: activityRunningCount > 0,
                    waitingCount: waitingAgentCount,
                    hasFailure: activityRunningCount == 0 && activityHasLatestTurnFailure
                )
                tabButton(
                    .browser,
                    count: 0,
                    running: browserStore.hasAnyTabAgentDriving || browserStore.hasAnyTabWaitingForHuman
                )
                PCodeGUISandboxTabButton(paneKey: pane.guiSandboxKey) { count in
                    tabButton(.gui, count: count, running: count > 0)
                }
            }

            Spacer(minLength: 2)

            PCodeInspectorIconButton(
                systemImage: inspectorState.isExpanded
                    ? "arrow.down.right.and.arrow.up.left"
                    : "arrow.up.left.and.arrow.down.right",
                label: inspectorState.isExpanded ? "Restore split" : "Expand to full width",
                help: PCodeShortcutAction.expandInspector.help(inspectorState.isExpanded ? "Restore split" : "Expand full width")
            ) {
                inspectorState.toggleExpanded()
            }

            PCodeInspectorIconButton(
                systemImage: "xmark",
                label: "Close inspector",
                help: isOverlay
                    ? "Close inspector (" + (["Esc"] + [PCodeShortcutAction.toggleInspector.hint].compactMap { $0 }).joined(separator: " / ") + ")"
                    : PCodeShortcutAction.toggleInspector.help("Close inspector")
            ) {
                inspectorState.setOpenByUser(false)
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, 8)
        .frame(height: 34)
    }

    /// Changed files in the scope being looked at.
    private var filesTabCount: Int {
        let branchState = PCodeBranchViewState.resolve(
            hasLoadedGit: changesStore.hasLoadedGit,
            isLoadingGit: changesStore.isLoadingGit,
            hasGitRepo: changesStore.hasGitRepo,
            baseBranchName: changesStore.baseBranchName,
            gitError: changesStore.gitError,
            requestedUncommittedOnly: inspectorState.uncommittedOnly
        )
        return changesStore.files(
            for: inspectorState.diffScope,
            uncommittedOnly: branchState.effectiveUncommittedOnly
        ).count
    }

    /// An edit is streaming in, or a file in the editor has unsaved changes.
    private var filesTabIsLive: Bool {
        changesStore.sessionFiles.contains(where: \.isStreaming) || filesStore.dirtyBufferCount > 0
    }

    private var activityRunningCount: Int {
        PCodeActivityEntry.activeCount(agents: agentsStore.agents, commands: commandsStore.commands)
    }

    private var waitingAgentCount: Int {
        agentsStore.agents.reduce(0) { $0 + ($1.status == .waiting ? 1 : 0) }
    }

    private var activitySettledCount: Int {
        agentsStore.agents.count + commandsStore.mainSessionCommands.count
    }

    private var activityHasLatestTurnFailure: Bool {
        let maxAgentTurn = agentsStore.agents.compactMap(\.turnIndex).max()
        let maxCommandTurn = commandsStore.mainSessionCommands.compactMap(\.turnIndex).max()
        let latestTurn = [maxAgentTurn, maxCommandTurn].compactMap { $0 }.max()
        let agentFailed = agentsStore.agents.contains { agent in
            (latestTurn == nil || agent.turnIndex == latestTurn) && agent.status == .failed
        }
        if agentFailed { return true }
        return commandsStore.mainSessionCommands.contains { command in
            (latestTurn == nil || command.turnIndex == latestTurn)
                && (command.status == .failed || command.status == .exitedNonZero)
        }
    }

    /// A tab: its title, a live dot while something in it is happening, and a count (changed
    /// files; running or settled agents and commands).
    private func tabButton(
        _ tab: PCodeInspectorTab,
        count: Int,
        running: Bool,
        waitingCount: Int = 0,
        hasFailure: Bool = false
    ) -> some View {
        let selected = inspectorState.activeTab == tab
        let isDark = colorScheme == .dark
        return Button {
            withAnimation(PCodeMotion.micro(reduceMotion: reduceMotion)) {
                inspectorState.activeTab = tab
            }
        } label: {
            HStack(spacing: 5) {
                Text(tab.title)
                    .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                if waitingCount > 0 {
                    Image(systemName: "questionmark.circle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.orange)
                } else if running {
                    PCodeInspectorPulseDot(pulsing: true)
                } else if hasFailure {
                    Circle()
                        .fill(Color.orange.opacity(0.85))
                        .frame(width: 5, height: 5)
                }
                if count > 0 {
                    Text("\(count)")
                        .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(selected ? .secondary : .tertiary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .foregroundStyle(selected ? Color.primary : Color.secondary.opacity(0.85))
            .padding(.horizontal, 8)
            .frame(height: 23)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.primary.opacity(selected ? (isDark ? 0.09 : 0.07) : 0))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Self.tabAccessibilityLabel(tab, count: count, running: running, waitingCount: waitingCount))
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    static func tabAccessibilityLabel(
        _ tab: PCodeInspectorTab,
        count: Int,
        running: Bool,
        waitingCount: Int = 0
    ) -> String {
        switch tab {
        case .files:
            return count > 0 ? "Files, \(count) changed" : "Files"
        case .activity:
            if waitingCount > 0 {
                return "Activity, \(waitingCount) waiting"
            }
            if running {
                return "Activity, \(count) running"
            }
            return count > 0 ? "Activity, \(count) items" : "Activity"
        case .browser:
            return running ? "Browser, active" : "Browser"
        case .gui:
            return count > 0 ? "GUI Sandbox, \(count) apps" : "GUI Sandbox"
        }
    }

    @ViewBuilder
    private func inspectorBody(isOverlay: Bool) -> some View {
        let resolvedActions = actions(isOverlay: isOverlay)
        switch inspectorState.activeTab {
        case .files:
            PCodeInspectorFilesTabView(
                state: inspectorState,
                changesStore: changesStore,
                filesStore: filesStore,
                pane: pane,
                workspace: workspace,
                actions: resolvedActions,
                typography: typography.snapshot,
                codeFont: typography.snapshot.diffCodeNSFont(),
                surfaceBackground: inspectorBackground,
                foregroundColor: NSColor(surfaceColors.foreground),
                dividerColor: surfaceColors.divider
            )
            .id(pane.id)
        case .activity:
            PCodeInspectorActivityView(
                state: inspectorState,
                agentsStore: agentsStore,
                commandsStore: commandsStore,
                composer: pane.composer,
                actions: resolvedActions,
                // The Files tab's dense size, not the transcript's: this sits beside 10-11pt chrome.
                codeFont: typography.snapshot.diffCodeNSFont(),
                foregroundColor: NSColor(surfaceColors.foreground),
                surfaceBackground: inspectorBackground,
                sessionDirectory: filesStore.sessionDirectory
            )
            .id(pane.id)
        case .browser:
            if let workspace {
                PCodeBrowserBeside(workspace: workspace, registry: workspace.browserRegistry, pane: pane)
            } else {
                PCodeInspectorBrowserView(store: browserStore)
            }
        case .gui:
            PCodeGUISandboxInspectorView(paneKey: pane.guiSandboxKey)
        }
    }
}

/// A preview is a reference, not an agent connection. Never mount a live web view twice.
private struct PCodeBrowserBeside: View {
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var registry: PCodeBrowserRegistry
    @ObservedObject var pane: PCodeSessionPane

    var body: some View {
        let preview = registry.entries.first {
            $0.id == pane.browserPreviewID && $0.store.activeTabID == $0.id
                && $0.belongs(to: workspace.activeSpace) && workspace.otherBrowserOwner(of: $0.store) == nil
        }
        let store = preview?.store ?? pane.browserStore
        let scope = PCodeBrowserScopeMode(workspace: workspace, pane: pane)
        if workspace.spaceLayout.visible.contains(.browser),
           workspace.displayedBrowserStore === store || workspace.globalBrowser.splitStoreIDs.contains(store.storeID) {
            // A WKWebView can only have one superview. Unmount the Browser
            // space before letting the session inspector claim its tab.
            Button("Show Here") { workspace.spaceLayout.remove(.browser) }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if workspace.isPoppedOutBrowserDisplaying(store: store) {
            Button("Show Here") {
                if store.activeTab.isPlaceholder || !registry.entries.contains(where: { $0.id == store.activeTabID }) {
                    workspace.dockGlobalBrowser()
                    workspace.openBrowser(for: pane)
                } else {
                    workspace.showBrowserTab(store.activeTabID, beside: pane)
                }
            }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if store === pane.browserStore {
            PCodePaneBrowserWithComposer(composer: pane.composer, store: store, scopeMode: scope)
                .id(store.storeID)
        } else {
            PCodeInspectorBrowserView(store: store, agentEnabled: false, canToggleAgent: false,
                                      onSetAgentEnabled: nil, scopeMode: scope)
                .id(store.storeID)
        }
    }
}

/// Observes `PCodeComposerSession` so the Browser toolbar's Agent status pill updates
/// live whenever `/browser pane` or `/browser off` changes `session_state["browser_pane"]`.
private struct PCodePaneBrowserWithComposer: View {
    @ObservedObject var composer: PCodeComposerSession
    @ObservedObject var store: PCodeInspectorBrowserStore
    var scopeMode: PCodeBrowserScopeMode?

    var body: some View {
        PCodeInspectorBrowserView(
            store: store,
            agentEnabled: composer.state.browserPaneEnabled,
            canToggleAgent: composer.connection == .attached,
            onSetAgentEnabled: { enabled in
                composer.setBrowserPaneEnabled(enabled)
            },
            scopeMode: scopeMode
        )
    }
}

/// Window-scoped local key monitor that dismisses narrow-overlay or expanded Inspector on `Esc`
/// even when focus stays in the Ghostty composer or an AppKit transcript/text view.
struct PCodeInspectorEscapeMonitor: NSViewRepresentable {
    let enabled: Bool
    var allowInTextView: Bool = false
    var allowInWebView: Bool = true
    /// The session this belongs to: in a split, only the focused column's takes Escape.
    var paneID: UUID?
    let onEscape: () -> Void

    func makeNSView(context: Context) -> MonitorView {
        let view = MonitorView()
        view.paneID = paneID
        view.enabled = enabled
        view.allowInTextView = allowInTextView
        view.allowInWebView = allowInWebView
        view.onEscape = onEscape
        return view
    }

    func updateNSView(_ view: MonitorView, context: Context) {
        view.paneID = paneID
        view.enabled = enabled
        view.allowInTextView = allowInTextView
        view.allowInWebView = allowInWebView
        view.onEscape = onEscape
    }

    static func dismantleNSView(_ view: MonitorView, coordinator: ()) {
        view.teardown()
    }

    final class MonitorView: NSView {
        var enabled = false {
            didSet { syncMonitor() }
        }
        var allowInTextView = false
        var allowInWebView = true
        var paneID: UUID?
        var onEscape: (() -> Void)?
        private var monitor: Any?

        deinit {
            teardown()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            syncMonitor()
        }

        func teardown() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }

        private func syncMonitor() {
            guard enabled, window != nil else {
                teardown()
                return
            }
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self,
                      self.enabled,
                      let window = self.window,
                      event.window === window,
                      event.keyCode == 53, // Escape
                      event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
                else {
                    return event
                }
                // These window monitors can run before the search field or Peek's own
                // monitor. Even a file-list dropdown must yield to the topmost surface.
                if let workspace = (window.windowController as? PCodeWorkspaceController)?.workspace,
                   workspace.sessionSearchOwnsEscape || workspace.peek.isShowing
                    || self.paneID.map({ workspace.sessionSplit.isSplit && $0 != workspace.selected }) == true {
                    return event
                }
                // Never swallow Escape during active IME composition.
                if let inputClient = window.firstResponder as? NSTextInputClient, inputClient.hasMarkedText() {
                    return event
                }
                // Let active text-input fields (e.g. agent message draft or search bar) handle Escape first,
                // unless an overlay popover like the file-list dropdown is open on top of them.
                if !self.allowInTextView, let responder = window.firstResponder as? NSTextView, responder.isEditable {
                    return event
                }
                // Let focused web content handle Escape (closing web modals/dropdowns) when requested.
                if !self.allowInWebView, let responderView = window.firstResponder as? NSView {
                    var cursor: NSView? = responderView
                    while let view = cursor {
                        if view is WKWebView {
                            return event
                        }
                        cursor = view.superview
                    }
                }
                self.onEscape?()
                return nil
            }
        }
    }
}

/// Compact `+N −M` pill in the window titlebar when the active session has edits;
/// clicking it opens the session's changes in the inspector.
struct PCodeSessionChangeStatsChip: View {
    @ObservedObject var changesStore: PCodeSessionChangesStore
    var action: (() -> Void)? = nil
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Whether the pill draws at all (the session has edits to show).
    static func isVisible(_ changesStore: PCodeSessionChangesStore) -> Bool {
        let stats = changesStore.sessionStats
        return !changesStore.sessionFiles.isEmpty && (stats.added > 0 || stats.removed > 0)
    }

    /// Compact line count: exact under 1,000, then `1.2k` / `12k` / `1.2m`.
    static func compactCount(_ count: Int) -> String {
        guard count >= 0 else { return "0" }
        if count < 1_000 { return "\(count)" }
        if count < 9_950 {
            let tenths = (count + 50) / 100
            let whole = tenths / 10
            let frac = tenths % 10
            return frac == 0 ? "\(whole)k" : "\(whole).\(frac)k"
        }
        if count < 999_500 {
            return "\((count + 500) / 1_000)k"
        }
        if count < 9_950_000 {
            let tenths = (count + 50_000) / 100_000
            let whole = tenths / 10
            let frac = tenths % 10
            return frac == 0 ? "\(whole)m" : "\(whole).\(frac)m"
        }
        return "\((count + 500_000) / 1_000_000)m"
    }

    var body: some View {
        let stats = changesStore.sessionStats
        if Self.isVisible(changesStore) {
            ViewThatFits(in: .horizontal) {
                Button {
                    action?()
                } label: {
                    HStack(spacing: 4) {
                        if stats.added > 0 {
                            Text("+\(Self.compactCount(stats.added))")
                                .foregroundStyle(Color.green.opacity(0.88))
                        }
                        if stats.removed > 0 {
                            Text("\u{2212}\(Self.compactCount(stats.removed))")
                                .foregroundStyle(Color.red.opacity(0.88))
                        }
                    }
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .frame(height: 14)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(
                        Capsule(style: .continuous)
                            .fill(Color.primary.opacity(hovering ? 0.11 : 0.06))
                    )
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
                .onHover { hovering = $0 }
                .onDisappear { hovering = false }
                .animation(PCodeMotion.micro(reduceMotion: reduceMotion), value: hovering)
                .help(Self.summary(added: stats.added, removed: stats.removed, files: changesStore.sessionFiles.count))
                .accessibilityLabel(Self.summary(
                    added: stats.added, removed: stats.removed, files: changesStore.sessionFiles.count))

                EmptyView()
            }
        }
    }

    /// The chip's tooltip and accessibility label (exact counts).
    static func summary(added: Int, removed: Int, files: Int) -> String {
        let fileText = files == 1 ? "1 file" : "\(files) files"
        return "Show changes: \(fileText), \(added) added, \(removed) removed"
    }
}
