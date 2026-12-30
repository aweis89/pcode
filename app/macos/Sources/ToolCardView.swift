import AppKit
import CoreGraphics
import QuartzCore

// MARK: - Running dot

/// A running row's mark: a dot that slowly breathes. The live heading above has the spinner
/// (`LiveHeadingView`), and a second one per call beside it would compete.
final class RunningDotView: NSView {
    private static let animationKey = "pcode.dot.breath"
    static let diameter: CGFloat = 5
    /// The dot's centre, on the chevron's axis, from the glyph box's left edge.
    static let midX: CGFloat = ToolRowHeader.chevronMidX - ToolRowHeader.glyphX
    private let dot = CALayer()
    private var color: NSColor = .pcodeAccent
    private var animationController: RepeatingAnimationController?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        dot.cornerRadius = Self.diameter / 2
        layer?.addSublayer(dot)
        animationController = RepeatingAnimationController(
            layer: dot,
            key: Self.animationKey,
            activeFrameRate: CAFrameRateRange(minimum: 8, maximum: 20, preferred: 15),
            inactiveFrameRate: nil,
            makeAnimation: { _ in
                let breath = CABasicAnimation(keyPath: "opacity")
                breath.fromValue = 1.0
                breath.toValue = 0.4
                breath.duration = 1.2
                breath.autoreverses = true
                breath.repeatCount = .infinity
                breath.isRemovedOnCompletion = false
                breath.timingFunction = Motion.easeInOut
                // Every dot on the page breathes together.
                breath.beginTime = 0
                breath.timeOffset = CACurrentMediaTime().truncatingRemainder(dividingBy: 2.4)
                return breath
            }
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        let controller = animationController
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                controller?.detach()
            }
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        animationController?.attach(to: window)
    }

    override func layout() {
        super.layout()
        placeDot()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColor()
    }

    func startAnimating(color: NSColor) {
        self.color = color
        applyColor()
        placeDot()
        animationController?.setRequested(true)
    }

    func stopAnimating() {
        animationController?.setRequested(false)
    }

    private func placeDot() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let side = Self.diameter
        dot.frame = CGRect(x: Self.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side)
        CATransaction.commit()
    }

    private func applyColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            dot.backgroundColor = color.cgColor
            CATransaction.commit()
        }
    }
}

// MARK: - Tool Card Row (One Quiet Line + Optional Expandable Detail)

final class ToolCardView: NSView, TranscriptRowHosting {
    let itemKind: TranscriptItem.Kind = .tool
    let textView = TextKit2BlockView()
    let glyphView = RowDisclosureGlyph()
    let headerTapButton = DisclosureHeaderButton()
    let modelBadgeView = DelegateModelBadgeView()
    let elapsedLabel = NSTextField(labelWithString: "")
    /// Trailing metadata ahead of the clock (`"j7 · 5 lines"`); a sub-agent shows its
    /// model there instead (`modelBadgeView`).
    let metaLabel = NSTextField(labelWithString: "")
    let copyButton = BlockActionButton(title: "Copy", symbol: "doc.on.doc")
    let inspectButton = NSButton()
    private let bottomCollapseButton = NSButton()
    private let bottomDivider = CALayer()
    let delegateAccentRail = CALayer()
    /// Quiet vertical rail drawn beside an opened shell command's body (`CommandCard`).
    private let commandRail = CALayer()
    /// Shows the lines a long command or output holds back, or hides them again.
    let moreButton = NSButton()
    private var onShowAll: (() -> Void)?
    /// The picture this call showed the agent: small beside the line, larger once expanded.
    let pictures = RowPictures()
    private let cardPicture = CardPicture()
    private var onToggle: (() -> Void)?
    private var onInspect: (() -> Void)?
    private var lastTheme: TranscriptTheme?
    private var lastIsExpanded = false
    private var lastCanExpand = false
    /// What a click on a sub-agent's row does to its card in the split below; `nil` when the
    /// row expands in place like any other.
    private var agentCard: AgentCardLink?
    private var lastHovered = false
    private var currentCall: PeekToolCall?
    private var textToCopy = ""
    private var showsCopy = false
    /// Re-runs the last `configure` (hover changes the text's room; the live clock grew).
    private var relayout: (() -> Void)?
    /// The trailing slot's text while hovered and at rest, when the slot is laid out.
    private var metaTexts: (hovered: String, resting: String?)?
    /// Characters in the live clock as last laid out, and the time `updateLiveElapsed` asked for.
    private var liveClockCharCount = 0
    private var clockNow: Date?
    /// The header's hover highlight and click target (chevron through duration).
    private(set) var hugRect: CGRect = .zero
    /// The header line's hover-only controls, so the pointer can reach them without
    /// leaving the row's hover region.
    private var controlsRect: CGRect = .zero

    var primaryTextView: TextKit2BlockView? { textView }
    var selectableTextLength: Int { textView.textContentStorage.attributedString?.length ?? 0 }
    override var isFlipped: Bool { true }

    private static let bottomCollapseBarHeight: CGFloat = 24
    private static let expandedBottomPad: CGFloat = 8
    /// Right padding of an expanded card's text.
    private static let expandedTrailingPad: CGFloat = 12
    /// Text width a collapsed row keeps before its trailing metadata gives way.
    static let minCollapsedTextWidth: CGFloat = 48

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        delegateAccentRail.isHidden = true
        delegateAccentRail.zPosition = 5
        layer?.addSublayer(delegateAccentRail)
        commandRail.isHidden = true
        commandRail.cornerCurve = .continuous
        commandRail.cornerRadius = 1
        layer?.addSublayer(commandRail)
        addSubview(textView)
        addSubview(glyphView)

        elapsedLabel.isEditable = false
        elapsedLabel.isSelectable = false
        elapsedLabel.drawsBackground = false
        elapsedLabel.isBezeled = false
        elapsedLabel.isHidden = true
        addSubview(elapsedLabel)

        metaLabel.isEditable = false
        metaLabel.isSelectable = false
        metaLabel.drawsBackground = false
        metaLabel.isBezeled = false
        metaLabel.isHidden = true
        addSubview(metaLabel)

        // Above the text, metadata and duration, below the model badge and copy/inspect buttons.
        headerTapButton.target = self
        headerTapButton.action = #selector(togglePressed)
        addSubview(headerTapButton)

        modelBadgeView.forwardingHeaderButton = headerTapButton
        modelBadgeView.isHidden = true
        addSubview(modelBadgeView)

        copyButton.target = self
        copyButton.action = #selector(copyPressed)
        copyButton.isHidden = true
        addSubview(copyButton)
        addSubview(pictures)

        inspectButton.isBordered = false
        inspectButton.title = ""
        inspectButton.imagePosition = .imageOnly
        inspectButton.target = self
        inspectButton.action = #selector(inspectPressed)
        inspectButton.toolTip = "Open in Inspector"
        inspectButton.isHidden = true
        addSubview(inspectButton)

        layer?.addSublayer(bottomDivider)
        bottomDivider.isHidden = true

        bottomCollapseButton.isBordered = false
        bottomCollapseButton.bezelStyle = .inline
        bottomCollapseButton.imagePosition = .imageLeading
        bottomCollapseButton.target = self
        bottomCollapseButton.action = #selector(togglePressed)
        bottomCollapseButton.isHidden = true
        addSubview(bottomCollapseButton)

        moreButton.isBordered = false
        moreButton.target = self
        moreButton.action = #selector(showAllPressed)
        moreButton.isHidden = true
        addSubview(moreButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setSelectedRange(_ range: NSRange?) {
        textView.selectedRange = range
    }

    /// The model's name keeps its tooltip over the text, which runs on beneath it.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = superview.map { convert(point, from: $0) } ?? point
        if !isHidden, let badge = modelBadgeView.hitTest(local) { return badge }
        return super.hitTest(point)
    }

    func setHovered(_ hovered: Bool) {
        guard lastHovered != hovered else { return }
        lastHovered = hovered
        if !lastIsExpanded, onInspect != nil, currentCall?.isDelegate != true { relayout?() }
        updateHoverControls()
        updateMetaLabel()
        if let theme = lastTheme, let call = currentCall {
            glyphView.configure(
                status: Self.glyphStatus(for: call),
                canExpand: lastCanExpand && agentCard == nil,
                isExpanded: lastIsExpanded,
                hovered: hovered,
                theme: theme,
                isDelegate: call.isDelegate,
                animated: true)
        }
        applyLayerColors(animated: true)
    }

    /// Collapsed, only the hugged header and its controls count as the row for hover; an
    /// expanded card is hovered anywhere, so its copy button stays reachable from the body.
    func hoverRegionContains(_ point: CGPoint) -> Bool {
        guard !lastIsExpanded else { return bounds.contains(point) }
        return hugRect.contains(point) || controlsRect.contains(point)
    }

