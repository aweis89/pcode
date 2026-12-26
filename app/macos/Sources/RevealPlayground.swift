import AppKit
import Combine
import QuartzCore
import SwiftUI

// MARK: - Model

/// Debug playground for comparing `RevealEffect`s side by side. Every pane is a real
/// `TranscriptScrollView` fed the same synthetic token stream through the live
/// settle → reveal queue → TextKit 2 draw path, so what you see here is what ships.
@MainActor
final class RevealPlaygroundModel: ObservableObject {
    enum Layout: String, CaseIterable, Identifiable {
        case compare = "Compare all"
        case single = "Single"
        case media = "Media"
        var id: String { rawValue }
    }

    @Published var layout: Layout = .compare
    @Published var singleEffect: RevealEffect = .blurRise
    @Published var params = TranscriptPreferences.shared.revealParams
    /// Tokens per second delivered by the fake model.
    @Published var tokensPerSecond: Double = 60
    /// Deliver tokens in irregular clumps, like a bursty network stream.
    @Published var bursty = false
    /// Multiplier on the reveal queue's sweep speed (live sessions use 1.0).
    @Published var revealSpeed: Double = 0.35
    @Published var sampleIndex = 0
    @Published var dark = true
    @Published private(set) var isStreaming = false
    @Published private(set) var frameStats = "–"

    let frameMeter = RevealFrameMeter()

    var shownPanes: [Pane] {
        switch layout {
        case .compare: RevealEffect.allCases.map { Pane(effect: $0) }
        case .single: [Pane(effect: singleEffect)]
        case .media: [
            Pane(effect: .feather, label: "Now"),
            Pane(effect: .feather, mediaPace: 1, label: "Smoother"),
            Pane(effect: .feather, mediaPace: 3, label: "Quicker"),
        ]
        }
    }

    /// One transcript on screen: a reveal effect, or the way media arrives.
    struct Pane: Hashable, Identifiable {
        let effect: RevealEffect
        var mediaPace: CGFloat?
        var label: String?
        var id: Self { self }
        var title: String { label ?? effect.title }
    }

    /// `media=/a.png,/b.mp4`: what the Media layout shows. Without any, it isn't offered.
    private(set) var mediaFiles: [String] = []

    private struct PaneEntry {
        weak var scrollView: TranscriptScrollView?
        weak var doc: TranscriptDocumentView?
    }

    /// Document views currently on screen, keyed by effect.
    private var panes: [Pane: PaneEntry] = [:]
    private var activeDocs: [TranscriptDocumentView] { panes.values.compactMap(\.doc) }
    private var tokens: [String] = []
    private var nextToken = 0
    private var tokenCredit: Double = 0
    private var burstHoldUntil: CFTimeInterval = 0
    private var lastTick: CFTimeInterval = 0
    private var timer: Timer?
    private var runID = 0
    private var cancellables: Set<AnyCancellable> = []

    init() {
        applyEnvironmentOverrides()
        frameMeter.onReport = { [weak self] text in self?.frameStats = text }
        frameMeter.shouldStayActive = { [weak self] in
            guard let self else { return false }
            return self.isStreaming || self.activeDocs.contains(where: \.reveals.isActive)
        }
        // Push tunables into every pane as they change.
        Publishers.CombineLatest($params, $revealSpeed)
            .sink { [weak self] params, speed in self?.applySettings(params: params, speed: speed) }
            .store(in: &cancellables)
    }

    /// `PCODE_REVEAL_PLAYGROUND="dark=0;speed=0.1;band=96;blur=4;rise=3;tint=0.8;tps=60;sample=1;effect=wordFade"`
    /// presets the controls, so scripted screenshots (which can't click SwiftUI controls) can
    /// cover light mode and slow motion. `effect=` switches to the single-pane layout.
    private func applyEnvironmentOverrides() {
        guard let spec = ProcessInfo.processInfo.environment["PCODE_REVEAL_PLAYGROUND"] else { return }
        for pair in spec.split(separator: ";") {
            let kv = pair.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard kv.count == 2 else { continue }
            let value = kv[1]
            let number = Double(value)
            switch kv[0] {
            case "dark": dark = value != "0" && value != "false"
            case "bursty": bursty = value != "0" && value != "false"
            case "speed": if let number { revealSpeed = number }
            case "tps": if let number { tokensPerSecond = number }
            case "sample":
                if let number {
                    let count = RevealPlaygroundSamples.all.count
                    sampleIndex = min(max(0, Int(number)), max(0, count - 1))
                }
            case "band": if let number { params.featherWidth = CGFloat(number) }
            case "blur": if let number { params.blurRadius = CGFloat(number) }
            case "rise": if let number { params.rise = CGFloat(number) }
            case "tint": if let number { params.tintStrength = CGFloat(number) }
            case "media":
                mediaFiles = value.split(separator: ",").map(String.init)
                layout = .media
            case "decode": if let number { MarkdownImageButton.debugDecodeDelay = number }
            case "effect":
                if let effect = RevealEffect(rawValue: value) {
                    singleEffect = effect
                    layout = .single
                }
            default: break
            }
        }
    }

