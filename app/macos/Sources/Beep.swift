import AppKit
import AudioToolbox

extension NSSound {
    /// The alert sound, instead of AppKit's own `beep()`: this one hides it from everything in
    /// the app, so that `AlertSound` can mute it.
    static func beep() {
        guard !AlertSound.isUnattended else { return }
        AudioServicesPlayAlertSound(kSystemSoundID_UserPreferredAlert)
    }
}

/// Keeps an app nobody is at the keyboard of from beeping through the speakers of whoever sits
/// at the Mac: the unit tests' host, or a test build an agent drives. AppKit beeps for a key
/// nothing in a window takes even while the app is behind the user's, once per letter typed.
enum AlertSound {
    static let isUnattended = isUnattended(ProcessInfo.processInfo.environment)

    static func isUnattended(_ environment: [String: String]) -> Bool {
        environment["PCODE_BACKGROUND_LAUNCH"] != nil || environment["XCTestConfigurationFilePath"] != nil
    }

    /// Silence AppKit's own beeps at the end of the responder chain, if nobody is here to hear
    /// them. Menus and modal sessions beep in ways this doesn't reach.
    @MainActor static func muteIfUnattended() {
        if isUnattended { _ = muted }
    }

    @MainActor private static let muted: Void = {
        // Beeping is all AppKit's own implementation does.
        let nothing: @convention(block) (NSResponder, Selector) -> Void = { _, _ in }
        replace(#selector(NSResponder.noResponder(for:))) { _ in nothing }
        // These pass up the chain, and beep where it ends.
        replace(#selector(NSResponder.doCommand(by:))) { original in
            let call = unsafeBitCast(original, to: (@convention(c) (NSResponder, Selector, Selector) -> Void).self)
            let command: @convention(block) (NSResponder, Selector) -> Void = { responder, selector in
                guard responder.nextResponder != nil || responder.responds(to: selector) else { return }
                call(responder, #selector(NSResponder.doCommand(by:)), selector)
            }
            return command
        }
        replace(#selector(NSResponder.insertText(_:))) { original in
            let call = unsafeBitCast(original, to: (@convention(c) (NSResponder, Selector, Any) -> Void).self)
            let insert: @convention(block) (NSResponder, Any) -> Void = { responder, text in
                guard responder.nextResponder != nil else { return }
                call(responder, #selector(NSResponder.insertText(_:)), text)
            }
            return insert
        }
    }()

    private static func replace(_ selector: Selector, with block: (IMP) -> Any) {
        guard let method = class_getInstanceMethod(NSResponder.self, selector) else { return }
        method_setImplementation(method, imp_implementationWithBlock(block(method_getImplementation(method))))
    }
}