    func resetForTranscriptReuse() {
        lastHovered = false
        relayout = nil
        liveClockCharCount = 0
        clockNow = nil
        textView.layer?.removeAnimation(forKey: "pcode.row.settle")
        setSelectedRange(nil)
        setCurtainRevealProgress(nil)
        primaryTextView?.inkSweepFrontier = nil
        layer?.removeAllAnimations()
        glyphView.reset()
        modelBadgeView.reset()
        elapsedLabel.isHidden = true
        elapsedLabel.stringValue = ""
        metaLabel.isHidden = true
        metaLabel.stringValue = ""
        metaTexts = nil
        copyButton.cancelCopiedFlash()
        copyButton.isHidden = true
        inspectButton.isHidden = true
        headerTapButton.setHoverTint(nil)
        onToggle = nil
        onInspect = nil
        currentCall = nil
        cardPicture.hide()
        pictures.show([], beside: .zero)
        lastIsExpanded = false
        lastCanExpand = false
        agentCard = nil
        showsCopy = false
        textToCopy = ""
        hugRect = .zero
        controlsRect = .zero
        bottomCollapseButton.isHidden = true
        moreButton.isHidden = true
        onShowAll = nil
        bottomDivider.isHidden = true
        delegateAccentRail.removeAllAnimations()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        delegateAccentRail.isHidden = true
        commandRail.isHidden = true
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyLayerColors(animated: false)
    }

    /// Update the live elapsed clock in-place while a command is running (no document
    /// relayout): its width is reserved for the widest clock, so nothing shifts.
    func updateLiveElapsed(now: Date = Date()) {
        guard let call = currentCall, call.isRunning else { return }
        let text = call.liveElapsedText(now: now)
        if (text?.count ?? 0) != liveClockCharCount, let relayout {
            // The clock gained a character (9.9s to 10s, 59m to 1h): widen its slot once.
            clockNow = now
            relayout()
            clockNow = nil
        }
        elapsedLabel.stringValue = text ?? ""
        elapsedLabel.isHidden = text == nil
    }

    /// The text a collapsed row shows after its name: a shell row's purpose and outcome
    /// (`collapsedShellSubject`), any other call's summary.
    static func collapsedSummary(for call: PeekToolCall) -> String {
        call.collapsedSummaryText
    }

    /// A collapsed row's first line. A bare `→ exit N` outcome is left off: the trailing
    /// slot states it (`collapsedExitTag`), so failed rows line their codes up in a column.
    static func collapsedHeadline(for call: PeekToolCall) -> String {
        let summary = collapsedSummary(for: call)
        var line = summary.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? summary
        if !call.isRunning, let code = call.exitCode, code != 0 {
            let outcome = " → exit \(code)"
            if line.hasSuffix(outcome) { line.removeLast(outcome.count) }
        }
        return line
    }

    /// A settled call's non-zero exit (`"exit 2"`) for its collapsed row's trailing slot,
    /// unless the row's text already says so or the job was stopped on purpose.
    static func collapsedExitTag(for call: PeekToolCall) -> String? {
        guard !call.isRunning, !call.isDelegate, let code = call.exitCode, code != 0,
              !call.wasStopped
        else { return nil }
        let tag = "exit \(code)"
        return collapsedHeadline(for: call).contains(tag) ? nil : tag
    }

