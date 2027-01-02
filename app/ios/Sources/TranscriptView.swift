import QuickLook
import SwiftUI

struct TranscriptView: View {
    /// How near the end still counts as reading along.
    private static let nearEnd: CGFloat = 48
    private nonisolated static let content = "content"

    private struct Extent: Equatable {
        var offset, text, room, left: CGFloat
        /// Where the part no bar covers begins, in the content.
        var top: CGFloat
    }

    /// Not observed: it changes with every frame of a scroll.
    @MainActor private final class Place {
        /// As it is now.
        var extent: Extent?
        /// The reader asked for the very top, with older turns still to come.
        var wantsTop = false
        /// `below`, from when older turns are to come in above it until the page is scrolled to
        /// match. The next ones wait for that, or they would go by where it was before.
        var awaited: String?
        /// Where that scroll goes.
        var target: CGFloat?

        let glide = PageGlide()
        let watch = PageWatch()
        let motion = Motion()
        /// Was following when a finger came down, which may only be a tap.
        var wasFollowing = false
        /// The reader's finger moved it, and it has not come to rest.
        var isScrolling = false

        func wait(for id: String?) { (awaited, target) = (id, nil) }
    }

    /// Whether the page moves, by the reader or by us. Only `OlderTurns` observes it: as state of the
    /// page it had the whole conversation made again as each scroll began and ended.
    @MainActor @Observable fileprivate final class Motion { var isMoving = false }

    /// Runs `layOut` while there are older turns to lay out and the page is still.
    private struct OlderTurns: View {
        let motion: Motion
        let isWanted: Bool
        let layOut: () async -> Void

        var body: some View {
            Color.clear.task(id: isWanted && !motion.isMoving) { await layOut() }
        }
    }

    /// Tells how far down the content what it is behind begins. Behind the few items that need it:
    /// it is asked again for each frame of a scroll.
    private struct YFinder: View {
        /// The first time, what it was is what it is.
        let found: (_ old: CGFloat, _ new: CGFloat) -> Void

