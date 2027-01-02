import XCTest

/// Drives the real app against a running `pcode mobile`: `ios.sh ui-test` (see dev/ios.md).
/// Skipped without one, so `make ios-test` needs no server.
@MainActor
final class SessionUITests: XCTestCase {
    /// What `pcode mobile link` printed. Its code works once, and then the app's key does.
    private var link = ""
    private let app = XCUIApplication()

    override func setUp() async throws {
        continueAfterFailure = false
        let environment = ProcessInfo.processInfo.environment
        guard let link = environment["PCODE_MOBILE_LINK"]
        else { throw XCTSkip("Needs a server; run app/scripts/ios.sh ui-test") }
        self.link = link
    }

    /// The link, for a computer called `name`, at another address if given.
    private func link(name: String, url: String? = nil) throws -> String {
        var parts = try XCTUnwrap(URLComponents(string: link))
        parts.queryItems = parts.queryItems?.map { item in
            switch item.name {
            case "name": URLQueryItem(name: "name", value: name)
            case "url": URLQueryItem(name: "url", value: url ?? item.value)
            default: item
            }
        }
        // Left alone by URLComponents, and a space to many who read links.
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return try XCTUnwrap(parts.string)
    }

    func testChatControls() {
        app.launchEnvironment = ["PCODE_MOBILE_LINK": link]
        app.launch()
        let controls = app.buttons["chat controls"]
        if !controls.waitForExistence(timeout: 3) {
            XCTAssertTrue(row.waitForExistence(timeout: 20))
            row.tap()
        }
        XCTAssertTrue(controls.waitForExistence(timeout: 10))
        controls.tap()
        // A row's label is its title and then its subtitle.
        func item(_ title: String) -> XCUIElement {
            app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
        }
        let thinking = item("Thinking")
        XCTAssertTrue(thinking.waitForExistence(timeout: 5))
        // A tap while the menu is still opening is lost.
        Thread.sleep(forTimeInterval: 1)
        attach("chat controls")
        thinking.tap()
        let latest = item("Latest Only")
        XCTAssertTrue(latest.waitForExistence(timeout: 5))
        XCTAssertTrue(item("Show All").exists && item("Hide").exists)
        Thread.sleep(forTimeInterval: 1)
        attach("thinking choices")
        latest.tap()
        XCTAssertTrue(latest.waitForNonExistence(timeout: 5))
        controls.tap()
        let chosen = app.buttons.matching(
            NSPredicate(format: "label BEGINSWITH 'Thinking' AND label CONTAINS 'Latest Only'")).firstMatch
        XCTAssertTrue(chosen.waitForExistence(timeout: 5))
        Thread.sleep(forTimeInterval: 1)
        attach("thinking chosen")
        let usage = app.buttons["Usage"].firstMatch
        XCTAssertTrue(usage.waitForExistence(timeout: 5))
        usage.tap()
        XCTAssertTrue(app.navigationBars["Usage"].waitForExistence(timeout: 5))
    }

