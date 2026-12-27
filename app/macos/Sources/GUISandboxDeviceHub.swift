import AppKit
import ApplicationServices

/// Device Hub, which replaced Simulator.app in Xcode 27, as the GUI Sandbox uses it.
///
/// It also shows and controls paired real iPhones, which "Allow iOS Simulator" doesn't
/// cover. So a session gets one window, opened for a simulator it named by UDID, and
/// nothing else of the app: not the device list, the toolbar, the menus or other windows.
///
/// Over the phone's screen it ignores posted mouse events unless it is frontmost, and the
/// sandbox never brings an app to the front. Everything there goes through accessibility.
///
/// Never quit it: that shuts down every booted simulator, whoever booted it.
@MainActor
enum DeviceHub {
    struct Simulator: Equatable {
        let udid: String
        let name: String
        let isBooted: Bool
    }

    // MARK: Which simulator

    /// `simctl list devices -j`. It only knows simulators, so a UDID from here is never a real device.
    nonisolated static func simulators(_ data: Data) -> [Simulator]? {
        struct Listing: Decodable {
            struct Device: Decodable { let udid: String, name: String, state: String }
            let devices: [String: [Device]]
        }
        guard let listing = try? JSONDecoder().decode(Listing.self, from: data) else { return nil }
        return listing.devices.values.joined().map { .init(udid: $0.udid, name: $0.name, isBooted: $0.state == "Booted") }
    }

    /// The names of the devices in `devicectl list devices -j` that aren't `simulators`.
    /// Nil when one can't be told: it might be a real device with any name.
    nonisolated static func realDeviceNames(_ data: Data, simulators: [Simulator]) -> [String]? {
        struct Listing: Decodable {
            struct Result: Decodable { let devices: [Device] }
            struct Device: Decodable {
                struct Old: Decodable { let name: String? }
                struct Properties: Decodable { let state: Old? }
                let identifier: String
                let deviceProperties: Old?
                let properties: Properties?
                var name: String? { properties?.state?.name ?? deviceProperties?.name }
            }
            let result: Result
        }
        guard let listing = try? JSONDecoder().decode(Listing.self, from: data) else { return nil }
        let known = Set(simulators.map { $0.udid.uppercased() })
        let real = listing.result.devices.filter { !known.contains($0.identifier.uppercased()) }
        let names = real.compactMap(\.name)
        return names.count == real.count ? names : nil
    }

    /// The booted simulator `args` names. Its window is recognised by its title, so no
    /// other device may have the same name.
    nonisolated static func choose(
        _ args: [String], simulators: [Simulator], realDevices: [String]
    ) -> Result<Simulator, GUIRefusal> {
        let booted = simulators.filter(\.isBooted).map { "\($0.name) (\($0.udid))" }.sorted()
        let list = booted.isEmpty ? "None is booted; boot one with `xcrun simctl boot <udid>`." : "Booted: \(booted.joined(separator: ", "))."
        guard let wanted = args.first(where: { UUID(uuidString: $0) != nil }) else {
            return .failure(.init(.badArgs, "Say which simulator: pass its UDID as the only argument. \(list)"))
        }
        guard let found = simulators.first(where: { $0.udid.caseInsensitiveCompare(wanted) == .orderedSame }) else {
            return .failure(.init(.badArgs, "\(wanted) isn't a simulator on this Mac; real devices can't be used here. \(list)"))
        }
        guard found.isBooted else {
            return .failure(.init(.launchFailed, "\(found.name) isn't booted; run `xcrun simctl boot \(found.udid)` first."))
        }
        let others = simulators.filter { $0.udid != found.udid }.map(\.name) + realDevices
        guard !others.contains(where: { $0 == found.name || shows($0, title: title(of: found.name)) || shows(found.name, title: title(of: $0)) }) else {
            return .failure(.init(.launchFailed, "Another device is also called \"\(found.name)\", so its window can't be told apart. Use a simulator with a name of its own (`xcrun simctl create` or `rename`)."))
        }
        return .success(found)
    }

    // MARK: Its window

    private nonisolated static func title(of name: String) -> String { "\(name) – " }
    /// Titles are "<device name> – iOS 27.3".
    nonisolated static func shows(_ name: String, title: String) -> Bool { title.hasPrefix(self.title(of: name)) }
    /// A window that is one device's for good. The other kind lists every device, real ones
    /// too, and can switch between them.
    nonisolated static func isDeviceWindow(_ identifier: String) -> Bool { identifier.hasPrefix("deviceWindow-") }
    nonisolated static func isDeviceList(_ identifier: String) -> Bool { identifier.contains("DeviceManagementWindow") }