        var body: some View {
            Color.clear.onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(TranscriptView.content)).minY } action: {
                found($0, $1)
            }
        }
    }

    /// How far down the content an item begins.
    private struct Mark: Equatable {
        var id: String
        var y: CGFloat
    }

    /// How much is below what shows. The visible part runs on under the bars.
    private static func left(_ geometry: ScrollGeometry) -> CGFloat {
        geometry.contentSize.height - (geometry.visibleRect.maxY - geometry.contentInsets.bottom)
    }

    @AppStorage("thinkingDisplay") private var thinking = ThinkingDisplay.hidden
    @State private var showingUsage = false
    let session: String
    var roomForInspector = false
    var onOpen: (String) -> Void = { _ in }
    /// Go back to the sheet with one that didn't start.
    var onEdit: (Launch) -> Void = { _ in }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(Gateway.self) private var gateway
    @Environment(ServerStore.self) private var store
    @State private var isTyping = false
    @State private var isDictating = false
    @State private var inspector = SessionInspector()
    @State private var detailWidth: CGFloat = 0
    @State private var sideThread = ""
    @State private var isSideTyping = false
    @State private var sideDetent: PresentationDetent = .medium
    @State private var sidePicked: MessageQuote?
    @State private var sideToast: SideReadyNotice?
    @State private var referenceSessionDraft: ReferenceDraft?
    @State private var picked: MessageQuote?
    /// The session's pictures and files, and the one just tapped.
    @State private var assets: [SessionAsset] = []
    @State private var openedAsset: SessionAsset.Content?
    @State private var slideshow: Slideshow?
    /// The one to open once the side thread's sheet is gone.
    @State private var nextSlideshow: Slideshow?

    private struct ReferenceDraft: Identifiable {
        let id = UUID()
        let project: String?
        let text: String
    }
    @State private var forkTarget: ForkTarget?
    /// The fork to open once the sheet that made it is gone.
    @State private var forked: String?
    @State private var position = ScrollPosition(idType: String.self, edge: .bottom)
    /// Whether new text scrolls into view: only while the reader is at the end.
    @State private var isFollowing = true
    @State private var isAtEnd = true
    @State private var hasLanded = false
    @State private var landing: Task<Void, Never>?
    /// The Mac is taking long enough over the conversation to say so.
    @State private var isSlow = false
    /// Laying out a long conversation takes seconds, so the turns where reading starts come
    /// first, and the older ones after that.
    private enum LaidOut: Equatable { case latest, from(String), all }
    @State private var laidOut = LaidOut.latest
    /// The item that older turns came in above last. It stays where it is on screen.
    @State private var below: String?
    @State private var place = Place()
    /// Where the last answer is read from (`TranscriptItem.Reading.start`).
    @State private var start: Mark?
    /// The answer that following has stopped at or been sent past. Each stops it once.
    @State private var passed: String?
    /// The answer the view rests at since following stopped there, until the reader moves it.
    @State private var held: String?
    @State private var lastResize: ContinuousClock.Instant?

    private var transcript: Transcript? {
        // One just started is all here, also before the selection opens it.
        gateway.transcript?.session == session ? gateway.transcript : launch.map { Transcript(of: $0) }
    }

    private var conversationItems: [TranscriptItem] {
        TranscriptItem.items(
            transcript?.rows ?? [], isWorking: transcript?.isWorking == true,
            isWaiting: transcript?.queued.isEmpty == false || transcript?.preview != nil || opening != nil,
            thinking: thinking)
    }

    private var sideInColumn: Bool {
        detailWidth >= SessionInspector.sideSplitThreshold
    }

    private var sideColumnWidth: CGFloat {
        SessionInspector.sideColumnWidth(for: detailWidth)
    }

    private var canUseSide: Bool {
        gateway.hasAsides && transcript?.ended == nil && launch == nil
    }

    var body: some View {
        let items = conversationItems
        // Keep the column in our own layout: a system inspector can dismiss itself
        // during rotation before the window has reported its new width.
        // Measure the full detail container before the split so opening `/btw` never
        // oscillates its own `>= 880 pt` docking threshold.
        HStack(spacing: 0) {
            conversation(items).opensSources(of: session).environment(\.openedAsset, $openedAsset)
            if inspector.showsColumn {
                Divider()
                if inspector.panel == .side, let transcript {
                    SideThreadView(
                        session: session,
                        transcript: transcript,
                        thread: $sideThread,
                        isDocked: true,
                        isTyping: $isSideTyping,
                        onClose: { closeSide() },
                        onQuoteToMain: { addQuoteToMain($0) },
                        onReferenceInNewSession: { openReferenceSession($0) }
                    )
                    .frame(width: sideColumnWidth)
                } else {
                    InspectorColumn(title: panelTitle(items), close: { inspector.close() }) { panelContent(items) }
                        .frame(width: 340)
                        .background(Color(.secondarySystemBackground))
                }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { detailWidth = $0 }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                SessionTitle(
                    session: session,
                    fork: gateway.canFork && transcript?.ended == nil && launch == nil
                        ? { startFork(turn: nil, excerpt: nil) } : nil)
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                if canUseSide {
                    SideThreadButton(
                        isOpen: inspector.panel == .side && (inspector.showsColumn || inspector.showsSheet),
                        runningCount: transcript?.runningSideCount ?? 0,
                        unreadCount: transcript?.unreadSideCount ?? 0,
                        threadCount: transcript?.sideThreads.count ?? 0,
                        action: { toggleSide() }
                    )
                }
                if let changes = transcript?.changes, !changes.isEmpty {
                    ChangesButton(changes: changes, isWorking: transcript?.isWorking == true) {
                        inspector.show(.changes)
                    }
                }
                // A phone has no room for it beside the name, so there it is in the menu.
                if sizeClass == .regular, !assets.isEmpty {
                    Button { show(Slideshow(assets)) } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "photo.on.rectangle")
                            Text("\(assets.count)").font(.caption.weight(.medium).monospacedDigit())
                        }
                        .fixedSize()
                    }
                    .accessibilityLabel("Attachments")
                    .accessibilityValue(assets.count == 1 ? "1 item" : "\(assets.count) items")
                }
                Menu {
                    if sizeClass != .regular, !assets.isEmpty {
                        Button("Attachments (\(assets.count))", systemImage: "photo.on.rectangle") {
                            show(Slideshow(assets))
                        }
                    }
                    Menu {
                        Picker("Thinking", selection: $thinking) {
                            ForEach(ThinkingDisplay.allCases, id: \.self) { display in
                                // A menu shows the second text as the row's subtitle.
                                Button {} label: {
                                    Text(display.title)
                                    Text(display.detail)
                                }
                                .tag(display)
                            }
                        }
                        .pickerStyle(.inline)
                    } label: {
                        Label("Thinking", systemImage: "brain")
                        Text(thinking.title)
                    }
                    if gateway.hasUsage {
                        Button("Usage", systemImage: "gauge.medium") { showingUsage = true }
                    }
                } label: {
                    Label("Chat controls", systemImage: "slider.horizontal.3")
                }
                .accessibilityIdentifier("chat controls")
            }
        }
        .sheet(isPresented: $showingUsage) { UsageSheet() }
        .fullScreenCover(item: $slideshow) { SlideshowView($0) }
        .onChange(of: openedAsset) { _, content in
            guard let content else { return }
            openedAsset = nil
            // A file tapped earlier can arrive while another is being looked at.
            if slideshow == nil { show(Slideshow(assets, at: content)) }
        }
        .task(id: SessionAsset.sources(transcript?.rows ?? [])) {
            let found = await SessionAsset.all(in: transcript?.rows ?? [])
            if !Task.isCancelled { assets = found }
        }
        .sheet(item: $referenceSessionDraft) { draft in
            NewSessionView(initialProject: draft.project, initialText: draft.text) { newSession in
                referenceSessionDraft = nil
                onOpen(newSession)
            }
        }
        // The fork takes this view's place. Doing that under a sheet still closing leaves the
        // sheet up, emptied and ready to fork again.
        .sheet(item: $forkTarget, onDismiss: openFork) { target in
            ForkSessionView(target: target) { session in
                forked = session
                forkTarget = nil
            }
        }
        .sheet(isPresented: $inspector.showsInspectorSheet, onDismiss: { inspector.sheetClosed() }) {
            InspectorSheet(
                session: session, title: panelTitle(items), isWide: sizeClass == .regular,
                inspector: $inspector
            ) { panelContent(items) }
        }
        .sheet(isPresented: $inspector.showsSideSheet, onDismiss: {
            (slideshow, nextSlideshow) = (nextSlideshow, nil)
        }) {
            if let transcript {
                SideThreadView(
                    session: session,
                    transcript: transcript,
                    thread: $sideThread,
                    isDocked: false,
                    isTyping: $isSideTyping,
                    onClose: { closeSide() },
                    onQuoteToMain: { addQuoteToMain($0) },
                    onReferenceInNewSession: { openReferenceSession($0) }
                )
                .presentationDetents([.medium, .large], selection: $sideDetent)
                .presentationBackgroundInteraction(.enabled(upThrough: .medium))
                .presentationDragIndicator(.visible)
            }
        }
        .onChange(of: roomForInspector, initial: true) { _, inColumn in
            inspector.place(inColumn: inColumn, sideInColumn: sideInColumn)
        }
        .onChange(of: sideInColumn, initial: true) { _, docked in
            inspector.place(inColumn: roomForInspector, sideInColumn: docked)
        }
        .onChange(of: isSideTyping) { _, typing in
            if typing, inspector.showsSideSheet {
                sideDetent = .large
            }
        }
        .onChange(of: gateway.sideReadyNotice) { _, notice in
            guard let notice, notice.session == gateway.key(session) else { return }
            let viewingThatThread = inspector.panel == .side
                && (inspector.showsColumn || inspector.showsSheet)
                && sideThread == notice.thread
            if viewingThatThread {
                gateway.markSideThreadRead(notice.thread, in: session)
                gateway.sideReadyNotice = nil
            } else {
                sideToast = notice
            }
        }
        .task(id: sideToast) {
            guard sideToast != nil, (try? await Task.sleep(for: .seconds(4))) != nil else { return }
            sideToast = nil
        }
        .focusedSceneValue(\.sideThread, canUseSide ? SideThreadActions(
            toggle: { toggleSide() },
            next: { nextSideThread() },
            canNext: inspector.panel == .side
                && (inspector.showsColumn || inspector.showsSheet)
                && (transcript?.sideThreads.count ?? 0) > (sideThread.isEmpty ? 0 : 1)
        ) : nil)
        .environment(\.quoteSelection, transcript?.ended == nil ? $picked : nil)
        .environment(\.sideQuoteSelection, canUseSide ? $sidePicked : nil)
        .onChange(of: picked) { _, quote in
            guard let quote else { return }
            picked = nil
            addQuoteToMain(quote)
        }
        .onChange(of: sidePicked) { _, quote in
            guard let quote else { return }
            sidePicked = nil
            addQuoteToSide(quote)
        }
        .background { OlderTurns(motion: place.motion, isWanted: wantsOlder, layOut: layOutOlder) }
        .task(id: gateway.isTranscriptCurrent) {
            isSlow = false
            guard !gateway.isTranscriptCurrent, (try? await Task.sleep(for: .seconds(1))) != nil else { return }
            isSlow = true
        }
    }

    /// What the Mac is still making of this, or failed to.
    private var launch: Launch? { gateway.launches.first { $0.id == session } }
    /// The message it started with, until the conversation has it.
    private var opening: Outgoing? { gateway.opening(of: session) }

    /// What goes on under a conversation the Mac hasn't sent, or a message it hasn't taken.
    private var starting: String? {
        guard let transcript, transcript.isWorking else { return nil }
        return transcript.preview ?? (opening == nil ? nil : "Thinking")
    }

    /// The messages waiting there, but for the one shown as `opening`.
    private var queued: [String] {
        var queued = transcript?.queued ?? []
        if let message = opening?.message?.trimmingCharacters(in: .whitespacesAndNewlines),
           let index = queued.firstIndex(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines) == message }) {
            queued.remove(at: index)
        }
        return queued
    }

    /// Its row, while it is to do and can be marked done: under its last answer, where reading ends.
    private var sessionToFinish: Session? {
        guard let transcript, !transcript.isWorking, transcript.preview == nil,
              gateway.outgoing(to: session).isEmpty,
              let row = gateway.sessions.first(where: { $0.isNamed(session) }),
              gateway.doneTarget(row) == true else { return nil }
        return row
    }

    private var hasExpandedQuestion: Bool {
        guard let transcript, transcript.isLoaded, transcript.ended == nil,
              let pending = gateway.question(for: session) else { return false }
        return !gateway.questionDraft(for: pending, in: session, startFolded: isTyping || isDictating).folded
    }

    private func conversation(_ items: [TranscriptItem]) -> some View {
        let reading = TranscriptItem.reading(of: items)
        let first = firstLaidOut(of: items)
        let afterWork = Set(zip(items, items.dropFirst()).compactMap { above, item in
            if case .work = above { item.id } else { nil }
        })
        let toFinish = sessionToFinish
        return ScrollView {
            // Not lazy: guessed row heights make the end jump. The Mac sends 400 rows at
            // most to begin with, and most of those fold into lines of work.
            VStack(alignment: .leading, spacing: 0) {
                if transcript?.truncated == true, first == 0 {
                    Text("Earlier messages are on your Mac.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.bottom, 12)
                }
                ForEach(Array(items[first...])) { item in
                    HostedItem(content: ItemView(
                        session: session,
                        item: item,
                        canFork: gateway.canFork && gateway.status == .connected && transcript?.ended == nil
                            && transcript?.preview == nil,
                        canEdit: gateway.canEdit && gateway.status == .connected
                            && transcript?.ended == nil && transcript?.preview == nil && !gateway.isSubmittingEdit(for: session),
                        canQuote: transcript?.ended == nil,
                        canSideQuote: canUseSide,
                        toFinish: item.id == reading?.answer ? toFinish : nil,
                        ci: item.id == reading?.answer ? transcript?.ciLine : nil,
                        open: { inspector.show(.work($0)) },
                        fork: { row in startFork(turn: row.turn, excerpt: row.text) },
                        edit: { row in
                            guard let turn = row.turn, !turn.isEmpty else { return }
                            gateway.beginEdit(turn: turn, prompt: row.text, in: session)
                            gateway.foldQuestion(in: session)
                            // Context-menu dismissal swallows synchronous focus changes on iOS.
                            Task {
                                try? await Task.sleep(for: .milliseconds(150))
                                isTyping = true
                            }
                        },
                        quote: { text in
                            guard let quote = MessageQuote(text, from: .prompt) else { return }
                            gateway.addQuote(quote, to: session)
                            gateway.foldQuestion(in: session)
                            Task {
                                try? await Task.sleep(for: .milliseconds(150))
                                isTyping = true
                            }
                        },
                        sideQuote: { text in
                            guard let quote = MessageQuote(text, from: .prompt) else { return }
                            Task {
                                try? await Task.sleep(for: .milliseconds(150))
                                addQuoteToSide(quote)
                            }
                        }), isGrowing: item.isGrowing)
                        .equatable()
                        .background {
                            if item.id == below || item.id == items[first].id {
                                YFinder { old, new in if item.id == below { keepPlace(movedBy: new - old) } }
                            }
                        }
                        .padding(.top, topSpace(of: item, isFirst: item.id == items.first?.id, isAfterWork: afterWork.contains(item.id)))
                        .background {
                            if item.id == reading?.start {
                                YFinder { _, y in
                                    start = Mark(id: item.id, y: y)
                                    place.glide.stop?.y = y
                                }
                            }
                        }
                }
                if let opening { bubble(opening, isFirst: items.isEmpty) }
                if let starting { WorkingLine(title: starting).padding(.top, 2) }
                if let launch, let problem = launch.problem, !launch.hasMessage {
                    LaunchProblem(
                        problem: problem, retry: { gateway.relaunch(launch.id) }, edit: { onEdit(launch) })
                }
                ForEach(Array(queued.enumerated()), id: \.offset) { _, text in
                    VStack(alignment: .trailing, spacing: 4) {
                        PromptBubble(text: text).opacity(0.6)
                        Text("Waiting").font(.caption2).foregroundStyle(.secondary)
                    }
                    .padding(.top, 14)
                }
                ForEach(gateway.outgoing(to: session).filter { !$0.opens }) { bubble($0) }
                if let ended = transcript?.ended {
                    Label(ended, systemImage: "moon.zzz")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.top, 14)
                }
            }
            .environment(\.pageWatch, place.watch)
            .scrollTargetLayout()
            // Full width even with no rows, or the overlay below is squeezed into none.
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity)
            .coordinateSpace(.named(Self.content))
            .background {
                PageFinder { [place] in
                    place.glide.page = $0
                    place.watch.page = $0
                }
            }
            // Not before it is where reading starts, or it is seen to jump there.
            .opacity(isLanding ? 0 : 1)
        }
        .scrollPosition($position)
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        // Return starts a new line, so the text above the box is what puts the keyboard away.
        .scrollDismissesKeyboard(.interactively)
        .simultaneousGesture(TapGesture().onEnded {
            isTyping = false
            UIApplication.shared.sendAction(
                #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        })
        .onScrollGeometryChange(for: Bool.self) { geometry in
            Self.left(geometry) <= Self.nearEnd
        } action: { _, atEnd in
            isAtEnd = atEnd
        }
        .onScrollGeometryChange(for: Extent.self) { geometry in
            Extent(
                offset: geometry.contentOffset.y, text: geometry.contentSize.height,
                room: geometry.containerSize.height, left: Self.left(geometry),
                top: geometry.visibleRect.minY + geometry.contentInsets.top)
        } action: { old, new in
            if new.room != old.room { lastResize = .now }
            place.extent = new
            place.watch.update()
            // `keepPlace` sees to it.
            if place.awaited != nil {
                if let target = place.target, abs(new.top - target) < 1 { place.wait(for: nil) }
                return
            }
            // A tap on the status bar: stopping only ever moved it down. More room (a keyboard
            // put away, a rotation) moves it up too, but leaves less below.
            if held != nil, let start, new.room == old.room, new.offset < old.offset, new.left > old.left,
               new.top < start.y - Self.nearEnd { held = nil }
            guard isFollowing, hasLanded else { return }
            let stop = reading.flatMap { stops(at: $0, in: new) ? $0 : nil }
            if new.text != old.text, new.room == old.room, !reduceMotion, place.glide.page != nil,
               place.glide.isActive || new.text > old.text && transcript?.isWorking == true {
                // Follow incoming lines in one motion, not in network-sized jumps.
                place.glide.stop = stop.flatMap { reading in start.map { ($0.y, { rest(at: reading) }) } }
                place.glide.follow()
            } else if new.text > old.text, let stop {
                rest(at: stop)
            } else if old.text != new.text || old.room != new.room {
                position.scrollTo(edge: .bottom)
            } else if new.offset < old.offset, new.left > Self.nearEnd {
                // Rotation moves the offset in the frames *after* the size changes.
                if let lastResize, lastResize.duration(to: .now) < .milliseconds(250) { return }
                // A status-bar tap can race a bottom animation already in flight.
                // Let the reader win even if another line arrives on this frame.
                isFollowing = false
                place.wantsTop = true
                withAnimation(reduceMotion ? nil : .default) { position.scrollTo(edge: .top) }
            }
        }
        .onScrollPhaseChange { _, phase in
            let isMoving = phase != .idle
            if place.motion.isMoving != isMoving { place.motion.isMoving = isMoving }
            place.glide.isSuspended = isMoving
            switch phase {
            case .tracking, .interacting:
                place.glide.cancel()
                place.wasFollowing = phase == .tracking && (isFollowing || place.wasFollowing)
                isFollowing = false
                place.wantsTop = false
                held = nil
                place.isScrolling = true
            case .idle:
                // Not after a jump of our own: the text may have grown past it.
                // The page can trail the end by more than `nearEnd` while text comes in fast.
                if place.isScrolling { isFollowing = isAtEnd || place.wasFollowing }
                place.wasFollowing = false
                place.isScrolling = false
                // The text may have grown past where a jump went.
                if isFollowing, hasLanded, !reduceMotion, transcript?.isWorking == true { place.glide.follow() }
            default: break
            }
        }
        .onDisappear { place.glide.cancel() }
        .onChange(of: transcript?.isLoaded == true, initial: true) { _, isLoaded in
            guard isLoaded, !hasLanded else { return }
            laidOut = tail(of: items)
            land()
        }
        .onChange(of: isTailGone(from: items)) { _, isGone in
            // Another conversation took its place, or its rows have other names now.
            if isGone { laidOut = tail(of: items) }
        }
        .onChange(of: held.map { TranscriptItem.goesOn(after: $0, in: items) }) { _, goesOn in
            // It was said on the way after all: go on with the work, to where the answer starts.
            if goesOn == true { scrollToEnd() }
        }
        .overlay {
            if let transcript, transcript.isLoaded || transcript.ended != nil, !isLanding {
                if transcript.rows.isEmpty, transcript.ended == nil, !transcript.isWorking,
                   transcript.preview == nil, transcript.queued.isEmpty, gateway.outgoing(to: session).isEmpty {
                    ContentUnavailableView("No messages yet", systemImage: "text.bubble")
                }
            } else {
                // A long conversation takes a while, and a bare spinner looks like an empty screen.
                ProgressView("Loading conversation").controlSize(.large)
            }
        }
        .overlay(alignment: .bottom) {
            // Animated here alone: on the page it would also animate `keepPlace`.
            ZStack {
                if !isAtEnd, !isFollowing, hasLanded, !hasExpandedQuestion {
                    Button("Latest", systemImage: "arrow.down", action: followToEnd)
                        .font(.footnote.weight(.medium))
                        .padding(.horizontal, 14)
                        .frame(minHeight: 36)
                        .background(.regularMaterial, in: .capsule)
                        .overlay(Capsule().strokeBorder(Color(.separator), lineWidth: 0.5))
                        .buttonStyle(.plain)
                        .padding(.bottom, 10)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.15), value: isAtEnd || hasExpandedQuestion)
        }
        .overlay(alignment: .top) {
            // Over the text, not above it: the reader's place must not move.
            VStack(spacing: 6) {
                if transcript?.isLoaded == true, !gateway.isTranscriptCurrent,
                   gateway.status != .connected || transcript?.preview == nil && isSlow { staleNotice }
                if let sideToast {
                    Button {
                        let target = sideToast.thread
                        self.sideToast = nil
                        gateway.sideReadyNotice = nil
                        openSide(thread: target, focusInput: false)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.turn.down.right")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(Color.sideThread)
                            Text("Side answer ready")
                                .font(.footnote.weight(.medium))
                            Text("View")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(Color.sideThread)
                        }
                        .padding(.horizontal, 14)
                        .frame(minHeight: 36)
                        .glassEffect()
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .accessibilityIdentifier("side ready toast")
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: sideToast)
        }
        // A bar, so text fades out behind it. Keep one structurally stable `Composer` when
        // folded or with no question so arriving/clearing questions never interrupt typing or dictation.
        .safeAreaBar(edge: .bottom) {
            if let transcript, transcript.isLoaded {
                let pending = transcript.ended == nil ? gateway.question(for: session) : nil
                let draft = pending.map {
                    gateway.questionDraft(for: $0, in: session, startFolded: isTyping || isDictating)
                }
                VStack(spacing: 8) {
                    if let pending, let draft {
                        if !draft.folded {
                            QuestionCardView(
                                pending: pending,
                                draft: draft,
                                canDismiss: gateway.hasQuestions && gateway.status == .connected,
                                onFold: {
                                    draft.cancelAdvance()
                                    withAnimation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.86)) {
                                        draft.folded = true
                                    }
                                },
                                onDismiss: {
                                    draft.cancelAdvance()
                                    gateway.dismissQuestion(pending.id, in: session)
                                },
                                onSubmit: { text in
                                    gateway.answerQuestion(text, questionID: pending.id, in: session)
                                    followToEnd()
                                }
                            )
                            .id(pending.id)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                        } else {
                            QuestionFoldedBar(pending: pending, draft: draft) {
                                isTyping = false
                                withAnimation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.86)) {
                                    draft.folded = false
                                }
                            }
                            .id(pending.id)
                            .padding(.horizontal, 12)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                        }
                    }
                    if draft == nil || draft?.folded == true {
                        Composer(
                            session: session, isWorking: transcript.isWorking && transcript.preview == nil,
                            hasEnded: transcript.ended != nil, choice: transcript.choice,
                            isTyping: $isTyping, isDictating: $isDictating,
                            onSideCommand: canUseSide ? { handleSideCommand($0, files: $1, quotes: $2) } : nil,
                            onSent: followToEnd)
                    }
                }
                .frame(maxWidth: 760)
            }
        }
    }

    private func panelTitle(_ items: [TranscriptItem]) -> String {
        switch inspector.panel {
        case .changes:
            let count = transcript?.changes?.count ?? 0
            return count == 1 ? "1 file changed" : "\(count) files changed"
        case .work(let work):
            let summary = current(work, in: items).summary
            return summary.isEmpty ? "Steps" : summary
        case .side:
            return "Side Thread"
        case nil: return ""
        }
    }

    @ViewBuilder private func panelContent(_ items: [TranscriptItem]) -> some View {
        switch inspector.panel {
        case .changes:
            if let transcript, let changes = transcript.changes {
                ChangesList(changes: changes, isWorking: transcript.isWorking) { inspector.open($0) }
            } else {
                ContentUnavailableView("No changes", systemImage: "doc")
            }
        case .work(let work):
            WorkSteps(work: current(work, in: items)).environment(\.quoteSource, .activity)
                .opensSources(of: session)
        case .side:
            if let transcript {
                SideThreadView(
                    session: session,
                    transcript: transcript,
                    thread: $sideThread,
                    isDocked: false,
                    isTyping: $isSideTyping,
                    onClose: { closeSide() },
                    onQuoteToMain: { addQuoteToMain($0) },
                    onReferenceInNewSession: { openReferenceSession($0) }
                )
            }
        case nil: EmptyView()
        }
    }

    // MARK: - Side thread actions

    private func toggleSide() {
        if inspector.panel == .side, inspector.showsColumn || inspector.showsSheet {
            closeSide()
            return
        }
        let asides = transcript?.asides ?? []
        let saved = gateway.sideSelectedThread[gateway.key(session)]
        let validSaved = saved.flatMap { id in
            id.isEmpty || asides.contains(where: { $0.effectiveThread == id }) ? id : nil
        }
        let chosen = validSaved ?? SideAside.latestThread(from: asides) ?? ""
        openSide(thread: chosen, focusInput: chosen.isEmpty)
    }

    private func openSide(thread wanted: String, focusInput: Bool) {
        guard canUseSide else { return }
        sideToast = nil
        if gateway.sideReadyNotice?.thread == wanted { gateway.sideReadyNotice = nil }
        sideThread = wanted
        gateway.sideSelectedThread[gateway.key(session)] = wanted
        isTyping = false
        sideDetent = focusInput ? .large : .medium
        inspector.show(.side)
        if !wanted.isEmpty { gateway.markSideThreadRead(wanted, in: session) }
        if focusInput {
            Task {
                try? await Task.sleep(for: .milliseconds(150))
                isSideTyping = true
            }
        }
    }

    /// A half-height side thread leaves the conversation in reach, but nothing opens over it.
    private func show(_ slideshow: Slideshow?) {
        if inspector.showsSideSheet {
            nextSlideshow = slideshow
            closeSide()
        } else {
            self.slideshow = slideshow
        }
    }

    private func closeSide() {
        isSideTyping = false
        inspector.close()
    }

    private func nextSideThread() {
        guard let next = SideAside.nextThread(after: sideThread, in: transcript?.asides ?? []) else { return }
        sideThread = next
        gateway.sideSelectedThread[gateway.key(session)] = next
        gateway.markSideThreadRead(next, in: session)
    }

    private func handleSideCommand(_ argument: String, files: [Attachment], quotes: [MessageQuote]) {
        if argument.isEmpty && files.isEmpty {
            if !quotes.isEmpty {
                for quote in quotes { gateway.addSideQuote(quote, to: session, thread: "") }
                openSide(thread: "", focusInput: true)
            } else {
                let asides = transcript?.asides ?? []
                let chosen = SideAside.latestThread(from: asides) ?? ""
                openSide(thread: chosen, focusInput: true)
            }
            return
        }
        openSide(thread: "", focusInput: false)
        Task {
            let (newThread, _) = await gateway.askSideDirect(
                in: session, argument: argument, files: files, quotes: quotes)
            if let newThread, !newThread.isEmpty,
               sideThread.isEmpty, inspector.panel == .side,
               inspector.showsColumn || inspector.showsSideSheet {
                sideThread = newThread
                gateway.sideSelectedThread[gateway.key(session)] = newThread
            }
        }
    }

    private func addQuoteToMain(_ quote: MessageQuote) {
        guard let transcript, transcript.ended == nil else { return }
        gateway.addQuote(quote, to: session)
        gateway.foldQuestion(in: session)
        if !inspector.activePanelInColumn { inspector.close() }
        isSideTyping = false
        isTyping = true
    }

    private func addQuoteToSide(_ quote: MessageQuote) {
        guard canUseSide else { return }
        let targetThread: String
        if inspector.panel == .side, inspector.showsColumn || inspector.showsSheet {
            targetThread = sideThread
        } else {
            targetThread = ""
        }
        gateway.addSideQuote(quote, to: session, thread: targetThread)
        openSide(thread: targetThread, focusInput: true)
    }

    private func openReferenceSession(_ text: String) {
        let projectPath = gateway.sessions.first(where: { $0.isNamed(session) })?.projectPath
        if !inspector.activePanelInColumn { closeSide() }
        Task {
            // Wait for sheet dismissal on iPhone/portrait iPad before presenting NewSessionView.
            if !sideInColumn { try? await Task.sleep(for: .milliseconds(350)) }
            referenceSessionDraft = ReferenceDraft(project: projectPath, text: text)
        }
    }

    /// The opened turn as it is now: new steps arrive.
    private func current(_ work: Work, in items: [TranscriptItem]) -> Work {
        items.lazy.compactMap { item in
            if case .work(let now) = item, now.id == work.id { now } else { nil }
        }.first ?? work.visible(in: thinking)
    }

    private var title: String {
        gateway.sessions.first { $0.isNamed(session) }?.title ?? launch?.title ?? "Session"
    }

    private func bubble(_ item: Outgoing, isFirst: Bool = false) -> OutgoingBubble {
        // The first message goes with the launch. One written since is a message like any other.
        let launch = item.opens ? launch : nil
        return OutgoingBubble(item: item, hold: gateway.hold(on: session), isFirst: isFirst) {
            if let launch { gateway.relaunch(launch.id) } else { gateway.resend(item, to: session) }
        } edit: {
            if let launch { onEdit(launch) } else { gateway.edit(item, to: session) }
        }
    }

    private func openFork() {
        guard let session = forked else { return }
        forked = nil
        onOpen(session)
    }

    private func startFork(turn: String?, excerpt: String?) {
        // The last one is about to take this view's place.
        guard forked == nil else { return }
        // Or the keyboard comes back between the sheet closing and the fork opening.
        isTyping = false
        let model = transcript?.choice
            ?? gateway.sessions.first { $0.isNamed(session) }.map { ModelChoice(model: $0.model) }
            ?? ModelChoice()
        forkTarget = ForkTarget(
            session: session,
            title: title,
            turn: turn,
            excerpt: excerpt.flatMap { ForkTarget.excerpt(from: $0) },
            choice: model,
            isWorking: transcript?.isWorking == true,
            hasUncommittedChanges: transcript?.changes?.state == "uncommitted",
            isChoiceExact: transcript?.choice != nil)
    }

    private var staleNotice: some View {
        HStack(spacing: 6) {
            if let server = store.selected {
                let state = gateway.state(of: server)
                Text(state == .connected ? "Updating" : state.title)
                Text("·")
                LastSeen(date: gateway.machines.lastSeen[server.id])
                if case .failed = gateway.status {
                    Button("Try Again") { gateway.retry() }.fontWeight(.semibold)
                }
            }
        }
        .font(.footnote)
        .padding(.horizontal, 14)
        .frame(minHeight: 34)
        .background(.regularMaterial, in: .capsule)
        .overlay(Capsule().strokeBorder(Color(.separator), lineWidth: 0.5))
        .padding(.top, 8)
    }

    /// Whether going on to the end would take the start of the answer off the top. Not when
    /// it is off already: the reader chose to be past it.
    private func stops(at reading: TranscriptItem.Reading, in extent: Extent) -> Bool {
        guard reading.answer != passed, let start, start.id == reading.start,
              // What grew may be a message below the answer, which is to be seen.
              transcript?.queued.isEmpty != false, gateway.outgoing(to: session).isEmpty
        else { return false }
        return extent.top <= start.y && extent.top + extent.left > start.y
    }

    /// Following ends here, for the reader to go on from.
    private func rest(at reading: TranscriptItem.Reading) {
        isFollowing = false
        passed = reading.answer
        held = reading.answer
        // Also when it is there already, or SwiftUI goes back to the end on a rotation.
        position.scrollTo(id: reading.start, anchor: .top)
    }

    /// Where to start reading: a finished answer, under its line of work, else what is
    /// happening now.
    private func land() {
        landing?.cancel()
        landing = Task {
            // Once it is laid out: scrolling to what has no place yet does nothing.
            guard (try? await Task.sleep(for: .milliseconds(50))) != nil else { return }
            // A screenful at least, or what shows would move down as older turns come in. Not for
            // ever: nothing stops this if the screen goes, and it can be told so while it stays.
            for _ in 0..<40 {
                guard laidOut != .all, let extent = place.extent, extent.text < extent.room else { break }
                addOlder()
                guard (try? await Task.sleep(for: .milliseconds(50))) != nil else { return }
            }
            // As they are by now: the Mac's rows can have taken the place of a copy's.
            let items = conversationItems
            if transcript?.isWorking != true, let reading = TranscriptItem.reading(of: items) {
                isFollowing = false
                position.scrollTo(id: reading.start, anchor: .top)
            } else {
                position.scrollTo(edge: .bottom)
            }
            guard (try? await Task.sleep(for: .milliseconds(100))) != nil else { return }
            hasLanded = true
            // An answer coming in can have grown past the end meanwhile.
            if !place.isScrolling { isFollowing = isAtEnd || transcript?.isWorking == true }
            gateway.shown(session)
        }
    }

    private var isLanding: Bool { transcript?.isLoaded == true && transcript?.preview == nil && !hasLanded }

    /// Named, as where it begins would change while an answer grows.
    private func tail(of items: [TranscriptItem]) -> LaidOut {
        let first = TranscriptItem.turns(before: items.count, of: items)
        return first == 0 ? .all : .from(items[first].id)
    }

    private func isTailGone(from items: [TranscriptItem]) -> Bool {
        guard case .from(let id) = laidOut else { return false }
        return !items.contains { $0.id == id }
    }

    private func firstLaidOut(of items: [TranscriptItem]) -> Int {
        switch laidOut {
        case .latest: TranscriptItem.turns(before: items.count, of: items)
        case .from(let id):
            items.firstIndex { $0.id == id } ?? TranscriptItem.turns(before: items.count, of: items)
        case .all: 0
        }
    }

    /// Not under a moving finger. Nor while following an answer still coming in, which scrolls
    /// by itself all the time, at the end and far from what is missing.
    private var wantsOlder: Bool {
        hasLanded && laidOut != .all && !(isFollowing && transcript?.isWorking == true)
    }

    private var canLayOutOlder: Bool { wantsOlder && !place.motion.isMoving }

    /// Cancelled when `canLayOutOlder` no longer holds, and run again once it does.
    private func layOutOlder() async {
        while canLayOutOlder {
            // Until the last ones are in place, then with room for a tap in between.
            for step in 0..<50 where place.awaited != nil || step < 2 {
                guard (try? await Task.sleep(for: .milliseconds(20))) != nil else { return }
            }
            // With `.all` this task is cancelled, before they are in place.
            guard let id = addOlder() else { return }
            place.wait(for: id)
            below = id
            Task {
                // In case they take no room, or are gone again.
                try? await Task.sleep(for: .seconds(1))
                guard place.awaited == id else { return }
                place.wait(for: nil)
                if isFollowing { position.scrollTo(edge: .bottom) }
            }
        }
    }

    /// Lay out the batch of turns before those there are. Returns the item they come in above.
    @discardableResult private func addOlder() -> String? {
        let items = conversationItems
        let now = firstLaidOut(of: items)
        let first = TranscriptItem.turns(before: now, of: items)
        laidOut = first == 0 ? .all : .from(items[first].id)
        return now > 0 ? items[now].id : nil
    }

    /// Older turns came in above what the reader sees. Scroll by as much in the same frame, so
    /// nothing is seen to move. Not by how much the whole grew: an answer may be growing too.
    private func keepPlace(movedBy distance: CGFloat) {
        guard distance > 0, place.awaited != nil, place.target == nil else { return }
        guard !place.wantsTop, let extent = place.extent else { return place.wait(for: nil) }
        let target = extent.top + distance
        place.target = target
        var still = Transaction()
        still.disablesAnimations = true
        withTransaction(still) { position.scrollTo(y: target) }
    }

    /// The reader asked for the end: the answer above it doesn't stop them on the way.
    private func followToEnd() {
        let items = conversationItems
        if let reading = TranscriptItem.reading(of: items) { passed = reading.answer }
        scrollToEnd()
    }

    private func scrollToEnd() {
        isFollowing = true
        held = nil
        place.glide.stop = nil
        withAnimation { position.scrollTo(edge: .bottom) }
    }

    private func topSpace(of item: TranscriptItem, isFirst: Bool, isAfterWork: Bool) -> CGFloat {
        if isFirst { return 0 }
        switch item {
        case .prompt: return 20
        // Its tap target has room of its own.
        case .work: return 2
        case .answer: return isAfterWork ? 6 : 16
        case .note: return 10
        }
    }
}