    func register(_ scrollView: TranscriptScrollView, for pane: Pane) {
        let effect = pane.effect
        let doc = scrollView.transcriptDocumentView
        panes[pane] = PaneEntry(scrollView: scrollView, doc: doc)
        doc.reveals.paceMode = .typed
        doc.reveals.look.appliesToBlocks = true
        doc.reveals.look.effect = effect
        doc.reveals.look.mediaPace = pane.mediaPace
        doc.reveals.look.params = RevealEffectParams.effective(for: effect, tuned: params)
        doc.reveals.speedMultiplier = CGFloat(revealSpeed)
    }

    func unregister(_ doc: TranscriptDocumentView) {
        panes = panes.filter { $0.value.doc != nil && $0.value.doc !== doc }
    }

    func refreshPaneActivity() {
        for entry in panes.values {
            entry.scrollView?.refreshPaneActiveState()
        }
    }

    private func applySettings(params: RevealEffectParams, speed: Double) {
        // Like Settings, the "Feather (current)" pane keeps the shipped values.
        for (pane, entry) in panes {
            guard let doc = entry.doc else { continue }
            doc.reveals.look.params = RevealEffectParams.effective(for: pane.effect, tuned: params)
            doc.reveals.speedMultiplier = CGFloat(speed)
        }
    }

    func restart() {
        stop()
        let docs = activeDocs
        guard !docs.isEmpty else { return }
        refreshPaneActivity()
        frameMeter.setPaused(false)
        runID += 1
        let samples = RevealPlaygroundSamples.all
        let clampedIndex = min(max(0, sampleIndex), samples.count - 1)
        let sample = layout == .media ? RevealPlaygroundSamples.media(mediaFiles) : samples[clampedIndex]
        tokens = Self.tokenize(sample.markdown)
        nextToken = 0
        tokenCredit = 0
        burstHoldUntil = 0
        for doc in docs {
            doc.setItems([], pinToBottom: true)
            doc.beginStreamingTurn(prompt: sample.prompt, forcePin: true)
            doc.beginStreamingMessage(id: "playground-\(runID)")
        }
        isStreaming = true
        lastTick = CACurrentMediaTime()
        let t = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// Play each pane's clip in turn, left first: only one ever plays at a time.
    func playClips() {
        func clips(in view: NSView) -> [MarkdownImageButton] {
            ((view as? MarkdownImageButton).map { [$0] } ?? []) + view.subviews.flatMap(clips)
        }
        let docs = shownPanes.compactMap { panes[$0]?.doc }
        for (index, clip) in docs.flatMap(clips).filter({ $0.kind == .video }).enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 4 * Double(index)) { clip.performClick(nil) }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        isStreaming = false
    }

    private func tick() {
        let now = CACurrentMediaTime()
        let dt = min(0.1, now - lastTick)
        lastTick = now
        var count: Int
        if bursty {
            // Hold, then dump a clump worth the time held (net rate still ~tokensPerSecond).
            guard now >= burstHoldUntil else { return }
            let hold = Double.random(in: 0.15...0.7)
            count = max(1, Int(tokensPerSecond * hold))
            burstHoldUntil = now + hold
        } else {
            tokenCredit += tokensPerSecond * dt
            count = Int(tokenCredit)
            tokenCredit -= Double(count)
        }
        guard count > 0 else { return }
        let end = min(tokens.count, nextToken + count)
        let delta = tokens[nextToken..<end].joined()
        nextToken = end
        for doc in activeDocs {
            doc.appendStreamingDelta(delta)
        }
        if nextToken >= tokens.count {
            for doc in activeDocs {
                doc.finishStreamingMessage()
                doc.finishStreamingTurn(status: .complete)
            }
            stop()
        }
    }