    /// Show the simulator `args` names in a window of its own, without activating the app.
    static func open(_ args: [String], app url: URL) async -> Result<DeviceHubWindow, GUIRefusal> {
        async let simctl = xcrun(["simctl", "list", "devices", "-j"])
        async let devicectl = xcrun(["devicectl", "list", "devices", "--quiet", "--timeout", "10", "-j", "-"])
        guard let listed = await simctl, let simulators = simulators(listed) else {
            return .failure(.init(.launchFailed, "Couldn't list the simulators (`xcrun simctl list devices` failed)."))
        }
        guard let devices = await devicectl, let real = realDeviceNames(devices, simulators: simulators) else {
            return .failure(.init(.launchFailed, "Couldn't tell which devices are real (`xcrun devicectl list devices` failed), so no window was opened."))
        }
        let simulator: Simulator
        switch choose(args, simulators: simulators, realDevices: real) {
        case .failure(let refusal): return .failure(refusal)
        case .success(let value): simulator = value
        }
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: GUIRefusals.deviceHubBundleID).first
        let before = Set(running.map { GUIWindow.all(of: $0.processIdentifier).map(\.id) } ?? [])
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.addsToRecentItems = false
        config.promptsUserIfNeeded = false
        guard let link = URL(string: "devices://device/open?id=\(simulator.udid)") else {
            return .failure(.init(.badArgs, "\(simulator.udid) isn't a UDID."))
        }
        let pid: pid_t
        do {
            let app = try await NSWorkspace.shared.open([link], withApplicationAt: url, configuration: config)
            try GUILauncher.checkStarted(pid: app.processIdentifier, exited: app.isTerminated)
            pid = app.processIdentifier
        } catch {
            return .failure(.init(.launchFailed, "Device Hub did not start: \(error.localizedDescription)"))
        }
        var list: AXElement?
        for attempt in 0..<48 {
            try? await Task.sleep(for: .milliseconds(250))
            let windows = AXElement.application(pid).windows
            let ours = windows.filter { shows(simulator.name, title: $0.title) }
            let matches = ours.filter { isDeviceWindow($0.identifier) }
            // A new one is only just opening: the title can come before the link is followed.
            let new = matches.first { $0.windowID.map { !before.contains($0) } ?? false }
            if let window = new ?? (attempt >= 4 ? matches.first : nil), let id = window.windowID {
                if running == nil { windows.filter { isDeviceList($0.identifier) }.forEach { $0.closeWindow() } }
                return .success(DeviceHubWindow(pid: pid, id: id, title: window.title, opened: new != nil))
            }
            list = ours.first { isDeviceList($0.identifier) }
            // The app started just now, so its device list is no one's yet: have it give the
            // simulator its own window.
            if running == nil, attempt == 16 {
                _ = list?.firstDescendant { $0.identifier == "canvas.openInNewWindow" }?.perform(kAXPressAction as String)
            }
        }
        return .failure(.init(.launchFailed, list == nil
            ? "Device Hub opened no window for \(simulator.name)."
            : "Device Hub shows \(simulator.name) in its window with the device list, which can also reach real devices. Ask the user to click Switch to Compact Window there, then launch again."))
    }

    /// What an `xcrun` tool printed, or nil if it failed or took too long.
    private nonisolated static func xcrun(_ arguments: [String], timeout: TimeInterval = 20) async -> Data? {
        await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process(), output = Pipe()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
                process.arguments = arguments
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = output
                process.standardError = FileHandle.nullDevice
                do { try process.run() } catch { return done.resume(returning: nil) }
                let stop = DispatchWorkItem { kill(process.processIdentifier, SIGKILL) }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: stop)
                let data = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                stop.cancel()
                done.resume(returning: process.terminationStatus == 0 ? data : nil)
            }
        }
    }
}

/// A session's one window of Device Hub: a simulator's, for as long as it lives.
@MainActor
struct DeviceHubWindow: Equatable {
    let pid: pid_t
    let id: CGWindowID
    let title: String
    /// Whether the sandbox opened it, so may close it.
    let opened: Bool

    func with(opened: Bool) -> Self { .init(pid: pid, id: id, title: title, opened: opened) }