private struct ItemView: View, Equatable {
    /// Its name can change while it is open, and the actions below go by it.
    let session: String
    let item: TranscriptItem
    let canFork: Bool
    let canEdit: Bool
    let canQuote: Bool
    let canSideQuote: Bool
    /// The session, when this is the answer it ends in.
    let toFinish: Session?
    /// What CI says of the work it ends in.
    let ci: CommitCI?
    let open: (Work) -> Void
    let fork: (Row) -> Void
    let edit: (Row) -> Void
    let quote: (String) -> Void
    let sideQuote: (String) -> Void

    @Environment(\.colorSchemeContrast) private var contrast

    /// All but the actions. Those only go by the item, the session and what is current when they run,
    /// so old ones do as well, and the page changes far more often than any one item.
    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.session == b.session && a.item == b.item && a.canFork == b.canFork && a.canEdit == b.canEdit
            && a.canQuote == b.canQuote && a.canSideQuote == b.canSideQuote && a.toFinish == b.toFinish && a.ci == b.ci
    }

    var body: some View {
        switch item {
        case .prompt(let row):
            PromptBubble(
                text: row.text, media: row.media,
                onEdit: canEdit && row.turn?.isEmpty == false ? { edit(row) } : nil,
                onQuote: canQuote ? quote : nil,
                onSideQuote: canSideQuote ? sideQuote : nil)
        case .work(let work): WorkLine(work: work) { open(work) }
        case .answer(let row):
            VStack(alignment: .leading, spacing: 2) {
                MarkdownText(markdown: row.text, isStreaming: row.state == "running", media: row.media, sources: row.sources).equatable()
                    .muted(row.muted == true && contrast != .increased)
                if row.state != "running", row.final != false {
                    AnswerActions(
                        markdown: row.text,
                        canFork: canFork && row.turn?.isEmpty == false,
                        toFinish: toFinish,
                        ci: ci,
                        onFork: { fork(row) })
                }
            }
        case .note(let row): NoteView(row: row).environment(\.quoteSource, .activity)
        }
    }
}

