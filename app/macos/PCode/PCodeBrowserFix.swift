import AppKit
import Combine
import SwiftUI

// "Fix in Project": point at an element, describe what's wrong, and hand a reviewable brief
// to a coding session as an unsent draft, optionally sharing the tab so the agent can
// verify the fix there.
//
// Safety model (on top of pointing's own, see PCodeBrowserPoint.swift):
// - Only reachable from a pick, so only from tabs whose profile allows the agent, and never
//   on sign-in pages. Availability is checked again when the draft is inserted.
// - Everything page-derived (element snippet, console errors, failed requests, source hints)
//   sits inside PCodeBrowserBrief's untrusted labels, sanitized and bounded. Console text is
//   already scrubbed of tokens by the store; URL queries are stripped again here.
// - The draft is inserted, never sent. Sharing the tab goes through `shareBrowser`, the same
//   path as `/browser`, and only when the user leaves the checkbox on.

// MARK: - Brief text

enum PCodeBrowserFixBrief {
    static let maxConsoleErrors = 5
    static let maxFailedRequests = 5
    static let maxSourceHints = 8
    static let maxLineLength = 300
    static let maxDescriptionLength = 4000

    struct Context: Equatable {
        /// What the user says is wrong (their own words, so outside the untrusted block).
        var description: String
        var snippet: String
        /// Already sanitized (`pageURL(_:)`).
        var pageURL: String?
        var consoleErrors: [String] = []
        var failedRequests: [String] = []
        var sourceHints: [String] = []
        /// A saved screenshot's prompt reference (`PCodePastedImage.reference`).
        var screenshotReference: String?
        /// The tab is being shared with the session: the draft asks to verify there. (Its
        /// title is the page's own text, so it is never named outside the untrusted block.)
        var sharesTab = false
    }

    static let lead = "Fix this in the project:"

    /// An http(s) page served from this machine: `localhost`, `*.localhost`, `127.0.0.0/8` or
    /// `::1`. Not any IP address (the address bar's `isLocal` takes those as "looks like a URL").
    static func isLocalDevPage(_ url: URL?) -> Bool {
        guard let url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              var host = url.host?.lowercased(), !host.isEmpty else { return false }
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        if host == "localhost" || host.hasSuffix(".localhost") || host == "::1" { return true }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts[0] == "127"
            && parts.allSatisfy { !$0.isEmpty && $0.count <= 3 && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber)
                && Int($0)! <= 255 }
    }

    static func pageURL(_ url: URL?) -> String? {
        url.flatMap(PCodeBrowserPointSnippet.sanitizedURL)
    }

    /// The most recent console errors and failed requests since `since` (the current
    /// document's commit), newest last, bounded and cleaned.
    static func recentProblems(
        _ all: [PCodeBrowserConsoleEntry], since: Date? = nil
    ) -> (console: [String], requests: [String]) {
        let entries = since.map { start in all.filter { $0.timestamp >= start } } ?? all
        let console = entries.filter { $0.level == "error" }.suffix(maxConsoleErrors).map { clean($0.message) }
        let requests = entries.filter { $0.level == "network" }.suffix(maxFailedRequests).map { clean($0.message) }
        return (console.filter { !$0.isEmpty }, requests.filter { !$0.isEmpty })
    }

    /// One line: sanitized, URL credentials, query strings and fragments dropped, length capped.
    static func clean(_ text: String) -> String {
        let stripped = text
            .replacingOccurrences(
                of: #"(?i)\b((?:https?|wss?)://)[^\s/?#@"'<>]*@"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(
                of: #"(?i)(\b(?:https?|wss?)://[^\s?#"'<>]*|(?<![\w/])/[\w.~%-][^\s?#"'<>]*)[?#][^\s"'<>]*"#,
                with: "$1", options: .regularExpression)
        return PCodeBrowserPointSnippet.collapse(PCodeBrowserBrief.sanitized(stripped), limit: maxLineLength)
    }

    /// The page-derived part of the brief, before labeling.
    static func untrustedBody(_ context: Context) -> String {
        var lines: [String] = []
        if let url = context.pageURL, !url.isEmpty { lines.append("Page: \(url)") }
        lines.append(context.snippet)
        func section(_ title: String, _ items: [String], limit: Int) {
            let items = items.suffix(limit).map(clean).filter { !$0.isEmpty }
            guard !items.isEmpty else { return }
            lines.append("\(title) (\(items.count)):")
            lines.append(contentsOf: items.map { "- \($0)" })
        }
        section("Recent console errors", context.consoleErrors, limit: maxConsoleErrors)
        section("Failed requests", context.failedRequests, limit: maxFailedRequests)
        section("Source hints from the local dev server", context.sourceHints, limit: maxSourceHints)
        return lines.joined(separator: "\n")
    }

    private static func description(_ context: Context) -> String {
        String(PCodeBrowserBrief.sanitized(context.description).prefix(maxDescriptionLength))
    }

    /// Lines after the untrusted block: written by pcode, not the page.
    private static func trailer(_ context: Context) -> [String] {
        var lines: [String] = []
        if let reference = context.screenshotReference { lines.append("Screenshot of the element: \(reference)") }
        if context.sharesTab {
            lines.append(
                "I'm sharing this page's browser tab with this session. After fixing it, reload that tab and "
                    + "verify the problem is gone. If you can't use the tab, tell me instead of guessing.")
        }
        return lines
    }

    /// The draft for a native composer; nil without a description or page context.
    static func composerText(_ context: Context) -> String? {
        let what = description(context)
        guard !what.isEmpty, let block = PCodeBrowserBrief.composerText(for: untrustedBody(context)) else { return nil }
        let tail = trailer(context).map { $0 + "\n" }.joined()
        return "\(lead) \(what)\n\n\(block)\(tail)"
    }

    /// The draft for a terminal composer, on one line (see `PCodeBrowserBrief.terminalText`).
    static func terminalText(_ context: Context) -> String? {
        let what = oneLine(description(context))
        guard !what.isEmpty, let block = PCodeBrowserBrief.terminalText(for: untrustedBody(context)) else { return nil }
        let tail = trailer(context).map { oneLine($0) + " " }.joined()
        return "\(lead) \(what) \(block)\(tail)"
    }

    private static func oneLine(_ text: String) -> String {
        PCodeBrowserBrief.sanitized(text).replacingOccurrences(of: "\t", with: " ")
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}

