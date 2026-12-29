import AppKit
import ObjectiveC

/// Keeps the alert sound out of apps an agent drives. A key nothing in a window takes beeps
/// even while its app is behind the user's, so a harness typing into a test build with
/// nothing focused beeped at the user once per letter.
@MainActor
enum AlertSound {
    /// Whether nobody is at this app's keyboard: a harness launch or the unit tests' host.
    nonisolated static func isUnattended(_ environment: [String: String]) -> Bool {
        environment["PCODE_BACKGROUND_LAUNCH"] != nil || environment["XCTestConfigurationFilePath"] != nil
    }

    /// Set once, at launch, before anything can beep.
    nonisolated(unsafe) private(set) static var isMuted = false

    static func muteIfUnattended() {
        guard !isMuted, isUnattended(ProcessInfo.processInfo.environment),
              let method = class_getInstanceMethod(NSResponder.self, #selector(NSResponder.noResponder(for:)))
        else { return }
        // Beeping is all AppKit's own implementation does.
        let silent: @convention(block) (NSResponder, Selector) -> Void = { _, _ in }
        method_setImplementation(method, imp_implementationWithBlock(silent))
        isMuted = true
    }

    /// Use instead of `NSSound.beep()`, which nothing can mute.
    nonisolated static func play() {
        if !isMuted { NSSound.beep() }
    }
}