/// Subtle per-answer overflow menu right beneath each finished response, and under the last one
/// what puts the session away and what CI says of its work.
private struct AnswerActions: View {
    let markdown: String
    let canFork: Bool
    let toFinish: Session?
    let ci: CommitCI?
    let onFork: () -> Void

    @State private var copied = false
    @ScaledMetric(relativeTo: .footnote) private var height: CGFloat = 36
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(spacing: 6) {
            Menu {
                if canFork {
                    Button("Fork from Here", systemImage: "arrow.triangle.branch", action: onFork)
                }
                Button("Copy", systemImage: "doc.on.doc") {
                    UIPasteboard.general.string = markdown
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        copied = false
                    }
                }
            } label: {
                Image(systemName: copied ? "checkmark" : "ellipsis.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 32, minHeight: 30, alignment: .leading)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("answer actions")
            .accessibilityLabel("Answer actions")
            if copied {
                Text("Copied")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .transition(.opacity)
            }
            if let toFinish {
                doneButton(toFinish)
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
                    .tint(.green)
                    .fixedSize()
                    .accessibilityIdentifier("mark done below")
                    .transition(.opacity)
            }
            if let ci {
                CommitCILine(ci: ci).transition(.opacity)
            }
        }
        // As tall with these as without, since they come a moment after the answer, which
        // must not move under the reader.
        .frame(height: height)
        .animation(.easeOut(duration: 0.15), value: copied)
        .animation(.easeOut(duration: 0.15), value: toFinish == nil)
        .animation(.easeOut(duration: 0.15), value: ci == nil)
    }