// MARK: - Source hints

/// Framework data attributes and entry-module paths the pick script reports, kept only for
/// local dev servers and only when they look like file references.
enum PCodeBrowserFixSourceHints {
    static let attributes: [String] = [
        "data-source-file", "data-source-line", "data-source", "data-inspector-relative-path",
        "data-inspector-line", "data-astro-source-file", "data-astro-source-loc", "data-v-inspector",
        "data-component", "data-component-name",
    ]
    static let frameworks: [(key: String, name: String)] = [
        ("next", "Next.js"), ("nuxt", "Nuxt"), ("vue", "Vue"), ("angular", "Angular"), ("astro", "Astro"),
        ("svelte", "Svelte"), ("react", "React"), ("vite", "Vite"),
    ]
    static let maxValueLength = 160
    static let maxModules = 3

    private static let safeValue = #"^[A-Za-z0-9_./@:~+\- ]+$"#

    static func lines(from result: [String: Any], pageURL: URL?) -> [String] {
        guard PCodeBrowserFixBrief.isLocalDevPage(pageURL) else { return [] }
        var lines: [String] = []
        let found = Set((result["frameworks"] as? [Any] ?? []).compactMap { $0 as? String })
        let names = frameworks.filter { found.contains($0.key) }.map(\.name)
        if !names.isEmpty { lines.append("Framework: " + names.joined(separator: ", ")) }

        var seen = Set<String>()
        for item in result["hints"] as? [Any] ?? [] {
            guard let pair = item as? [Any], pair.count == 2, let rawName = pair[0] as? String,
                  let rawValue = pair[1] as? String else { continue }
            let name = rawName.lowercased()
            let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard attributes.contains(name), isSafe(value) else { continue }
            let line = "\(name)=\"\(value)\""
            if seen.insert(line).inserted { lines.append(line) }
            if lines.count >= PCodeBrowserFixBrief.maxSourceHints { return lines }
        }

        var modules: [String] = []
        for item in result["modules"] as? [Any] ?? [] {
            guard let path = item as? String, path.hasPrefix("/"), isSafe(path), !modules.contains(path) else { continue }
            modules.append(path)
            if modules.count >= maxModules { break }
        }
        if !modules.isEmpty { lines.append("Entry modules: " + modules.joined(separator: ", ")) }
        return Array(lines.prefix(PCodeBrowserFixBrief.maxSourceHints))
    }

    private static func isSafe(_ value: String) -> Bool {
        !value.isEmpty && value.count <= maxValueLength && value.range(of: safeValue, options: .regularExpression) != nil
    }
}