    /// Whether the window is still open. Asks the window server: the app may be too busy to say.
    nonisolated var exists: Bool {
        let ids = [UnsafeRawPointer(bitPattern: UInt(id))] as [UnsafeRawPointer?]
        let list = ids.withUnsafeBufferPointer { CFArrayCreate(nil, UnsafeMutablePointer(mutating: $0.baseAddress), 1, nil) }
        return (CGWindowListCreateDescriptionFromArray(list) as? [[String: Any]])?.isEmpty == false
    }

    /// The window, if it still shows the simulator it was opened for.
    nonisolated var window: AXElement? {
        AXElement.application(pid).windows.first {
            $0.windowID == id && DeviceHub.isDeviceWindow($0.identifier) && $0.title == title
        }
    }

    /// Whether it is closed, or has come to show something else. Not when the app is only slow
    /// to answer: a missing title says nothing.
    nonisolated var isLost: Bool {
        guard exists else { return true }
        guard let window = AXElement.application(pid).windows.first(where: { $0.windowID == id }) else { return false }
        let (identifier, shown) = (window.identifier, window.title)
        return !identifier.isEmpty && !DeviceHub.isDeviceWindow(identifier) || !shown.isEmpty && shown != title
    }

    /// Whether the user is in Device Hub: they decide which of its windows gets the keys.
    var isFrontmost: Bool { NSRunningApplication(processIdentifier: pid)?.isActive == true }

    var refusal: GUIRefusal {
        exists
            ? .init(.notAllowed, "Device Hub's window doesn't show the simulator it was opened for (or isn't answering). Launch the simulator again.")
            : .init(.noApp, "The simulator's window was closed.")
    }

    func close() { window?.closeWindow() }

    // MARK: What the agent sees

    /// The phone's screen. Device Hub lists it twice; both are the same.
    private static func screen(of window: AXElement) -> AXElement? {
        window.firstDescendant(maxDepth: 8) { isScreen($0) }
    }

    private static func isScreen(_ element: AXElement) -> Bool { element.subrole == "iOSContentGroup" }

    /// Home, Screenshot, Record and Rotate, under the phone. The toolbar above it leads to
    /// the device list.
    private static func isDeviceButton(_ element: AXElement) -> Bool {
        element.identifier.hasPrefix("com.apple.devicekit.actionbar.control.")
    }

    /// Whether what is on the phone's screen can be read. Device Hub only starts to find out
    /// when first asked.
    var isReady: Bool { window.flatMap(Self.screen)?.children.isEmpty == false }

    /// For the agent, while `isReady` is false. It looks like a phone that is still starting,
    /// but one with its accessibility off stays like this: a new simulator's can be.
    static let unreadable = """
        Nothing on the phone's screen can be read yet, only the buttons around it. If it is still starting, look again \
        in a few seconds. If that doesn't help, its accessibility is off. For a simulator of your own (not one someone \
        else is using: this restarts it), run `xcrun simctl spawn <udid> defaults write com.apple.Accessibility \
        AccessibilityEnabled -bool true`, the same for ApplicationAccessibilityEnabled, then `xcrun simctl shutdown \
        <udid>`, `xcrun simctl boot <udid>` and `xcrun simctl bootstatus <udid>`, and launch it here again.
        """

    /// What `gui_tree` walks, each with the part of the display it can be seen in: content
    /// scrolled off the phone's screen still has a place, over whatever is there.
    func treeRoots() -> [GUIAXTree.Root] {
        guard let window else { return [] }
        let screen = Self.screen(of: window).map { GUIAXTree.Root(node: $0, clip: $0.frame) }
        let buttons = window.descendants(maxDepth: 6, skipping: Self.isScreen).filter(Self.isDeviceButton)
        return [screen].compactMap { $0 } + buttons.map { GUIAXTree.Root(node: $0, clip: $0.frame) }
    }

    /// The text field on the phone that has the keyboard, password fields included.
    func focusedField() -> AXElement? {
        window.flatMap(Self.screen)?.firstDescendant { ($0.takesText || $0.isSecure) && $0.isFocused }
    }

    // MARK: Acting on it

    static let noControl = GUIRefusal(.badArgs, "Nothing there takes that click. Device Hub ignores mouse events in the background, so the simulator only takes a single left click on a control gui_tree lists: not a tap on a bare canvas or web page, a double or long press, a swipe or a drag.")