    /// Without its name where that would leave no room for what CI says.
    @ViewBuilder private func doneButton(_ session: Session) -> some View {
        if ci != nil, typeSize.isAccessibilitySize {
            DoneButton(session: session).labelStyle(.iconOnly)
        } else {
            DoneButton(session: session)
        }
    }
}

/// Reserve the same space while the Mac is looking up a paste and while it loads.
private struct PromptPictures: View {
    let images: [SentMessage.File]
    @State private var opened: URL?
    private let side: CGFloat = 76

    var body: some View {
        ViewThatFits(in: .horizontal) {
            strip.fixedSize()
            ScrollView(.horizontal) { strip }.scrollIndicators(.hidden)
        }
        .quickLookPreview($opened)
        .tracksNearness()
    }

    private var strip: some View {
        HStack(spacing: 6) {
            ForEach(images) { image in
                Group {
                    if let file = image.media, file.pending != true, file.missing == nil {
                        PictureTile(file: file, caption: image.name, open: { opened = $0 }, thumbnailSide: side)
                            .frame(width: side, height: side)
                    } else {
                        Image(systemName: "photo")
                            .frame(width: image.media == nil ? nil : side, height: image.media == nil ? nil : side)
                            .accessibilityLabel(image.name)
                    }
                }
                .accessibilityIdentifier("sent image")
            }
        }
    }
}

