import AppKit

/// How an opened shell command reads: its row line stays as it was closed, then the command
/// and the end of its output sit beside a quiet vertical rail.
///
/// Output is a window onto its last lines, so a running command fills the window once and then
/// scrolls inside it: the title and command stay in view and the rows below stop moving.
enum CommandCard {
    /// Output lines shown until the reader asks for the rest.
    static let windowLines = 14
    /// Lines and characters of a long command (a heredoc, a script) shown until then.
    static let commandLines = 5
    static let commandCharacters = 420
    /// Layout rhythm for the command body beside its vertical rail.
    static let textIndent: CGFloat = 14
    static let titleGap: CGFloat = 3
    static let commandGap: CGFloat = 6
    static let bottomPad: CGFloat = 6

    /// Marks the command's and the output's characters, for placing the rail and controls.
    enum Part: String { case command, output }
    static let partKey = NSAttributedString.Key("PCodeCommandCardPart")

    static func applies(to call: PeekToolCall) -> Bool {
        call.isShellLike && !call.isDelegate
    }

    // MARK: Content

    /// What the command printed, without the notes its result carries for the model: the
    /// `[j7 · exit 0 · 3s]` line and any guidance under it. A background job's own result is
    /// nothing but those, so it is empty until its output is followed.
    static func output(of call: PeekToolCall) -> String {
        PeekToolCall.stripJobEnvelope(call.output).trimmingCharacters(in: .newlines)
    }

    /// Plain text copied for a shell command (its printed output without model envelopes, or
    /// the command itself when nothing was printed).
    static func copyText(for call: PeekToolCall) -> String {
        let printed = output(of: call)
        return printed.isEmpty ? command(of: call) : printed
    }