    /// Everything a row's trailing slot ahead of the clock (`metaLabel`) can show, which is
    /// what it shows while hovered and the width it always keeps, so hovering never
    /// truncates or shifts the row's text: the job id, (collapsed) how many lines expanding
    /// shows, and a non-zero exit. At rest the row shows less (`restingMetaText`).
    static func trailingMetaText(for call: PeekToolCall, isExpanded: Bool) -> String? {
        guard !call.isDelegate else { return nil }
        var parts: [String] = []
        if call.isShellLike, let id = call.jobID { parts.append(id) }
        // A running launch row's output is its "started in the background" result until a
        // stream feeds it; counting those lines would misreport the job's progress.
        let countsLines = !(call.isBackgroundJob && call.isRunning && !call.streamsOutput)
        if !isExpanded, countsLines {
            let count = expandableLineCount(for: call)
            // A summary that already states a line count (`read a.py → lines 1-2 · 2 lines`)
            // gets no second, differently counted one.
            let summaryCountsLines = collapsedSummary(for: call)
                .range(of: #"\b\d+ lines?\b"#, options: .regularExpression) != nil
            if count > 0, !summaryCountsLines {
                parts.append(count == 1 ? "1 line" : "\(count) lines")
            }
        }
        // Last, so it keeps its place beside the clock when hovering reveals the rest.
        if !isExpanded, let exit = collapsedExitTag(for: call) { parts.append(exit) }
        if isExpanded, CommandCard.applies(to: call), !call.isRunning, !call.wasStopped,
           let code = call.exitCode, code != 0 { parts.append("exit \(code)") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// What the trailing slot shows while the row is not hovered: only what is news. A
    /// running job shows its id (what `wait_for_job` and `stop_job` name), a settled row a
    /// non-zero exit, and everything else waits for the pointer.
    static func restingMetaText(for call: PeekToolCall, isExpanded: Bool) -> String? {
        guard !call.isDelegate else { return nil }
        if isExpanded { return trailingMetaText(for: call, isExpanded: true) }
        if call.isRunning { return call.isShellLike ? call.jobID : nil }
        return collapsedExitTag(for: call)
    }

    /// The trailing slot's text. On a row whose glyph reports a failure (`tintsExit`), the
    /// exit code wears the same muted failure tint; a command that ran and exited non-zero
    /// stays plain metadata, as its glyph does.
    static func metaAttributedText(
        _ text: String, tintsExit: Bool, theme: TranscriptTheme
    ) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.alignment = .right
        style.lineBreakMode = .byClipping
        let out = NSMutableAttributedString(string: text, attributes: [
            .font: ToolRowHeader.durationFont,
            .foregroundColor: ToolRowHeader.metaColor(theme),
            .paragraphStyle: style,
        ])
        let ns = text as NSString
        let exit = ns.range(of: #"exit -?\d+$"#, options: .regularExpression)
        if tintsExit, exit.location != NSNotFound {
            out.addAttribute(.foregroundColor, value: theme.toolFailureForeground, range: exit)
        }
        return out
    }

    /// Number of lines in the expandable payload (output if present, otherwise multiline summary).
    /// Excludes a job's trailing `[jN · outcome · elapsed]` status envelope so settled counts
    /// reflect only what the command printed, and prefers the uncapped `outputLineCount` when
    /// live command output was clipped for rendering.
    static func expandableLineCount(for call: PeekToolCall) -> Int {
        if let counted = call.outputLineCount {
            return counted
        }
        if !call.output.isEmpty {
            return outputLineCountMemo.count(id: call.id, output: call.output, isShellLike: call.isShellLike) {
                let body = call.isShellLike ? PeekToolCall.stripJobEnvelope(call.output) : call.output
                return Self.countLines(body)
            }
        }
        let summary = call.summaryText
        if summary.contains("\n") {
            return Self.countLines(summary)
        }
        return 0
    }

    /// Output line counts by call, so the many re-configures of a card whose output has not
    /// changed (hover, clock ticks, sibling rows streaming) skip the envelope regex and the
    /// scan. An entry is reused only while the output is the same string. Entries share the
    /// transcript's output storage; the small cap limits what a closed transcript leaves alive.
    static let outputLineCountMemo = OutputLineCountMemo()

    final class OutputLineCountMemo: @unchecked Sendable {
        static let capacity = 256

        private struct Entry {
            let output: String
            let isShellLike: Bool
            let count: Int
        }

        private let lock = NSLock()
        private var entries: [Int: Entry] = [:]

        func count(id: Int, output: String, isShellLike: Bool, compute: () -> Int) -> Int {
            lock.lock()
            // Equal strings sharing storage compare in O(1); a changed output costs one
            // memcmp, far less than the envelope regex and line scan it saves.
            if let entry = entries[id], entry.isShellLike == isShellLike, entry.output == output {
                lock.unlock()
                return entry.count
            }
            lock.unlock()
            let counted = compute()
            lock.lock()
            if entries.count >= Self.capacity { entries.removeAll(keepingCapacity: true) }
            entries[id] = Entry(output: output, isShellLike: isShellLike, count: counted)
            lock.unlock()
            return counted
        }
    }

    /// Lines in `raw`, ignoring one trailing newline: the number of `"\n"` characters plus one.
    /// Counts UTF-8 bytes without allocating; a CR LF pair is a single `Character` that is not
    /// `"\n"`, so an LF right after a CR is not a break (matching `split(separator: "\n")`).
    static func countLines(_ raw: String) -> Int {
        var s = raw[...]
        if s.last?.isNewline == true {
            s = s.dropLast()
        }
        guard !s.isEmpty else { return 0 }
        var count = 1
        var previous: UInt8 = 0
        for byte in s.utf8 {
            if byte == 0x0A, previous != 0x0D { count += 1 }
            previous = byte
        }
        return count
    }

    /// A sub-agent stays visually active while either it or any of its nested calls is running.
    static func isEffectivelyRunning(_ call: PeekToolCall) -> Bool {
        call.isRunning || (call.isDelegate && (call.nestedSummary?.runningCount ?? 0) > 0)
    }

    private static func isStoppedDelegate(_ call: PeekToolCall) -> Bool {
        guard call.isDelegate else { return false }
        return ["Stopped", "Cancelled", "Canceled", "Did not complete"].contains { outcome in
            call.detail.hasSuffix(" → " + outcome) || call.detail == outcome
        }
    }

    /// Sub-agents and background jobs are the rows a reader follows, so each reports how it
    /// ended with a checkmark or a stop mark. Ordinary tools stay quiet. A non-zero exit
    /// (grep found nothing, a CI watcher saw red) is only worth a look, in the background or
    /// not: the failure tint is for calls that failed to run.
    static func glyphStatus(for call: PeekToolCall) -> RowDisclosureGlyph.Status {
        if call.awaitsAnswer { return .waiting }
        if isEffectivelyRunning(call) { return .running }
        if isStoppedDelegate(call) || call.wasStopped { return .stopped }
        if call.failed { return .failed }
        if call.exitedNonZero { return .attention }
        return call.isDelegate || call.isBackgroundJob ? .succeeded : .none
    }

    /// Spoken status for accessibility.
    static func statusLabel(for call: PeekToolCall) -> String {
        if call.awaitsAnswer { return "Waiting for an answer" }
        if isEffectivelyRunning(call) { return "Running" }
        if isStoppedDelegate(call) || call.wasStopped { return "Stopped" }
        if call.failed { return "Failed" }
        if call.exitedNonZero { return "Exited \(call.exitCode ?? 0)" }
        return call.isDelegate ? "Sub-agent completed" : "Succeeded"
    }

    /// A closed sub-agent row: its task over what it is doing now, then over what it found.
    /// There is always a second line, so nothing below moves as the sub-agent works.
    static func agentRowHeight(_ typography: TypographySnapshot) -> CGFloat {
        ToolRowHeader.height + typography.lineHeight(scale: ToolRowHeader.lineScale) + agentRowGap
    }

    /// Room under the second line, keeping it closer to its own task than to the next row.
    static let agentRowGap: CGFloat = 5

    /// The second line of a sub-agent's closed row.
    static func agentStatusText(for call: PeekToolCall) -> String {
        if call.awaitsAnswer { return "Waiting for an answer" }
        let nested = call.nestedSummary
        if isEffectivelyRunning(call) {
            let ticker = nested?.activeTicker?.prefix { !$0.isNewline } ?? ""
            return ticker.isEmpty ? "Working" : String(ticker)
        }
        if let prompt = call.workerPrompt, prompt.source == "worker" {
            let result = TranscriptEventCard.reportPreview(prompt.body)
            if !result.isEmpty { return result }
        }
        guard let nested, nested.totalCount > 0 else { return statusLabel(for: call) }
        let tools = nested.totalCount == 1 ? "1 tool" : "\(nested.totalCount) tools"
        return nested.failedCount > 0 ? "\(tools) · \(nested.failedCount) failed" : tools
    }

    /// Single source of truth for rendered tool card text (shared by drawing and copy).
    static func attributedText(
        for call: PeekToolCall,
        isExpanded: Bool,
        showsAll: Bool = false,
        typography: TypographySnapshot,
        theme: TranscriptTheme
    ) -> NSAttributedString {
        if isExpanded, CommandCard.applies(to: call) {
            return CommandCard.attributedText(for: call, showsAll: showsAll, typography: typography, theme: theme)
        }
        let out = NSMutableAttributedString()
        let lineHeight = typography.lineHeight(scale: ToolRowHeader.lineScale)
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = lineHeight
        style.maximumLineHeight = lineHeight
        style.lineBreakMode = isExpanded ? .byWordWrapping : .byTruncatingTail

        let summary = call.isJobWait ? call.jobSubjectText : call.summaryText
        let running = Self.isEffectivelyRunning(call)
        // Words that describe the call read in the prose font; what it quotes (the command,
        // a path, output) keeps the code font (`ToolRowHeader`).
        let label = ToolRowHeader.labelFont(typography)
        let font = ToolRowHeader.literalFont(typography)
        let small = typography.codeNSFont(scale: 0.78)
        let primary = ToolRowHeader.primaryColor(theme, running: running)
        let secondary = ToolRowHeader.secondaryColor(theme, running: running)
        let sepAttrs: [NSAttributedString.Key: Any] = [
            .font: label,
            .foregroundColor: ToolRowHeader.separatorColor(theme),
            .paragraphStyle: style,
        ]
        func append(_ string: String, _ font: NSFont, _ color: NSColor) {
            out.append(NSAttributedString(
                string: string,
                attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style]))
        }

        // The task is the subject, not the tool name.
        if call.isDelegate && !isExpanded {
            let title = call.delegateTitle
            append(title.prefix(1).uppercased() + title.dropFirst(),
                   ToolRowHeader.labelFont(typography, weight: .medium),
                   theme.foreground.withAlphaComponent(running ? 0.94 : 0.82))
            append("\n" + agentStatusText(for: call), label,
                   call.awaitsAnswer
                       ? theme.palette.color(.attention)
                       : theme.secondaryForeground.withAlphaComponent(running ? 0.76 : 0.68))
            return out
        }

        let collapsedSummary = Self.collapsedSummary(for: call)
        let rawDisplayName = call.displayName
        let isShellPrompt = rawDisplayName == "$"
        // Keep `"$"` for compact one-line commands; use `"shell"` when expanded (line 1 sits
        // above the command) or when no command text is present yet.
        let displayName = (isShellPrompt && (isExpanded || collapsedSummary.isEmpty))
            ? "shell"
            : rawDisplayName
        let nameFont = ToolRowHeader.nameFont(displayName, typography: typography)
        append(displayName, nameFont, primary)

        let leadSeparator = displayName == "$" ? " " : "  "

        if isExpanded, call.isDelegate, let nested = call.nestedSummary, nested.totalCount > 0 {
            let countLabel = nested.totalCount == 1 ? "1 tool" : "\(nested.totalCount) tools"
            append(" · \(countLabel)", label, secondary)
            if nested.failedCount > 0 {
                append(" · \(nested.failedCount) failed", label, secondary)
            }
        }

        // A shell row that states its purpose shows those words, not the command.
        let describes = call.collapsedSummaryIsDescription
        if isExpanded, !summary.isEmpty {
            append("\n" + summary, call.isDelegate ? label : font, call.isDelegate
                ? theme.foreground.withAlphaComponent(0.84)
                : theme.secondaryForeground.withAlphaComponent(0.85))
        } else if !isExpanded, !collapsedSummary.isEmpty {
            let firstLine = collapsedHeadline(for: call)
            append(leadSeparator, nameFont, secondary)
            // A stated purpose is the row's subject, so it reads a step clearer than a
            // quoted command or a group's counts.
            append(firstLine, describes ? label : font, describes ? primary : secondary)
        }

        // Collapsed, a non-zero exit rides in the trailing slot (`collapsedExitTag`).
        let exitTagCode: Int? = {
            guard isExpanded, !call.isRunning, let code = call.exitCode, code != 0,
                  !call.wasStopped
            else { return nil }
            return summary.contains("exit \(code)") ? nil : code
        }()
        if let code = exitTagCode {
            // Expanded, the tag stays on the header line, before the command.
            let tag = NSAttributedString(
                string: " · exit \(code)",
                attributes: [.font: small, .foregroundColor: secondary, .paragraphStyle: style])
            if !summary.isEmpty {
                let headerEnd = (out.string as NSString).range(of: "\n").location
                out.insert(tag, at: headerEnd == NSNotFound ? out.length : headerEnd)
            } else {
                out.append(tag)
            }
        }

        // The line count and job id ride in the trailing label (`trailingMetaText`).
        // Lazy tool output rendering: only format/append output when expanded.
        if isExpanded {
            if !call.output.isEmpty && call.outputIsMarkdown {
                out.append(NSAttributedString(string: "\n", attributes: [.paragraphStyle: style]))
                out.append(TranscriptMarkdown.attributedString(
                    forProse: call.output, typography: typography, theme: theme, scale: 0.92))
            } else if !call.output.isEmpty {
                append("\n" + call.output, font, theme.foreground.withAlphaComponent(0.84))
            } else if call.isRunning {
                append("\nWaiting for output…", label, theme.secondaryForeground.withAlphaComponent(0.58))
            }
        }
        return out
    }

    func configure(
        call: PeekToolCall,
        isExpanded: Bool,
        attributedText: NSAttributedString,
        width: CGFloat,
        theme: TranscriptTheme,
        selectedRange: NSRange?,
        trailingMeta precomputedMeta: String?? = nil,
        typography: TypographySnapshot? = nil,
        agentCard: AgentCardLink? = nil,
        onToggle: @escaping () -> Void,
        onInspect: (() -> Void)? = nil,
        showsAll: Bool = false,
        onShowAll: (() -> Void)? = nil
    ) -> CGFloat {
        let header = ToolRowHeader.self
        let typography = typography ?? Typography.shared.snapshot
        let isCommand = isExpanded && CommandCard.applies(to: call)
        self.onShowAll = onShowAll
        let agentCard = isExpanded ? nil : agentCard
        let expansionChanged = currentCall?.id == call.id && lastIsExpanded != isExpanded
        let compactDelegate = call.isDelegate && !isExpanded
        // Only the text changes; leave the clock and spinning glyph undisturbed.
        if compactDelegate, !expansionChanged, let previous = currentCall, previous.id == call.id,
           Self.isEffectivelyRunning(previous), Self.isEffectivelyRunning(call) {
            if previous.nestedSummary?.activeTicker != call.nestedSummary?.activeTicker {
                Motion.crossfadeSettle(textView)
            }
        } else {
            textView.layer?.removeAnimation(forKey: "pcode.row.settle")
        }
        self.onToggle = onToggle
        self.onInspect = onInspect
        self.lastTheme = theme
        self.lastIsExpanded = isExpanded
        // The same call going from running to settled: fade between the two looks.
        let settlesInPlace = currentCall.map { $0.id == call.id && Self.isEffectivelyRunning($0) } ?? false
        self.currentCall = call
        if isExpanded {
            self.textToCopy = CommandCard.applies(to: call)
                ? CommandCard.copyText(for: call)
                : (!call.output.isEmpty ? call.output : call.summaryText)
        } else {
            self.textToCopy = ""
        }

        let canExpand = call.canExpand
        lastCanExpand = canExpand
        self.agentCard = agentCard
        showsCopy = isExpanded && !textToCopy.isEmpty
        let running = Self.isEffectivelyRunning(call)
        if settlesInPlace && !running {
            Motion.crossfadeSettle(self)
        }

        // A call held in its running look after it finished shows the time it took.
        let showLiveElapsed = running && call.startedAt != nil && !call.isClockFrozen
        let settledElapsedText: String? = (running && !call.isClockFrozen) ? nil : call.formattedElapsed
        // The live clock's slot fits its current text with every digit as wide as a zero,
        // so it ticks in place; it only re-lays out when the clock gains a character
        // (`updateLiveElapsed`), and never clips (100m0s and beyond).
        let liveClockText = showLiveElapsed ? call.liveElapsedText(now: clockNow ?? Date()) : nil
        liveClockCharCount = liveClockText?.count ?? 0
        let clockText = showLiveElapsed ? liveClockText : settledElapsedText
        // The row's trailing metadata, ahead of the clock: a sub-agent's model, or the job id
        // and line count. `precomputedMeta` is `.some(nil)` for a row known to have none.
        let badgeIdentity: WorkerIdentity? = call.isDelegate ? call.workerIdentity : nil
        // The slot is laid out for all it can show (`metaText`), and shows less at rest.
        let metaText = precomputedMeta ?? Self.trailingMetaText(for: call, isExpanded: isExpanded)
        let restingMeta = Self.restingMetaText(for: call, isExpanded: isExpanded)
        let wantsMeta = badgeIdentity != nil || metaText != nil
        // Beside metadata, a collapsed row's clock takes the standard slot (even before it
        // has a time to show), so stacked rows end their metadata on one edge.
        let durationWidth: CGFloat? = wantsMeta && (!isExpanded || isCommand)
            ? header.clockSlotWidth(clockText)
            : clockText.map(header.durationWidth)
        let copyWidth: CGFloat = showsCopy ? max(64, ceil(copyButton.frame.width)) : 0
        let controlCount = onInspect != nil ? 1 : 0
        let controlsWidth = header.controlsWidth(count: controlCount)
            + (showsCopy && !isCommand ? copyWidth + header.controlGap : 0)

        let picturesWidth = isExpanded || call.picture.isEmpty ? 0 : RowPictures.width(count: 1)
        let textX = header.textX
        let reserveControls = header.reservedControlsWidth(
            controlsWidth, hasTrailing: durationWidth != nil || restingMeta != nil, hovered: lastHovered)
        // Metadata gives way before the row's text does: it narrows (a model name truncates),
        // then falls back to its shorter resting tag (e.g. "exit 2"), then goes, once the text
        // would be left less than `minCollapsedTextWidth`.
        let metaRoom = floor(header.maxTextWidth(
            rowWidth: width - picturesWidth, metaWidth: 0, durationWidth: durationWidth, controlsWidth: reserveControls)
            - Self.minCollapsedTextWidth)
        let badgeWidth: CGFloat? = badgeIdentity.flatMap { identity in
            let intrinsic = DelegateModelBadgeView.intrinsicWidth(for: identity.displayName)
            if isExpanded { return intrinsic }
            return metaRoom >= DelegateModelBadgeView.minimumWidth ? min(intrinsic, metaRoom) : nil
        }
        let resolvedMeta: (hovered: String, resting: String?, width: CGFloat)? = {
            guard badgeIdentity == nil, let metaText else { return nil }
            let fullWidth = header.metaWidth(metaText)
            if isExpanded || fullWidth <= metaRoom {
                return (metaText, restingMeta, fullWidth)
            }
            if let restingMeta {
                let restingWidth = header.metaWidth(restingMeta)
                if restingWidth <= metaRoom {
                    return (restingMeta, restingMeta, restingWidth)
                }
            }
            return nil
        }()
        let metaLabelWidth = resolvedMeta?.width
        let metaWidth = badgeWidth ?? metaLabelWidth
        let maxTextWidth = header.maxTextWidth(
            rowWidth: width - picturesWidth,
            metaWidth: metaWidth,
            durationWidth: durationWidth,
            controlsWidth: reserveControls)
        // A sub-agent's second line runs on under its model and clock.
        let isAgentRow = call.isDelegate && !isExpanded
        let textWidth: CGFloat = if isExpanded {
            max(1, width - textX - Self.expandedTrailingPad)
        } else if isAgentRow {
            header.maxTextWidth(rowWidth: width - picturesWidth, durationWidth: nil, controlsWidth: reserveControls)
        } else {
            maxTextWidth
        }
        let renderedText = isCommand || isAgentRow
            ? CommandCard.withTitleTrailingReserve(
                attributedText,
                reserve: textWidth - maxTextWidth,
                textWidth: textWidth,
                minTitleWidth: Self.minCollapsedTextWidth)
            : attributedText
        let textHeight = textView.configure(attributedText: renderedText, width: textWidth)
        textView.selectedRange = selectedRange
        let lineHeight = textView.lineFrames(limit: 1).frames.first?.height ?? textHeight
        let topPad = header.textY(headerHeight: header.height, lineHeight: lineHeight)
        // Heights follow `topPad`; only the text moves, onto the baseline its neighbours share.
        let textTop = topPad - header.baselineShift(of: textView, typography: typography)
        textView.frame = CGRect(x: textX, y: textTop, width: textWidth, height: textHeight)

        // A command's own line closes it again; its window keeps that line in view.
        let showBottomCollapse = canExpand && isExpanded && !isCommand
        let contentHeight = isAgentRow ? Self.agentRowHeight(typography) : isExpanded
            ? max(header.height, textHeight + topPad + (isCommand
                ? CommandCard.bottomPad + (showsAll ? Self.bottomCollapseBarHeight : 0)
                : Self.expandedBottomPad))
            : max(header.height, textHeight + topPad * 2)
        let pictureHeight = cardPicture.show(
            isExpanded ? call.picture : "", in: self, at: CGPoint(x: textX, y: contentHeight), width: textWidth)
        let totalHeight = contentHeight + pictureHeight + (showBottomCollapse ? Self.bottomCollapseBarHeight : 0)

        glyphView.frame = header.glyphFrame(headerHeight: header.height, typography: typography)
        glyphView.configure(
            status: Self.glyphStatus(for: call),
            canExpand: canExpand && agentCard == nil,
            isExpanded: isExpanded,
            hovered: lastHovered,
            theme: theme,
            isDelegate: call.isDelegate,
            animated: expansionChanged)

        // Only an expanded sub-agent is a container, so only it wears the rail. Collapsed, it
        // is a row like its neighbours and shares their left edge.
        let showRail = call.isDelegate && isExpanded
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        delegateAccentRail.isHidden = !showRail
        if showRail {
            delegateAccentRail.frame = CGRect(x: 0, y: 0, width: 2.5, height: totalHeight)
        }
        CATransaction.commit()

        // An opened command keeps its clock where its closed row had it.
        let pinsTrailing = (!isExpanded || isCommand) && (durationWidth != nil || metaWidth != nil)
        let usedWidth = pinsTrailing ? maxTextWidth : header.usedWidth(of: textView)
        let layout = header.layout(
            usedTextWidth: usedWidth,
            metaWidth: metaWidth,
            durationWidth: durationWidth,
            baseline: header.firstBaseline(of: textView),
            headerHeight: header.height,
            blockWidth: isAgentRow ? textWidth : nil,
            blockMaxY: isAgentRow ? contentHeight - 3 : nil)
        hugRect = layout.hugRect

        // Clicking the hugged header toggles; the rest of the row (and an expanded card's
        // command and output) stays plain selectable text. A drag still selects.
        headerTapButton.isHidden = !canExpand && agentCard == nil
        if !headerTapButton.isHidden {
            headerTapButton.frame = layout.hugRect
            headerTapButton.hitHeight = isExpanded ? max(1, topPad + lineHeight - layout.hugRect.minY - 1) : nil
            headerTapButton.toolTip = nil
            headerTapButton.setAccessibilityLabel(
                "\(agentCard?.clickName ?? (isExpanded ? "Collapse" : "Expand")) \(call.spokenDisplayName), "
                    + Self.statusLabel(for: call))
        }

        if let badgeIdentity, badgeWidth != nil, let metaFrame = layout.metaFrame {
            modelBadgeView.frame = metaFrame
            modelBadgeView.configure(
                identity: badgeIdentity,
                running: running,
                theme: theme)
            modelBadgeView.isHidden = false
        } else {
            modelBadgeView.reset()
        }

        if let resolvedMeta, let metaFrame = layout.metaFrame {
            metaLabel.frame = metaFrame
            metaTexts = (hovered: resolvedMeta.hovered, resting: resolvedMeta.resting)
        } else {
            metaTexts = nil
        }
        updateMetaLabel()

        if let durationFrame = layout.durationFrame, let clockText {
            elapsedLabel.frame = durationFrame
            elapsedLabel.stringValue = clockText
            header.styleDuration(
                elapsedLabel,
                color: running ? header.runningDurationColor(theme) : header.durationColor(theme))
            elapsedLabel.isHidden = false
        } else {
            elapsedLabel.isHidden = true
            elapsedLabel.stringValue = ""
        }

        // Hover-only controls sit right after the highlight: open in inspector, then copy.
        // (An expanded card's header can be wider than the room left; keep them inside.)
        var controlsX = header.controlsStartX(
            layout: layout, rowWidth: width - picturesWidth, controlsWidth: controlsWidth) + picturesWidth
        pictures.show(picturesWidth > 0 ? [call.picture] : [], beside: layout.hugRect)
        var controls = CGRect.zero
        if onInspect != nil {
            let symCfg = NSImage.SymbolConfiguration(pointSize: 10, weight: .medium)
            inspectButton.toolTip = ReadFileReference.isInspectableFileTool(call.name)
                ? "Open file in Inspector"
                : (call.isShellLike ? "Open command in Inspector" : "Open tool in Inspector")
            inspectButton.image = NSImage(systemSymbolName: "sidebar.right",
                                          accessibilityDescription: inspectButton.toolTip)?.withSymbolConfiguration(symCfg)
            inspectButton.contentTintColor = theme.secondaryForeground
            inspectButton.frame = CGRect(
                x: controlsX,
                y: layout.headerMidY - header.controlSize * 0.5,
                width: header.controlSize,
                height: header.controlSize)
            controls = inspectButton.frame
            controlsX = inspectButton.frame.maxX + header.controlGap
        }
        if isCommand {
            layOutCommand(
                width: width, contentHeight: contentHeight, showsAll: showsAll,
                copyWidth: copyWidth, typography: typography, theme: theme)
        } else {
            hideCommandShapes()
        }
        if showsCopy, !isCommand {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                copyButton.applyTheme(foreground: theme.secondaryForeground, background: .clear)
            }
            copyButton.frame = CGRect(
                x: controlsX,
                y: layout.headerMidY - header.controlSize * 0.5,
                width: copyWidth,
                height: header.controlSize)
            controls = controls.isEmpty ? copyButton.frame : controls.union(copyButton.frame)
        }
        controlsRect = layout.controlsHoverRect(controls)
        updateHoverControls()
        // Hovering changes how much room the text gets (above); re-run this layout then.
        relayout = (!isExpanded && controlsWidth > 0) || showLiveElapsed
            ? { [weak self] in
                _ = self?.configure(
                    call: call, isExpanded: isExpanded, attributedText: attributedText, width: width,
                    theme: theme, selectedRange: self?.textView.selectedRange,
                    trailingMeta: .some(metaText), typography: typography,
                    agentCard: agentCard, onToggle: onToggle, onInspect: onInspect,
                    showsAll: showsAll, onShowAll: onShowAll)
            }
            : nil

        bottomCollapseButton.isHidden = !showBottomCollapse
        bottomDivider.isHidden = !showBottomCollapse
        if showBottomCollapse {
            let lineCount = Self.expandableLineCount(for: call)
            let title: String
            if call.isRunning {
                title = lineCount > 1 ? " Collapse (streaming · \(lineCount) lines)" : " Collapse (streaming)"
            } else {
                title = lineCount > 1 ? " Collapse (\(lineCount) lines)" : " Collapse"
            }
            let symCfg = NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold)
            bottomCollapseButton.image = NSImage(systemSymbolName: "chevron.up", accessibilityDescription: "Collapse")?
                .withSymbolConfiguration(symCfg)
            bottomCollapseButton.contentTintColor = theme.secondaryForeground
            bottomCollapseButton.attributedTitle = NSAttributedString(
                string: title,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 11, weight: .medium),
                    .foregroundColor: theme.secondaryForeground,
                ])
            bottomCollapseButton.frame = CGRect(
                x: 8,
                y: contentHeight + 1,
                width: max(1, width - 16),
                height: Self.bottomCollapseBarHeight - 2)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            bottomDivider.frame = CGRect(x: 8, y: contentHeight, width: max(0, width - 16), height: 1)
            CATransaction.commit()
        }

        applyLayerColors(animated: false)
        return totalHeight
    }

    private func hideCommandShapes() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        commandRail.isHidden = true
        CATransaction.commit()
        moreButton.isHidden = true
    }

    /// The part of the laid-out text marked `part`, in this view's coordinates.
    private func commandRect(_ part: CommandCard.Part) -> CGRect? {
        guard let text = textView.textContentStorage.attributedString else { return nil }
        var found: NSRange?
        text.enumerateAttribute(CommandCard.partKey, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            guard value as? String == part.rawValue else { return }
            found = found.map { NSUnionRange($0, range) } ?? range
        }
        return found.flatMap { textView.boundingRect(forUTF16: $0) }?
            .offsetBy(dx: textView.frame.minX, dy: textView.frame.minY)
    }

    /// Place the quiet vertical rail and controls for an opened shell command.
    private func layOutCommand(
        width: CGFloat,
        contentHeight: CGFloat,
        showsAll: Bool,
        copyWidth: CGFloat,
        typography: TypographySnapshot,
        theme: TranscriptTheme
    ) {
        let textX = ToolRowHeader.textX
        let output = commandRect(.output)
        let top = (commandRect(.command) ?? output)?.minY ?? ToolRowHeader.height
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        commandRail.isHidden = false
        commandRail.frame = CGRect(x: textX, y: top + 2, width: 2, height: max(1, contentHeight - top - 6))
        CATransaction.commit()

        effectiveAppearance.performAsCurrentDrawingAppearance {
            copyButton.applyTheme(foreground: theme.secondaryForeground, background: theme.background)
        }
        let size = ToolRowHeader.controlSize
        copyButton.frame = CGRect(
            x: width - copyWidth - 8, y: (output?.minY ?? top) - 2, width: copyWidth, height: size)

        let holdsBack = currentCall.map(CommandCard.hidesText) ?? false
        moreButton.isHidden = !holdsBack || onShowAll == nil
        guard !moreButton.isHidden else { return }
        let font = typography.proseNSFont(scale: 0.78, weight: .medium)
        moreButton.attributedTitle = NSAttributedString(
            string: showsAll ? "Show less" : "Show all",
            attributes: [.font: font, .foregroundColor: theme.linkColor])
        moreButton.sizeToFit()
        if showsAll {
            moreButton.frame.origin = CGPoint(
                x: textX + CommandCard.textIndent,
                y: contentHeight - Self.bottomCollapseBarHeight - 4)
        } else if let output {
            let lineHeight = typography.lineHeight(scale: ToolRowHeader.lineScale) * 0.92
            let offsetY = max(0, round((lineHeight - moreButton.frame.height) * 0.5))
            moreButton.frame.origin = CGPoint(
                x: textX + CommandCard.textIndent + moreButtonOffset(),
                y: output.minY + offsetY)
            // Keep Copy from overlapping "Show all" in very narrow panes.
            if showsCopy, moreButton.frame.maxX + 8 > copyButton.frame.minX {
                copyButton.frame.origin.y = max(top - 2, output.minY + lineHeight)
            }
        } else {
            moreButton.isHidden = true
        }
    }

    /// Where the `41 earlier lines` (or `Long command`) caption ends, for the button that follows it.
    private func moreButtonOffset() -> CGFloat {
        guard let text = textView.textContentStorage.attributedString else { return 0 }
        var outputRange: NSRange?
        text.enumerateAttribute(CommandCard.partKey, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            guard value as? String == CommandCard.Part.output.rawValue else { return }
            outputRange = outputRange.map { NSUnionRange($0, range) } ?? range
        }
        guard let outputRange else { return 0 }
        let line = (text.string as NSString).range(
            of: #"(?m)^(?:\d+ earlier lines?|Long command)$"#,
            options: .regularExpression,
            range: outputRange)
        guard line.location != NSNotFound, let rect = textView.boundingRect(forUTF16: line) else { return 0 }
        return rect.width + 10
    }

    private func updateHoverControls() {
        inspectButton.isHidden = onInspect == nil || !lastHovered
        copyButton.isHidden = !showsCopy || !lastHovered
    }

    /// Show the trailing slot's text for the row's hover state, in the frame `configure` set.
    private func updateMetaLabel() {
        guard let theme = lastTheme, let texts = metaTexts,
              let text = lastHovered ? texts.hovered : texts.resting
        else {
            metaLabel.isHidden = true
            metaLabel.stringValue = ""
            return
        }
        ToolRowHeader.styleDuration(metaLabel, color: ToolRowHeader.metaColor(theme))
        let tintsExit = currentCall.map { Self.glyphStatus(for: $0) == .failed } ?? false
        metaLabel.attributedStringValue = Self.metaAttributedText(text, tintsExit: tintsExit, theme: theme)
        metaLabel.isHidden = false
    }

    private func applyLayerColors(animated: Bool = false) {
        guard let theme = lastTheme else { return }
        let isDelegate = currentCall?.isDelegate == true
        let bgColor: NSColor?
        let borderColor: NSColor?
        let railColor: NSColor?
        if lastIsExpanded {
            if isDelegate {
                let tint = ToolRowHeader.delegateAccent(theme)
                railColor = tint.withAlphaComponent(theme.isDark ? 0.62 : 0.56)
                bgColor = tint.withAlphaComponent(theme.isDark ? 0.07 : 0.05)
                borderColor = tint.withAlphaComponent(theme.isDark ? 0.20 : 0.16)
            } else if let call = currentCall, CommandCard.applies(to: call) {
                // Quiet vertical rail frames the command body (`layOutCommand`).
                railColor = nil
                bgColor = nil
                borderColor = nil
            } else {
                railColor = nil
                bgColor = theme.toolBackground
                borderColor = theme.foreground.withAlphaComponent(theme.isDark ? 0.09 : 0.08)
            }
        } else {
            // A collapsed row is a line of quiet text at rest, running or settled; only the
            // hugged header lights up on hover.
            railColor = nil
            bgColor = nil
            borderColor = nil
        }
        // A sub-agent whose card is open below stays lit, so the row shows what it opened.
        let isLit = agentCard?.isOpen == true || (lastHovered && (lastCanExpand || agentCard != nil))
        headerTapButton.setHoverTint(
            isLit ? ToolRowHeader.hoverColor(theme) : nil,
            cornerRadius: ToolRowHeader.hugCornerRadius,
            maskedCorners: ToolRowHeader.allCorners,
            animated: animated)

        if !modelBadgeView.isHidden {
            modelBadgeView.applyAppearance()
        }

        effectiveAppearance.performAsCurrentDrawingAppearance {
            Motion.runLayerTransaction(animated: animated) {
                layer?.backgroundColor = bgColor?.cgColor
                layer?.cornerRadius = lastIsExpanded && !isDelegate ? 8 : 6
                commandRail.backgroundColor = theme.secondaryForeground.withAlphaComponent(theme.isDark ? 0.18 : 0.22).cgColor
                layer?.borderWidth = borderColor == nil ? 0 : 1
                layer?.borderColor = borderColor?.cgColor
                delegateAccentRail.backgroundColor = railColor?.cgColor
                bottomDivider.backgroundColor = theme.foreground.withAlphaComponent(theme.isDark ? 0.10 : 0.12).cgColor
            }
        }
    }

    @objc private func inspectPressed() {
        onInspect?()
    }

    @objc private func showAllPressed() {
        onShowAll?()
    }

    @objc private func togglePressed() {
        onToggle?()
    }

    @objc private func copyPressed() {
        guard !textToCopy.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(textToCopy, forType: .string)
        copyButton.flashCopied()
    }
}