struct PromptBubble: View {
    private static let foldedLines = 8

    /// As the model got it.
    private let sent: String
    /// What was typed, apart from the quotes.
    private let text: String
    private let quotes: [PromptQuote]
    private let files: [SentMessage.File]
    private let tint: Color
    private let leadingInset: CGFloat
    private let onEdit: (() -> Void)?
    private let onQuote: ((String) -> Void)?
    private let onSideQuote: ((String) -> Void)?
    @State private var isOpen = false
    @Environment(\.colorScheme) private var scheme

    init(
        text: String, media: [MediaFile]? = nil, tint: Color = .accentColor,
        leadingInset: CGFloat = 44, onEdit: (() -> Void)? = nil,
        onQuote: ((String) -> Void)? = nil, onSideQuote: ((String) -> Void)? = nil
    ) {
        let parts = PromptQuote.split(of: text)
        // A picture named in a quote wasn't sent with this message.
        let message = SentMessage(parts?.text ?? text, media: media)
        sent = text
        quotes = parts?.quotes ?? []
        self.text = message.text
        files = message.files
        self.tint = tint
        self.leadingInset = leadingInset
        self.onEdit = onEdit
        self.onQuote = onQuote
        self.onSideQuote = onSideQuote
    }

    /// About what fits in the folded lines. Exact is not worth measuring for.
    private var isLong: Bool {
        text.count > 320 || text.components(separatedBy: "\n").count > Self.foldedLines
    }

