import SwiftUI

extension Color {
    /// Accent for `/btw` side threads, distinct from the main conversation's tint.
    static let sideThread = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.68, green: 0.56, blue: 1.0, alpha: 1.0)
            : UIColor(red: 0.43, green: 0.27, blue: 0.85, alpha: 1.0)
    })
}

/// Toolbar button that opens or closes `/btw` side threads and surfaces live/unread status.
struct SideThreadButton: View {
    let isOpen: Bool
    let runningCount: Int
    let unreadCount: Int
    let threadCount: Int
    let action: () -> Void

    private var isAccented: Bool { isOpen || runningCount > 0 || unreadCount > 0 }

    private var statusDescription: String {
        if runningCount > 0 { return runningCount == 1 ? "1 running" : "\(runningCount) running" }
        if unreadCount > 0 { return unreadCount == 1 ? "1 unread" : "\(unreadCount) unread" }
        if threadCount > 0 { return threadCount == 1 ? "1 thread" : "\(threadCount) threads" }
        return "No side threads"
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: "arrow.turn.down.right")
                    .font(.subheadline.weight(.semibold))
                if runningCount > 0 {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(.sideThread)
                } else if unreadCount > 0 {
                    Text("\(unreadCount)")
                        .font(.caption2.weight(.bold).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.sideThread, in: .capsule)
                } else if isOpen, threadCount > 0 {
                    Text("\(threadCount)")
                        .font(.caption2.weight(.semibold).monospacedDigit())
                }
            }
            .foregroundStyle(isAccented ? Color.sideThread : .primary)
            .padding(.horizontal, isAccented ? 6 : 2)
            .padding(.vertical, 4)
            .background(
                isOpen ? Color.sideThread.opacity(0.16) : Color.clear,
                in: .capsule
            )
            .fixedSize()
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("side thread")
        .accessibilityLabel(isOpen ? "Hide side thread" : "Open side thread")
        .accessibilityValue(statusDescription)
    }
}

/// `/btw` side thread panel, shared by the docked iPad column and the iPhone/portrait sheet.
struct SideThreadView: View {
    let session: String
    let transcript: Transcript
    @Binding var thread: String
    let isDocked: Bool
    @Binding var isTyping: Bool
    let onClose: () -> Void
    let onQuoteToMain: (MessageQuote) -> Void
    let onReferenceInNewSession: (String) -> Void

    @Environment(Gateway.self) private var gateway
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showingPicker = false
    @State private var isKeeping = false
    @State private var copied = false
    @State private var quoteToMain: MessageQuote?
    @State private var scrollPosition = ScrollPosition(edge: .bottom)
    @State private var glide = PageGlide()
    @State private var isAtEnd = true

    private var summaries: [SideThreadSummary] { transcript.sideThreads }
    private var asides: [SideAside] { thread.isEmpty ? [] : transcript.sideThread(thread) }
    private var isNewThread: Bool { thread.isEmpty }
    private var isThreadRunning: Bool { asides.last?.isRunning ?? false }
    private var hasSettledAnswer: Bool { asides.contains(where: \.hasSettledAnswer) }
    private var canKeepThread: Bool { asides.contains { $0.replied && $0.hasSettledAnswer } }
    private var bridgedStatus: String {
        asides.reversed().first(where: { !$0.bridged.isEmpty })?.bridged ?? ""
    }
    private var activeIndex: Int? { summaries.firstIndex(where: { $0.id == thread }) }
    private var unreadElsewhere: Bool { summaries.contains { $0.id != thread && $0.hasUnread } }

    /// The model this thread inherits without a per-message override: the thread's, else main's.
    private var inheritedModel: String {
        if let lastModel = asides.last?.model, !lastModel.isEmpty { return lastModel }
        let main = transcript.choice?.model ?? ""
        if main.contains(":"), !main.hasPrefix("team:") { return main }
        return ""
    }

    private var referenceText: String? {
        guard let first = asides.first else { return nil }
        let recordedIDs = asides.filter { $0.recorded && $0.hasSettledAnswer }.map(\.id)
        return BtwText.reference(
            conversation: first.conversation, question: first.question, recordedTurnIDs: recordedIDs)
    }

    private var headerTitle: String {
        if let first = asides.first { return BtwText.excerpt(first.question, maxLength: 48) }
        return isNewThread ? "New side thread" : "Side thread"
    }