    /// Failure reason carried in `detail` when a failed shell call has no stdout/stderr.
    static func failureDetail(of call: PeekToolCall) -> String? {
        guard call.failed else { return nil }
        let subject = call.collapsedShellSubject
        guard let arrow = subject.range(of: " → ") else { return nil }
        let reason = String(subject[arrow.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        return reason.isEmpty ? nil : reason
    }

    struct Window: Equatable {
        var lines: [Substring]
        /// Lines above the first one shown (including any omitted by `capTailLines`).
        var earlier: Int
        /// Whether `limit` dropped locally available lines that "Show all" can reveal.
        var canRevealMore: Bool
    }

    static func window(_ output: String, total: Int?, limit: Int?) -> Window {
        guard !output.isEmpty else { return Window(lines: [], earlier: 0, canRevealMore: false) }
        var lines = output.split(separator: "\n", omittingEmptySubsequences: false)
        // The reducer's own note about the lines it dropped: parse its count and fold it here.
        var omittedByReducer = 0
        if let first = lines.first, first.hasPrefix("… ("), first.hasSuffix(" earlier lines omitted)") {
            let digits = first.dropFirst(3).prefix { $0.isNumber }
            omittedByReducer = Int(digits) ?? 0
            lines.removeFirst()
        }
        // Only trust an external `total` to report omitted lines beyond `lines` when the output
        // was actually truncated by the reducer; otherwise `lines` already has every trimmed line
        // and `total` may only differ by leading/trailing blank lines.
        let totalCount = omittedByReducer > 0
            ? max(total ?? 0, lines.count + omittedByReducer)
            : lines.count
        let droppedLocally: Int
        if let limit, lines.count > limit {
            droppedLocally = lines.count - limit
            lines.removeFirst(droppedLocally)
        } else {
            droppedLocally = 0
        }
        return Window(lines: lines, earlier: max(0, totalCount - lines.count), canRevealMore: droppedLocally > 0)
    }

    static func shortened(_ command: String, characters: Int = commandCharacters) -> (text: String, isCut: Bool) {
        let lines = command.split(separator: "\n", omittingEmptySubsequences: false)
        var text = lines.prefix(commandLines).joined(separator: "\n")
        if text.count > characters { text = String(text.prefix(characters)) }
        let isCut = text.count < command.count
        return (isCut ? text + " …" : text, isCut)
    }

    /// The command to show: job waits and old transcripts may only have a summary.
    static func command(of call: PeekToolCall) -> String {
        call.command.isEmpty ? (call.purpose.isEmpty ? call.summaryText : "") : call.command
    }

    /// Whether some of the command or output is held back until the reader asks.
    static func hidesText(_ call: PeekToolCall) -> Bool {
        window(output(of: call), total: call.outputLineCount, limit: windowLines).canRevealMore
            || shortened(command(of: call)).isCut
    }

    // MARK: Text

    static func attributedText(
        for call: PeekToolCall,
        showsAll: Bool = false,
        typography: TypographySnapshot,
        theme: TranscriptTheme
    ) -> NSAttributedString {
        let lineHeight = typography.lineHeight(scale: ToolRowHeader.lineScale)
        let codeFont = typography.codeNSFont(scale: 0.76)
        let codeLineHeight = ceil(lineHeight * 0.92)
        let running = ToolCardView.isEffectivelyRunning(call)

        func style(
            _ height: CGFloat,
            firstIndent: CGFloat,
            headIndent: CGFloat? = nil,
            wraps: Bool,
            after: CGFloat = 0
        ) -> NSParagraphStyle {
            let style = NSMutableParagraphStyle()
            style.minimumLineHeight = height
            style.maximumLineHeight = height
            style.firstLineHeadIndent = firstIndent
            style.headIndent = headIndent ?? firstIndent
            style.lineBreakMode = wraps ? .byWordWrapping : .byTruncatingTail
            style.paragraphSpacing = after
            return style
        }

        let out = NSMutableAttributedString()
        let titleStyle = NSMutableParagraphStyle()
        titleStyle.setParagraphStyle(style(lineHeight, firstIndent: 0, wraps: false, after: titleGap))
        // Default room for trailing metadata when rendered standalone; `ToolCardView` overrides
        // this dynamically with the exact reserve for the laid-out width.
        titleStyle.tailIndent = -titleTrailingRoom
        let full = command(of: call)
        let shellPrompt = "$ "
        let nameFont = ToolRowHeader.nameFont("$", typography: typography)
        out.append(NSAttributedString(string: shellPrompt, attributes: [
            .font: nameFont, .foregroundColor: ToolRowHeader.primaryColor(theme, running: running),
            .paragraphStyle: titleStyle,
        ]))
        let title = call.purpose.isEmpty
            ? full.prefix { !$0.isNewline }.trimmingCharacters(in: .whitespaces) : call.purpose
        out.append(NSAttributedString(string: title, attributes: [
            .font: call.purpose.isEmpty ? nameFont : ToolRowHeader.labelFont(typography),
            .foregroundColor: theme.foreground.withAlphaComponent(0.92),
            .paragraphStyle: titleStyle,
        ]))

        // A short single-line command without a separate purpose is already readable whole on the
        // row's title line.
        let isOnTitle = call.purpose.isEmpty && full.count <= titleCommandCharacters && !full.contains(where: \.isNewline)
        if !full.isEmpty, !isOnTitle {
            let text = showsAll ? full : shortened(full).text
            let hang = ceil((shellPrompt as NSString).size(withAttributes: [.font: codeFont]).width)
            let body = NSMutableAttributedString()
            body.append(NSAttributedString(string: "\n", attributes: [.paragraphStyle: titleStyle]))
            let start = body.length
            body.append(NSAttributedString(string: shellPrompt, attributes: [
                .font: codeFont,
                .foregroundColor: theme.secondaryForeground.withAlphaComponent(0.55),
            ]))
            body.append(highlighted(text, font: codeFont, theme: theme))
            let range = NSRange(location: start, length: body.length - start)
            let ns = body.string as NSString
            // First paragraph hangs after `$ `; every continuation paragraph aligns under the text.
            let firstPara = ns.paragraphRange(for: NSRange(location: start, length: 0))
            let lastPara = ns.paragraphRange(for: NSRange(location: body.length - 1, length: 0))
            let isSinglePara = firstPara.location == lastPara.location
            body.addAttribute(
                .paragraphStyle,
                value: style(
                    codeLineHeight,
                    firstIndent: textIndent,
                    headIndent: textIndent + hang,
                    wraps: true,
                    after: isSinglePara ? commandGap : 0),
                range: NSIntersectionRange(firstPara, range))
            if !isSinglePara {
                let restStart = firstPara.location + firstPara.length
                if restStart < body.length {
                    body.addAttribute(
                        .paragraphStyle,
                        value: style(codeLineHeight, firstIndent: textIndent + hang, wraps: true),
                        range: NSRange(location: restStart, length: body.length - restStart))
                }
                body.addAttribute(
                    .paragraphStyle,
                    value: style(codeLineHeight, firstIndent: textIndent + hang, wraps: true, after: commandGap),
                    range: NSIntersectionRange(lastPara, range))
            }
            body.addAttribute(partKey, value: Part.command.rawValue, range: range)
            out.append(body)
        }

        func appendOutput(_ string: String, _ font: NSFont, _ color: NSColor, wraps: Bool) {
            if out.length > 0 {
                let breakStyle = out.attribute(.paragraphStyle, at: out.length - 1, effectiveRange: nil)
                out.append(NSAttributedString(string: "\n", attributes: breakStyle.map { [.paragraphStyle: $0] } ?? [:]))
            }
            out.append(NSAttributedString(string: string, attributes: [
                .font: font, .foregroundColor: color, partKey: Part.output.rawValue,
                .paragraphStyle: style(codeLineHeight, firstIndent: textIndent, wraps: wraps),
            ]))
        }

        let label = typography.proseNSFont(scale: 0.78)
        let dim = theme.secondaryForeground.withAlphaComponent(0.62)
        let shown = window(
            output(of: call), total: call.outputLineCount,
            limit: showsAll ? nil : windowLines)
        let commandWasCut = !showsAll && !full.isEmpty && !isOnTitle && shortened(full).isCut
        guard !shown.lines.isEmpty else {
            if commandWasCut {
                appendOutput("Long command", label, dim, wraps: false)
            }
            if let reason = failureDetail(of: call) {
                appendOutput(reason, label, theme.toolFailureForeground, wraps: true)
            } else {
                appendOutput(running ? "Waiting for output…" : "No output", label, dim, wraps: false)
            }
            return out
        }
        if shown.earlier > 0 {
            appendOutput(earlierText(shown.earlier), label, dim, wraps: false)
        } else if commandWasCut {
            appendOutput("Long command", label, dim, wraps: false)
        }
        // Inside a window each line keeps to one row, so the card's height is steady and a
        // progress bar stays a bar.
        appendOutput(
            shown.lines.joined(separator: "\n"), codeFont, theme.foreground.withAlphaComponent(0.74),
            wraps: showsAll || (!running && shown.earlier == 0))
        return out
    }

    /// Adjust the title paragraph's trailing indent to the exact room taken by metadata, clock,
    /// and controls at the current row width.
    static func withTitleTrailingReserve(
        _ attributedText: NSAttributedString,
        reserve: CGFloat,
        textWidth: CGFloat,
        minTitleWidth: CGFloat
    ) -> NSAttributedString {
        guard attributedText.length > 0 else { return attributedText }
        let clamped = min(max(0, reserve), max(0, textWidth - minTitleWidth))
        let targetIndent: CGFloat = clamped > 0 ? -clamped : 0
        let firstPara = (attributedText.string as NSString).paragraphRange(for: NSRange(location: 0, length: 0))
        if let existing = attributedText.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle,
           abs(existing.tailIndent - targetIndent) < 0.5
        {
            return attributedText
        }
        let mutable = NSMutableAttributedString(attributedString: attributedText)
        let base = (attributedText.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
            ?? NSParagraphStyle.default
        let updated = base.mutableCopy() as! NSMutableParagraphStyle
        updated.tailIndent = targetIndent
        mutable.addAttribute(.paragraphStyle, value: updated, range: firstPara)
        return mutable
    }

    static func earlierText(_ count: Int) -> String {
        count == 1 ? "1 earlier line" : "\(count) earlier lines"
    }

    static let titleTrailingRoom: CGFloat = 150
    /// The longest single-line command the row's title line shows whole without repeating it
    /// under the rail, even in narrower panes beside the Inspector.
    static let titleCommandCharacters = 30

    // MARK: Highlighting

    /// Light enough to scan: the program each statement runs stands out, strings are tinted,
    /// and flags and the plumbing between statements recede. A scanner rather than the code
    /// blocks' highlighter, which answers later: a card would flash.
    static func highlighted(_ command: String, font: NSFont, theme: TranscriptTheme) -> NSAttributedString {
        let palette = SyntaxPalette.make(background: theme.background, foreground: theme.foreground)
        let plain = theme.foreground.withAlphaComponent(0.76)
        let dim = theme.secondaryForeground.withAlphaComponent(0.85)
        let out = NSMutableAttributedString()
        for token in tokens(command) {
            let color: NSColor = switch token.kind {
            case .program: theme.foreground
            case .string: palette.string
            case .flag, .plumbing: dim
            case .plain: plain
            }
            out.append(NSAttributedString(string: token.text, attributes: [.font: font, .foregroundColor: color]))
        }
        return out
    }

    enum TokenKind { case program, string, flag, plumbing, plain }

    /// `command` split for colouring only; joined, the pieces are the command again.
    static func tokens(_ command: String) -> [(text: String, kind: TokenKind)] {
        var out: [(text: String, kind: TokenKind)] = []
        var expectsProgram = true
        var index = command.startIndex
        func take(while matches: (Character) -> Bool) -> String {
            let start = index
            while index < command.endIndex, matches(command[index]) { index = command.index(after: index) }
            return String(command[start..<index])
        }
        while index < command.endIndex {
            let character = command[index]
            if character.isWhitespace {
                let space = take { $0.isWhitespace }
                if space.contains(where: \.isNewline) { expectsProgram = true }
                out.append((space, .plain))
            } else if ";|&(){}<>".contains(character) {
                let plumbing = take { ";|&(){}<>".contains($0) }
                // `2>&1` and `> file` redirect; the rest start another statement.
                expectsProgram = !plumbing.contains(">") && !plumbing.contains("<")
                out.append((plumbing, .plumbing))
            } else if character == "\"" || character == "'" {
                var text = String(character)
                index = command.index(after: index)
                while index < command.endIndex {
                    let next = command[index]
                    text.append(next)
                    index = command.index(after: index)
                    if next == "\\", character == "\"", index < command.endIndex {
                        text.append(command[index])
                        index = command.index(after: index)
                    } else if next == character {
                        break
                    }
                }
                expectsProgram = false
                out.append((text, .string))
            } else {
                let word = take { !$0.isWhitespace && !";|&(){}<>\"'".contains($0) }
                if word.hasPrefix("-") {
                    out.append((word, .flag))
                } else if expectsProgram, word.dropFirst().contains("="), !word.hasPrefix("=") {
                    out.append((word, .plumbing))
                } else {
                    out.append((word, expectsProgram ? .program : .plain))
                    expectsProgram = false
                }
            }
        }
        return out
    }
}

// MARK: - Document View Hookup

extension TranscriptDocumentView {
    /// The open, mounted rows of background jobs still running, by job.
    private var openJobs: [(itemID: String, jobID: String)] {
        runningToolIDs.compactMap { id in
            guard mountedViews[id] != nil, let index = rawItemIndexByID[id], rawItems.indices.contains(index),
                  case .tool(let call, true) = rawItems[index].payload,
                  call.isRunning, call.isBackgroundJob, let jobID = call.jobID
            else { return nil }
            return (id, jobID)
        }
    }

    /// A background job's output isn't streamed to the transcript, so while its row is open and
    /// on screen, ask for it. Runs off the running rows' clock, one round at a time.
    func followOpenJobs() {
        guard openJobsTask == nil else { return }
        let jobs = openJobs
        guard !jobs.isEmpty else { return }
        openJobsTask = Task { [weak self] in
            for (itemID, jobID) in jobs {
                guard !Task.isCancelled else { return }
                guard let tail = await self?.jobTail(jobID) else { continue }
                guard !Task.isCancelled else { return }
                self?.showJobOutput(tail.output, in: itemID)
            }
            guard !Task.isCancelled else { return }
            self?.openJobsTask = nil
        }
    }

    private func showJobOutput(_ output: String, in itemID: String) {
        // It may have finished or closed while the host answered.
        guard let index = rawItemIndexByID[itemID], rawItems.indices.contains(index),
              case .tool(let call, true) = rawItems[index].payload, call.isRunning
        else { return }
        let text = TranscriptEventReducer.capTailLines(
            output, maxLines: TranscriptEventReducer.maxCommandOutputLines)
        guard text != call.output else { return }
        let item = rawItems[index]
        upsertItem(TranscriptItem(
            id: itemID,
            payload: .tool(
                call.withFollowedOutput(text, lineCount: ToolCardView.countLines(output)), isExpanded: true),
            spacingAfter: item.spacingAfter,
            depth: item.depth,
            turnID: item.turnID,
            isMainTurnPrompt: item.isMainTurnPrompt,
            promptSource: item.promptSource))
    }

    /// Show all of an open command's text, or only the end of it again.
    func toggleFullCommand(id: String) {
        guard let index = itemIndexByID[id], items.indices.contains(index) else { return }
        shrinkHolds.readerResized(id)
        find.contentWillChange()
        let wasShowingAll = fullCommandIDs.remove(id) != nil
        if !wasShowingAll {
            fullCommandIDs.insert(id)
            unpinFromBottom()
        }
        removeAttributedCache(for: id)
        appliedStates.removeValue(forKey: id)
        find.contentDidChange()
        mountViews(in: pcodeClipViewportRect)
        NSAccessibility.post(element: self, notification: .layoutChanged)
        // Collapsing from "Show less" at the bottom of a long command keeps its header in view.
        if wasShowingAll, let scrollView = enclosingScrollView, layoutEngine.entries.indices.contains(index) {
            let entry = layoutEngine.entries[index]
            let vis = scrollView.documentVisibleRect
            if entry.yOffset < vis.minY {
                finishWidthSettling()
                unpinFromBottom()
                let targetY = max(-scrollView.contentInsets.top, entry.yOffset - scrollView.contentInsets.top - 12)
                moveClip(to: CGPoint(x: 0, y: targetY), in: scrollView)
                mountViews(in: pcodeClipViewportRect)
            }
        }
    }
}