    private var hasWords: Bool { !text.isEmpty || !quotes.isEmpty }

    private var hasActions: Bool {
        onEdit != nil || hasWords
    }

    var body: some View {
        let answers = AnsweredQuestion.parse(text)
        VStack(alignment: .leading, spacing: 6) {
            // Above the words, as in the message box.
            let images = files.filter(\.isImage)
            if !images.isEmpty { PromptPictures(images: images) }
            ForEach(files.filter { !$0.isImage }) { file in
                Label(file.name, systemImage: "doc")
                    .font(.footnote.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            ForEach(Array(quotes.enumerated()), id: \.offset) { _, quote in
                SentQuote(quote).padding(.vertical, 2)
            }
            if let answers {
                AnsweredQuestionsList(answers: answers)
            } else {
                if !text.isEmpty {
                    Text(text)
                        .font(.body)
                        .lineLimit(isLong && !isOpen ? Self.foldedLines : nil)
                }
                if isLong {
                    Button(isOpen ? "Show less" : "Show more") { isOpen.toggle() }
                        .font(.footnote.weight(.medium))
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, answers == nil ? 10 : 12)
        .background(
            tint.opacity(
                answers == nil
                    ? (scheme == .dark ? 0.3 : 0.14)
                    : (scheme == .dark ? 0.20 : 0.09)
            ),
            in: .rect(cornerRadius: 18)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(tint.opacity(scheme == .dark ? 0.22 : 0.16), lineWidth: answers == nil ? 0 : 0.5)
        )
        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 18))
        .contextMenu {
            if hasActions {
                if let onEdit {
                    Button("Edit", systemImage: "square.and.pencil", action: onEdit)
                }
                if hasWords {
                    Button("Copy", systemImage: "doc.on.doc") {
                        UIPasteboard.general.string = SentMessage(sent).text
                    }
                    if let onQuote, !text.isEmpty {
                        Button("Add to Message", systemImage: "text.quote") { onQuote(text) }
                    }
                    if let onSideQuote, !text.isEmpty {
                        Button("Ask in Side Thread", systemImage: "arrow.turn.down.right") { onSideQuote(text) }
                    }
                }
            }
        }
        .frame(maxWidth: 540, alignment: .trailing)
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, leadingInset)
    }
}

private struct AnsweredQuestionsList: View {
    let answers: [AnsweredQuestion]
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(answers.enumerated()), id: \.offset) { index, item in
                if index > 0 {
                    Rectangle()
                        .fill(Color.accentColor.opacity(scheme == .dark ? 0.24 : 0.18))
                        .frame(height: 0.5)
                        .padding(.vertical, 10)
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text(item.question)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if !item.picked.isEmpty {
                        AnswerPillFlow(spacing: 6) {
                            ForEach(Array(item.picked.enumerated()), id: \.offset) { _, option in
                                HStack(spacing: 5) {
                                    Image(systemName: "checkmark")
                                        .font(.caption2.weight(.bold))
                                        .foregroundStyle(Color.accentColor)
                                        .accessibilityHidden(true)
                                    Text(option)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                }
                                .padding(.leading, 8)
                                .padding(.trailing, 10)
                                .padding(.vertical, 4)
                                .background(
                                    Color.accentColor.opacity(scheme == .dark ? 0.24 : 0.15),
                                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                                )
                            }
                        }
                        .padding(.top, 1)
                    }
                    if !item.typed.isEmpty {
                        Text(item.typed)
                            .font(.body)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if item.skipped && item.picked.isEmpty {
                        Text(AnsweredQuestion.skippedText)
                            .font(.subheadline.italic())
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}

private struct AnswerPillFlow: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        let childProposal = ProposedViewSize(width: maxWidth.isFinite ? maxWidth : nil, height: nil)
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var widest: CGFloat = 0
        for view in subviews {
            let measured = view.sizeThatFits(childProposal)
            let width = maxWidth.isFinite ? min(measured.width, maxWidth) : measured.width
            if x > 0 && x + spacing + width > maxWidth {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            let originX = x == 0 ? 0 : x + spacing
            x = originX + width
            rowHeight = max(rowHeight, measured.height)
            widest = max(widest, x)
        }
        return CGSize(width: widest, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let childProposal = ProposedViewSize(width: bounds.width, height: nil)
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        for view in subviews {
            let measured = view.sizeThatFits(childProposal)
            let width = min(measured.width, bounds.width)
            if x > 0 && x + spacing + width > bounds.width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            let originX = x == 0 ? 0 : x + spacing
            view.place(
                at: CGPoint(x: bounds.minX + originX, y: bounds.minY + y),
                proposal: ProposedViewSize(width: width, height: measured.height)
            )
            x = originX + width
            rowHeight = max(rowHeight, measured.height)
        }
    }
}

private struct NoteView: View {
    let row: Row

    var body: some View {
        if row.state == "failed" || row.state == "warning" {
            let color: Color = row.state == "failed" ? .red : .orange
            Label {
                TranscriptText(text: AttributedString(row.text), style: .subheadline)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(color)
            }
            .font(.subheadline)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(color.opacity(0.1), in: .rect(cornerRadius: 12))
        } else {
            TranscriptText(text: AttributedString(row.text), style: .footnote, secondary: true)
        }
    }
}