// MARK: - Targets

enum PCodeBrowserFixTarget: Hashable {
    case pane(UUID)
    case newSession(String)
}

enum PCodeBrowserFixTargets {
    struct Candidate: Equatable {
        let id: UUID
        let projectPath: String
        /// The tab already lives in this session's browser.
        let ownsTab: Bool
    }

    /// Sessions first (the tab's own session, then sessions in the tab's project, then the
    /// rest in their given order), then "new session" for each project, the tab's first.
    static func ordered(panes: [Candidate], tabProject: String?, projects: [String]) -> [PCodeBrowserFixTarget] {
        let project = tabProject.map(trimmed)
        func rank(_ pane: Candidate) -> Int {
            if pane.ownsTab { return 0 }
            if let project, trimmed(pane.projectPath) == project { return 1 }
            return 2
        }
        let sessions = panes.enumerated()
            .sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }
            .map { PCodeBrowserFixTarget.pane($0.element.id) }
        var paths = projects.map(trimmed)
        if let project {
            paths.removeAll { $0 == project }
            paths.insert(project, at: 0)
        }
        var seen = Set<String>()
        let fresh = paths.filter { !$0.isEmpty && seen.insert($0).inserted }.map(PCodeBrowserFixTarget.newSession)
        return sessions + fresh
    }

    private static func trimmed(_ path: String) -> String {
        path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }
}

// MARK: - Handoff

@MainActor
enum PCodeBrowserFixHandoff {
    /// Shares waiting for a new session's host to attach, keyed per request.
    private static var waiters: [UUID: AnyCancellable] = [:]
    static let attachTimeout: TimeInterval = 120

    /// Puts the draft in `target`'s composer (creating the session if asked), and shares the
    /// tab when `share` is on and the session can take it. Never sends anything.
    static func deliver(
        _ base: PCodeBrowserFixBrief.Context, to target: PCodeBrowserFixTarget, share: Bool,
        tab: PCodeBrowserTab, workspace: PCodeWorkspace,
        canStillShare: @escaping () -> Bool = { true }
    ) {
        let pane: PCodeSessionPane
        switch target {
        case .pane(let id):
            guard let found = workspace.panes.first(where: { $0.id == id }) else { return NSSound.beep() }
            pane = found
        case .newSession(let path):
            let directory = PCodeWorkspace.normalizePath(path)
            let before = workspace.selectedPane
            workspace.newSession(directory: directory, reuseDraft: false)
            // A failed launch leaves the old selection: never fall back to an existing session.
            guard let created = workspace.selectedPane, workspace.projectPath(for: created) == directory,
                  created !== before || created.isBlank else {
                return NSSound.beep()
            }
            pane = created
        }

        var context = base
        let composer = pane.composer
        let sharing = share && composer != nil && !tab.isClosed && canStillShare()
        context.sharesTab = sharing
        if sharing, let composer {
            if composer.connection == .attached {
                workspace.shareBrowser(.share(tab.id), with: pane, toast: { composer.showToast($0) })
            } else {
                shareWhenAttached(
                    tab: tab, pane: pane, composer: composer, workspace: workspace, canStillShare: canStillShare)
            }
        }

        workspace.select(pane)
        if let surface = pane.surface {
            guard let draft = PCodeBrowserFixBrief.terminalText(context) else { return }
            surface.surfaceModel?.sendText(draft)
            DispatchQueue.main.async { Ghostty.moveFocus(to: surface) }
        } else if let composer {
            guard let draft = PCodeBrowserFixBrief.composerText(context) else { return }
            composer.insert(draft)
        }
    }

    /// A new session's host isn't attached yet, and sharing needs it: share once it is.
    private static func shareWhenAttached(
        tab: PCodeBrowserTab,
        pane: PCodeSessionPane,
        composer: PCodeComposerSession,
        workspace: PCodeWorkspace,
        canStillShare: @escaping () -> Bool
    ) {
        final class Flag { var handled = false }
        let key = UUID()
        let flag = Flag()
        waiters[key] = composer.$connection
            .first { state in
                if case .failed = state { return true }
                return state == .attached
            }
            .timeout(.seconds(attachTimeout), scheduler: DispatchQueue.main)
            .receive(on: DispatchQueue.main)
            .sink(
                receiveCompletion: { [weak composer] _ in
                    MainActor.assumeIsolated {
                        waiters[key] = nil
                        if !flag.handled { composer?.showToast("Couldn't share the tab yet. Run /browser to share it.") }
                    }
                },
                receiveValue: { [weak tab, weak pane, weak composer, weak workspace] state in
                    MainActor.assumeIsolated {
                        guard state == .attached, let tab, !tab.isClosed, let pane, let composer, let workspace,
                              workspace.panes.contains(where: { $0 === pane }) else { return }
                        flag.handled = true
                        guard canStillShare() else {
                            composer.showToast("Page changed, so the tab wasn't shared. Run /browser to share it.")
                            return
                        }
                        workspace.shareBrowser(.share(tab.id), with: pane, toast: { composer.showToast($0) })
                    }
                })
    }
}