// MARK: - Tool Group Summary Row (Folded Consecutive Settled Tools & Edits)

final class ToolGroupCardView: NSView, TranscriptRowHosting {
    let itemKind: TranscriptItem.Kind = .toolGroup
    let textView = TextKit2BlockView()
    let glyphView = RowDisclosureGlyph()
    let elapsedLabel = NSTextField(labelWithString: "")
    /// The newest pictures its calls showed the agent.
    let pictures = RowPictures()
    let inspectButton = NSButton()
    let tapButton = DisclosureHeaderButton()
    private var onToggle: (() -> Void)?
    private var onInspect: (() -> Void)?
    private var lastTheme: TranscriptTheme?
    private var lastPayload: ToolGroupPayload?
    private var lastIsExpanded = false
    private var lastHovered = false
    private var lastConfiguredGroupID: String?
    private var lastAbsorbPulse: UInt64 = 0
    private var hasConfigured = false
    /// The summary line's hover highlight and click target (chevron through duration).
    private(set) var hugRect: CGRect = .zero
    private var controlsRect: CGRect = .zero
    /// Re-runs the last `configure` (hovering changes the text's room).
    private var relayout: (() -> Void)?
    /// Set while the live heading draws this row's line, over it (`LiveHeadingView`): the row
    /// keeps only its height, its click and its hover highlight.
    private(set) weak var liveHeading: LiveHeadingModel?