    private var canSwitchThreads: Bool {
        summaries.count > 1 || (isNewThread && !summaries.isEmpty)
    }

    private var latestAnswerText: String? {
        asides.reversed()
            .map { $0.answer.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            conversation
        }
        .background(isDocked ? Color(.secondarySystemBackground) : Color(.systemBackground))
        .onAppear {
            markReadIfNeeded()
            reconcileMissingThread()
        }
        .onChange(of: thread) { markReadIfNeeded() }
        .onChange(of: asides.map(\.status)) { markReadIfNeeded() }
        .onChange(of: transcript.asides.map(\.effectiveThread)) { oldThreads, newThreads in
            if thread.isEmpty, gateway.isSubmittingSide(in: session, thread: "") || !oldThreads.isEmpty {
                // Older host fallback: pick up a newly started thread when ask_aside returned no thread ID.
                let previous = Set(oldThreads)
                if let added = newThreads.last(where: { !previous.contains($0) }),
                   transcript.sideThread(added).last?.isRunning == true {
                    thread = added
                    gateway.sideSelectedThread[gateway.key(session)] = added
                }
            } else {
                reconcileMissingThread()
            }
        }
        .onChange(of: quoteToMain) { _, quote in
            guard let quote else { return }
            quoteToMain = nil
            onQuoteToMain(quote)
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 6) {
            Button {
                if !summaries.isEmpty { showingPicker = true }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.turn.down.right")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(Color.sideThread)
                        .frame(width: 22, height: 22)
                        .background(Color.sideThread.opacity(0.14), in: .rect(cornerRadius: 6))
                    Text(headerTitle)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if canSwitchThreads {
                        HStack(spacing: 3) {
                            if unreadElsewhere {
                                Circle().fill(Color.sideThread).frame(width: 6, height: 6)
                            }
                            if let activeIndex {
                                Text("\(activeIndex + 1)/\(summaries.count)")
                                    .font(.caption2.weight(.medium).monospacedDigit())
                                    .foregroundStyle(.secondary)
                            } else {
                                Text("\(summaries.count)")
                                    .font(.caption2.weight(.medium).monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(Color(.tertiarySystemFill), in: .capsule)
                        .fixedSize()
                    }
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(summaries.isEmpty)
            .accessibilityIdentifier("side thread switcher")
            .popover(isPresented: $showingPicker) {
                SideThreadPicker(
                    summaries: summaries,
                    activeThread: thread,
                    onSelect: { selected in
                        showingPicker = false
                        thread = selected
                        gateway.sideSelectedThread[gateway.key(session)] = selected
                    },
                    onNew: {
                        showingPicker = false
                        startNewThread(delayedFocus: true)
                    }
                )
                .frame(idealWidth: 340, idealHeight: 380)
                .presentationCompactAdaptation(.sheet)
                .presentationDetents([.medium, .large])
            }

            Spacer(minLength: 4)

            Button {
                startNewThread()
            } label: {
                Image(systemName: "plus.bubble")
                    .font(.body)
                    .frame(minWidth: 34, minHeight: 36)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .foregroundStyle(isNewThread ? .tertiary : .primary)
            .disabled(isNewThread)
            .accessibilityIdentifier("new side thread")
            .accessibilityLabel("New side thread")

            actionsMenu

            Button("Done", action: onClose)
                .font(.subheadline.weight(.semibold))
                .frame(minHeight: 36)
                .padding(.leading, 2)
                .contentShape(.rect)
                .accessibilityIdentifier("close side thread")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var actionsMenu: some View {
        Menu {
            Button("Summarize into Chat", systemImage: "text.quote") {
                runKeep(action: "summary")
            }
            .disabled(!canKeepThread || isThreadRunning || isKeeping)

            Button("Merge into Chat", systemImage: "arrow.triangle.merge") {
                runKeep(action: "merge")
            }
            .disabled(!canKeepThread || isThreadRunning || isKeeping)

            Divider()

            Button("Reference in New Session", systemImage: "square.and.pencil") {
                if let ref = referenceText { onReferenceInNewSession("\n\n" + ref) }
            }
            .disabled(referenceText == nil)

            Button("Copy Latest Answer", systemImage: "doc.on.doc") {
                if let latest = latestAnswerText {
                    UIPasteboard.general.string = latest
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        copied = false
                    }
                }
            }
            .disabled(latestAnswerText == nil)

            if isThreadRunning {
                Divider()
                Button("Stop Side Answer", systemImage: "stop.circle", role: .destructive) {
                    Task { _ = await gateway.stopSide(in: session, thread: thread) }
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.body)
                .frame(minWidth: 34, minHeight: 36)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("side thread actions")
        .accessibilityLabel("Side thread actions")
    }

    // MARK: - Conversation

    private var conversation: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if isNewThread {
                    emptyState
                } else if asides.isEmpty {
                    VStack(spacing: 8) {
                        ProgressView()
                        Text("Starting side question…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 48)
                } else {
                    ForEach(Array(asides.enumerated()), id: \.element.id) { index, aside in
                        SideAsideBlock(aside: aside, isFirst: index == 0)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background { PageFinder { [glide] in glide.page = $0 } }
        }
        .scrollPosition($scrollPosition)
        .onScrollPhaseChange { _, phase in glide.isSuspended = phase != .idle }
        .onDisappear { glide.cancel() }
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .scrollDismissesKeyboard(.interactively)
        .simultaneousGesture(TapGesture().onEnded {
            isTyping = false
            UIApplication.shared.sendAction(
                #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        })
        .onScrollGeometryChange(for: Bool.self) { geometry in
            let left = geometry.contentSize.height - (geometry.visibleRect.maxY - geometry.contentInsets.bottom)
            return left <= 48
        } action: { _, atEnd in
            isAtEnd = atEnd
        }
        .onChange(of: asides.last?.answer.count) {
            // The glide can trail the end by more than `isAtEnd` allows.
            guard isAtEnd || glide.isActive else { return }
            if reduceMotion { scrollPosition.scrollTo(edge: .bottom) } else { glide.follow() }
        }
        .onChange(of: asides.count) {
            withAnimation(reduceMotion ? nil : .default) {
                scrollPosition.scrollTo(edge: .bottom)
            }
        }
        .environment(\.quoteSelection, transcript.ended == nil ? $quoteToMain : nil)
        .environment(\.quoteActionTitle, "Add to Main Message")
        .environment(\.sideQuoteSelection, nil)
        .overlay(alignment: .top) {
            if copied {
                Label("Copied side answer", systemImage: "checkmark.circle")
                    .font(.footnote.weight(.medium))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .glassEffect()
                    .padding(.top, 8)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: copied)
        .safeAreaBar(edge: .bottom) {
            VStack(spacing: 6) {
                if !isNewThread, canKeepThread || !bridgedStatus.isEmpty,
                   !(sizeClass == .compact && isTyping) {
                    keepBar
                }
                SideComposer(
                    session: session,
                    thread: $thread,
                    inheritedModel: inheritedModel,
                    isThreadRunning: isThreadRunning,
                    hasEnded: transcript.ended != nil,
                    isTyping: $isTyping,
                    onSent: {
                        withAnimation(reduceMotion ? nil : .default) {
                            scrollPosition.scrollTo(edge: .bottom)
                        }
                    }
                )
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "bubble.left.and.text.bubble.right")
                .font(.title2)
                .foregroundStyle(Color.sideThread)
            Text("Ask a side question")
                .font(.headline)
            Text("Runs beside this conversation using its current context, without interrupting or steering the main turn.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 12)

            if !summaries.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Recent side threads")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.top, 12)
                    ForEach(summaries.prefix(3)) { summary in
                        Button {
                            thread = summary.id
                            gateway.sideSelectedThread[gateway.key(session)] = summary.id
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "arrow.turn.down.right")
                                    .font(.caption2)
                                    .foregroundStyle(Color.sideThread)
                                Text(BtwText.excerpt(summary.first.question, maxLength: 60))
                                    .font(.subheadline)
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                if summary.isRunning {
                                    ProgressView().controlSize(.mini)
                                } else if summary.hasUnread {
                                    Circle().fill(Color.sideThread).frame(width: 7, height: 7)
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                            .background(Color(.tertiarySystemFill), in: .rect(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 6)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
    }

    private var keepBar: some View {
        HStack(spacing: 8) {
            Button {
                runKeep(action: "summary")
            } label: {
                Label("Summarize", systemImage: "text.quote")
                    .font(.caption.weight(.medium))
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .tint(.sideThread)
            .disabled(!canKeepThread || isThreadRunning || isKeeping)

            Button {
                runKeep(action: "merge")
            } label: {
                Label("Merge", systemImage: "arrow.triangle.merge")
                    .font(.caption.weight(.medium))
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .tint(.sideThread)
            .disabled(!canKeepThread || isThreadRunning || isKeeping)

            Spacer(minLength: 4)

            if isKeeping {
                ProgressView().controlSize(.mini)
            } else if !bridgedStatus.isEmpty {
                Label(bridgedStatus.capitalized, systemImage: "checkmark")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 4)
    }

    private func startNewThread(delayedFocus: Bool = false) {
        thread = ""
        gateway.sideSelectedThread[gateway.key(session)] = ""
        if delayedFocus {
            Task {
                try? await Task.sleep(for: .milliseconds(200))
                isTyping = true
            }
        } else {
            isTyping = true
        }
    }

    private func reconcileMissingThread() {
        guard !thread.isEmpty, asides.isEmpty, transcript.hasAsideSync,
              !gateway.isSubmittingSide(in: session, thread: "") else { return }
        let fallback = SideAside.latestThread(from: transcript.asides) ?? ""
        thread = fallback
        gateway.sideSelectedThread[gateway.key(session)] = fallback
    }

    private func markReadIfNeeded() {
        guard !thread.isEmpty else { return }
        gateway.markSideThreadRead(thread, in: session)
    }

    private func runKeep(action: String) {
        guard !thread.isEmpty, !isKeeping else { return }
        let targetThread = thread
        isKeeping = true
        Task {
            let error = await gateway.keepSide(in: session, thread: targetThread, action: action)
            isKeeping = false
            if error == nil, !isDocked, thread == targetThread {
                onClose()
            }
        }
    }
}

// MARK: - Single side Q&A block

private struct SideAsideBlock: View {
    let aside: SideAside
    let isFirst: Bool

    private var parts: [BtwAnswerPart] {
        BtwAnswerPart.parts(of: aside.answer)
    }

    private var hasVisibleAnswer: Bool {
        parts.contains { !$0.isFromUser && !$0.isBlank }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .trailing, spacing: 3) {
                PromptBubble(text: aside.question, media: aside.media, tint: .sideThread, leadingInset: 24)
                if !aside.model.isEmpty || !aside.effort.isEmpty {
                    let pieces = [
                        aside.model.isEmpty ? nil : ModelName.short(aside.model),
                        aside.effort.isEmpty || aside.effort == "default" ? nil : ModelName.effort(aside.effort),
                    ].compactMap { $0 }
                    if !pieces.isEmpty {
                        Text(pieces.joined(separator: " · "))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                let trimmed = part.text.trimmingCharacters(in: .newlines)
                if !trimmed.isEmpty {
                    if part.isFromUser {
                        PromptBubble(text: trimmed, tint: .sideThread, leadingInset: 24)
                    } else {
                        MarkdownText(
                            markdown: trimmed,
                            isStreaming: aside.isRunning,
                            media: aside.media
                        ).equatable()
                    }
                }
            }

            if aside.isRunning {
                SideRunningRow(activity: aside.activity, startedAt: aside.startedDate)
            } else if !aside.error.isEmpty {
                Label {
                    Text(aside.error)
                        .font(.footnote)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                }
                .foregroundStyle(.red)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.red.opacity(0.1), in: .rect(cornerRadius: 10))
            } else if aside.status != "answered" {
                let label = aside.status == "cancelled" ? "Stopped" : aside.status.capitalized
                let suffix = hasVisibleAnswer ? "" : " (no answer)"
                let elapsed = aside.elapsed.map { " · \(Self.formatElapsed($0))" } ?? ""
                Label("\(label)\(suffix)\(elapsed)", systemImage: "stop.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if !hasVisibleAnswer {
                let elapsed = aside.elapsed.map { " · \(Self.formatElapsed($0))" } ?? ""
                Text("No answer\(elapsed)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            ForEach(Array(aside.steers.enumerated()), id: \.offset) { _, steer in
                VStack(alignment: .trailing, spacing: 3) {
                    PromptBubble(text: steer, tint: .sideThread, leadingInset: 24).opacity(0.65)
                    Text("Steering").font(.caption2).foregroundStyle(.secondary)
                }
            }
            ForEach(Array(aside.queued.enumerated()), id: \.offset) { _, item in
                VStack(alignment: .trailing, spacing: 3) {
                    PromptBubble(text: item, tint: .sideThread, leadingInset: 24).opacity(0.65)
                    Text("Queued").font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.top, isFirst ? 0 : 18)
    }

    static func formatElapsed(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        if total < 60 { return "\(total)s" }
        return "\(total / 60)m \(total % 60)s"
    }
}

private struct SideRunningRow: View {
    let activity: String
    let startedAt: Date?

    private var label: String {
        let cleaned = activity.trimmingCharacters(in: CharacterSet(charactersIn: "…. "))
        return cleaned.isEmpty ? "Answering…" : "\(cleaned)…"
    }

    var body: some View {
        HStack(spacing: 6) {
            ProgressView()
                .controlSize(.mini)
                .tint(.sideThread)
            Text(label)
                .font(.footnote)
                .foregroundStyle(.secondary)
            if let startedAt {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let elapsed = max(0, context.date.timeIntervalSince(startedAt))
                    Text(SideAsideBlock.formatElapsed(elapsed))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.top, 2)
    }
}

// MARK: - Side Composer

private struct SideComposer: View {
    let session: String
    @Binding var thread: String
    let inheritedModel: String
    let isThreadRunning: Bool
    let hasEnded: Bool
    @Binding var isTyping: Bool
    let onSent: () -> Void

    @Environment(Gateway.self) private var gateway
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var voice = VoiceDraft()
    @AppStorage(SpeechSettingKey.cleanup) private var cleanup = true
    @State private var isAttaching = false

    private var key: String { gateway.sideKey(session, thread: thread) }

    private var draft: String {
        get { gateway.sideDrafts[key] ?? "" }
        nonmutating set { gateway.sideDrafts[key] = newValue }
    }

    private var attachments: [Attachment] {
        get { gateway.sideAttachments[key] ?? [] }
        nonmutating set { gateway.sideAttachments[key] = newValue }
    }

    private var quotes: [MessageQuote] {
        get { gateway.sideQuotes[key] ?? [] }
        nonmutating set { gateway.sideQuotes[key] = newValue }
    }

    private var target: ModelChoice {
        get { gateway.sideTargets[key] ?? ModelChoice() }
        nonmutating set { gateway.sideTargets[key] = newValue }
    }

    private var problem: String? {
        get { gateway.sideProblems[key] }
        nonmutating set { gateway.sideProblems[key] = newValue }
    }

    private var isSubmitting: Bool { gateway.isSubmittingSide(in: session, thread: thread) }

    private var isEmpty: Bool {
        attachments.isEmpty && draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var placeholder: String {
        if thread.isEmpty { return "Ask a side question" }
        return isThreadRunning ? "Steer side answer" : "Reply in side thread"
    }

    var body: some View {
        let input = AttachmentInput(
            files: Binding { attachments } set: { attachments = $0 },
            problem: Binding { problem } set: { problem = $0 },
            isLoading: $isAttaching,
            limit: gateway.uploadLimit)
        VStack(alignment: .leading, spacing: 6) {
            if let problem = voice.problem ?? problem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 4)
            }
            VStack(alignment: .leading, spacing: 8) {
                if !quotes.isEmpty {
                    QuoteStrip(quotes: Binding { quotes } set: { quotes = $0 })
                        .tint(.sideThread)
                }
                if !attachments.isEmpty {
                    AttachmentStrip(files: Binding { attachments } set: { attachments = $0 })
                }
                MessageField(
                    placeholder: placeholder,
                    text: Binding { voice.preview(draft) } set: { if !voice.active { draft = $0 } },
                    lines: sizeClass == .compact ? 1...5 : 1...8,
                    attachments: hasEnded ? nil : input,
                    focus: $isTyping)
                    .disabled(voice.active)
                    .accessibilityIdentifier("side message")
                HStack(spacing: 8) {
                    if !hasEnded && !voice.active {
                        AttachButton(input: input)
                    }
                    if !hasEnded && !voice.active && !gateway.models.isEmpty {
                        ModelPill(
                            choice: target,
                            allowTeamsAndAuto: false,
                            defaultLabel: "Same as chat",
                            inheritedModel: inheritedModel.isEmpty ? nil : inheritedModel
                        ) { new in
                            // Picking the inherited model with default effort clears the override.
                            let clearedEffort = new.effort.isEmpty || new.effort == "default"
                            if (new.model.isEmpty || new.model == inheritedModel), clearedEffort {
                                target = ModelChoice()
                            } else {
                                target = ModelChoice(
                                    model: new.model == inheritedModel ? "" : new.model,
                                    effort: clearedEffort ? "" : new.effort)
                            }
                            return nil
                        }
                    }
                    if !voice.active { Spacer(minLength: 0) }
                    if !hasEnded {
                        DictationControls(voice: voice, draft: Binding { draft } set: { draft = $0 })
                    }
                    Group {
                        if isThreadRunning && !voice.active {
                            Button("Stop side answer", systemImage: "stop.circle.fill") {
                                Task { problem = await gateway.stopSide(in: session, thread: thread) }
                            }
                            .tint(.red)
                        }
                        if isSubmitting {
                            ProgressView().frame(width: 28, height: 28)
                        } else {
                            sendButton
                        }
                    }
                    .labelStyle(.iconOnly)
                    .font(.title2)
                }
            }
            .padding(.leading, 14)
            .padding([.trailing, .bottom], 8)
            .padding(.top, 10)
            .glassEffect(.regular, in: .rect(cornerRadius: 24))
            .overlay(
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .strokeBorder(Color.sideThread.opacity(0.35), lineWidth: 1)
                    .allowsHitTesting(false)
            )
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .onChange(of: thread) { voice.cancel() }
    }

    @ViewBuilder private var sendButton: some View {
        let disabled = (voice.active ? !voice.listening : isEmpty) || isAttaching || hasEnded
        let button = Button(voice.active ? "Finish and send" : "Send", systemImage: "arrow.up.circle.fill") {
            if voice.active {
                Task {
                    await voice.finish(cleanup: cleanup) { complete in
                        draft = voice.preview(draft)
                        if complete { send(mode: "steering") }
                    }
                }
            } else {
                send(mode: "steering")
            }
        }
        .tint(.sideThread)
        .keyboardShortcut(isTyping ? KeyboardShortcut(.return, modifiers: .command) : nil)
        .disabled(disabled)
        .accessibilityIdentifier("side send")

        if isThreadRunning && !voice.active && !disabled {
            button.contextMenu {
                Button("Steer now", systemImage: "arrow.uturn.right") { send(mode: "steering") }
                Button("Queue after answer", systemImage: "text.append") { send(mode: "queue") }
            }
        } else {
            button
        }
    }

    private func send(mode: String) {
        voice.problem = nil
        let targetThread = thread
        Task {
            let (newThread, _) = await gateway.submitSide(in: session, thread: targetThread, mode: mode)
            if let newThread, !newThread.isEmpty, thread == targetThread {
                thread = newThread
            }
            onSent()
        }
    }
}

// MARK: - Thread Switcher

private struct SideThreadPicker: View {
    let summaries: [SideThreadSummary]
    let activeThread: String
    let onSelect: (String) -> Void
    let onNew: () -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button(action: onNew) {
                        Label("New side thread", systemImage: "plus.bubble")
                            .foregroundStyle(Color.sideThread)
                    }
                }
                Section("Threads (\(summaries.count))") {
                    ForEach(summaries) { summary in
                        Button { onSelect(summary.id) } label: {
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(BtwText.excerpt(summary.first.question, maxLength: 72))
                                        .font(.subheadline.weight(summary.id == activeThread ? .semibold : .regular))
                                        .foregroundStyle(.primary)
                                        .lineLimit(2)
                                    HStack(spacing: 6) {
                                        if !summary.latest.model.isEmpty {
                                            Text(ModelName.short(summary.latest.model))
                                        }
                                        if summary.followUpCount > 0 {
                                            Text("+\(summary.followUpCount)")
                                        }
                                        if !summary.bridged.isEmpty {
                                            Text(summary.bridged.capitalized)
                                        } else if summary.isRunning {
                                            Text("Running")
                                                .foregroundStyle(Color.sideThread)
                                        }
                                    }
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 4)
                                if summary.isRunning {
                                    ProgressView().controlSize(.mini).tint(.sideThread)
                                } else if summary.hasUnread {
                                    Circle().fill(Color.sideThread).frame(width: 8, height: 8)
                                }
                                if summary.id == activeThread {
                                    Image(systemName: "checkmark")
                                        .font(.footnote.weight(.semibold))
                                        .foregroundStyle(Color.sideThread)
                                }
                            }
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .navigationTitle("Side Threads")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