// MARK: - Review

/// The review step: the user's description, what will be attached, the target session, and
/// a preview of the exact draft. Inserting adds it to the composer unsent.
struct PCodeBrowserFixReview: View {
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var tab: PCodeBrowserTab
    let pick: PCodeBrowserPointPick
    let isStillAllowed: () -> Bool
    let dismiss: () -> Void

    private enum Screenshot: Equatable {
        case capturing
        case ready(Data)
        case unavailable
    }

    @State private var description = ""
    @State private var includeConsole = true
    @State private var includeRequests = true
    @State private var includeHints = true
    @State private var includeScreenshot = true
    @State private var share: Bool
    @State private var targetChoice: PCodeBrowserFixTarget?
    @State private var screenshot: Screenshot = .capturing
    @State private var refusal: String?
    /// Console problems as they were when the review opened.
    @State private var problems: (console: [String], requests: [String])

    init(
        workspace: PCodeWorkspace, tab: PCodeBrowserTab, pick: PCodeBrowserPointPick,
        isStillAllowed: @escaping () -> Bool, dismiss: @escaping () -> Void
    ) {
        self.workspace = workspace
        self.tab = tab
        self.pick = pick
        self.isStillAllowed = isStillAllowed
        self.dismiss = dismiss
        _share = State(initialValue: PCodeBrowserFixBrief.isLocalDevPage(pick.pageURL))
        _problems = State(initialValue: PCodeBrowserFixBrief.recentProblems(
            tab.consoleEntries, since: tab.documentCommittedAt))
    }

    private var targets: [PCodeBrowserFixTarget] {
        let project = workspace.browserRegistry.entries.first { $0.id == tab.id }?.projectPath
            .map(PCodeWorkspace.normalizePath)
        let panes = workspace.panes.map { pane in
            PCodeBrowserFixTargets.Candidate(
                id: pane.id, projectPath: workspace.projectPath(for: pane),
                ownsTab: pane.browserStore.tab(withID: tab.id) === tab)
        }
        return PCodeBrowserFixTargets.ordered(
            panes: panes, tabProject: project, projects: workspace.browserProjectPaths.map(PCodeWorkspace.normalizePath))
    }

    private var target: PCodeBrowserFixTarget? {
        let all = targets
        if let targetChoice, all.contains(targetChoice) { return targetChoice }
        return all.first
    }

    /// Only native composers can share a tab (`/browser`).
    private var targetCanShare: Bool {
        switch target {
        case .pane(let id): return workspace.panes.first { $0.id == id }?.composer != nil
        case .newSession: return true
        case nil: return false
        }
    }

    private var context: PCodeBrowserFixBrief.Context {
        var context = PCodeBrowserFixBrief.Context(
            description: description, snippet: pick.snippet, pageURL: PCodeBrowserFixBrief.pageURL(pick.pageURL))
        if includeConsole { context.consoleErrors = problems.console }
        if includeRequests { context.failedRequests = problems.requests }
        if includeHints { context.sourceHints = pick.sourceHints }
        if includeScreenshot, case .ready = screenshot { context.screenshotReference = "<screenshot>" }
        context.sharesTab = share && targetCanShare
        return context
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Fix in Project", systemImage: "hammer").font(.headline)
            Text("Describe what's wrong. The page details below are added as untrusted text, and the draft is not sent.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            TextEditor(text: $description)
                .font(.body)
                .frame(minHeight: 56, maxHeight: 110)
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.primary.opacity(0.15)))
                .accessibilityLabel("What's wrong")

