import AppKit
import Testing
@testable import Pcode

/// Device Hub also controls real devices, so what it may be opened for, and which of its
/// windows count, must hold without one at hand.
struct GUISandboxDeviceHubTests {
    private let mine = DeviceHub.Simulator(udid: "11111111-1111-1111-1111-111111111111", name: "My Test", isBooted: true)
    private let other = DeviceHub.Simulator(udid: "22222222-2222-2222-2222-222222222222", name: "iPhone 18 Pro", isBooted: true)
    private let off = DeviceHub.Simulator(udid: "33333333-3333-3333-3333-333333333333", name: "Off", isBooted: false)

    private func refusal(_ args: [String], simulators: [DeviceHub.Simulator]? = nil, real: [String] = []) -> GUIRefusal? {
        if case .failure(let refusal) = DeviceHub.choose(args, simulators: simulators ?? [mine, other, off], realDevices: real) { return refusal }
        return nil
    }

    @Test func onlyANamedBootedSimulatorIsOpened() throws {
        #expect(try DeviceHub.choose([mine.udid.lowercased()], simulators: [mine, other], realDevices: ["Aaron's iPhone"]).get() == mine)
        #expect(refusal([])?.code == .badArgs)
        #expect(refusal(["booted"])?.code == .badArgs)
        // A real device's UDID: simctl doesn't list it.
        #expect(refusal(["44444444-4444-4444-4444-444444444444"])?.code == .badArgs)
        #expect(refusal([off.udid])?.message.contains("simctl boot \(off.udid)") == true)
    }

    @Test func aNameAnotherDeviceHasIsRefused() {
        #expect(refusal([mine.udid]) == nil)
        #expect(refusal([mine.udid], real: ["My Test"])?.code == .launchFailed)
        #expect(refusal([mine.udid], simulators: [mine, .init(udid: off.udid, name: "My Test", isBooted: false)])?.code == .launchFailed)
        // Titles are "<name> – iOS 27.3", so this one's starts just as ours does.
        #expect(refusal([mine.udid], real: ["My Test – spare"])?.code == .launchFailed)
        #expect(refusal([mine.udid], real: ["My Test 2"]) == nil)
    }

    @Test func devicesSimctlDoesNotListAreReal() throws {
        let simctl = Data("""
        {"devices": {"iOS-27-3": [{"udid": "\(mine.udid)", "name": "My Test", "state": "Booted", "isAvailable": true}], "iOS-26-0": []}}
        """.utf8)
        let simulators = try #require(DeviceHub.simulators(simctl))
        #expect(simulators == [mine])
        func devicectl(_ phone: String) -> Data {
            Data("""
            {"info": {}, "result": {"devices": [
              {"identifier": "\(mine.udid)", "deviceProperties": {"name": "My Test"}},
              {"identifier": "ABCD", \(phone)}]}}
            """.utf8)
        }
        #expect(DeviceHub.realDeviceNames(devicectl(#""deviceProperties": {"name": "Aaron"}"#), simulators: simulators) == ["Aaron"])
        #expect(DeviceHub.realDeviceNames(devicectl(#""properties": {"state": {"name": "Aaron"}}"#), simulators: simulators) == ["Aaron"])
        // Unsure is a no.
        #expect(DeviceHub.realDeviceNames(devicectl(#""deviceProperties": {}"#), simulators: simulators) == nil)
        #expect(DeviceHub.realDeviceNames(Data("oops".utf8), simulators: simulators) == nil)
        #expect(DeviceHub.simulators(Data()) == nil)
    }

    @Test func onlyAWindowOfOneDeviceCounts() {
        #expect(DeviceHub.isDeviceWindow("deviceWindow-AppWindow-3"))
        let list = "com.apple.dt.DeviceKit.DeviceManagementWindow-AppWindow-1"
        #expect(!DeviceHub.isDeviceWindow(list) && DeviceHub.isDeviceList(list))
        #expect(!DeviceHub.isDeviceWindow(""))
        #expect(DeviceHub.shows("My Test", title: "My Test – iOS 27.3"))
        #expect(!DeviceHub.shows("My Test", title: "My Test 2 – iOS 27.3"))
    }

    @Test func deviceHubStartedByAScriptIsNotAWayRoundTheToggle() {
        let table = GUIProcessInfo(
            parent: { $0 == 51 ? 50 : nil }, bundleID: { $0 == 51 ? GUIRefusals.deviceHubBundleID : nil }, ownPID: 1)
        var list = GUIAllowlist()
        list.admit(50)
        #expect(list.allows(50, process: table) && !list.allows(51, process: table))
        list.simulator = 51
        #expect(list.allows(51, process: table))
    }