    var primaryTextView: TextKit2BlockView? { textView }
    var selectableTextLength: Int { textView.textContentStorage.attributedString?.length ?? 0 }
    override var isFlipped: Bool { true }

    /// Height of the summary line, collapsed or expanded, settled or live.
    static let rowHeight: CGFloat = ToolRowHeader.height

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true

        addSubview(glyphView)
        addSubview(textView)

        elapsedLabel.isEditable = false
        elapsedLabel.isSelectable = false
        elapsedLabel.drawsBackground = false
        elapsedLabel.isBezeled = false
        elapsedLabel.isHidden = true
        addSubview(elapsedLabel)

        tapButton.target = self
        tapButton.action = #selector(togglePressed)
        addSubview(tapButton)

        inspectButton.isBordered = false
        inspectButton.title = ""
        inspectButton.imagePosition = .imageOnly
        inspectButton.target = self
        inspectButton.action = #selector(inspectPressed)
        inspectButton.isHidden = true
        addSubview(inspectButton)
        addSubview(pictures)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setSelectedRange(_ range: NSRange?) {
        textView.selectedRange = range
    }

    func setHovered(_ hovered: Bool) {
        guard lastHovered != hovered else { return }
        lastHovered = hovered
        liveHeading?.hover(hovered)
        relayout?()
        inspectButton.isHidden = (onInspect == nil) || !hovered
        if let theme = lastTheme, let payload = lastPayload {
            glyphView.configure(
                status: Self.glyphStatus(for: payload),
                canExpand: true,
                isExpanded: payload.isExpanded,
                hovered: hovered,
                theme: theme,
                animated: true)
        }
        applyLayerColors(animated: true)
    }

