import SwiftUI
import Testing
@testable import PcodeMobile

struct MessageQuoteTests {
    @MainActor @Test func onlyTheHighlightedWordsGoInTheDraft() throws {
        let view = UITextView()
        view.text = "📱 Before **here** after"
        var picked: MessageQuote?
        let menu = TranscriptText.Coordinator()
        let range = (view.text as NSString).range(of: "here")
        #expect(menu.textView(view, editMenuForTextIn: range, suggestedActions: []) == nil)
        menu.source = .prompt
        menu.picked = Binding(get: { picked }, set: { picked = $0 })
        let copy = UIAction(title: "Copy") { _ in }
        let actions = try #require(menu.textView(view, editMenuForTextIn: range, suggestedActions: [copy]))
        #expect(actions.children.map(\.title) == ["Add to Message", "Copy"])
        let button = UIButton(primaryAction: try #require(actions.children.first as? UIAction))
        button.sendActions(for: .primaryActionTriggered)
        #expect(picked?.text == "here")
        #expect(picked?.source == .prompt)
        #expect(menu.textView(view, editMenuForTextIn: NSRange(location: 0, length: 0), suggestedActions: []) == nil)
    }

    @MainActor @Test func aQuoteFollowsItsDraftThroughTheOutboxAndEdit() throws {
        let gateway = Gateway()
        let reply = try #require(MessageQuote("\nfirst\n\n  second\n", from: .reply))
        gateway.drafts["a"] = "Why?"
        gateway.addQuote(reply, to: "a")
        gateway.addQuote(try #require(MessageQuote(reply.text, from: .reply)), to: "a")
        gateway.addQuote(reply, to: "b")
        gateway.sendDraft(to: "a")
        let item = try #require(gateway.outgoing(to: "a").first)
        #expect(item.prompt == "Why?\n\n> From your earlier reply:\n>\n> first\n>\n>   second")
        #expect(gateway.quotes["a"] == nil)
        #expect(gateway.quotes["b"] == [reply])
        let other = try #require(MessageQuote("also", from: .activity))
        gateway.addQuote(other, to: "a")
        gateway.edit(item, to: "a")
        #expect(gateway.quotes["a"] == [reply, other])
        #expect(gateway.drafts["a"] == "Why?")
    }

    /// The phone and the Mac draw the same parts, from whichever it was sent.
    @Test func aSentMessageComesApartIntoItsQuotesAndWhatWasTyped() throws {
        let quotes = try [("one\n\n  > two", PromptQuote.Origin.reply), ("three", .activity)].map {
            try #require(MessageQuote($0.0, from: $0.1))
        }
        // Files go below the quotes.
        let sent = SentMessage.compose(MessageQuote.prompt("Why?\n\n> mine", about: quotes), files: ["/tmp/a.pdf"])
        let split = try #require(PromptQuote.split(of: sent))
        #expect(split.text == "Why?\n\n> mine\n\n/tmp/a.pdf")
        #expect(split.quotes.map(\.text) == quotes.map(\.text))
        #expect(split.quotes.map { $0.origin.label(turnPrompt: $0.turnPrompt) }
            == ["From the reply to an earlier message", "From the work on an earlier message"])
        let fromMac = try #require(PromptQuote.split(of: "Go\n\n> From your reply to “Fix it”:\n>\n> ok"))
        #expect(fromMac.quotes == [PromptQuote(text: "ok", origin: .reply, turnPrompt: "Fix it")])
        for typed in ["Why?", "> From me:\n>\n> hi", "a\n> From your earlier reply:\n>\n> b"] {
            #expect(PromptQuote.split(of: typed) == nil, "\(typed)")
        }
    }

    @Test func longSelectionsKeepBothEndsAndStayQuoted() throws {
        #expect(MessageQuote(" \n ", from: .reply) == nil)
        let quote = try #require(MessageQuote("start" + String(repeating: "x", count: 4000) + "end", from: .prompt))
        let prompt = MessageQuote.prompt("Question", about: [quote])
        #expect(prompt.hasPrefix("Question\n\n> From my earlier message:\n>\n> start"))
        #expect(prompt.contains("\n> [… 8 characters left out …]\n> "))
        #expect(prompt.hasSuffix("end"))
    }

    @MainActor @Test func bothHomeScreenItemsHaveRoutes() throws {
        let items = try #require(Bundle.main.object(forInfoDictionaryKey: "UIApplicationShortcutItems") as? [[String: String]])
        let actions = items.compactMap { $0["UIApplicationShortcutItemType"].flatMap(HomeScreenActions.Action.init(rawValue:)) }
        #expect(actions == [.newSession, .search])
    }
}