    @Test func typedTextReplacesOrFollowsWhatTheFieldHolds() {
        #expect(DeviceHubWindow.filled("old", placeholder: "Name", with: "new", replacing: true) == "new")
        #expect(DeviceHubWindow.filled("old", placeholder: "Name", with: " new", replacing: false) == "old new")
        #expect(DeviceHubWindow.filled("Name", placeholder: "Name", with: "new", replacing: false) == "new")
    }

    @Test func scrollingPicksAPageDirectionAndTheNearestElement() {
        #expect(DeviceHubWindow.direction(dx: 0, dy: 300) == "Down")
        #expect(DeviceHubWindow.direction(dx: 10, dy: -300) == "Up")
        #expect(DeviceHubWindow.direction(dx: 300, dy: 10) == "Right")
        #expect(DeviceHubWindow.direction(dx: -300, dy: 0) == "Left")
        let frame = CGRect(x: 10, y: 10, width: 10, height: 10)
        #expect(DeviceHubWindow.distance(CGPoint(x: 15, y: 15), frame) == 0)
        #expect(DeviceHubWindow.distance(CGPoint(x: 23, y: 24), frame) == 5)
        #expect(DeviceHubWindow.distance(.zero, .null) == .infinity)
    }

    // MARK: Sessions sharing it

    /// No process or window has these numbers, so letting go of one touches nothing.
    private let pid = pid_t.max - 1
    private func window(_ id: CGWindowID, opened: Bool = true) -> DeviceHubWindow {
        DeviceHubWindow(pid: pid, id: id, title: "My Test – iOS 27.3", opened: opened)
    }

    @MainActor private func makeSandbox() throws -> GUISandbox {
        let defaults = try #require(UserDefaults(suiteName: "device-hub-\(UUID().uuidString)"))
        let sandbox = GUISandbox(defaults: defaults)
        (sandbox.access, sandbox.allowSimulator) = (.allow, true)
        return sandbox
    }

    @MainActor private func launched(_ window: DeviceHubWindow, _ id: String, in sandbox: GUISandbox) -> GUISandboxSession {
        let session = sandbox.session(id, directory: "/tmp")
        #expect(sandbox.adopt(window, session: session))
        session.admit(pid, name: "Device Hub", simulator: true)
        return session
    }

    @Test @MainActor func takingOverDuringALaunchKeepsTheUsersWindowAndControl() throws {
        let sandbox = try makeSandbox()
        let session = launched(window(1 << 30), "a", in: sandbox)
        session.paused = true
        // Another simulator, and the same one again.
        for id: CGWindowID in [1 << 30 + 1, 1 << 30] {
            #expect(!sandbox.adopt(window(id), session: session))
            #expect(session.paused && session.deviceHub == window(1 << 30) && session.isSimulator(pid))
        }
        session.paused = false
        #expect(sandbox.adopt(window(1 << 30, opened: false), session: session))
        #expect(session.deviceHub?.opened == true)
        sandbox.allowSimulator = false
        #expect(session.deviceHub == nil && !session.isSimulator(pid))
        #expect(!sandbox.adopt(window(1 << 30), session: session) && session.deviceHub == nil)
    }

    @Test @MainActor func aSharedWindowIsLeftToWhoeverStillHasIt() throws {
        let sandbox = try makeSandbox()
        let first = launched(window(1 << 30), "a", in: sandbox)
        let second = launched(window(1 << 30, opened: false), "b", in: sandbox)
        sandbox.letGo(ofSimulator: pid, session: first)
        #expect(first.apps.isEmpty && first.deviceHub == nil)
        #expect(second.deviceHub?.opened == true && second.isSimulator(pid))
    }

    @Test @MainActor func picturesShowOnlyTheSimulatorsWindow() {
        let session = GUISandboxSession(id: "a", directory: "/tmp")
        // This process stands in for Device Hub: whatever else it shows is left out.
        session.deviceHub = DeviceHubWindow(pid: getppid(), id: 1 << 30, title: "", opened: false)
        session.admit(getppid(), name: "Device Hub", simulator: true)
        #expect(session.captureScope().windows == [])
        #expect(session.captureScope().isEmpty && session.onScreenWindows().isEmpty)
        session.pruneExited()  // It is closed, though the app lives on.
        #expect(session.apps.isEmpty && session.deviceHub == nil)
    }
}