    func hoverRegionContains(_ point: CGPoint) -> Bool {
        hugRect.contains(point) || controlsRect.contains(point)
    }

    func resetForTranscriptReuse() {
        if lastHovered { liveHeading?.hover(false) }
        liveHeading = nil
        textView.isHidden = false
        glyphView.isHidden = false
        lastHovered = false
        relayout = nil
        lastConfiguredGroupID = nil
        lastAbsorbPulse = 0
        lastPayload = nil
        setSelectedRange(nil)
        setCurtainRevealProgress(nil)
        primaryTextView?.inkSweepFrontier = nil
        layer?.removeAllAnimations()
        glyphView.reset()
        pictures.show([], beside: .zero)
        elapsedLabel.isHidden = true
        elapsedLabel.stringValue = ""
        inspectButton.isHidden = true
        tapButton.setHoverTint(nil)
        onToggle = nil
        onInspect = nil
        lastIsExpanded = false
        hasConfigured = false
        hugRect = .zero
        controlsRect = .zero
    }

    var hasInspectAction: Bool { onInspect != nil }

    func triggerInspect() {
        onInspect?()
    }

    @objc private func inspectPressed() {
        onInspect?()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyLayerColors(animated: false)
    }

    /// Single source of truth for rendered tool group summary text (shared by drawing, copy,
    /// and Find): the capped summary (`ToolGroupPayload.summaryParts`), plus any live
    /// preview rows below it.
    static func attributedText(
        for payload: ToolGroupPayload,
        typography: TypographySnapshot,
        theme: TranscriptTheme
    ) -> NSAttributedString {
        if payload.sectionTitle != nil {
            return ToolRowHeader.sectionHeadingText(
                parts: payload.summaryParts(capped: true).map(\.text), typography: typography, theme: theme)
        }
        let out = NSMutableAttributedString()
        let lineHeight = Self.lineHeight(typography)
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = lineHeight
        style.maximumLineHeight = lineHeight
        style.lineBreakMode = .byTruncatingTail

        // The summary is counts in words, so it reads in the prose font.
        let label = ToolRowHeader.labelFont(typography)
        let sepAttrs: [NSAttributedString.Key: Any] = [
            .font: label,
            .foregroundColor: ToolRowHeader.separatorColor(theme),
            .paragraphStyle: style,
        ]
        let running = payload.runningCount > 0
        for (idx, part) in payload.summaryParts(capped: true).enumerated() {
            if idx > 0 {
                out.append(NSAttributedString(string: " · ", attributes: sepAttrs))
            }
            // A settled group is the quietest row in a stretch: the commands and sub-agents
            // around it are what the reader follows, so its counts never outshine them.
            let color: NSColor
            switch part.role {
            case .head:
                color = running
                    ? ToolRowHeader.primaryColor(theme, running: true)
                    : ToolRowHeader.secondaryColor(theme)
            // The spinner says the group is live; its running count reads as the head does.
            case .running: color = ToolRowHeader.secondaryColor(theme, running: true)
            case .category, .more, .failed: color = ToolRowHeader.secondaryColor(theme)
            }
            out.append(NSAttributedString(
                string: part.text,
                attributes: [.font: label, .foregroundColor: color, .paragraphStyle: style]))
        }
        for entry in payload.windowEntries {
            out.append(NSAttributedString(string: "\n", attributes: sepAttrs))
            appendWindowRow(entry, to: out, typography: typography, style: style, theme: theme)
        }
        return out
    }