    /// Split into model-like tokens: words with their leading space, punctuation and newlines
    /// on their own, long words chopped into ~4-character pieces.
    static func tokenize(_ text: String) -> [String] {
        var out: [String] = []
        var current = ""
        func flush() {
            guard !current.isEmpty else { return }
            var rest = Substring(current)
            while rest.count > 6 {
                out.append(String(rest.prefix(4)))
                rest = rest.dropFirst(4)
            }
            out.append(String(rest))
            current = ""
        }
        for ch in text {
            if ch == " " {
                flush()
                current = " "
            } else if ch.isNewline || ch.isPunctuation {
                flush()
                out.append(String(ch))
            } else {
                current.append(ch)
            }
        }
        flush()
        return out
    }
}

/// Measures display-link frame intervals for the playground window: average FPS and the
/// worst frame over the last second.
@MainActor
final class RevealFrameMeter: NSObject {
    var onReport: ((String) -> Void)?
    /// Queried at the end of each 1s reporting window; when `false`, the display link pauses so
    /// an idle playground window doesn't spin at 120Hz.
    var shouldStayActive: (() -> Bool)?
    private var link: CADisplayLink?
    private var last: CFTimeInterval = 0
    private var intervals: [CFTimeInterval] = []
    private var windowStart: CFTimeInterval = 0

    func attach(to view: NSView) {
        detach()
        let l = view.displayLink(target: self, selector: #selector(step(_:)))
        l.add(to: .main, forMode: .common)
        link = l
    }

    func detach() {
        link?.invalidate()
        link = nil
        resetSamples()
    }

    func setPaused(_ paused: Bool) {
        if !paused { resetSamples() }
        link?.isPaused = paused
    }

    private func resetSamples() {
        last = 0
        windowStart = 0
        intervals.removeAll(keepingCapacity: true)
    }

    @objc private func step(_ sender: CADisplayLink) {
        let now = sender.timestamp
        defer { last = now }
        guard last > 0 else { windowStart = now; return }
        let dt = now - last
        // Ignore multi-second pauses (window miniaturized, system sleep, display link resumed).
        if dt > 1.0 {
            windowStart = now
            intervals.removeAll(keepingCapacity: true)
            return
        }
        intervals.append(dt)
        guard now - windowStart >= 1 else { return }
        let avg = intervals.reduce(0, +) / Double(max(1, intervals.count))
        let worst = intervals.max() ?? 0
        let budget = sender.targetTimestamp - sender.timestamp
        let missed = intervals.filter { $0 > max(budget, 1.0 / 120.0) * 1.5 }.count
        onReport?(String(format: "%.0f fps · worst %.1f ms · %d long frames/s", 1 / max(avg, 0.0001), worst * 1000, missed))
        intervals.removeAll(keepingCapacity: true)
        windowStart = now
        if let shouldStayActive, !shouldStayActive() {
            setPaused(true)
        }
    }
}

// MARK: - Views

struct RevealPlaygroundView: View {
    @ObservedObject var model: RevealPlaygroundModel