            VStack(alignment: .leading, spacing: 4) {
                Toggle("Recent console errors (\(problems.console.count))", isOn: $includeConsole)
                    .disabled(problems.console.isEmpty)
                Toggle("Failed requests (\(problems.requests.count))", isOn: $includeRequests)
                    .disabled(problems.requests.isEmpty)
                if !pick.sourceHints.isEmpty {
                    Toggle("Source hints (\(pick.sourceHints.count))", isOn: $includeHints)
                }
                Toggle(screenshotLabel, isOn: $includeScreenshot)
                    .disabled(screenshot == .unavailable || screenshot == .capturing)
                Toggle("Share this tab with the session so it can verify the fix", isOn: $share)
                    .disabled(!targetCanShare)
            }
            .toggleStyle(.checkbox)

            Picker("Session", selection: Binding(get: { target }, set: { targetChoice = $0 })) {
                ForEach(targets, id: \.self) { option in
                    Text(label(option)).tag(Optional(option))
                }
            }

            ScrollView {
                Text(PCodeBrowserFixBrief.composerText(context) ?? "Describe what's wrong to see the draft.")
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .frame(minHeight: 80, maxHeight: 200)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.05)))

            if let refusal {
                Text(refusal).font(.callout).foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: dismiss)
                    .keyboardShortcut(.cancelAction)
                Button("Add to Prompt") { insert() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(target == nil || PCodeBrowserFixBrief.composerText(context) == nil)
            }
        }
        .padding(14)
        .frame(width: 460)
        // Pin the default so a session opening meanwhile can't silently change the target.
        .onAppear { if targetChoice == nil { targetChoice = targets.first } }
        .task { await captureScreenshot() }
    }

    private var screenshotLabel: String {
        switch screenshot {
        case .capturing: return "Screenshot of the element (capturing\u{2026})"
        case .ready: return "Screenshot of the element"
        case .unavailable: return "Screenshot of the element (unavailable)"
        }
    }

    private func label(_ option: PCodeBrowserFixTarget) -> String {
        switch option {
        case .pane(let id):
            guard let pane = workspace.panes.first(where: { $0.id == id }) else { return "Session" }
            return "\(workspace.projectName(for: pane)) \u{2014} \(workspace.displayTitle(for: pane))"
        case .newSession(let path):
            let name = (path as NSString).lastPathComponent
            return "New Session in \(name.isEmpty ? path : name)\u{2026}"
        }
    }

    /// Masked capture of the picked element, only while the tab still shows the picked page.
    private func captureScreenshot() async {
        guard let rect = pick.rect, isStillAllowed(), !tab.isAgentDriving, !tab.isClosed,
              tab.webView.url == pick.pageURL else {
            screenshot = .unavailable
            return
        }
        let bounds = tab.webView.bounds
        let region = rect.insetBy(dx: -8, dy: -8).intersection(bounds)
        guard !region.isNull, region.width >= 1, region.height >= 1,
              let png = await tab.maskedSnapshotPNG(of: region) else {
            screenshot = .unavailable
            return
        }
        screenshot = .ready(png)
    }

    private func insert() {
        // Re-check: the tab may have navigated to a sign-in page or changed profile meanwhile.
        guard !tab.isClosed, isStillAllowed(),
              tab.webView.url.flatMap(PCodeBrowserFixBrief.pageURL) == PCodeBrowserFixBrief.pageURL(pick.pageURL) else {
            refusal = "This page changed or no longer allows the agent. Point at the element again."
            return
        }
        guard let target else { return }
        var base = context
        base.screenshotReference = nil
        base.sharesTab = false
        var capture: Data?
        if includeScreenshot, case .ready(let data) = screenshot { capture = data }
        let png = capture, prepared = base
        let share = share && targetCanShare
        let tab = tab, workspace = workspace, allowed = isStillAllowed,
            expectedURL = PCodeBrowserFixBrief.pageURL(pick.pageURL)
        let canStillShare: () -> Bool = { [weak tab] in
            guard let tab, !tab.isClosed, allowed() else { return false }
            return tab.webView.url.flatMap(PCodeBrowserFixBrief.pageURL) == expectedURL
        }
        dismiss()
        Task { @MainActor in
            var context = prepared
            if let png {
                let saved = await withCheckedContinuation { (cont: CheckedContinuation<PCodePastedImage.Pasted?, Never>) in
                    DispatchQueue.global(qos: .userInitiated).async { cont.resume(returning: PCodePastedImage.save(png)) }
                }
                if let saved, saved.unsendable == nil { context.screenshotReference = saved.reference }
            }
            PCodeBrowserFixHandoff.deliver(
                context, to: target, share: share, tab: tab, workspace: workspace, canStillShare: canStillShare)
        }
    }
}
