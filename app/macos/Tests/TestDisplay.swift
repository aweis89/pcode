import AppKit
import XCTest
@testable import Pcode

/// Where UI tests put their windows. **This is automatic**: the test bundle's principal class
/// (`TestBundle`, set as `NSPrincipalClass` by the PcodeTests target) installs it before any test
/// runs. `TestDisplay.show(window)` remains as the explicit spelling.
typealias TestDisplay = HiddenWindows

/// The test bundle's `NSPrincipalClass`: XCTest instantiates it when it loads the bundle,
/// before any XCTest or Swift Testing test runs. Set by the PcodeTests target's
/// `INFOPLIST_KEY_NSPrincipalClass` (app/ghostty/patches). XCTest loads bundles on the
/// main thread.
@objc(TestBundle)
final class TestBundle: NSObject {
    override init() {
        super.init()
        CrashTrace.install()
        MainActor.assumeIsolated { TestDisplay.install() }
    }
}