    func testConnectWithALink() throws {
        app.launch()
        let field = app.textFields["link"]
        while !field.waitForExistence(timeout: 10) { remove() }
        attach("add a computer")
        field.tap()
        field.typeText(try link(name: "First Mac"))
        app.buttons["Connect"].tap()
        let new = app.buttons["New Session"].firstMatch
        XCTAssertTrue(new.waitForExistence(timeout: 10))
        wait(for: [expectation(
            for: NSPredicate(format: "enabled == true"), evaluatedWith: new)], timeout: 15)

        // A second computer, which is not there, then back to the first.
        app.buttons["Connection"].tap()
        app.buttons["Add a Computer"].tap()
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText(try link(name: "Second Mac", url: "ws://127.0.0.1:9"))
        app.buttons["Connect"].tap()
        XCTAssertTrue(app.buttons["New Session"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["New Session"].firstMatch.isEnabled)
        app.buttons["Connection"].tap()
        attach("computers")
        let first = app.buttons.matching(identifier: "computer")
            .matching(NSPredicate(format: "label CONTAINS 'First Mac'")).firstMatch
        // It answers, though the app is connected to the other one.
        wait(for: [expectation(
            for: NSPredicate(format: "label CONTAINS 'Available'"), evaluatedWith: first)], timeout: 15)
        attach("one of them answers")
        first.tap()
        let enabled = expectation(
            for: NSPredicate(format: "enabled == true"), evaluatedWith: app.buttons["New Session"].firstMatch)
        wait(for: [enabled], timeout: 15)
        remove()
        remove()
        XCTAssertTrue(field.waitForExistence(timeout: 10))
    }

    /// Runs first, by its name, and leaves the session the last test needs.
    func testAStartedSessionStaysUp() {
        app.launchEnvironment = ["PCODE_MOBILE_LINK": link]
        app.launch()
        let new = app.buttons["New Session"].firstMatch
        XCTAssertTrue(new.waitForExistence(timeout: 20))
        wait(for: [expectation(
            for: NSPredicate(format: "enabled == true"), evaluatedWith: new)], timeout: 15)
        new.tap()
        let message = app.descendants(matching: .any).matching(identifier: "first message").firstMatch
        XCTAssertTrue(message.waitForExistence(timeout: 10))
        message.tap()
        message.typeText("Reply with exactly: Started from a phone")
        pickHaiku()
        attach("new session")
        app.buttons["Start"].tap()
        // Its screen first: the list behind the sheet has sessions named after this reply.
        XCTAssertTrue(field.waitForExistence(timeout: 120))
        XCTAssertTrue(app.buttons["Start"].waitForNonExistence(timeout: 10))
        let reply = transcriptText(matching: "Started from a phone\\.?").firstMatch
        XCTAssertTrue(reply.waitForExistence(timeout: 120))
        reply.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 12, dy: 10)).press(forDuration: 1)
        let add = app.descendants(matching: .any)["Add to Message"].firstMatch
        XCTAssertTrue(add.waitForExistence(timeout: 5))
        add.tap()
        XCTAssertTrue(app.staticTexts["Started"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        app.buttons["Remove quote"].tap()
        XCTAssertFalse(app.buttons["Remove quote"].exists)
        openPicker()
        attach("model picker")
        pick("claude:claude-sonnet-5-6")
        let sonnet = NSPredicate(format: "label CONTAINS 'sonnet'")
        wait(for: [expectation(
            for: sonnet, evaluatedWith: app.buttons["model"])], timeout: 60)
        openPicker()
        app.buttons["Low"].tap()
        app.buttons["Done"].tap()
        wait(for: [expectation(
            for: NSPredicate(format: "label CONTAINS 'Low'"), evaluatedWith: app.buttons["model"])],
             timeout: 30)
        attach("composer")
        openPicker()
        pick("claude:claude-haiku-5-5")
        // Longer than a session with no terminal lasts by itself.
        app.navigationBars.buttons.firstMatch.tap()
        Thread.sleep(forTimeInterval: 25)
        XCTAssertTrue(row.exists)
        attach("sessions")
    }

    /// The conversation is there from the tap on Start, and goes on by itself once the Mac has it.
    func testAStartedSessionShowsItsMessageAtOnce() {
        app.launchEnvironment = ["PCODE_MOBILE_LINK": link]
        app.launch()
        let new = app.buttons["New Session"].firstMatch
        XCTAssertTrue(new.waitForExistence(timeout: 20))
        wait(for: [expectation(
            for: NSPredicate(format: "enabled == true"), evaluatedWith: new)], timeout: 15)
        new.tap()
        pickHaiku()
        let first = app.descendants(matching: .any).matching(identifier: "first message").firstMatch
        first.tap()
        first.typeText("Reply with exactly: Ready to go")
        app.buttons["Start"].tap()
        XCTAssertTrue(app.buttons["Start"].waitForNonExistence(timeout: 60))
        let isShown = transcriptText(matching: "Reply with exactly: Ready to go").firstMatch
            .waitForExistence(timeout: 2)
        let isAtWork = app.descendants(matching: .any)["work"].firstMatch.exists
        attach("just started")
        let hasReply = transcriptText(matching: "Ready to go\\.?").firstMatch.waitForExistence(timeout: 45)
        attach("replied")
        XCTAssertTrue(isShown)
        XCTAssertTrue(isAtWork)
        XCTAssertTrue(hasReply)
        // Read before, so it is there as it opens again.
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        XCTAssertTrue(transcriptText(matching: "Ready to go\\.?").firstMatch.waitForExistence(timeout: 5))
        attach("opened again")
    }

    /// On iPad the picker is a popover over the sheet, which once shrank to its Done button.
    func testPickingAModelForANewSession() {
        app.launchEnvironment = ["PCODE_MOBILE_LINK": link]
        app.launch()
        let new = app.buttons["New Session"].firstMatch
        XCTAssertTrue(new.waitForExistence(timeout: 20))
        wait(for: [expectation(
            for: NSPredicate(format: "enabled == true"), evaluatedWith: new)], timeout: 15)
        new.tap()
        XCTAssertTrue(app.buttons["model"].firstMatch.waitForExistence(timeout: 30))
        // What the Mac would use, by its name.
        let named = NSPredicate(format: "label MATCHES 'Model.*[0-9].*'")
        wait(for: [expectation(for: named, evaluatedWith: app.buttons["model"].firstMatch)], timeout: 15)
        attach("new session")
        openPicker()
        attach("new session's model picker")
        XCTAssertGreaterThan(app.navigationBars["Model"].frame.width, 300)
        pick("claude:claude-haiku-5-5")
        XCTAssertTrue(app.navigationBars["Model"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["model"].label.localizedCaseInsensitiveContains("haiku"))
        attach("model picked")
    }

    func testSettingUpANewSession() {
        app.launchEnvironment = ["PCODE_MOBILE_LINK": link]
        app.launch()
        let new = app.buttons["New Session"].firstMatch
        XCTAssertTrue(new.waitForExistence(timeout: 20))
        wait(for: [expectation(
            for: NSPredicate(format: "enabled == true"), evaluatedWith: new)], timeout: 15)
        new.tap()
        pickHaiku()
        let limit = app.sliders["context limit"]
        XCTAssertTrue(limit.waitForExistence(timeout: 15))
        attach("settings of a new session")
        let before = limit.value as? String
        limit.adjust(toNormalizedSliderPosition: 0.3)
        XCTAssertNotEqual(limit.value as? String, before)
        attach("settings changed")
        app.buttons["Reset context limit"].tap()
        XCTAssertEqual(limit.value as? String, before)
    }

    /// Use a full-size iPad simulator and a throwaway server with two saved sessions.
    func testSidebarSwitchPreservesDraft() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        let device = XCUIDevice.shared
        let original = device.orientation
        device.orientation = .landscapeLeft
        defer { device.orientation = original }
        app.launchEnvironment = ["PCODE_MOBILE_LINK": link]
        app.launch()
        let rows = app.buttons.matching(identifier: "session")
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        // A new install folds Done.
        if !rows.element(boundBy: 1).exists, app.buttons["group-done"].exists {
            app.buttons["group-done"].tap()
        }
        XCTAssertTrue(rows.element(boundBy: 1).waitForExistence(timeout: 5))
        row.tap()
        XCTAssertTrue(field.waitForExistence(timeout: 15))
        XCTAssertLessThan(row.frame.maxX, field.frame.minX)
        attach("landscape workspace")
        let work = app.buttons["work"].firstMatch
        if work.exists {
            work.tap()
            let done = app.buttons["Done"].firstMatch
            XCTAssertTrue(done.waitForExistence(timeout: 5))
            XCTAssertLessThan(field.frame.maxX, done.frame.minX)
            attach("work inspector")
            device.orientation = .portrait
            // A page sheet doesn't always expose a Sheet element. Only its Done is in a navigation bar.
            let sheetDone = app.navigationBars.buttons["Done"].firstMatch
            XCTAssertTrue(sheetDone.waitForExistence(timeout: 5))
            device.orientation = .landscapeLeft
            XCTAssertTrue(sheetDone.waitForNonExistence(timeout: 5))
            XCTAssertTrue(done.waitForExistence(timeout: 5))
            done.tap()
            XCTAssertTrue(done.waitForNonExistence(timeout: 5))
        }
        field.tap()
        field.typeText("A draft")
        app.typeKey(.rightArrow, modifierFlags: [.command, .control])
        let draft = NSPredicate(format: "value == %@", "A draft")
        let switched = NSCompoundPredicate(notPredicateWithSubpredicate: draft)
        wait(for: [expectation(for: switched, evaluatedWith: field)], timeout: 10)
        app.typeKey(.leftArrow, modifierFlags: [.command, .control])
        wait(for: [expectation(for: draft, evaluatedWith: field)], timeout: 10)
        field.tap()
        app.typeKey("k", modifierFlags: .command)
        let search = app.textFields["Title or project"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.typeText("a")
        app.typeKey(.return, modifierFlags: .command)
        XCTAssertEqual(field.value as? String, "A draft")
    }

    /// Needs a server whose app has two Spaces with different sessions.
    func testChoosingASpaceNarrowsTheList() throws {
        app.launchEnvironment = ["PCODE_MOBILE_LINK": link]
        app.launch()
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        let picker = app.buttons["space-picker"]
        try XCTSkipUnless(picker.exists, "The Mac has no Spaces to choose between")
        func titles() -> [String] {
            app.descendants(matching: .any).matching(identifier: "session").allElementsBoundByIndex.map(\.label)
        }
        func choose(_ index: Int) -> String {
            picker.tap()
            let items = app.collectionViews.buttons
            XCTAssertTrue(items.element(boundBy: index).waitForExistence(timeout: 5))
            attach("space menu \(index)")
            items.element(boundBy: index).tap()
            Thread.sleep(forTimeInterval: 1)
            attach("space \(index)")
            return picker.value as? String ?? ""
        }
        XCTAssertTrue(choose(0).hasPrefix("All Spaces"))
        let all = titles()
        let first = choose(1)
        let inFirst = titles()
        XCTAssertNotEqual(inFirst, all)
        let second = choose(2)
        XCTAssertNotEqual(first, second)
        XCTAssertNotEqual(titles(), all)
        XCTAssertNotEqual(titles(), inFirst)

        app.terminate()
        app.launchEnvironment = [:]  // The link works once.
        app.launch()
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        XCTAssertEqual(picker.value as? String, second, "remembered")
        app.buttons["New Session"].firstMatch.tap()
        Thread.sleep(forTimeInterval: 1)
        attach("new session in a space")
        app.buttons["Cancel"].tap()
        XCTAssertTrue(choose(0).hasPrefix("All Spaces"))
    }

    func testSearchSessions() {
        app.launchEnvironment = ["PCODE_MOBILE_LINK": link]
        app.launch()
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        let field = app.textFields["Title or project"]
        XCTAssertFalse(field.exists)
        app.buttons["Search"].tap()
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.typeText("unlikelysessionname")
        XCTAssertTrue(row.waitForNonExistence(timeout: 5))
        attach("filtered sessions")
        app.buttons["Close Search"].tap()
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        XCTAssertFalse(field.exists)
    }

    func testTheTranscriptPutsTheKeyboardAway() {
        app.launchEnvironment = ["PCODE_MOBILE_LINK": link]
        app.launch()
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        row.tap()
        XCTAssertTrue(field.waitForExistence(timeout: 20))
        field.tap()
        field.typeText("Not sent yet")
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        attach("typing")
        let text = app.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.3))
        text.tap()
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5))
        XCTAssertEqual(field.value as? String, "Not sent yet")
        attach("tapped the transcript")

        field.tap()
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        text.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.98)))
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5))
        attach("dragged the transcript")
    }

    /// Needs two sessions in To Do. Leaves them there.
    func testMarkingDoneFromTheListAndTheSession() {
        app.launchEnvironment = ["PCODE_MOBILE_LINK": link]
        app.launch()
        let header = app.buttons["group-todo"], undo = app.buttons["undo done"]
        XCTAssertTrue(header.waitForExistence(timeout: 20))
        let before = header.label
        // The first row under the header.
        let rows = app.buttons.matching(identifier: "session").allElementsBoundByIndex
        guard let first = rows.first(where: { $0.frame.minY > header.frame.maxY }) else { return XCTFail("No row") }
        // Without how long ago it was, which goes on.
        let title = first.label.components(separatedBy: ", ").dropLast().joined(separator: ", ")
        first.swipeLeft(velocity: .slow)
        let done = app.buttons["Mark Done"].firstMatch
        if done.waitForExistence(timeout: 2) {
            attach("swiped")
            done.tap()
        }
        XCTAssertTrue(undo.waitForExistence(timeout: 5))
        XCTAssertNotEqual(header.label, before)
        attach("marked done in the list")
        undo.tap()
        XCTAssertTrue(undo.waitForNonExistence(timeout: 5))
        wait(for: [expectation(for: NSPredicate(format: "label == %@", before), evaluatedWith: header)], timeout: 10)

        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch.tap()
        app.buttons["session actions"].tap()
        let mark = app.buttons["Mark Done"].firstMatch
        XCTAssertTrue(mark.waitForExistence(timeout: 20))
        mark.tap()
        // Back on the list.
        XCTAssertTrue(undo.waitForExistence(timeout: 5))
        XCTAssertTrue(header.waitForExistence(timeout: 5))
        attach("marked done in the session")
        undo.tap()

        // Coming back to To Do offers to clear it.
        app.buttons["sidebar-more"].tap()
        app.buttons["Status"].tap()
        XCTAssertTrue(header.waitForNonExistence(timeout: 5))
        app.buttons["sidebar-more"].tap()
        app.buttons["To Do"].tap()
        let keep = app.buttons["Keep Them"]
        XCTAssertTrue(keep.waitForExistence(timeout: 5))
        attach("start fresh")
        keep.tap()
        XCTAssertTrue(header.waitForExistence(timeout: 5))
    }

    /// Needs sessions in To Do that nothing waits on, and one that is held back. Leaves the first
    /// in Done.
    func testMarkingAllDoneLeavesWhatMayNeedTheUser() {
        app.launchEnvironment = ["PCODE_MOBILE_LINK": link]
        app.launch()
        let header = app.buttons["group-todo"], finish = app.buttons["mark picked done"]
        XCTAssertTrue(header.waitForExistence(timeout: 20))
        let before = header.label
        app.buttons["sidebar-more"].tap()
        attach("menu")
        app.buttons["Mark All Done"].tap()
        XCTAssertTrue(finish.waitForExistence(timeout: 5))
        attach("mark all done")
        finish.tap()
        XCTAssertTrue(finish.waitForNonExistence(timeout: 5))
        // What was held back is still there.
        XCTAssertTrue(header.waitForExistence(timeout: 5))
        wait(for: [expectation(for: NSPredicate(format: "label != %@", before), evaluatedWith: header)], timeout: 10)
        attach("marked all done")
    }

    /// Needs a first session with an answer in it, and a long one to be worth much: focus
    /// changes froze the app only under a conversation of several screens.
    func testForkingWhileTypingOpensTheFork() {
        app.launchEnvironment = ["PCODE_MOBILE_LINK": link]
        app.launch()
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        row.tap()
        XCTAssertTrue(field.waitForExistence(timeout: 20))
        field.tap()
        field.typeText("Stays with the source")
        app.buttons["session actions"].tap()
        let fork = app.buttons["Fork Session"]
        XCTAssertTrue(fork.waitForExistence(timeout: 10))
        fork.tap()
        let message = app.descendants(matching: .any).matching(identifier: "fork message").firstMatch
        XCTAssertTrue(message.waitForExistence(timeout: 10))
        message.tap()
        message.typeText("x")
        message.typeText(XCUIKeyboardKey.delete.rawValue)
        attach("fork sheet")
        app.buttons["confirm fork"].tap()
        XCTAssertTrue(app.buttons["confirm fork"].waitForNonExistence(timeout: 10))
        // What it goes on from is there at once.
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "answer actions").firstMatch
            .waitForExistence(timeout: 2))
        attach("just forked")
        // The source's box holds a draft; the fork's is empty.
        let isFork = NSPredicate { [field] _, _ in field.exists && field.value as? String != "Stays with the source" }
        wait(for: [expectation(for: isFork, evaluatedWith: nil)], timeout: 30)
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "answer actions").firstMatch
            .waitForExistence(timeout: 20))
        attach("fork")
        field.tap()
        field.typeText("Still responds")
        XCTAssertEqual(field.value as? String, "Still responds")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.3)).tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
    }

    /// Needs a first session with an answer in it.
    func testAForkShowsItsMessageUnderTheConversationAtOnce() {
        app.launchEnvironment = ["PCODE_MOBILE_LINK": link]
        app.launch()
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        row.tap()
        let answer = app.descendants(matching: .any).matching(identifier: "answer actions").firstMatch
        XCTAssertTrue(answer.waitForExistence(timeout: 20))
        app.buttons["session actions"].tap()
        let fork = app.buttons["Fork Session"]
        XCTAssertTrue(fork.waitForExistence(timeout: 10))
        fork.tap()
        let message = app.descendants(matching: .any).matching(identifier: "fork message").firstMatch
        XCTAssertTrue(message.waitForExistence(timeout: 10))
        message.tap()
        message.typeText("Reply with exactly: From the fork")
        app.buttons["confirm fork"].tap()
        XCTAssertTrue(app.buttons["confirm fork"].waitForNonExistence(timeout: 10))
        XCTAssertTrue(transcriptText(matching: "Reply with exactly: From the fork").firstMatch
            .waitForExistence(timeout: 2))
        XCTAssertTrue(answer.exists)
        attach("just forked")
        XCTAssertTrue(transcriptText(matching: "From the fork\\.?").firstMatch.waitForExistence(timeout: 60))
        attach("the fork replied")
    }

    func testSendAMessageThenStopALongReply() {
        app.launchEnvironment = ["PCODE_MOBILE_LINK": link]
        app.launch()
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        row.tap()

        send("Reply with exactly: Hello from the Mac")
        // The prompt has these words too, so look for the reply alone.
        XCTAssertTrue(transcriptText(matching: "Hello from the Mac\\.?").firstMatch.waitForExistence(timeout: 90))
        let stop = app.buttons["Stop"]
        XCTAssertTrue(stop.waitForNonExistence(timeout: 30))

        send("Write a 2500 word story about a lighthouse. Use no tools.")
        XCTAssertTrue(stop.waitForExistence(timeout: 60))
        // It follows the text until the start reaches the top, and on from there when asked to.
        let latest = app.buttons["Latest"]
        XCTAssertTrue(latest.waitForExistence(timeout: 60))
        attach("stopped at the start")
        latest.tap()
        XCTAssertTrue(latest.waitForNonExistence(timeout: 5))
        app.swipeDown()
        XCTAssertTrue(latest.waitForExistence(timeout: 5))
        attach("scrolled away")
        Thread.sleep(forTimeInterval: 2)
        XCTAssertTrue(latest.exists)
        latest.tap()
        XCTAssertTrue(latest.waitForNonExistence(timeout: 5))
        attach("streaming")
        // A tap on the status bar goes to the top, and stays there.
        if stop.exists {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.02)).tap()
            XCTAssertTrue(latest.waitForExistence(timeout: 5))
            Thread.sleep(forTimeInterval: 2)
            XCTAssertTrue(latest.exists)
            latest.tap()
        }
        if stop.exists { stop.tap() }
        XCTAssertTrue(transcriptText(matching: "Stopped").firstMatch.waitForExistence(timeout: 30))
        XCTAssertTrue(stop.waitForNonExistence(timeout: 30))

        // What was typed is still there after leaving and coming back.
        field.tap()
        field.typeText("Not sent yet")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(app.buttons["New Session"].firstMatch.waitForExistence(timeout: 10))
        row.tap()
        XCTAssertTrue(field.waitForExistence(timeout: 20))
        XCTAssertEqual(field.value as? String, "Not sent yet")
    }

    /// Starts a session of its own and sends it pictures from the photo library.
    func testAttachingPicturesToMessages() {
        app.launchEnvironment = ["PCODE_MOBILE_LINK": link]
        app.launch()
        let new = app.buttons["New Session"].firstMatch
        XCTAssertTrue(new.waitForExistence(timeout: 20))
        wait(for: [expectation(
            for: NSPredicate(format: "enabled == true"), evaluatedWith: new)], timeout: 15)
        new.tap()
        pickHaiku()
        let first = app.descendants(matching: .any).matching(identifier: "first message").firstMatch
        first.tap()
        first.typeText("In one word, which animal, plant or thing is this?")
        attachPhoto()
        attach("new session with a picture")
        app.buttons["Start"].tap()
        XCTAssertTrue(field.waitForExistence(timeout: 120))
        let picture = app.descendants(matching: .any).matching(identifier: "sent image").firstMatch
        XCTAssertTrue(picture.waitForExistence(timeout: 60))
        XCTAssertTrue(app.buttons["Stop"].waitForNonExistence(timeout: 60))
        attach("sent with a picture")

        // One can be taken off again, and a picture alone is a message.
        attachPhoto()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Remove '")).firstMatch.tap()
        XCTAssertFalse(app.buttons["Send"].isEnabled)
        attachPhoto()
        attach("composer with a picture")
        app.buttons["Send"].tap()
        // Pocketed at once, and it still arrives.
        XCUIDevice.shared.press(.home)
        Thread.sleep(forTimeInterval: 5)
        app.activate()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "sent image").element(boundBy: 1)
            .waitForExistence(timeout: 60))
        XCTAssertTrue(app.buttons["Send"].waitForExistence(timeout: 30))
        attach("a picture alone")
    }

    /// Starts a session of its own, which writes a file with a line too long for the screen.
    func testChangesAreShownAndSendingDoesNotBlock() {
        app.launchEnvironment = ["PCODE_MOBILE_LINK": link]
        app.launch()
        let new = app.buttons["New Session"].firstMatch
        XCTAssertTrue(new.waitForExistence(timeout: 20))
        wait(for: [expectation(
            for: NSPredicate(format: "enabled == true"), evaluatedWith: new)], timeout: 15)
        new.tap()
        pickHaiku()
        let first = app.descendants(matching: .any).matching(identifier: "first message").firstMatch
        first.tap()
        first.typeText("Write a file notes.txt with two lines: a short one, and one of 40 words. Do nothing else.")
        app.buttons["Start"].tap()
        XCTAssertTrue(field.waitForExistence(timeout: 120))
        let changes = app.buttons["changes"]
        XCTAssertTrue(changes.waitForExistence(timeout: 90))
        XCTAssertTrue(app.buttons["Stop"].waitForNonExistence(timeout: 60))
        wait(for: [expectation(
            for: NSPredicate(format: "value CONTAINS 'Uncommitted'"), evaluatedWith: changes)], timeout: 30)

        // Both leave the box at once, and arrive in order, each shown once.
        send("Reply with exactly: one")
        XCTAssertFalse(app.buttons["Send"].isEnabled)
        send("Reply with exactly: two")
        attach("sent one after another")
        let sending = app.staticTexts["sending"].firstMatch
        XCTAssertTrue(sending.waitForNonExistence(timeout: 30))
        XCTAssertTrue(app.buttons["Stop"].waitForNonExistence(timeout: 90))
        for text in ["one", "two"] {
            XCTAssertEqual(transcriptText(matching: "Reply with exactly: \(text)").count, 1)
        }
        attach("both arrived")

        changes.tap()
        let file = app.buttons.matching(NSPredicate(format: "label CONTAINS 'notes.txt'")).firstMatch
        XCTAssertTrue(file.waitForExistence(timeout: 10))
        attach("changed files")
        file.tap()
        XCTAssertTrue(app.buttons["Wrap Lines"].waitForExistence(timeout: 10))
        XCTAssertTrue(addedLines.element(boundBy: 1).waitForExistence(timeout: 10))
        attach("diff")
    }

    /// Buttons, as they can be picked.
    private var addedLines: XCUIElementQuery {
        app.buttons.matching(NSPredicate(format: "identifier == 'diff line' AND label BEGINSWITH '+'"))
    }

    /// Needs a first session that changed two files or more, the first two by two lines or more that
    /// follow each other.
    func testLinesOfADiffGoInTheMessage() {
        app.launchEnvironment = ["PCODE_MOBILE_LINK": link]
        app.launch()
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        row.tap()
        let changes = app.buttons["changes"]
        XCTAssertTrue(changes.waitForExistence(timeout: 20))
        changes.tap()
        let files = app.buttons.matching(identifier: "changed file")
        XCTAssertTrue(files.element(boundBy: 1).waitForExistence(timeout: 10))
        let second = files.element(boundBy: 1).label.components(separatedBy: ",")[0]
        files.element(boundBy: 0).tap()
        let page = app.staticTexts["page"], quote = app.buttons["quote lines"].firstMatch
        func expectPage(_ number: Int, line: UInt = #line) {
            let shown = expectation(for: NSPredicate(format: "label BEGINSWITH %@", "\(number) of "), evaluatedWith: page)
            XCTAssertEqual(XCTWaiter.wait(for: [shown], timeout: 5), .completed, page.label, line: line)
            XCTAssertTrue(addedLines.element(boundBy: 1).waitForExistence(timeout: 10), line: line)
        }
        /// From a line, which is there to be tapped too.
        func swipe(to end: CGFloat) {
            let start = addedLines.element(boundBy: 0).coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.5))
            let across = app.frame.width * end
            start.press(
                forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: across, dy: 0)), withVelocity: .fast,
                thenHoldForDuration: 0)
        }
        func pickTwo(line: UInt = #line) {
            addedLines.element(boundBy: 0).tap()
            XCTAssertTrue(quote.waitForExistence(timeout: 5), line: line)
            XCTAssertTrue(quote.label.hasPrefix("Add Line "), quote.label, line: line)
            addedLines.element(boundBy: 1).tap()
            XCTAssertTrue(quote.label.hasPrefix("Add Lines "), quote.label, line: line)
        }
        XCTAssertTrue(page.waitForExistence(timeout: 10))
        // Lines that fit leave sideways swipes to the pager.
        if app.buttons["Wrap Lines"].exists { app.buttons["Wrap Lines"].tap() }
        expectPage(1)
        XCTAssertFalse(quote.exists)
        attach("no lines picked")
        pickTwo()
        attach("lines picked")
        app.buttons["Clear Selection"].tap()
        XCTAssertTrue(quote.waitForNonExistence(timeout: 5))

        // Another file starts with none, and so does this one on the way back, however it is left.
        pickTwo()
        swipe(to: -0.45)
        expectPage(2)
        XCTAssertFalse(quote.exists)
        attach("the next file")
        pickTwo()
        app.buttons["Previous"].firstMatch.tap()
        expectPage(1)
        XCTAssertFalse(quote.exists)
        app.buttons["Next"].firstMatch.tap()
        expectPage(2)
        XCTAssertFalse(quote.exists)

        pickTwo()
        attach("lines picked in the next file")
        quote.tap()
        // Back in the conversation, ready to say something about them.
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10))
        XCTAssertFalse(page.exists)
        XCTAssertTrue(app.staticTexts["From a file"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "\(second):")).firstMatch.exists)
        attach("in the message")
    }

    /// Needs a first session whose answer names `gateway.py:506` and `TranscriptView.swift:5000-5004`
    /// of its project, after a step that read `gateway.py` (`dev/ios.md`).
    func testFilesInTheConversationOpen() {
        app.launchEnvironment = ["PCODE_MOBILE_LINK": link]
        app.launch()
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        row.tap()
        let source = app.descendants(matching: .any).matching(identifier: "source").firstMatch
        // Find has one of its own.
        let close = app.navigationBars.buttons["Close"].firstMatch

        let link = app.links["TranscriptView.swift:5000-5004"].firstMatch
        XCTAssertTrue(link.waitForExistence(timeout: 20))
        attach("links")
        link.tap()
        XCTAssertTrue(source.waitForExistence(timeout: 20))
        let quote = app.buttons["quote lines"].firstMatch
        XCTAssertTrue(quote.waitForExistence(timeout: 5))
        XCTAssertEqual(quote.label, "Add Lines 5000–5004 to Message")
        Thread.sleep(forTimeInterval: 1)
        attach("a file at its lines")
        app.buttons["Wrap Lines"].tap()
        Thread.sleep(forTimeInterval: 1)
        attach("wrapped")
        app.buttons["Don't Wrap Lines"].tap()

        app.buttons["Find"].tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        app.typeText("measured")
        Thread.sleep(forTimeInterval: 2)
        attach("find")
        let count = app.descendants(matching: .any).matching(NSPredicate(format: "label MATCHES '.*[1-9][0-9]* (of|results|matches).*'"))
        XCTAssertTrue(count.firstMatch.exists, "Find has no matches")
        close.tap()
        XCTAssertTrue(source.waitForNonExistence(timeout: 5))

        app.links["gateway.py:506"].firstMatch.tap()
        XCTAssertTrue(source.waitForExistence(timeout: 20))
        Thread.sleep(forTimeInterval: 1)
        source.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.3)).press(forDuration: 1)
        Thread.sleep(forTimeInterval: 1)
        attach("selected by touch")
        quote.tap()
        XCTAssertTrue(source.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["From a file"].waitForExistence(timeout: 5))
        attach("quoted")

        // From a step, over the sheet it is in.
        app.buttons["work"].firstMatch.tap()
        let step = app.buttons.matching(NSPredicate(format: "label CONTAINS 'gateway.py'")).firstMatch
        XCTAssertTrue(step.waitForExistence(timeout: 5))
        attach("steps")
        step.tap()
        XCTAssertTrue(source.waitForExistence(timeout: 20))
        XCTAssertTrue(quote.waitForExistence(timeout: 5))
        XCTAssertEqual(quote.label, "Add Lines 500–524 to Message")
        attach("a file from a step")
    }

    /// Needs a first session that changed three files or more, and whose answer shows four
    /// pictures, clips, documents or pages (`dev/ios.md`).
    func testReviewingChangesAndAttachmentsInOrder() {
        app.launchEnvironment = ["PCODE_MOBILE_LINK": link]
        app.launch()
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        row.tap()
        let changes = app.buttons["changes"], page = app.staticTexts["page"]
        let next = app.buttons["Next"].firstMatch, previous = app.buttons["Previous"].firstMatch
        func expectPage(_ number: Int, line: UInt = #line) {
            let shown = expectation(for: NSPredicate(format: "label BEGINSWITH %@", "\(number) of "), evaluatedWith: page)
            XCTAssertEqual(XCTWaiter.wait(for: [shown], timeout: 5), .completed, page.label, line: line)
        }
        /// Low enough for a sheet that only covers half the screen.
        func drag(from start: CGFloat, to end: CGFloat) {
            func point(_ x: CGFloat) -> XCUICoordinate { app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0.8)) }
            point(start).press(forDuration: 0.05, thenDragTo: point(end), withVelocity: .fast, thenHoldForDuration: 0)
        }
        XCTAssertTrue(changes.waitForExistence(timeout: 20))
        Thread.sleep(forTimeInterval: 3)
        attach("conversation")
        changes.tap()
        let file = app.buttons["changed file"].firstMatch
        XCTAssertTrue(file.waitForExistence(timeout: 10))
        Thread.sleep(forTimeInterval: 1)
        attach("files")
        file.tap()
        XCTAssertTrue(page.waitForExistence(timeout: 10))
        expectPage(1)
        XCTAssertFalse(previous.isEnabled)
        Thread.sleep(forTimeInterval: 1)
        attach("first diff")
        // Turned faster than it scrolls.
        next.tap()
        next.tap()
        expectPage(3)
        Thread.sleep(forTimeInterval: 1)
        attach("third diff")
        drag(from: 0.3, to: 0.8)
        expectPage(2)
        drag(from: 0.8, to: 0.3)
        expectPage(3)
        for (orientation, name) in [(UIDeviceOrientation.landscapeLeft, "turned"), (.portrait, "turned back")] {
            XCUIDevice.shared.orientation = orientation
            Thread.sleep(forTimeInterval: 2)
            attach(name)
            expectPage(3)
        }
        app.buttons["Done"].firstMatch.tap()

        let button = app.buttons["Attachments"].firstMatch
        if !button.waitForExistence(timeout: 3) {
            app.buttons["chat controls"].tap()
            Thread.sleep(forTimeInterval: 1)
            attach("menu")
            app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Attachments'")).firstMatch.tap()
        } else {
            button.tap()
        }
        XCTAssertTrue(page.waitForExistence(timeout: 10))
        let first = app.navigationBars.containing(.button, identifier: "Done").firstMatch.identifier
        let count = Int(page.label.split(separator: " ").last ?? "") ?? 0
        XCTAssertGreaterThan(count, 3)
        for number in 1...count {
            expectPage(number)
            Thread.sleep(forTimeInterval: 2)
            attach("attachment \(number)")
            if number < count { next.tap() }
        }
        XCTAssertFalse(next.isEnabled)
        drag(from: 0.3, to: 0.8)
        expectPage(count - 1)
        app.buttons["Done"].firstMatch.tap()
        XCTAssertTrue(page.waitForNonExistence(timeout: 5))

        // From the answer itself.
        app.buttons.matching(NSPredicate(format: "label == %@", first)).firstMatch.tap()
        expectPage(1)
    }

    private func attachPhoto() {
        app.buttons["attach"].firstMatch.tap()
        let library = app.buttons["Photo Library"]
        XCTAssertTrue(library.waitForExistence(timeout: 10))
        // A tap while the menu is still opening is lost.
        Thread.sleep(forTimeInterval: 1)
        library.tap()
        let photo = app.images.matching(NSPredicate(format: "identifier == 'PXGGridLayout-Info'")).firstMatch
        XCTAssertTrue(photo.waitForExistence(timeout: 30))
        photo.tap()
        let add = app.navigationBars.buttons.matching(NSPredicate(format: "label IN {'Add', 'Done'}")).firstMatch
        XCTAssertTrue(add.waitForExistence(timeout: 10))
        add.tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Remove '")).firstMatch
            .waitForExistence(timeout: 20))
    }

    private var row: XCUIElement { app.buttons.matching(identifier: "session").firstMatch }

    /// Read-only text views expose the words as their value on some iOS versions.
    private func transcriptText(matching pattern: String) -> XCUIElementQuery {
        app.descendants(matching: .any).matching(
            NSPredicate(format: "label MATCHES %@ OR value MATCHES %@", pattern, pattern))
    }

    private func openPicker() {
        // The models come after the projects, a while after on a server just started.
        XCTAssertTrue(app.buttons["model"].firstMatch.waitForExistence(timeout: 30))
        app.buttons["model"].firstMatch.tap()
        XCTAssertTrue(app.searchFields["Model or provider"].waitForExistence(timeout: 10))
    }

    private func pickHaiku() {
        openPicker()
        pick("claude:claude-haiku-5-5")
    }

    /// Find a model in the open picker by searching, and take it, which closes the picker.
    private func pick(_ model: String) {
        let search = app.searchFields["Model or provider"]
        XCTAssertTrue(search.waitForExistence(timeout: 15))
        search.tap()
        search.typeText(String(model.split(separator: ":")[1]))
        let row = app.buttons[model]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        // The sheet grows as the keyboard comes, and a tap meanwhile lands where the row was.
        var frame = CGRect.null
        while frame != row.frame {
            frame = row.frame
            Thread.sleep(forTimeInterval: 0.7)
        }
        row.tap()
        XCTAssertTrue(search.waitForNonExistence(timeout: 60))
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

    /// Forget the computer it is connected to.
    private func remove() {
        app.buttons["Connection"].tap()
        let computer = app.buttons.matching(identifier: "computer").firstMatch
        XCTAssertTrue(computer.waitForExistence(timeout: 10))
        computer.swipeLeft()
        app.buttons["Remove"].tap()
        if app.buttons["Done"].waitForExistence(timeout: 2) { app.buttons["Done"].tap() }
    }

    private func attach(_ name: String) {
        let picture = XCTAttachment(screenshot: app.screenshot())
        picture.name = name
        picture.lifetime = .keepAlways
        add(picture)
    }
}
