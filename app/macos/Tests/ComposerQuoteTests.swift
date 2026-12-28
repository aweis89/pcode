import AppKit
import Testing
@testable import Pcode

/// "Add to Message": the quotes above the editor and the prompt they are sent in.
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
        let one = ComposerQuote.prompt("why?", about: [quote])
        #expect(one.contains("> START") && one.hasSuffix("END"))
        #expect(one.contains("\n> [… 5010 characters left out …]\n> xxx"))
        // Several share the room, whatever their line count.
        let short = try #require(ComposerQuote(text: String(repeating: "a\n", count: 3_000), origin: .reply))
        let all = ComposerQuote.prompt("why?", about: [quote, short, quote])
        #expect(all.count < 5_000)
        #expect(all.split(separator: "\n").dropFirst().allSatisfy { $0.hasPrefix(">") })
        #expect(ComposerQuote(text: " \n ", origin: .reply) == nil)
    }

    @Test func aSentPromptComesApartIntoItsQuotes() throws {
        let origins: [ComposerQuote.Origin] = [.reply, .prompt, .activity, .mixed]
        for turn in ["", "say “hi”: now", String(repeating: "long ", count: 40)] {
            let quotes = try origins.map {
                try #require(ComposerQuote(text: "one\n\n  > two\nthree", origin: $0, turnPrompt: turn))
            }
            let parts = try #require(QuotedPrompt.parts(of: ComposerQuote.prompt("why?\n\n> mine", about: quotes)))
            guard case .text("why?\n\n> mine") = parts[0] else { Issue.record("\(parts[0])"); return }
            let read = parts.dropFirst().compactMap { part -> ComposerQuote? in
                if case .quote(let quote) = part { quote } else { nil }
            }
            #expect(read.map(\.label) == quotes.map(\.label))
            #expect(read.map(\.text) == quotes.map(\.text))
        }
        // What the user typed is left as it is.
        for typed in ["why?", "> From your reply", "> From me:\n>\n> hi", "a\n> From your earlier reply:\n>\n> b"] {
            #expect(QuotedPrompt.parts(of: typed) == nil, "\(typed)")
        }
    }

    @Test @MainActor func aSentQuoteIsDrawnAboveTheMessageWithASubtleOriginTag() throws {
        let quote = try #require(ComposerQuote(text: "some text\nand more", origin: .reply, turnPrompt: "do it all"))
        let drawn = TranscriptMarkdown.attributedString(
            forHumanPrompt: ComposerQuote.prompt("why?", about: [quote]),
            typography: TypographySnapshot(style: .sansAndMono, size: 14, weight: .regular, codeFamilyAvailable: false),
            theme: .make(background: .black, foreground: .white))
        #expect(drawn.string == "From the reply to: do it all\nsome text\nand more\n\nwhy?")
        func barred(_ text: String) -> Bool {
            let at = (drawn.string as NSString).range(of: text).location
            return drawn.attribute(.pcodeBlockquoteDepth, at: at, effectiveRange: nil) != nil
        }
        #expect(barred("From the reply") && barred("some text") && barred("and more") && !barred("why?"))
        let labelAt = (drawn.string as NSString).range(of: "From the reply").location
        let bodyAt = (drawn.string as NSString).range(of: "some text").location
        let labelColor = try #require(drawn.attribute(.foregroundColor, at: labelAt, effectiveRange: nil) as? NSColor)
        let bodyColor = try #require(drawn.attribute(.foregroundColor, at: bodyAt, effectiveRange: nil) as? NSColor)
        let labelFont = try #require(drawn.attribute(.font, at: labelAt, effectiveRange: nil) as? NSFont)
        let bodyFont = try #require(drawn.attribute(.font, at: bodyAt, effectiveRange: nil) as? NSFont)
        #expect(labelColor.alphaComponent < bodyColor.alphaComponent)
        #expect(labelFont.pointSize < bodyFont.pointSize)
    }

    @Test @MainActor func quotedPromptRendersQuotesAboveTextAndClampsLongQuotes() throws {
        let scroll = TranscriptScrollView(typography: .shared, theme: .make(background: .black, foreground: .white))
        scroll.frame = CGRect(x: 0, y: 0, width: 720, height: 900)
        scroll.layoutSubtreeIfNeeded()
        let doc = scroll.transcriptDocumentView
        defer { withExtendedLifetime(scroll) {} }

        let shortQuote = try #require(ComposerQuote(text: "keep just collapsed edit diffs", origin: .reply))
        let longLines = (1...8).map { "Line \($0) of a longer quoted reply that should clamp." }.joined(separator: "\n")
        let longQuote = try #require(ComposerQuote(text: longLines, origin: .reply, turnPrompt: "clean up quotes"))

        doc.setItems([
            TranscriptItem(id: "short", payload: .prompt(
                label: "", text: ComposerQuote.prompt("yes do this", about: [shortQuote]), isSide: false)),
            TranscriptItem(id: "long", payload: .prompt(
                label: "/btw", text: ComposerQuote.prompt("go with that", about: [longQuote]), isSide: true)),
        ], pinToBottom: true)
        scroll.layoutSubtreeIfNeeded()

        let shortRow = try #require(doc.mountedRow(forItemID: "short") as? PromptRowView)
        #expect(!shortRow.quoteStack.isHidden)
        #expect(shortRow.quoteStack.frame.maxY < shortRow.textView.frame.minY)
        let shortQuoteView = try #require(shortRow.quoteStack.quoteViews.first)
        #expect(!shortQuoteView.isExpandable)
        #expect(shortQuoteView.toggleButton.isHidden)
        #expect(shortQuoteView.labelField.frame.width >= shortQuoteView.labelField.fittingSize.width)

        let longRow = try #require(doc.mountedRow(forItemID: "long") as? PromptRowView)
        #expect(!longRow.promptLabelView.isHidden)
        #expect(longRow.promptLabelView.frame.maxY <= longRow.quoteStack.frame.minY)
        #expect(longRow.quoteStack.frame.maxY < longRow.textView.frame.minY)
        let longQuoteView = try #require(longRow.quoteStack.quoteViews.first)
        #expect(longQuoteView.isExpandable)
        #expect(longQuoteView.isClamped)
        #expect(!longQuoteView.toggleButton.isHidden)
        #expect(longQuoteView.toggleButton.attributedTitle.string == "Show more")
        let clampedHeight = longRow.frame.height

        // Hit-testing through the document view must hand clicks to the toggle button.
        let buttonCenter = doc.superview!.convert(
            longQuoteView.toggleButton.convert(
                CGPoint(x: longQuoteView.toggleButton.bounds.midX, y: longQuoteView.toggleButton.bounds.midY), to: nil),
            from: nil)
        #expect(doc.hitTest(buttonCenter) === longQuoteView.toggleButton)

        longQuoteView.toggleButton.performClick(nil)
        scroll.layoutSubtreeIfNeeded()
        #expect(!longQuoteView.isClamped)
        #expect(longQuoteView.toggleButton.attributedTitle.string == "Show less")
        #expect(longRow.frame.height > clampedHeight + 30)

        longQuoteView.toggleButton.performClick(nil)
        scroll.layoutSubtreeIfNeeded()
        #expect(longQuoteView.isClamped)
        #expect(longQuoteView.toggleButton.attributedTitle.string == "Show more")
        #expect(abs(longRow.frame.height - clampedHeight) < 0.5)

        for style in PromptStyle.cycleOrder {
            doc.promptStyle = style
            scroll.layoutSubtreeIfNeeded()
            let styled = try #require(doc.mountedRow(forItemID: "short") as? PromptRowView)
            #expect(styled.quoteStack.frame.maxY < styled.textView.frame.minY, "\(style)")
        }
    }

    @Test func aShortenedQuoteStaysOneQuoteWhereverItIsCut() throws {
        for width in 90...110 {
            let line = String(repeating: "x", count: width)
            let quote = try #require(ComposerQuote(
                text: Array(repeating: line, count: 80).joined(separator: "\n"), origin: .reply))
            let parts = try #require(QuotedPrompt.parts(of: ComposerQuote.prompt("why?", about: [quote])))
            #expect(parts.count == 2, "\(width)")
            if case .quote(let read) = parts[1] { #expect(!read.text.contains(">"), "\(width)") }
        }
    }

    @Test func onlyWordsForAModelCarryQuotes() {
        let catalog = CommandCatalog()
        for text in ["why?", "/btw why?", "/tmp/shot.png why?"] {
            #expect(ComposerSession.canCarryQuotes(text, catalog: catalog), "\(text)")
        }
        for text in ["!ls", "!", "/btw", "/model"] {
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
        #expect(session.takeDraftForAll() == nil)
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
