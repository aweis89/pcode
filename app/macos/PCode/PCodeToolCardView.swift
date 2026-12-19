import AppKit
import CoreGraphics
import QuartzCore

// MARK: - Native Swift Running Spinner (CoreAnimation GPU Arc)

/// Crisp CoreAnimation spinning arc indicator for running tool calls and live edit
/// previews, in a 12pt box: a ring about as wide as the disclosure chevron it stands in
/// for and stroked about as heavily, so a running row's gutter weighs what a settled one's
/// does. Animates smoothly on the GPU without timers or Kitty spinners.
final class PCodeRunningSpinnerView: NSView {
    private static let animationKey = "pcode.spinner.rotation"
    static let lineWidth: CGFloat = 1.4
    /// Room kept between the ring's centre line and its box, so the stroke never clips.
    static let ringInset: CGFloat = 1.5
    private let spinnerContainer = CALayer()
    private let trackLayer = CAShapeLayer()
    private let arcLayer = CAShapeLayer()
    private var lastAccentColor: NSColor = .controlAccentColor
    private var animationController: PCodeRepeatingAnimationController?
    private var isAnimating = false

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        trackLayer.fillColor = nil
        trackLayer.lineWidth = Self.lineWidth
        arcLayer.fillColor = nil
        arcLayer.lineWidth = Self.lineWidth
        arcLayer.lineCap = .round
        arcLayer.strokeStart = 0
        arcLayer.strokeEnd = 0.68
        spinnerContainer.addSublayer(trackLayer)
        spinnerContainer.addSublayer(arcLayer)
        layer?.addSublayer(spinnerContainer)

        animationController = PCodeRepeatingAnimationController(
            layer: spinnerContainer,
            key: Self.animationKey,
            activeFrameRate: CAFrameRateRange(minimum: 10, maximum: 30, preferred: 30),
            inactiveFrameRate: CAFrameRateRange(minimum: 5, maximum: 10, preferred: 10),
            respectsReduceMotion: true,
            makeAnimation: { _ in
                let spin = CABasicAnimation(keyPath: "transform.rotation.z")
                spin.fromValue = 0
                spin.toValue = Double.pi * 2
                spin.duration = 0.85
                spin.repeatCount = .infinity
                spin.isRemovedOnCompletion = false
                spin.beginTime = 0
                spin.timeOffset = CACurrentMediaTime().truncatingRemainder(dividingBy: 0.85)
                return spin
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
        updateBackingScale()
        animationController?.attach(to: window)
    }

    override func layout() {
        super.layout()
        updatePaths()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateBackingScale()
    }

    private func updateBackingScale() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        spinnerContainer.contentsScale = scale
        trackLayer.contentsScale = scale
        arcLayer.contentsScale = scale
        CATransaction.commit()
    }

    func startAnimating(color: NSColor) {
        lastAccentColor = color
        applyColors()
        updatePaths()
        isAnimating = true
        animationController?.setRequested(true)
    }

    func stopAnimating() {
        isAnimating = false
        animationController?.setRequested(false)
    }

    private func updatePaths() {
        updateBackingScale()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        spinnerContainer.frame = bounds
        let side = min(bounds.width, bounds.height)
        let radius = max(1, side * 0.5 - Self.ringInset)
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let path = CGMutablePath()
        path.addArc(center: center, radius: radius, startAngle: -.pi / 2, endAngle: .pi * 1.5, clockwise: false)
        trackLayer.frame = bounds
        trackLayer.path = path
        arcLayer.frame = bounds
        arcLayer.path = path
        CATransaction.commit()
    }

    private func applyColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            trackLayer.strokeColor = lastAccentColor.withAlphaComponent(0.18).cgColor
            arcLayer.strokeColor = lastAccentColor.cgColor
            CATransaction.commit()
        }
    }
}

// MARK: - Tool Card Row (One Quiet Line + Optional Expandable Detail)

final class PCodeToolCardView: NSView, PCodeTranscriptRowHosting {
    let itemKind: PCodeTranscriptItem.Kind = .tool
    let textView = PCodeTextKit2BlockView()
    let glyphView = PCodeRowDisclosureGlyph()
    let headerTapButton = PCodeDisclosureHeaderButton()
    let modelBadgeView = PCodeDelegateModelBadgeView()
    let elapsedLabel = NSTextField(labelWithString: "")
    /// Trailing metadata ahead of the clock (`"j7 · 5 lines"`); a sub-agent shows its
    /// model there instead (`modelBadgeView`).
    let metaLabel = NSTextField(labelWithString: "")
    let copyButton = PCodeBlockActionButton(title: "Copy", symbol: "doc.on.doc")
    let inspectButton = NSButton()
    private let bottomCollapseButton = NSButton()
    private let bottomDivider = CALayer()
    let delegateAccentRail = CALayer()
    private var onToggle: (() -> Void)?
    private var onInspect: (() -> Void)?
    private var lastTheme: PCodeTranscriptTheme?
    private var lastIsExpanded = false
    private var lastCanExpand = false
    private var lastHovered = false
    private var currentCall: PCodePeekToolCall?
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

