import AppKit
import AudioToolbox

extension NSSound {
    /// The alert sound, instead of AppKit's own `beep()`: this one hides it from everything in
    /// the app. Silent in tests, which ran it through the speakers of whoever sat at the Mac,
    /// cut to a click by the test process exiting.
    static func beep() {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        AudioServicesPlayAlertSound(kSystemSoundID_UserPreferredAlert)
    }
}