    var body: some View {
        VStack(spacing: 0) {
            controls
                .padding(10)
                .background(.bar)
            Divider()
            panes
        }
        .frame(minWidth: 900, minHeight: 600)
        .onAppear { model.restart() }
        .onDisappear { model.stop() }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 14) {
                Picker("Layout", selection: $model.layout) {
                    ForEach(RevealPlaygroundModel.Layout.allCases.filter { $0 != .media || !model.mediaFiles.isEmpty }) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 200)
                if model.layout == .single {
                    Picker("Effect", selection: $model.singleEffect) {
                        ForEach(RevealEffect.allCases) { Text($0.title).tag($0) }
                    }
                    .frame(width: 200)
                }
                Picker("Sample", selection: $model.sampleIndex) {
                    ForEach(RevealPlaygroundSamples.all.indices, id: \.self) {
                        Text(RevealPlaygroundSamples.all[$0].title).tag($0)
                    }
                }
                .frame(width: 220)
                if model.layout == .media { Button("Play Clips") { model.playClips() } }
                Toggle("Dark", isOn: $model.dark)
                Toggle("Bursty", isOn: $model.bursty)
                Button(model.isStreaming ? "Restart" : "Play") { model.restart() }
                    .keyboardShortcut("r", modifiers: [.command])
                Spacer()
                Text(model.frameStats)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 18) {
                slider("Tokens/s", value: $model.tokensPerSecond, in: 5...400, format: "%.0f")
                slider("Reveal speed", value: $model.revealSpeed, in: 0.05...2, format: "%.2f×")
                slider("Band", value: paramBinding(\.featherWidth), in: 8...240, format: "%.0f pt")
                slider("Blur", value: paramBinding(\.blurRadius), in: 0...10, format: "%.1f")
                slider("Rise", value: paramBinding(\.rise), in: -8...8, format: "%.1f")
                slider("Tint", value: paramBinding(\.tintStrength), in: 0...1, format: "%.2f")
            }
        }
        .controlSize(.small)
    }

    private func slider(_ label: String, value: Binding<Double>, in range: ClosedRange<Double>, format: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(label)  \(String(format: format, value.wrappedValue))")
                .font(.caption)
                .foregroundStyle(.secondary)
            Slider(value: value, in: range)
                .frame(minWidth: 110)
        }
    }

    private func paramBinding(_ key: WritableKeyPath<RevealEffectParams, CGFloat>) -> Binding<Double> {
        Binding(
            get: { Double(model.params[keyPath: key]) },
            set: { model.params[keyPath: key] = CGFloat($0) })
    }

    @ViewBuilder
    private var panes: some View {
        let effects = model.shownPanes
        let columns = model.layout == .media ? effects.count : effects.count > 1 ? 2 : 1
        let rows = stride(from: 0, to: effects.count, by: columns).map { Array(effects[$0..<min($0 + columns, effects.count)]) }
        VStack(spacing: 1) {
            ForEach(rows.indices, id: \.self) { r in
                HStack(spacing: 1) {
                    ForEach(rows[r]) { pane in
                        RevealPlaygroundPane(model: model, pane: pane, dark: model.dark)
                            .background(Color(nsColor: RevealPlaygroundPane.theme(dark: model.dark).background))
                            .overlay(alignment: .topTrailing) {
                                Text(pane.title)
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(.ultraThinMaterial, in: Capsule())
                                    .padding(8)
                            }
                            .id("\(pane)-\(model.dark)")
                    }
                }
            }
        }
        .background(Color.black.opacity(0.3))
        .onChange(of: model.layout) { _, _ in DispatchQueue.main.async { model.restart() } }
        .onChange(of: model.singleEffect) { _, _ in DispatchQueue.main.async { model.restart() } }
        .onChange(of: model.sampleIndex) { _, _ in model.restart() }
        .onChange(of: model.dark) { _, _ in DispatchQueue.main.async { model.restart() } }
    }
}

private struct RevealPlaygroundPane: NSViewRepresentable {
    let model: RevealPlaygroundModel
    let pane: RevealPlaygroundModel.Pane
    let dark: Bool

    static func theme(dark: Bool) -> TranscriptTheme {
        dark
            ? TranscriptTheme.make(
                background: NSColor(srgbRed: 0.11, green: 0.11, blue: 0.125, alpha: 1),
                foreground: NSColor(srgbRed: 0.9, green: 0.9, blue: 0.92, alpha: 1))
            : TranscriptTheme.make(
                background: NSColor(srgbRed: 0.98, green: 0.98, blue: 0.97, alpha: 1),
                foreground: NSColor(srgbRed: 0.12, green: 0.12, blue: 0.13, alpha: 1))
    }

    final class Coordinator {
        let model: RevealPlaygroundModel
        init(model: RevealPlaygroundModel) { self.model = model }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model)
    }

    func makeNSView(context: Context) -> TranscriptScrollView {
        let scrollView = TranscriptScrollView(typography: .shared, theme: Self.theme(dark: dark))
        scrollView.followsRevealEffectPreference = false
        scrollView.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        // Every pane follows the bottom regardless of which one has focus (and keeps revealing
        // when ordered behind other windows during background test launches).
        scrollView.paneActivityProvider = { [weak scrollView] in
            let onScreen = scrollView?.window.map { $0.isVisible && !$0.isMiniaturized } ?? false
            return PaneActivity(isActive: onScreen, isOnScreen: onScreen, isCovered: false)
        }
        model.register(scrollView, for: pane)
        return scrollView
    }

    func updateNSView(_ nsView: TranscriptScrollView, context: Context) {}

    static func dismantleNSView(_ nsView: TranscriptScrollView, coordinator: Coordinator) {
        MainActor.assumeIsolated {
            coordinator.model.unregister(nsView.transcriptDocumentView)
        }
    }
}

// MARK: - Window + menu

@MainActor
final class RevealPlaygroundWindow: NSObject, NSWindowDelegate {
    static let shared = RevealPlaygroundWindow()
    let model = RevealPlaygroundModel()
    private var window: NSWindow?

