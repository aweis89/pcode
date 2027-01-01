import AppKit
import SwiftUI
import Testing
@testable import Pcode

/// Draws the prototypes with the app's own views, for comparing. Goes away with `QuestionLook`.
@MainActor
struct QuestionLookTests {
    private static let folder = URL(fileURLWithPath: "/private/tmp/pcode-question-designs/native")
    private static let tool = AskedQuestion(
        "How should I take the required answer tool forward?", header: "Answer tool", options: [
            .init("Test compliance first", detail: "Build a prototype behind a setting that's off by default. Run the same few tasks on Claude, Codex and Antigravity, then show you how often each complies and what it costs.", recommended: true),
            .init("Build it for every model", detail: "Skip the comparison and turn on the tool and its enforcement everywhere."),
            .init("Only for Antigravity", detail: "That's where most misplaced answers come from, but also the hardest to enforce because it runs its own loop."),
            .init("Hold off", detail: "Use the new display for a week or two and see whether answers still get lost."),
        ])
    private static let audience = AskedQuestion(
        "Who should see the setting?", header: "Setting", options: [.init("Just me", recommended: true), .init("Everyone")])
    private static let ignored = AskedQuestion(
        "What should happen when a model ignores it?", header: "Ignored", options: [.init("Ask once more"), .init("Show it as is")])

    private func card(_ questions: [AskedQuestion], _ prepare: (QuestionDraft) -> Void = { _ in }) -> some View {
        let watcher = NotificationWatcher(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let event = SessionAttention(
            id: UUID().uuidString, sessionID: "s", kind: "question", message: "Pick", questions: questions)
        let draft = watcher.draft(for: event)
        prepare(draft)
        let composer = ComposerSession(
            directory: "/tmp/question-look", resumeSessionID: nil, launchHostID: "cafe0001", existingHostID: "cafe0001")
        return SessionQuestionCard(
            event: event, maxHeight: .infinity, composer: composer, draft: draft, watcher: watcher,
            navigation: InlineQuestions())
    }

    private func draw(_ name: String, dark: Bool, _ look: QuestionLook, _ content: some View) throws {
        let background = dark ? Color(red: 0.118, green: 0.110, blue: 0.102) : Color(red: 0.996, green: 0.976, blue: 0.945)
        let accent = dark ? Color(red: 0.890, green: 0.604, blue: 0.404) : Color(red: 0.647, green: 0.314, blue: 0.110)
        let page = VStack(alignment: .leading, spacing: 14) {
            Text("Replies are landing in the wrong place less often since the new display shipped. A required answer tool would close the rest of the gap, if models follow it.")
                .font(.system(size: 14.5)).lineSpacing(4).fixedSize(horizontal: false, vertical: true)
            content
        }
        .padding(.horizontal, 32).padding(.vertical, 24)
        .frame(width: 720, alignment: .leading)
        .background(background)
        .environment(\.questionLook, look)
        .environment(\.colorScheme, dark ? .dark : .light)
        .environment(\.pcodeSurfaceColors, SurfaceColors(background: background, foreground: .primary, divider: .gray))
        .accentColor(accent)
        let host = NSHostingView(rootView: page)
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        window.setContentSize(host.fittingSize)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        let size = host.bounds.size
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2), bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = size
        host.cacheDisplay(in: host.bounds, to: rep)
        try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        try #require(rep.representation(using: .png, properties: [:]))
            .write(to: Self.folder.appendingPathComponent("\(name)-\(look.rawValue)\(dark ? "-dark" : "").png"))
    }

    @Test(arguments: [QuestionLook.today, .card, .page], [false, true])
    func drawsEachState(look: QuestionLook, dark: Bool) throws {
        try draw("one", dark: dark, look, card([Self.tool]))
        try draw("several-answers", dark: dark, look, card([Self.tool]) { draft in
            draft.switchMode()
            draft.pick(0)
            draft.pick(2)
        })
        try draw("questions", dark: dark, look, card([Self.audience, Self.tool, Self.ignored]) { $0.pick(0) })
        let answer = AnsweredQuestion(header: "Answer tool", question: Self.tool.question, picked: ["Test compliance first"])
        try draw("answered", dark: dark, look, InlineQuestions().history("a", questions: [Self.tool], answers: [answer]))
    }
}
