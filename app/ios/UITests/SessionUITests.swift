import XCTest

/// Drives the real app against a running `pcode mobile`: `ios.sh ui-test` (see dev/ios.md).
/// Skipped without one, so `make ios-test` needs no server.
@MainActor
final class SessionUITests: XCTestCase {
    private var url = ""
    private var token = ""
    private let app = XCUIApplication()

    override func setUp() async throws {
        continueAfterFailure = false
        let environment = ProcessInfo.processInfo.environment
        guard let url = environment["PCODE_MOBILE_URL"],
              let token = environment["PCODE_MOBILE_TOKEN"]
        else { throw XCTSkip("Needs a server; run app/scripts/ios.sh ui-test") }
        self.url = url
        self.token = token
    }

    func testConnectByTypingTheAddressAndToken() {
        app.launch()
        let address = app.textFields["Address"]
        if !address.waitForExistence(timeout: 10) { disconnect() }
        XCTAssertTrue(address.waitForExistence(timeout: 10))
        // Past the end of the text, then back over it: a triple tap doesn't always select.
        address.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: 0.5)).tap()
        let old = address.value as? String ?? ""
        address.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: old.count) + url)
        XCTAssertEqual(address.value as? String, url)
        app.textFields["Token"].tap()
        app.textFields["Token"].typeText(token)
        app.buttons["Connect"].tap()
        XCTAssertTrue(app.navigationBars["Sessions"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.cells.firstMatch.waitForExistence(timeout: 10))
        disconnect()
        XCTAssertTrue(address.waitForExistence(timeout: 10))
    }

    func testSendAMessageThenStopALongReply() {
        app.launchEnvironment = ["PCODE_MOBILE_URL": url, "PCODE_MOBILE_TOKEN": token]
        app.launch()
        XCTAssertTrue(app.cells.firstMatch.waitForExistence(timeout: 20))
        app.cells.firstMatch.tap()

        send("Reply with exactly: Hello from the Mac")
        // The prompt has these words too, so look for the reply alone.
        let reply = NSPredicate(format: "label MATCHES %@", "Hello from the Mac\\.?")
        XCTAssertTrue(app.staticTexts.matching(reply).firstMatch.waitForExistence(timeout: 90))
        let stop = app.buttons["Stop"]
        XCTAssertTrue(stop.waitForNonExistence(timeout: 30))

        send("Write a 900 word story about a lighthouse. Use no tools.")
        XCTAssertTrue(stop.waitForExistence(timeout: 60))
        // Long enough for some of the story to arrive first.
        Thread.sleep(forTimeInterval: 6)
        stop.tap()
        XCTAssertTrue(app.staticTexts["Stopped"].waitForExistence(timeout: 30))
        XCTAssertTrue(stop.waitForNonExistence(timeout: 30))

        // What was typed is still there after leaving and coming back.
        field.tap()
        field.typeText("Not sent yet")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Sessions"].waitForExistence(timeout: 10))
        app.cells.firstMatch.tap()
        XCTAssertTrue(field.waitForExistence(timeout: 20))
        XCTAssertEqual(field.value as? String, "Not sent yet")
    }

    /// The message box. One that grows is a text view to accessibility on some versions.
    private var field: XCUIElement {
        app.descendants(matching: .any).matching(identifier: "message").firstMatch
    }

    private func send(_ text: String) {
        XCTAssertTrue(field.waitForExistence(timeout: 20))
        field.tap()
        field.typeText(text)
        app.buttons["Send"].tap()
    }

    private func disconnect() {
        app.buttons["Connection"].tap()
        app.buttons["Disconnect from this Mac"].tap()
    }
}