    /// The glyph status for a group: running, every call failed, or some failed (muted);
    /// a group that simply succeeded shows just its chevron.
    static func glyphStatus(for payload: ToolGroupPayload) -> RowDisclosureGlyph.Status {
        // A folded section is a heading: its counts say how the commands ended, and its
        // chevron says it opens.
        if payload.sectionTitle != nil { return .none }
        if payload.runningCount > 0 { return .running }
        if payload.failedCount > 0 {
            return payload.succeededCount == 0 ? .failed : .attention
        }
        return .none
    }

    static func statusLabel(for payload: ToolGroupPayload) -> String {
        if let title = payload.sectionTitle {
            return title + (payload.failedCount > 0 ? " completed with failures" : " completed")
        }
        switch glyphStatus(for: payload) {
        case .running, .waiting: return "Tools running"
        case .failed: return "Tools failed"
        case .attention: return "Tools completed with failures"
        case .stopped: return "Tools stopped"
        case .none, .succeeded: return "Tools completed"
        }
    }

    /// A window row's status glyph: running, failed, ran but exited non-zero, or ok.
    /// Tool failures and non-zero exits stay muted so nested calls read calmly.
    static func windowGlyph(for entry: ToolGroupEntry, theme: TranscriptTheme) -> (String, NSColor) {
        if entry.isRunning { return ("◌", theme.palette.color(.running)) }
        if entry.failed { return ("✗", theme.toolFailureForeground) }
        if entry.wasStopped { return ("■", theme.secondaryForeground.withAlphaComponent(0.55)) }
        if entry.exitedNonZero { return ("•", theme.secondaryForeground.withAlphaComponent(0.68)) }
        return ("✓", theme.secondaryForeground.withAlphaComponent(0.55))
    }

    /// One call as a single line: `name summary  duration`. Window rows (and the hover peek)
    /// share one text view, so the duration stays inline here.
    /// `describes` is true when the detail is words about the call (a shell command's stated
    /// purpose) rather than text quoted from it.
    static func entryLine(
        _ entry: ToolGroupEntry
    ) -> (name: String, detail: String, elapsed: String?, describes: Bool) {
        let name: String
        var detail: String
        let elapsed: String?
        let describes: Bool
        switch entry.content {
        case .tool(let call):
            name = call.displayName
            detail = call.collapsedSummaryText
            elapsed = call.formattedElapsed
            describes = call.collapsedSummaryIsDescription
        case .diff(let diff):
            name = diff.displayToolName
            detail = DiffCardView.summaryLine(for: diff)
            if detail.hasPrefix(name) { detail = String(detail.dropFirst(name.count)) }
            elapsed = diff.formattedElapsed
            describes = false
        }
        let oneLine = detail
            .split(whereSeparator: \.isNewline)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        return (name, oneLine, elapsed, describes)
    }