    /// The element at a point and those it is in, up to the phone's screen or a device button.
    private func hit(_ point: CGPoint) -> [AXElement]? {
        var found: AXUIElement?
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &found) == .success, let found else { return nil }
        var chain: [AXElement] = []
        var current: AXElement? = AXElement(found, pid: pid)
        // Another of the app's windows can be in front of this one.
        guard current?.windowID == id else { return nil }
        while let element = current, chain.count < GUIAXTree.maxDepth {
            if Self.isScreen(element) { return chain }
            chain.append(element)
            if Self.isDeviceButton(element) { return chain }
            current = element.parent
        }
        return nil
    }

    /// Press what is at a global point; false when nothing there can be.
    func press(at point: CGPoint) -> Bool {
        guard window != nil, let element = hit(point)?.first(where: { $0.actions.contains(kAXPressAction as String) }) else { return false }
        return element.perform(kAXPressAction as String)
    }

    /// Whether `element` is this window's, on the phone or one of its buttons.
    func owns(_ element: AXElement) -> Bool { window != nil && element.windowID == id }

    /// Scroll by a page, as VoiceOver does: the only way that needs no scroll event.
    func scroll(at point: CGPoint, dx: Int, dy: Int) -> String? {
        guard let window, let screen = Self.screen(of: window), let chain = hit(point) else { return nil }
        let direction = Self.direction(dx: dx, dy: dy)
        let action = "AXScroll\(direction)ByPage"
        // Between rows the point is on the screen itself, which can't scroll: use what is nearest.
        let near = screen.descendants(maxDepth: GUIAXTree.maxDepth, limit: 300)
            .map { ($0, Self.distance(point, $0.frame)) }.filter { $0.1.isFinite }
            .sorted { $0.1 < $1.1 }.prefix(12).map(\.0)
        guard let element = (chain + near).first(where: { $0.actions.contains(action) }),
              element.perform(action) else { return nil }
        return direction.lowercased()
    }

    nonisolated static func direction(dx: Int, dy: Int) -> String {
        abs(dy) >= abs(dx) ? (dy < 0 ? "Up" : "Down") : (dx < 0 ? "Left" : "Right")
    }

    nonisolated static func distance(_ point: CGPoint, _ frame: CGRect) -> CGFloat {
        guard !frame.isNull, !frame.isEmpty else { return .infinity }
        let dx = max(frame.minX - point.x, 0, point.x - frame.maxX), dy = max(frame.minY - point.y, 0, point.y - frame.maxY)
        return hypot(dx, dy)
    }

    /// What a field holds once `text` is typed: a named single-line field's text is replaced,
    /// anything else gets it at the end. An empty field reads as its placeholder.
    nonisolated static func filled(_ value: String, placeholder: String, with text: String, replacing: Bool) -> String {
        replacing || value == placeholder ? text : value + text
    }

    /// Put `text` in a field by setting its value: iOS autocorrects typed keys, and only
    /// knows those on the keyboard. False when the field didn't take it.
    func fill(_ field: AXElement, with text: String, replacing: Bool) async -> Bool {
        let old = field.value
        let new = Self.filled(old, placeholder: field.placeholder, with: text, replacing: replacing)
        // Already empty: it would go on reading as its placeholder.
        if new.isEmpty, old == field.placeholder { return true }
        guard field.setValue(new) else { return false }
        guard old != new else { return true }
        // An app can reformat it, but a field that ignored it still has the old text.
        for _ in 0..<10 {
            try? await Task.sleep(for: .milliseconds(100))
            if field.value != old { return true }
        }
        return false
    }

    /// Give a field the phone's keyboard.
    func focus(_ field: AXElement) async -> Bool {
        if field.isFocused { return true }
        guard field.perform(kAXPressAction as String) else { return false }
        for _ in 0..<15 {
            try? await Task.sleep(for: .milliseconds(100))
            if field.isFocused { return true }
        }
        return false
    }

    /// Send a key to the phone. Keys go to the app's main window, whichever that is, so this
    /// one is made it first (which doesn't bring the app to the front).
    func key(_ code: CGKeyCode, shift: Bool) -> Bool {
        guard takeKeys() else { return false }
        // The phone sees keys going down and up, not the flags on them.
        if shift { GUIInput.shift(down: true, pid: pid) }
        GUIInput.press(code, flags: shift ? .maskShift : [], pid: pid)
        if shift { GUIInput.shift(down: false, pid: pid) }
        return true
    }

    func takeKeys() -> Bool {
        guard !isFrontmost, let window else { return false }
        let app = AXElement.application(pid)
        if app.mainWindow?.windowID == id { return true }
        window.makeMain()
        return app.mainWindow?.windowID == id
    }
}