    private func present(_ window: NSWindow) {
        if ProcessInfo.processInfo.environment["PCODE_BACKGROUND_LAUNCH"] != nil && !NSApp.isActive {
            if model.mediaFiles.isEmpty { window.orderBack(nil) } else { window.orderFrontRegardless() }
        } else {
            window.makeKeyAndOrderFront(nil)
        }
    }

    func show() {
        if let window {
            present(window)
            model.refreshPaneActivity()
            return
        }
        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1400, height: 900),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false)
        w.title = RevealPlaygroundMenu.title
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.contentView = NSHostingView(rootView: RevealPlaygroundView(model: model))
        w.center()
        if let content = w.contentView { model.frameMeter.attach(to: content) }
        window = w
        present(w)
        model.refreshPaneActivity()
    }

    func windowWillClose(_ notification: Notification) {
        model.stop()
        model.frameMeter.detach()
        window?.contentView = nil
        window = nil
    }
}

/// Installs `Text Reveal Playground` in the `Window` menu.
final class RevealPlaygroundMenu: NSObject {
    static let shared = RevealPlaygroundMenu()
    static let title = "Text Reveal Playground"

    func install(in windowMenu: NSMenu) {
        guard !windowMenu.items.contains(where: { $0.action == #selector(open(_:)) }) else { return }
        let item = NSMenuItem(title: Self.title, action: #selector(open(_:)), keyEquivalent: "")
        item.target = self
        windowMenu.addItem(.separator())
        windowMenu.addItem(item)
    }

    @objc private func open(_ sender: Any?) {
        MainActor.assumeIsolated { RevealPlaygroundWindow.shared.show() }
    }
}

// MARK: - Samples

enum RevealPlaygroundSamples {
    struct Sample {
        let title: String
        let prompt: String
        let markdown: String
    }

    static func media(_ files: [String]) -> Sample {
        let lines = [
            "The export page is done. Orders now download as a CSV with one row per line item, and the "
                + "totals match what the customer paid. Here is how it looks:",
            "And here it is running, from opening the app to the finished file:",
        ]
        let body = files.enumerated().map { index, file in
            "\(lines[min(index, lines.count - 1)])\n\n![Preview](<\(file)>)"
        }.joined(separator: "\n\n")
        return Sample(
            title: "Media", prompt: "Build the export page and show me.",
            markdown: body + "\n\nBoth files are saved in the project, and all the tests pass.")
    }

    static let all: [Sample] = [
        Sample(
            title: "Prose answer",
            prompt: "Why does the transcript settle blocks before revealing them?",
            markdown: """
            Short version: **so nothing you are reading ever moves.** A Markdown block can change shape \
            right up until it is finished: a line that starts with `**` might become bold, a list item \
            might grow a second paragraph, and a half-typed word can push the last word of a line onto \
            the next one.

            So the transcript waits until a block can no longer change, lays it out once at its final \
            size, and only then uncovers it. The reveal you see is purely cosmetic: the text is already \
            sitting in its final position, and the animation just decides how much of it to show.

            That split is what makes effects like these cheap. Each one only has to answer a single \
            question for the line under the frontier: given how far the sweep has got, how should this \
            glyph look right now? Everything behind the frontier is plain text again.
            """),
        Sample(
            title: "Mixed Markdown",
            prompt: "Summarize the change and show the key function.",
            markdown: """
            ## What changed

            The reveal effect is now a property of each text block view, so the playground can switch \
            it per pane without touching live sessions. Three things to look for:

            - **Blur + rise** should feel like ink settling, not like a loading shimmer.
            - **Edge tint** should read as a soft glow riding the cursor, and vanish once text settles.
            - **Word fade** trades the continuous sweep for discrete words, see [the WWDC session](https://developer.apple.com/videos/play/wwdc2024/10151/) for the inspiration.

            The hook itself is tiny:

            ```swift
            PCodeRevealEffectRenderer.drawFrontierLine(revealEffect, line)
            ```

            > Only the line the frontier is crossing goes through the renderer; settled lines draw \
            exactly as before.

            Long tokens like `PCodeTranscriptDocumentView.applyRevealEffect(to:)` and URLs such as \
            https://example.com/a/very/long/path/that/keeps/going stress the word splitter.
            """),
        Sample(
            title: "Long fast burst",
            prompt: "Explain the reveal queue speed model in detail.",
            markdown: String(
                repeating: """
                The reveal queue moves at a minimum speed and accelerates when a backlog builds, so a burst \
                of tokens never leaves the sweep far behind the model. Speed never drops mid-reveal, which \
                keeps the motion steady even when the network stutters. \

                """,
                count: 6)),
    ]
}