    /// One window row: a status glyph, then the call on a single line. Every row must stay
    /// exactly one line, or the window's fixed height would clip it.
    private static func appendWindowRow(
        _ entry: ToolGroupEntry,
        to out: NSMutableAttributedString,
        typography: TypographySnapshot,
        style: NSParagraphStyle,
        theme: TranscriptTheme
    ) {
        let (glyph, glyphColor) = windowGlyph(for: entry, theme: theme)
        let line = entryLine(entry)
        // The status marks keep the code font's fixed advance, so the names line up.
        let literal = ToolRowHeader.literalFont(typography)
        let label = ToolRowHeader.labelFont(typography)
        let secondary = ToolRowHeader.secondaryColor(theme)
        func append(_ string: String, _ font: NSFont, _ color: NSColor) {
            out.append(NSAttributedString(
                string: string, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style]))
        }
        append("\(glyph) ", literal, glyphColor)
        append(line.name, ToolRowHeader.nameFont(line.name, typography: typography), ToolRowHeader.primaryColor(theme))
        if !line.detail.isEmpty {
            append(" \(line.detail)", line.describes ? label : literal, secondary)
        }
        if let elapsed = line.elapsed {
            append((line.detail.isEmpty ? " " : "") + "  \(elapsed)", label, secondary)
        }
    }

    /// Height of a collapsed nested-call group showing `rowCount` live preview rows
    /// below the summary (`1` while active; settled groups use `rowHeight`).
    static func windowHeight(rowCount: Int, lineHeight: CGFloat) -> CGFloat {
        rowHeight + CGFloat(rowCount) * lineHeight + windowBottomPad
    }

    private static let windowBottomPad: CGFloat = 4

    /// Every line's height, clamped in `attributedText`; the window's fixed height relies on it.
    static func lineHeight(_ typography: TypographySnapshot) -> CGFloat {
        typography.lineHeight(scale: ToolRowHeader.lineScale)
    }

    func configure(
        payload: ToolGroupPayload,
        groupID: String = "",
        attributedText: NSAttributedString,
        width: CGFloat,
        lineHeight: CGFloat,
        theme: TranscriptTheme,
        selectedRange: NSRange?,
        typography: TypographySnapshot? = nil,
        onToggle: @escaping () -> Void,
        onInspect: (() -> Void)? = nil,
        inspectTooltip: String? = nil,
        fadeSummaryOnAbsorb: Bool = false,
        liveHeading: LiveHeadingModel? = nil
    ) -> CGFloat {
        let header = ToolRowHeader.self
        let typography = typography ?? Typography.shared.snapshot
        let wasConfigured = hasConfigured
        let expansionChanged = wasConfigured && (lastIsExpanded != payload.isExpanded)
        let groupIdentity = groupID.isEmpty ? (payload.entries.first?.id ?? "") : groupID
        // A row just folded into this same group: dissolve the row to its new summary over
        // the fold instead of snapping it. On the row's own layer, so the text, the duration
        // and the hover shape that hugs them change together.
        if fadeSummaryOnAbsorb,
           wasConfigured,
           lastConfiguredGroupID == groupIdentity,
           payload.absorbPulse > lastAbsorbPulse,
           !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        {
            layer?.add(Self.summaryFadeTransition(), forKey: Self.summaryFadeKey)
        }

        self.onToggle = onToggle
        self.onInspect = onInspect
        self.lastTheme = theme
        self.lastPayload = payload
        self.lastIsExpanded = payload.isExpanded
        self.lastConfiguredGroupID = groupIdentity
        self.lastAbsorbPulse = payload.absorbPulse
        self.hasConfigured = true

        let wasHeading = self.liveHeading
        self.liveHeading = liveHeading
        let elapsedText = liveHeading == nil ? payload.rowElapsedText : nil
        let durationWidth = elapsedText.map(header.durationWidth)
        let controlsWidth = header.controlsWidth(count: onInspect != nil ? 1 : 0)
        // A finished turn's one line stays plain, and a live one changes too often.
        let seen = payload.isWorkGroup || payload.isExpanded || liveHeading != nil || !payload.windowEntries.isEmpty
            ? [] : RowPictures.newest(in: payload.entries)
        let picturesWidth = RowPictures.width(count: seen.count)
        let textWidth = header.maxTextWidth(
            rowWidth: width - picturesWidth,
            durationWidth: durationWidth,
            controlsWidth: header.reservedControlsWidth(
                controlsWidth, hasTrailing: durationWidth != nil, hovered: lastHovered))
        let measuredHeight = textView.configure(attributedText: attributedText, width: textWidth)
        textView.selectedRange = selectedRange
        let windowRowCount = payload.windowEntries.count
        let totalHeight: CGFloat
        let textHeight: CGFloat
        let textY: CGFloat
        if windowRowCount > 0 {
            // Fixed by row count, never by measured text, so a long call can't resize it.
            totalHeight = Self.windowHeight(rowCount: windowRowCount, lineHeight: lineHeight)
            textHeight = CGFloat(windowRowCount + 1) * lineHeight
            textY = floor((Self.rowHeight - lineHeight) * 0.5)
        } else {
            totalHeight = max(Self.rowHeight, measuredHeight + 4)
            textHeight = measuredHeight
            textY = floor((totalHeight - textHeight) * 0.5)
        }
        // The live heading's spinner has a line of its own above the summary.
        let summaryY = liveHeading == nil ? 0 : LiveHeading.spinnerLineHeight
        textView.frame = CGRect(
            x: header.textX, y: summaryY + textY - header.baselineShift(of: textView, typography: typography),
            width: textWidth, height: textHeight)
        // Controls line up with the summary line, which is the whole row unless windowed.
        let headerHeight = windowRowCount > 0 ? Self.rowHeight : totalHeight

        glyphView.frame = header.glyphFrame(headerHeight: headerHeight, typography: typography)
            .offsetBy(dx: 0, dy: summaryY)
        glyphView.configure(
            status: Self.glyphStatus(for: payload),
            canExpand: true,
            isExpanded: payload.isExpanded,
            hovered: lastHovered,
            theme: theme,
            animated: expansionChanged)
        textView.isHidden = liveHeading != nil
        glyphView.isHidden = liveHeading != nil
        if let liveHeading {
            liveHeading.hover(lastHovered)
        } else if let wasHeading {
            wasHeading.hover(false)
            takeOverLine()
        }

        // A live group's preview rows below the summary are part of the click target too.
        let layout = header.layout(
            usedTextWidth: liveHeading.map { min(textWidth, max(0, $0.contentWidth - header.textX)) }
                ?? (durationWidth == nil ? header.usedWidth(of: textView) : textWidth),
            durationWidth: durationWidth,
            baseline: header.firstBaseline(of: textView),
            headerHeight: headerHeight,
            blockWidth: windowRowCount > 0 ? header.usedWidth(of: textView, lines: windowRowCount + 1) : nil,
            blockMaxY: windowRowCount > 0 ? textY + textHeight : nil)
        hugRect = layout.hugRect.offsetBy(dx: 0, dy: summaryY)
        pictures.show(seen, beside: hugRect)

        if let elapsedText, let frame = layout.durationFrame {
            elapsedLabel.stringValue = elapsedText
            header.styleDuration(elapsedLabel, color: header.durationColor(theme))
            elapsedLabel.isHidden = false
            elapsedLabel.frame = frame
        } else {
            elapsedLabel.isHidden = true
            elapsedLabel.stringValue = ""
        }

        controlsRect = .zero
        if onInspect != nil {
            let symCfg = NSImage.SymbolConfiguration(pointSize: 10, weight: .medium)
            inspectButton.toolTip = inspectTooltip ?? "Show in Activity"
            inspectButton.image = NSImage(systemSymbolName: payload.isNestedGroup ? "rectangle.grid.2x2" : "sidebar.right",
                                          accessibilityDescription: inspectButton.toolTip)?.withSymbolConfiguration(symCfg)
            inspectButton.contentTintColor = theme.secondaryForeground
            inspectButton.frame = CGRect(
                x: header.controlsStartX(
                    layout: layout, rowWidth: width - picturesWidth, controlsWidth: controlsWidth) + picturesWidth,
                y: summaryY + layout.headerMidY - header.controlSize * 0.5,
                width: header.controlSize,
                height: header.controlSize)
            inspectButton.isHidden = !lastHovered
            controlsRect = layout.controlsHoverRect(inspectButton.frame)
        } else {
            inspectButton.isHidden = true
        }

        relayout = onInspect != nil
            ? { [weak self] in
                _ = self?.configure(
                    payload: payload, groupID: groupID, attributedText: attributedText, width: width,
                    lineHeight: lineHeight, theme: theme, selectedRange: self?.textView.selectedRange,
                    typography: typography,
                    onToggle: onToggle, onInspect: onInspect, inspectTooltip: inspectTooltip,
                    liveHeading: liveHeading)
            }
            : nil

        tapButton.frame = hugRect
        tapButton.toolTip = nil
        // The live heading's own row has nothing to open.
        tapButton.isHidden = payload.entries.isEmpty
        if payload.entries.isEmpty { hugRect = .zero }
        let expandLabel: String
        if let title = payload.sectionTitle {
            expandLabel = payload.isExpanded
                ? "Collapse \(title.lowercased())"
                : "Expand \(payload.totalCount) \(title.lowercased()): \(payload.fullSummaryText)"
        } else if payload.isWorkGroup {
            expandLabel = payload.isExpanded
                ? "Collapse work summary"
                : "Expand work summary: \(payload.fullSummaryText)"
        } else {
            expandLabel = payload.isExpanded
                ? "Collapse tool group"
                : "Expand \(payload.totalCount) tool calls: \(payload.fullSummaryText)"
        }
        tapButton.setAccessibilityLabel(expandLabel)

        applyLayerColors(animated: false)
        return summaryY + totalHeight
    }

    /// The heading's line got longer or shorter: its highlight and click target follow.
    func liveHeadingResized() {
        guard let liveHeading, lastPayload?.entries.isEmpty == false else { return }
        if let relayout { return relayout() }
        let end = min(bounds.width, liveHeading.contentWidth + ToolRowHeader.hugTrailingPad)
        hugRect.size.width = max(0, end - hugRect.minX)
        tapButton.frame = hugRect
    }

    /// The heading has moved on: the row's own line comes up once the heading's has gone.
    private func takeOverLine() {
        guard window != nil, !Motion.appKitReduceMotion else { return }
        for view in [textView, glyphView] {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.toValue = 1
            fade.duration = Motion.scaled(0.28)
            fade.beginTime = CACurrentMediaTime() + Motion.scaled(LiveHeadingView.leaveDuration)
            fade.fillMode = .backwards
            view.layer?.add(fade, forKey: "pcode.heading.handover")
        }
    }

    /// A layer keeps any `CATransition` under this key whatever key it was added with.
    private static let summaryFadeKey = kCATransition

    /// The summary's old text dissolving into its new text, in step with the fold.
    static func summaryFadeTransition() -> CATransition {
        let fade = CATransition()
        fade.type = .fade
        fade.duration = Motion.scaled(Motion.foldDuration)
        fade.timingFunction = Motion.easeOutCubic
        return fade
    }

    /// Whether the summary is cross-fading to new text right now.
    var isSummaryFadeInFlight: Bool {
        layer?.animation(forKey: Self.summaryFadeKey) != nil
    }

    private func applyLayerColors(animated: Bool) {
        guard let theme = lastTheme else { return }
        // A group header stays a quiet borderless line whether collapsed or expanded;
        // the chevron and nesting guide mark an open group, and hover lights up the
        // hugged summary.
        tapButton.setHoverTint(
            lastHovered ? ToolRowHeader.hoverColor(theme) : nil,
            cornerRadius: ToolRowHeader.hugCornerRadius,
            maskedCorners: ToolRowHeader.allCorners,
            animated: animated)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            Motion.runLayerTransaction(animated: animated) {
                layer?.backgroundColor = nil
                layer?.cornerRadius = 0
                layer?.borderWidth = 0
                layer?.borderColor = nil
            }
        }
    }

    @objc private func togglePressed() {
        onToggle?()
    }
}
