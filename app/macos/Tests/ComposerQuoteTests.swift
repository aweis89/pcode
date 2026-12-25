import AppKit
import Testing
@testable import Pcode

/// "Ask About This": the quotes above the editor and the prompt they are sent in.
struct ComposerQuoteTests {
    @Test func thePromptLeadsWithTheQuestionAndQuotesEveryOtherLine() throws {
        let quote = try #require(ComposerQuote(
            text: "\nfirst line\n\nuse +high\n", origin: .reply, turnPrompt: "\n Fix the login \nand more"))
        #expect(quote.label == "From the reply to: Fix the login")
        #expect(ComposerQuote.prompt(" why?\n", about: [quote]) == """
            why?

            > From your reply to “Fix the login”:
            >
            > first line
            >
            > use +high
            """)
    }

    @Test func aLongQuoteKeepsBothEnds() throws {
        let text = "START" + String(repeating: "x", count: 9_000) + "END"
        let quote = try #require(ComposerQuote(text: text, origin: .activity))
        #expect(quote.text.hasPrefix("START") && quote.text.hasSuffix("END"))
        #expect(quote.text.contains("[… 5008 characters left out …]"))
        #expect(ComposerQuote(text: " \n ", origin: .reply) == nil)
    }

    @Test func onlyWordsForAModelCarryQuotes() {
        let catalog = CommandCatalog()
        for text in ["why?", "/btw why?", "/tmp/shot.png why?"] {
            #expect(ComposerSession.canCarryQuotes(text, catalog: catalog), "\(text)")
        }
        for text in ["!ls", "/btw", "/model"] {
            #expect(!ComposerSession.canCarryQuotes(text, catalog: catalog), "\(text)")
        }
    }

    @Test @MainActor func sendingTakesTheQuotesAndACommandLeavesThem() throws {
        let dir = NSTemporaryDirectory()
        let session = ComposerSession(directory: dir, resumeSessionID: nil,
                                      launchHostID: "deadbeef", existingHostID: "deadbeef")
        defer { session.stop() }
        let quote = try #require(ComposerQuote(text: "some text", origin: .reply))
        session.addQuote(quote)
        session.addQuote(try #require(ComposerQuote(text: "some text", origin: .reply)))
        #expect(session.quotes == [quote])

        // Nothing typed: the quote waits for a question.
        session.submitCurrentDraft()
        #expect(session.outbox.isEmpty && session.quotes == [quote])

        session.replaceText(with: "!ls")
        session.submitCurrentDraft()
        #expect(session.quotes == [quote])

        session.replaceText(with: "why?")
        session.submitCurrentDraft()
        #expect(session.quotes.isEmpty)
        guard case .submit(let text, _) = try #require(session.outbox.last) else {
            Issue.record("not a prompt")
            return
        }
        #expect(text == "why?\n\n> From your earlier reply:\n>\n> some text")
    }

    @Test @MainActor func theButtonStaysInView() {
        let size = CGSize(width: 100, height: 20)
        let visible = CGRect(x: 0, y: 100, width: 400, height: 300)
        func origin(_ line: CGRect) -> CGPoint { SelectionAskButton.origin(for: size, beside: line, in: visible) }
        #expect(origin(CGRect(x: 200, y: 200, width: 10, height: 16)) == CGPoint(x: 160, y: 222))
        // No room below, and at the right edge.
        #expect(origin(CGRect(x: 390, y: 380, width: 10, height: 16)) == CGPoint(x: 294, y: 354))
    }
}