    var primaryTextView: PCodeTextKit2BlockView? { textView }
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
        if !lastIsExpanded, onInspect != nil, currentCall?.isDelegate != true { relayout?() }
        updateHoverControls()
        updateMetaLabel()
        if let theme = lastTheme, let call = currentCall {
            glyphView.configure(
                status: Self.glyphStatus(for: call),
                canExpand: lastCanExpand,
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

    var peekAnchorRect: CGRect? {
        guard !lastIsExpanded, lastCanExpand, let call = currentCall, !Self.isEffectivelyRunning(call) else { return nil }
        return hugRect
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
        lastIsExpanded = false
        lastCanExpand = false
        showsCopy = false
        textToCopy = ""
        hugRect = .zero
        controlsRect = .zero
        bottomCollapseButton.isHidden = true
        bottomDivider.isHidden = true
        delegateAccentRail.removeAllAnimations()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        delegateAccentRail.isHidden = true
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
    static func collapsedSummary(for call: PCodePeekToolCall) -> String {
        call.collapsedSummaryText
    }

    /// A collapsed row's first line. A bare `→ exit N` outcome is left off: the trailing
    /// slot states it (`collapsedExitTag`), so failed rows line their codes up in a column.
    static func collapsedHeadline(for call: PCodePeekToolCall) -> String {
        let summary = collapsedSummary(for: call)
        var line = summary.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? summary
        if !call.isRunning, let code = call.exitCode, code != 0 {
            let outcome = " → exit \(code)"
            if line.hasSuffix(outcome) { line.removeLast(outcome.count) }
        }
        return line
    }

    /// A settled call's non-zero exit (`"exit 2"`) for its collapsed row's trailing slot,
    /// unless the row's text already says so.
    static func collapsedExitTag(for call: PCodePeekToolCall) -> String? {
        guard !call.isRunning, !call.isDelegate, let code = call.exitCode, code != 0 else { return nil }
        let tag = "exit \(code)"
        return collapsedHeadline(for: call).contains(tag) ? nil : tag
    }

    /// Everything a row's trailing slot ahead of the clock (`metaLabel`) can show, which is
    /// what it shows while hovered and the width it always keeps, so hovering never
    /// truncates or shifts the row's text: the job id, (collapsed) how many lines expanding
    /// shows, and a non-zero exit. At rest the row shows less (`restingMetaText`).
    static func trailingMetaText(for call: PCodePeekToolCall, isExpanded: Bool) -> String? {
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
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// What the trailing slot shows while the row is not hovered: only what is news. A
    /// running job shows its id (what `wait_for_job` and `stop_job` name), a settled row a
    /// non-zero exit, and everything else waits for the pointer.
    static func restingMetaText(for call: PCodePeekToolCall, isExpanded: Bool) -> String? {
        guard !call.isDelegate else { return nil }
        if isExpanded { return trailingMetaText(for: call, isExpanded: true) }
        if call.isRunning { return call.isShellLike ? call.jobID : nil }
        return collapsedExitTag(for: call)
    }

    /// The trailing slot's text. On a row whose glyph reports a failure (`tintsExit`), the
    /// exit code wears the same muted failure tint; an ordinary tool's non-zero exit stays
    /// plain metadata, as its glyph does.
    static func metaAttributedText(
        _ text: String, tintsExit: Bool, theme: PCodeTranscriptTheme
    ) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.alignment = .right
        style.lineBreakMode = .byClipping
        let out = NSMutableAttributedString(string: text, attributes: [
            .font: PCodeToolRowHeader.durationFont,
            .foregroundColor: PCodeToolRowHeader.metaColor(theme),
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
    static func expandableLineCount(for call: PCodePeekToolCall) -> Int {
        if let counted = call.outputLineCount {
            return counted
        }
        if !call.output.isEmpty {
            return outputLineCountMemo.count(id: call.id, output: call.output, isShellLike: call.isShellLike) {
                let body = call.isShellLike ? PCodePeekToolCall.stripJobEnvelope(call.output) : call.output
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
    static func isEffectivelyRunning(_ call: PCodePeekToolCall) -> Bool {
        call.isRunning || (call.isDelegate && (call.nestedSummary?.runningCount ?? 0) > 0)
    }

    /// The last non-blank line a running shell-like call has printed, bounded for one row;
    /// nil for delegates, background jobs nothing is streaming into (their output is the
    /// launch result, and their height stays a fixed single line), any other call, before
    /// output, or before the call has run long enough to be worth a second line
    /// (`PCodePeekToolCall.showsLiveOutput`).
    static func latestOutputLine(for call: PCodePeekToolCall, now: Date = Date()) -> String? {
        latestOutputLines(for: call, now: now).last
    }

    /// How many of a running command's newest lines its row shows. Enough to follow a build
    /// or a test run without opening the row; a background job keeps its single line.
    static let liveOutputLineLimit = 5
    /// How many closing lines a failed call keeps on its row once settled.
    static let failureOutputLineLimit = 3

    /// The newest lines a running shell-like call has printed (`latestOutputLine` is the
    /// last of them): up to `liveOutputLineLimit`, or one for a background job, whose row
    /// stays a fixed two lines at most.
    static func latestOutputLines(for call: PCodePeekToolCall, now: Date = Date()) -> [String] {
        guard call.isRunning, call.isShellLike, !call.isDelegate,
              !call.isBackgroundJob || call.streamsOutput,
              call.showsLiveOutput(now: now)
        else { return [] }
        return outputTail(call.output, limit: call.isBackgroundJob ? 1 : liveOutputLineLimit)
    }

    /// What a failed call says for itself, shown under its header so the reason is on screen
    /// without opening the row: the closing lines of its output, or its error. Empty for a
    /// call that is not a `PCodePeekToolCall.isConspicuousFailure`.
    static func failureOutputLines(for call: PCodePeekToolCall) -> [String] {
        guard call.isConspicuousFailure else { return [] }
        return outputTail(call.output, limit: failureOutputLineLimit)
    }

    /// The last `limit` lines of `output` worth a glance, each bounded for one row. Blank
    /// lines, the shell's own preamble (direnv loading an `.envrc`) and the host's closing
    /// status line (`[j3 · exit 1 · 2.1s]`) are not the command's output.
    static func outputTail(_ output: String, limit: Int) -> [String] {
        guard limit > 0 else { return [] }
        var lines: [String] = []
        for line in output.split(separator: "\n").reversed() {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.isEmpty || text.hasPrefix("direnv: ") { continue }
            if text.hasPrefix("["), text.hasSuffix("]"), text.contains(" · ") { continue }
            lines.append(text.count > 200 ? String(text.prefix(200)) + "…" : text)
            if lines.count == limit { break }
        }
        return lines.reversed()
    }

    private static func isStoppedDelegate(_ call: PCodePeekToolCall) -> Bool {
        guard call.isDelegate else { return false }
        return ["Stopped", "Cancelled", "Canceled", "Did not complete"].contains { outcome in
            call.detail.hasSuffix(" → " + outcome) || call.detail == outcome
        }
    }

    /// Sub-agents and background jobs are the rows a reader follows, so each reports how it
    /// ended: a checkmark, or a failure for a job that exited non-zero. Ordinary tools stay
    /// quiet, and their non-zero exits (grep found nothing) are only worth a look.
    static func glyphStatus(for call: PCodePeekToolCall) -> PCodeRowDisclosureGlyph.Status {
        if isEffectivelyRunning(call) { return .running }
        if isStoppedDelegate(call) { return .stopped }
        if call.failed { return .failed }
        if call.exitedNonZero { return call.isBackgroundJob ? .failed : .attention }
        return call.isDelegate || call.isBackgroundJob ? .succeeded : .none
    }

    /// Spoken status for accessibility.
    static func statusLabel(for call: PCodePeekToolCall) -> String {
        if isEffectivelyRunning(call) { return "Running" }
        if isStoppedDelegate(call) { return "Stopped" }
        if call.failed { return "Failed" }
        if call.exitedNonZero { return "Exited \(call.exitCode ?? 0)" }
        return call.isDelegate ? "Sub-agent completed" : "Succeeded"
    }

    /// Single source of truth for rendered tool card text (shared by drawing and copy).
    static func attributedText(
        for call: PCodePeekToolCall,
        isExpanded: Bool,
        typography: PCodeTypographySnapshot,
        theme: PCodeTranscriptTheme,
        now: Date = Date()
    ) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let lineHeight = typography.lineHeight(scale: PCodeToolRowHeader.lineScale)
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = lineHeight
        style.maximumLineHeight = lineHeight
        style.lineBreakMode = isExpanded ? .byWordWrapping : .byTruncatingTail

        let summary = call.isJobWait ? call.jobSubjectText : call.summaryText
        let running = Self.isEffectivelyRunning(call)
        // Words that describe the call read in the prose font; what it quotes (the command,
        // a path, output) keeps the code font (`PCodeToolRowHeader`).
        let label = PCodeToolRowHeader.labelFont(typography)
        let font = PCodeToolRowHeader.literalFont(typography)
        let small = typography.codeNSFont(scale: 0.78)
        let primary = PCodeToolRowHeader.primaryColor(theme, running: running)
        let secondary = PCodeToolRowHeader.secondaryColor(theme, running: running)
        let sepAttrs: [NSAttributedString.Key: Any] = [
            .font: label,
            .foregroundColor: PCodeToolRowHeader.separatorColor(theme),
            .paragraphStyle: style,
        ]
        func append(_ string: String, _ font: NSFont, _ color: NSColor) {
            out.append(NSAttributedString(
                string: string,
                attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style]))
        }

        // Sub-agents render as one steady line when collapsed: live ticker while running,
        // nested tool count once settled. The task is the subject, not the tool name.
        if call.isDelegate && !isExpanded {
            append(call.delegateTitle, label, primary)
            if let nested = call.nestedSummary, nested.totalCount > 0 {
                if running {
                    if let ticker = nested.activeTicker, !ticker.isEmpty {
                        out.append(NSAttributedString(string: " · ", attributes: sepAttrs))
                        append(String(ticker.prefix { !$0.isNewline }), label, theme.secondaryForeground.withAlphaComponent(0.78))
                    }
                } else {
                    out.append(NSAttributedString(string: " · ", attributes: sepAttrs))
                    append(nested.totalCount == 1 ? "1 tool" : "\(nested.totalCount) tools", label, secondary)
                    if nested.failedCount > 0 {
                        out.append(NSAttributedString(string: " · ", attributes: sepAttrs))
                        append("\(nested.failedCount) failed", label, secondary)
                    }
                }
            }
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
        let nameFont = PCodeToolRowHeader.nameFont(displayName, typography: typography)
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
            guard isExpanded, !call.isRunning, let code = call.exitCode, code != 0 else { return nil }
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
        let liveLines = isExpanded ? [] : latestOutputLines(for: call, now: now)
        let failureLines = isExpanded ? [] : failureOutputLines(for: call)
        if !liveLines.isEmpty || !failureLines.isEmpty {
            // A running command's newest lines (or a failed call's last ones), on lines of
            // their own so a long command on the header can't push them out of view. A dim
            // connector sits under the `$` and the text starts on the header text's column;
            // the spinner already says live.
            let column = ceil((displayName + leadSeparator as NSString).size(withAttributes: [.font: nameFont]).width)
            let liveStyle = (style.mutableCopy() as? NSMutableParagraphStyle) ?? style
            liveStyle.paragraphSpacingBefore = 2
            liveStyle.tabStops = [NSTextTab(textAlignment: .left, location: column)]
            liveStyle.defaultTabInterval = column
            let laterStyle = (liveStyle.mutableCopy() as? NSMutableParagraphStyle) ?? liveStyle
            laterStyle.paragraphSpacingBefore = 0
            // Quieter than the header they hang under: a glimpse, not the subject. A failure's
            // lines take the failure colour, so the reason reads as part of the verdict.
            let lines = liveLines.isEmpty ? failureLines : liveLines
            let lineColor = liveLines.isEmpty
                ? theme.toolFailureForeground
                : theme.secondaryForeground.withAlphaComponent(0.78)
            for (index, line) in lines.enumerated() {
                let lineStyle = index == 0 ? liveStyle : laterStyle
                out.append(NSAttributedString(string: "\n", attributes: [.paragraphStyle: style]))
                out.append(NSAttributedString(
                    string: (index == lines.count - 1 ? "╰" : "│") + "\t",
                    attributes: [
                        .font: font,
                        .foregroundColor: PCodeToolRowHeader.separatorColor(theme),
                        .paragraphStyle: lineStyle,
                    ]))
                out.append(NSAttributedString(
                    string: line,
                    attributes: [.font: font, .foregroundColor: lineColor, .paragraphStyle: lineStyle]))
            }
        }

        // Lazy tool output rendering: only format/append output when expanded.
        if isExpanded {
            if !call.output.isEmpty && call.isDelegate {
                // A sub-agent's report is Markdown written for a reader, not tool output.
                out.append(NSAttributedString(string: "\n", attributes: [.paragraphStyle: style]))
                out.append(PCodeTranscriptMarkdown.attributedString(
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
        call: PCodePeekToolCall,
        isExpanded: Bool,
        attributedText: NSAttributedString,
        width: CGFloat,
        theme: PCodeTranscriptTheme,
        selectedRange: NSRange?,
        trailingMeta precomputedMeta: String?? = nil,
        typography: PCodeTypographySnapshot? = nil,
        onToggle: @escaping () -> Void,
        onInspect: (() -> Void)? = nil
    ) -> CGFloat {
        let header = PCodeToolRowHeader.self
        let typography = typography ?? PCodeTypography.shared.snapshot
        let expansionChanged = currentCall?.id == call.id && lastIsExpanded != isExpanded
        let compactDelegate = call.isDelegate && !isExpanded
        // Only the text changes; leave the clock and spinning glyph undisturbed.
        if compactDelegate, !expansionChanged, let previous = currentCall, previous.id == call.id,
           Self.isEffectivelyRunning(previous), Self.isEffectivelyRunning(call) {
            if previous.nestedSummary?.activeTicker != call.nestedSummary?.activeTicker {
                PCodeMotion.crossfadeSettle(textView)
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
        self.textToCopy = !call.output.isEmpty ? call.output : call.summaryText

        let canExpand = call.canExpand
        lastCanExpand = canExpand
        showsCopy = isExpanded && !textToCopy.isEmpty
        let running = Self.isEffectivelyRunning(call)
        if settlesInPlace && !running {
            PCodeMotion.crossfadeSettle(self)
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
        let badgeIdentity: PCodeWorkerIdentity? = call.isDelegate ? call.workerIdentity : nil
        // The slot is laid out for all it can show (`metaText`), and shows less at rest.
        let metaText = precomputedMeta ?? Self.trailingMetaText(for: call, isExpanded: isExpanded)
        let restingMeta = Self.restingMetaText(for: call, isExpanded: isExpanded)
        let wantsMeta = badgeIdentity != nil || metaText != nil
        // Beside metadata, a collapsed row's clock takes the standard slot (even before it
        // has a time to show), so stacked rows end their metadata on one edge.
        let durationWidth: CGFloat? = wantsMeta && !isExpanded
            ? header.clockSlotWidth(clockText)
            : clockText.map(header.durationWidth)
        let copyWidth: CGFloat = showsCopy ? max(64, ceil(copyButton.frame.width)) : 0
        let controlCount = onInspect != nil ? 1 : 0
        let controlsWidth = header.controlsWidth(count: controlCount)
            + (showsCopy ? copyWidth + header.controlGap : 0)

        let textX = header.textX
        // Reserve controls on rows with a visible clock or resting metadata so hovering never moves either.
        let reserveControls: CGFloat = (lastHovered || durationWidth != nil || restingMeta != nil) ? controlsWidth : 0
        // Metadata gives way before the row's text does: it narrows (a model name truncates),
        // then falls back to its shorter resting tag (e.g. "exit 2"), then goes, once the text
        // would be left less than `minCollapsedTextWidth`.
        let metaRoom = floor(header.maxTextWidth(
            rowWidth: width, metaWidth: 0, durationWidth: durationWidth, controlsWidth: reserveControls)
            - Self.minCollapsedTextWidth)
        let badgeWidth: CGFloat? = badgeIdentity.flatMap { identity in
            let intrinsic = PCodeDelegateModelBadgeView.intrinsicWidth(for: identity.shortName)
            if isExpanded { return intrinsic }
            return metaRoom >= PCodeDelegateModelBadgeView.minimumWidth ? min(intrinsic, metaRoom) : nil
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
            rowWidth: width,
            metaWidth: metaWidth,
            durationWidth: durationWidth,
            controlsWidth: reserveControls)
        let textWidth = isExpanded ? max(1, width - textX - Self.expandedTrailingPad) : maxTextWidth
        let textHeight = textView.configure(attributedText: attributedText, width: textWidth)
        textView.selectedRange = selectedRange
        let lineHeight = textView.lineFrames(limit: 1).frames.first?.height ?? textHeight
        let topPad = header.textY(headerHeight: header.height, lineHeight: lineHeight)
        // Heights follow `topPad`; only the text moves, onto the baseline its neighbours share.
        let textTop = topPad - header.baselineShift(of: textView, typography: typography)
        textView.frame = CGRect(x: textX, y: textTop, width: textWidth, height: textHeight)

        let showBottomCollapse = canExpand && isExpanded
        let contentHeight = isExpanded
            ? max(header.height, textHeight + topPad + Self.expandedBottomPad)
            : max(header.height, textHeight + topPad * 2)
        let totalHeight = contentHeight + (showBottomCollapse ? Self.bottomCollapseBarHeight : 0)

        glyphView.frame = header.glyphFrame(headerHeight: header.height, typography: typography)
        glyphView.configure(
            status: Self.glyphStatus(for: call),
            canExpand: canExpand,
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

        let pinsTrailing = !isExpanded && (durationWidth != nil || metaWidth != nil)
        let usedWidth = pinsTrailing ? textWidth : header.usedWidth(of: textView)
        // The header and the output lines under it (`latestOutputLines`, `failureOutputLines`).
        let visibleLines = isExpanded
            ? 1
            : textView.lineFrames(limit: 1 + Self.liveOutputLineLimit).frames.count
        let layout = header.layout(
            usedTextWidth: usedWidth,
            metaWidth: metaWidth,
            durationWidth: durationWidth,
            baseline: header.firstBaseline(of: textView),
            headerHeight: header.height,
            blockWidth: visibleLines > 1 ? header.usedWidth(of: textView, lines: visibleLines) : nil,
            blockMaxY: visibleLines > 1 ? textView.frame.minY + textHeight : nil)
        hugRect = layout.hugRect

        // Clicking the hugged header toggles; the rest of the row (and an expanded card's
        // command and output) stays plain selectable text. A drag still selects.
        headerTapButton.isHidden = !canExpand
        if canExpand {
            headerTapButton.frame = layout.hugRect
            headerTapButton.hitHeight = isExpanded ? max(1, topPad + lineHeight - layout.hugRect.minY - 1) : nil
            headerTapButton.toolTip = nil
            headerTapButton.setAccessibilityLabel(
                "\(isExpanded ? "Collapse" : "Expand") \(call.spokenDisplayName), \(Self.statusLabel(for: call))")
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
        var controlsX = header.controlsStartX(layout: layout, rowWidth: width, controlsWidth: controlsWidth)
        var controls = CGRect.zero
        if onInspect != nil {
            let symCfg = NSImage.SymbolConfiguration(pointSize: 10, weight: .medium)
            inspectButton.toolTip = call.isDelegate
                ? "Focus in Sub-agent Overview"
                : (PCodeReadFileReference.isInspectableFileTool(call.name)
                    ? "Open file in Inspector"
                    : (call.isShellLike ? "Open command in Inspector" : "Open tool in Inspector"))
            inspectButton.image = NSImage(systemSymbolName: call.isDelegate ? "viewfinder" : "sidebar.right",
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
        if showsCopy {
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
                    onToggle: onToggle, onInspect: onInspect)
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
        PCodeToolRowHeader.styleDuration(metaLabel, color: PCodeToolRowHeader.metaColor(theme))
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
                let tint = PCodeToolRowHeader.delegateAccent(theme)
                railColor = tint.withAlphaComponent(theme.isDark ? 0.62 : 0.56)
                bgColor = tint.withAlphaComponent(theme.isDark ? 0.07 : 0.05)
                borderColor = tint.withAlphaComponent(theme.isDark ? 0.20 : 0.16)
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
        headerTapButton.setHoverTint(
            lastHovered && lastCanExpand ? PCodeToolRowHeader.hoverColor(theme) : nil,
            cornerRadius: PCodeToolRowHeader.hugCornerRadius,
            maskedCorners: PCodeToolRowHeader.allCorners,
            animated: animated)

        if !modelBadgeView.isHidden {
            modelBadgeView.applyAppearance()
        }

        effectiveAppearance.performAsCurrentDrawingAppearance {
            PCodeMotion.runLayerTransaction(animated: animated) {
                layer?.backgroundColor = bgColor?.cgColor
                layer?.cornerRadius = 6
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

/// Invisible hit target over a disclosure row's header: a click without a drag toggles
/// the row, as native disclosure rows do; the second click of a double-click doesn't
/// toggle it again, and a click on a link opens the link instead. Mouse events are forwarded to the transcript
/// document view, so a drag that starts on the header still makes a model-owned text
/// selection, and right-clicks get the transcript's context menu. Without a document
/// view (standalone or in tests) it behaves as a plain button. Being an `NSButton` keeps
/// it in the document view's hit-test pass-through list and gives it a button role and
/// press action for accessibility.
final class PCodeDisclosureHeaderButton: NSButton {
    /// Movement (in points) beyond which a press counts as a drag rather than a click.
    static let clickSlop: CGFloat = 3

    private var mouseDownLocation: NSPoint?
    private var isDragging = false
    private var isMultiClick = false
    /// The document view that took this press's mouseDown. Held for the whole gesture so a
    /// row unmounted mid-press still finishes the document's drag state on mouseUp.
    private weak var gestureDocument: PCodeTranscriptDocumentView?
    /// When set, only the top `hitHeight` points take clicks; the rest of the frame (still
    /// tinted on hover) passes clicks through to the text below.
    var hitHeight: CGFloat?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        title = ""
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private var transcriptDocumentView: PCodeTranscriptDocumentView? {
        var ancestor = superview
        while let current = ancestor {
            if let doc = current as? PCodeTranscriptDocumentView { return doc }
            ancestor = current.superview
        }
        return nil
    }

    /// The link under `point` (in this button's coordinates) in the enclosing row's text,
    /// using the same lookup the document view uses to open links on click.
    func linkURL(at point: NSPoint) -> URL? {
        var ancestor = superview
        while let current = ancestor {
            if let row = current as? PCodeTranscriptRowHosting {
                return row.linkURL(at: row.convert(point, from: self))
            }
            ancestor = current.superview
        }
        return nil
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        guard hit === self, let hitHeight else { return hit }
        let local = convert(point, from: superview)
        let fromTop = isFlipped ? local.y : bounds.height - local.y
        return fromTop <= hitHeight ? self : nil
    }

    /// Whether a press from `start` to `end` with `clickCount` is a toggle click.
    static func isToggleClick(from start: NSPoint, to end: NSPoint, clickCount: Int) -> Bool {
        clickCount <= 1 && hypot(end.x - start.x, end.y - start.y) <= clickSlop
    }

    /// Subtle header highlight; `nil` clears it.
    func setHoverTint(
        _ color: NSColor?,
        cornerRadius: CGFloat = 6,
        maskedCorners: CACornerMask = [],
        animated: Bool = false
    ) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            PCodeMotion.runLayerTransaction(animated: animated) {
                layer?.backgroundColor = color?.cgColor
                layer?.cornerRadius = cornerRadius
                layer?.maskedCorners = maskedCorners
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        gestureDocument = transcriptDocumentView
        guard let doc = gestureDocument else {
            super.mouseDown(with: event)
            return
        }
        mouseDownLocation = event.locationInWindow
        isDragging = false
        isMultiClick = event.clickCount > 1
        doc.mouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let doc = gestureDocument else {
            if mouseDownLocation == nil { super.mouseDragged(with: event) }
            return
        }
        if !isDragging, let start = mouseDownLocation,
           !Self.isToggleClick(from: start, to: event.locationInWindow, clickCount: 1) {
            isDragging = true
        }
        // Small jitter inside the slop is still a click: don't let it start a selection.
        if isDragging {
            doc.mouseDragged(with: event)
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard let doc = gestureDocument else {
            if mouseDownLocation == nil { super.mouseUp(with: event) }
            mouseDownLocation = nil
            return
        }
        let start = mouseDownLocation
        // Toggle only if the row is still mounted in the same document (not recycled
        // mid-press). A click on a link opens it (the document view's mouseUp does that)
        // instead of toggling.
        let shouldToggle = !doc.previewedLink && !isDragging && !isMultiClick && transcriptDocumentView === doc && start.map {
            Self.isToggleClick(from: $0, to: event.locationInWindow, clickCount: event.clickCount)
        } == true && linkURL(at: convert(event.locationInWindow, from: nil)) == nil
        mouseDownLocation = nil
        isDragging = false
        isMultiClick = false
        gestureDocument = nil
        doc.mouseUp(with: event)
        if shouldToggle, let action {
            NSApp.sendAction(action, to: target, from: self)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        transcriptDocumentView?.menu(for: event) ?? super.menu(for: event)
    }
}

final class PCodeToolGroupCardView: NSView, PCodeTranscriptRowHosting {
    let itemKind: PCodeTranscriptItem.Kind = .toolGroup
    let textView = PCodeTextKit2BlockView()
    let glyphView = PCodeRowDisclosureGlyph()
    let elapsedLabel = NSTextField(labelWithString: "")
    let inspectButton = NSButton()
    let tapButton = PCodeDisclosureHeaderButton()
    private var onToggle: (() -> Void)?
    private var onInspect: (() -> Void)?
    private var lastTheme: PCodeTranscriptTheme?
    private var lastPayload: PCodeToolGroupPayload?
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

    var primaryTextView: PCodeTextKit2BlockView? { textView }
    var selectableTextLength: Int { textView.textContentStorage.attributedString?.length ?? 0 }
    override var isFlipped: Bool { true }

    /// Height of the summary line, collapsed or expanded, settled or live.
    static let rowHeight: CGFloat = PCodeToolRowHeader.height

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
        if !lastIsExpanded { relayout?() }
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
        guard !lastIsExpanded else { return bounds.contains(point) }
        return hugRect.contains(point) || controlsRect.contains(point)
    }

    var peekAnchorRect: CGRect? {
        guard let payload = lastPayload, !payload.isExpanded, payload.runningCount == 0,
              payload.windowEntries.isEmpty
        else { return nil }
        return hugRect
    }

    func resetForTranscriptReuse() {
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
    /// and Find): the capped summary (`PCodeToolGroupPayload.summaryParts`), plus any live
    /// preview rows below it.
    static func attributedText(
        for payload: PCodeToolGroupPayload,
        typography: PCodeTypographySnapshot,
        theme: PCodeTranscriptTheme
    ) -> NSAttributedString {
        if payload.sectionTitle != nil {
            return PCodeToolRowHeader.sectionHeadingText(
                parts: payload.summaryParts(capped: true).map(\.text), typography: typography, theme: theme)
        }
        let out = NSMutableAttributedString()
        let lineHeight = Self.lineHeight(typography)
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = lineHeight
        style.maximumLineHeight = lineHeight
        style.lineBreakMode = .byTruncatingTail

        // The summary is counts in words, so it reads in the prose font.
        let label = PCodeToolRowHeader.labelFont(typography)
        let sepAttrs: [NSAttributedString.Key: Any] = [
            .font: label,
            .foregroundColor: PCodeToolRowHeader.separatorColor(theme),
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
                    ? PCodeToolRowHeader.primaryColor(theme, running: true)
                    : PCodeToolRowHeader.secondaryColor(theme)
            // The spinner says the group is live; its running count reads as the head does.
            case .running: color = PCodeToolRowHeader.secondaryColor(theme, running: true)
            case .category, .more, .failed: color = PCodeToolRowHeader.secondaryColor(theme)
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

    /// The gutter status for a group: running, every call failed, or some failed (muted);
    /// a group that simply succeeded shows just its chevron.
    static func glyphStatus(for payload: PCodeToolGroupPayload) -> PCodeRowDisclosureGlyph.Status {
        // A folded section is a heading: its counts say how the commands ended, and its
        // chevron says it opens.
        if payload.sectionTitle != nil { return .none }
        if payload.runningCount > 0 { return .running }
        if payload.failedCount > 0 {
            return payload.succeededCount == 0 ? .failed : .attention
        }
        return .none
    }

    static func statusLabel(for payload: PCodeToolGroupPayload) -> String {
        if let title = payload.sectionTitle {
            return title + (payload.failedCount > 0 ? " completed with failures" : " completed")
        }
        switch glyphStatus(for: payload) {
        case .running: return "Tools running"
        case .failed: return "Tools failed"
        case .attention: return "Tools completed with failures"
        case .stopped: return "Tools stopped"
        case .none, .succeeded: return "Tools completed"
        }
    }

    /// A window row's status glyph: running, failed, ran but exited non-zero, or ok.
    /// Tool failures and non-zero exits stay muted so nested calls read calmly.
    static func windowGlyph(for entry: PCodeToolGroupEntry, theme: PCodeTranscriptTheme) -> (String, NSColor) {
        if entry.isRunning { return ("◌", theme.accent) }
        if entry.failed { return ("✗", theme.toolFailureForeground) }
        // A background command that exits non-zero failed at its job (`glyphStatus(for:)`
        // on its own row); a tool in a pill that did only has news.
        if entry.exitedNonZero, case .tool(let call) = entry.content, call.isBackgroundJob {
            return ("✗", theme.toolFailureForeground)
        }
        if entry.exitedNonZero { return ("•", theme.secondaryForeground.withAlphaComponent(0.68)) }
        return ("✓", theme.secondaryForeground.withAlphaComponent(0.55))
    }

    /// One call as a single line: `name summary  duration`. Window rows (and the hover peek)
    /// share one text view, so the duration stays inline here.
    /// `describes` is true when the detail is words about the call (a shell command's stated
    /// purpose) rather than text quoted from it.
    static func entryLine(
        _ entry: PCodeToolGroupEntry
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
            detail = PCodeDiffCardView.summaryLine(for: diff)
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
        _ entry: PCodeToolGroupEntry,
        to out: NSMutableAttributedString,
        typography: PCodeTypographySnapshot,
        style: NSParagraphStyle,
        theme: PCodeTranscriptTheme
    ) {
        let (glyph, glyphColor) = windowGlyph(for: entry, theme: theme)
        let line = entryLine(entry)
        // The status marks keep the code font's fixed advance, so the names line up.
        let literal = PCodeToolRowHeader.literalFont(typography)
        let label = PCodeToolRowHeader.labelFont(typography)
        let secondary = PCodeToolRowHeader.secondaryColor(theme)
        func append(_ string: String, _ font: NSFont, _ color: NSColor) {
            out.append(NSAttributedString(
                string: string, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style]))
        }
        append("\(glyph) ", literal, glyphColor)
        append(line.name, PCodeToolRowHeader.nameFont(line.name, typography: typography), PCodeToolRowHeader.primaryColor(theme))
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
    static func lineHeight(_ typography: PCodeTypographySnapshot) -> CGFloat {
        typography.lineHeight(scale: PCodeToolRowHeader.lineScale)
    }

    func configure(
        payload: PCodeToolGroupPayload,
        groupID: String = "",
        attributedText: NSAttributedString,
        width: CGFloat,
        lineHeight: CGFloat,
        theme: PCodeTranscriptTheme,
        selectedRange: NSRange?,
        typography: PCodeTypographySnapshot? = nil,
        onToggle: @escaping () -> Void,
        onInspect: (() -> Void)? = nil,
        inspectTooltip: String? = nil,
        fadeSummaryOnAbsorb: Bool = false
    ) -> CGFloat {
        let header = PCodeToolRowHeader.self
        let typography = typography ?? PCodeTypography.shared.snapshot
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

        let elapsedText = payload.rowElapsedText
        let durationWidth = elapsedText.map(header.durationWidth)
        let controlsWidth = header.controlsWidth(count: onInspect != nil ? 1 : 0)
        let textWidth = header.maxTextWidth(
            rowWidth: width,
            durationWidth: durationWidth,
            controlsWidth: lastHovered || durationWidth != nil ? controlsWidth : 0)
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
        textView.frame = CGRect(
            x: header.textX, y: textY - header.baselineShift(of: textView, typography: typography),
            width: textWidth, height: textHeight)
        // Controls line up with the summary line, which is the whole row unless windowed.
        let headerHeight = windowRowCount > 0 ? Self.rowHeight : totalHeight

        glyphView.frame = header.glyphFrame(headerHeight: headerHeight, typography: typography)
        glyphView.configure(
            status: Self.glyphStatus(for: payload),
            canExpand: true,
            isExpanded: payload.isExpanded,
            hovered: lastHovered,
            theme: theme,
            animated: expansionChanged)

        // A live group's preview rows below the summary are part of the click target too.
        let layout = header.layout(
            usedTextWidth: durationWidth == nil ? header.usedWidth(of: textView) : textWidth,
            durationWidth: durationWidth,
            baseline: header.firstBaseline(of: textView),
            headerHeight: headerHeight,
            blockWidth: windowRowCount > 0 ? header.usedWidth(of: textView, lines: windowRowCount + 1) : nil,
            blockMaxY: windowRowCount > 0 ? textY + textHeight : nil)
        hugRect = layout.hugRect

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
            inspectButton.image = NSImage(systemSymbolName: payload.isNestedGroup ? "viewfinder" : "sidebar.right",
                                          accessibilityDescription: inspectButton.toolTip)?.withSymbolConfiguration(symCfg)
            inspectButton.contentTintColor = theme.secondaryForeground
            inspectButton.frame = CGRect(
                x: header.controlsStartX(layout: layout, rowWidth: width, controlsWidth: controlsWidth),
                y: layout.headerMidY - header.controlSize * 0.5,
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
                    onToggle: onToggle, onInspect: onInspect, inspectTooltip: inspectTooltip)
            }
            : nil

        tapButton.frame = layout.hugRect
        tapButton.toolTip = nil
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
        return totalHeight
    }

    /// A layer keeps any `CATransition` under this key whatever key it was added with.
    private static let summaryFadeKey = kCATransition

    /// The summary's old text dissolving into its new text, in step with the fold.
    static func summaryFadeTransition() -> CATransition {
        let fade = CATransition()
        fade.type = .fade
        fade.duration = PCodeMotion.scaled(PCodeMotion.foldDuration)
        fade.timingFunction = PCodeMotion.easeOutCubic
        return fade
    }

    /// Whether the summary is cross-fading to new text right now.
    var isSummaryFadeInFlight: Bool {
        layer?.animation(forKey: Self.summaryFadeKey) != nil
    }

    private func applyLayerColors(animated: Bool) {
        guard let theme = lastTheme else { return }
        let bgColor: NSColor?
        let borderColor: NSColor?
        if lastIsExpanded {
            bgColor = theme.foreground.withAlphaComponent(theme.isDark ? 0.055 : 0.042)
            borderColor = theme.foreground.withAlphaComponent(theme.isDark ? 0.10 : 0.09)
        } else {
            // A collapsed group is a line of quiet text, running or settled; only the hugged
            // summary lights up on hover.
            bgColor = nil
            borderColor = nil
        }
        tapButton.setHoverTint(
            lastHovered ? PCodeToolRowHeader.hoverColor(theme) : nil,
            cornerRadius: PCodeToolRowHeader.hugCornerRadius,
            maskedCorners: PCodeToolRowHeader.allCorners,
            animated: animated)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            PCodeMotion.runLayerTransaction(animated: animated) {
                layer?.backgroundColor = bgColor?.cgColor
                layer?.cornerRadius = 6
                layer?.borderWidth = borderColor == nil ? 0 : 1
                layer?.borderColor = borderColor?.cgColor
            }
        }
    }

    @objc private func togglePressed() {
        onToggle?()
    }
}
