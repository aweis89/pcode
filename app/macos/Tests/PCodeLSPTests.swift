import CodeEditSourceEditor
import Combine
import Darwin
import Foundation
import LanguageServerProtocol
import Testing
@testable import Ghostty

struct PCodeLSPTests {
    // MARK: - Registry & config

    @Test func registryFindsServerByExtension() {
        let registry = PCodeLSPRegistry.builtIn
        #expect(registry.server(forPath: "/a/b/main.py")?.id == "python")
        #expect(registry.server(forPath: "/a/App.TSX")?.id == "typescript")
        #expect(registry.server(forPath: "/a/App.tsx")?.languageID(forPath: "/a/App.tsx") == "typescriptreact")
        #expect(registry.server(forPath: "/a/x.mm")?.languageID(forPath: "/a/x.mm") == "objective-cpp")
        #expect(registry.server(forPath: "/a/main.go")?.id == "go")
        #expect(registry.server(forPath: "/a/lib.rs")?.id == "rust")
        #expect(registry.server(forPath: "/a/View.swift")?.id == "swift")
        #expect(registry.server(forPath: "/a/README.md") == nil)
        #expect(registry.server(forPath: "/a/Makefile") == nil)
    }

    @Test func overridesDisableAndReplaceCommands() {
        let registry = PCodeLSPRegistry.builtIn.applying([
            PCodeLSPServerOverride(id: "go", isEnabled: false),
            PCodeLSPServerOverride(id: "python", command: PCodeLSPCommand("/opt/bin/pylsp", ["-v"])),
            PCodeLSPServerOverride(id: "nope", isEnabled: false),
        ])
        #expect(registry.server(id: "go")?.isEnabled == false)
        #expect(registry.server(id: "python")?.commands == [PCodeLSPCommand("/opt/bin/pylsp", ["-v"])])
        #expect(registry.server(id: "python")?.isEnabled == true)
        #expect(registry.servers.count == PCodeLSPRegistry.builtIn.servers.count)
    }

    @Test func overridesRoundTripThroughDefaults() throws {
        let defaults = try #require(UserDefaults(suiteName: "pcode-lsp-tests-\(UUID().uuidString)"))
        #expect(PCodeLSPConfigStore.loadOverrides(defaults: defaults).isEmpty)
        let overrides = [PCodeLSPServerOverride(id: "rust", isEnabled: false)]
        PCodeLSPConfigStore.saveOverrides(overrides, defaults: defaults, notificationCenter: NotificationCenter())
        #expect(PCodeLSPConfigStore.loadOverrides(defaults: defaults) == overrides)
        #expect(PCodeLSPConfigStore.loadRegistry(defaults: defaults).server(id: "rust")?.isEnabled == false)

        // Hand-written JSON may omit optional fields.
        let json = #"[{"id":"go","command":{"executable":"gopls"}}]"#
        defaults.set(Data(json.utf8), forKey: PCodeLSPConfigStore.overridesKey)
        #expect(PCodeLSPConfigStore.loadOverrides(defaults: defaults) == [
            PCodeLSPServerOverride(id: "go", command: PCodeLSPCommand("gopls")),
        ])
        #expect(PCodeLSPCommand.parse("pyright-langserver --stdio") == PCodeLSPCommand("pyright-langserver", ["--stdio"]))
        #expect(PCodeLSPCommand.parse("  ") == nil)
    }

    @Test func launchResolverTriesCandidatesInOrder() throws {
        let python = try #require(PCodeLSPRegistry.builtIn.server(id: "python"))
        let onlyPyright: (String, [String: String]) -> String? = { name, _ in
            name == "pyright-langserver" ? "/env/bin/pyright-langserver" : nil
        }
        let launch = try PCodeLSPLaunchResolver.resolve(
            python, environment: ["PATH": "/env/bin"], workingDirectory: "/proj", resolve: onlyPyright, xcrunFind: { _ in nil }
        ).get()
        #expect(launch.executablePath == "/env/bin/pyright-langserver")
        #expect(launch.arguments == ["--stdio"])
        #expect(launch.environment == ["PATH": "/env/bin"])
        #expect(launch.workingDirectory == "/proj")

        let missing = PCodeLSPLaunchResolver.resolve(
            python, environment: [:], workingDirectory: "/proj", resolve: { _, _ in nil }, xcrunFind: { _ in nil }
        )
        #expect(missing == .failure(.notInstalled(["basedpyright-langserver", "pyright-langserver"])))

        var disabled = python
        disabled.isEnabled = false
        #expect(PCodeLSPLaunchResolver.resolve(disabled, environment: [:], workingDirectory: "/") == .failure(.disabled))

        let swift = try #require(PCodeLSPRegistry.builtIn.server(id: "swift"))
        let viaXcrun = try PCodeLSPLaunchResolver.resolve(
            swift, environment: [:], workingDirectory: "/", resolve: { _, _ in nil },
            xcrunFind: { $0 == "sourcekit-lsp" ? "/Xcode/usr/bin/sourcekit-lsp" : nil }
        ).get()
        #expect(viaXcrun.executablePath == "/Xcode/usr/bin/sourcekit-lsp")
        #expect(PCodeLSPUnavailable.notInstalled(["gopls"]).message.contains("gopls"))
    }

    @Test func workspaceRootIsNearestMarker() {
        let existing: Set<String> = ["/home/me/repo/.git", "/home/me/repo/svc/go.mod"]
        let exists: (String) -> Bool = { existing.contains($0) }
        let markers = ["go.mod", ".git"]
        #expect(PCodeLSPWorkspaceRoot.find(
            forFile: "/home/me/repo/svc/pkg/a.go", markers: markers, sessionDirectory: "/home/me/repo",
            homeDirectory: "/home/me", fileExists: exists
        ) == "/home/me/repo/svc")
        #expect(PCodeLSPWorkspaceRoot.find(
            forFile: "/home/me/repo/tools/b.go", markers: markers, sessionDirectory: "/home/me/repo",
            homeDirectory: "/home/me", fileExists: exists
        ) == "/home/me/repo")
        // No marker: the session directory if the file is inside it, else its folder.
        #expect(PCodeLSPWorkspaceRoot.find(
            forFile: "/home/me/scratch/c.go", markers: markers, sessionDirectory: "/home/me/scratch",
            homeDirectory: "/home/me", fileExists: { _ in false }
        ) == "/home/me/scratch")
        #expect(PCodeLSPWorkspaceRoot.find(
            forFile: "/tmp/x/d.go", markers: markers, sessionDirectory: "/home/me/repo",
            homeDirectory: "/home/me", fileExists: { _ in false }
        ) == "/tmp/x")
        // Never above home: a stray ~/.git doesn't make home the root.
        #expect(PCodeLSPWorkspaceRoot.find(
            forFile: "/home/me/notes/e.go", markers: markers, sessionDirectory: "/home/me/notes",
            homeDirectory: "/home/me", fileExists: { $0 == "/home/me/.git" }
        ) == "/home/me/notes")
    }

    // MARK: - Environment

    @Test func parsesLoginShellEnvironment() {
        var output = Data("\u{1b}[2 q motd noise\n\(PCodeLSPEnvironment.marker)\n".utf8)
        output.append(Data("PATH=/a:/b\0EQ=x=y\0MULTI=line1\nline2\0=bad\0".utf8))
        let env = PCodeLSPEnvironment.parse(output)
        #expect(env == ["PATH": "/a:/b", "EQ": "x=y", "MULTI": "line1\nline2"])
        #expect(PCodeLSPEnvironment.parse(Data("PATH=/a\0".utf8)) == nil)
        // A timed-out read: the unterminated last entry is dropped, not truncated.
        let cut = Data("\(PCodeLSPEnvironment.marker)\nPATH=/a\0HOME=/Us".utf8)
        #expect(PCodeLSPEnvironment.parse(cut) == ["PATH": "/a"])
    }

    // MARK: - Positions

    @Test func convertsOffsetsToLSPPositions() {
        let text = "ab\ncd\r\nef\rgh"
        #expect(PCodeLSPText.position(utf16Offset: 0, in: text) == Position(line: 0, character: 0))
        #expect(PCodeLSPText.position(utf16Offset: 2, in: text) == Position(line: 0, character: 2))
        #expect(PCodeLSPText.position(utf16Offset: 3, in: text) == Position(line: 1, character: 0))
        #expect(PCodeLSPText.position(utf16Offset: 7, in: text) == Position(line: 2, character: 0))
        #expect(PCodeLSPText.position(utf16Offset: 10, in: text) == Position(line: 3, character: 0))
        #expect(PCodeLSPText.position(utf16Offset: 99, in: text) == Position(line: 3, character: 2))

        // UTF-16: an emoji is two code units, as in NSRange.
        let emoji = "x = \"😀\"; y"
        let yOffset = (emoji as NSString).range(of: "y").location
        #expect(PCodeLSPText.position(utf16Offset: yOffset, in: emoji) == Position(line: 0, character: 10))
        #expect(PCodeLSPText.utf16Offset(of: Position(line: 0, character: 10), in: emoji) == yOffset)
    }

    @Test func convertsLSPPositionsToOffsetsAndLines() {
        let text = "ab\ncd\r\nef\rgh"
        #expect(PCodeLSPText.utf16Offset(of: Position(line: 1, character: 1), in: text) == 4)
        #expect(PCodeLSPText.utf16Offset(of: Position(line: 2, character: 0), in: text) == 7)
        // Past the line's end clamps to it (before the break); past the text, to its end.
        #expect(PCodeLSPText.utf16Offset(of: Position(line: 1, character: 50), in: text) == 5)
        #expect(PCodeLSPText.utf16Offset(of: Position(line: 9, character: 0), in: text) == 12)
        #expect(PCodeLSPText.lineText(1, in: text) == "cd")
        #expect(PCodeLSPText.lineText(3, in: text) == "gh")
        #expect(PCodeLSPText.lineText(4, in: text) == nil)
        #expect(PCodeLSPText.lineText(1, in: "a\n") == "")
        let range = LSPRange(start: Position(line: 1, character: 0), end: Position(line: 1, character: 2))
        #expect(PCodeLSPText.range(of: range, in: text) == NSRange(location: 3, length: 2))
        let cursor = PCodeLSPText.cursorPosition(Position(line: 4, character: 7))
        #expect(cursor.start.line == 5 && cursor.start.column == 8)
        #expect(PCodeLSPURI.path(forURI: PCodeLSPURI.uri(forPath: "/tmp/a b/c.py")) == "/tmp/a b/c.py")
        #expect(PCodeLSPURI.path(forURI: "jdt://contents/x") == nil)
    }

    // MARK: - Document versions

    @Test func documentVersionsIncreaseWithEverySend() throws {
        var doc = PCodeLSPDocumentState(uri: "file:///a.py", languageID: "python", text: "v1")
        #expect(!doc.isOpenOnServer)
        doc.update(text: "v1b")
        let beforeOpen = doc.makeChange()
        #expect(beforeOpen == nil) // not open yet: didOpen carries the latest text
        let open = doc.makeOpen()
        #expect(open.textDocument.version == 1)
        #expect(open.textDocument.text == "v1b")
        #expect(open.textDocument.languageId == "python")
        let unchanged = doc.makeChange()
        #expect(unchanged == nil) // nothing new

        doc.update(text: "v2")
        let maybeChange = doc.makeChange()
        let change = try #require(maybeChange)
        #expect(change.textDocument.version == 2)
        #expect(change.contentChanges == [TextDocumentContentChangeEvent(range: nil, rangeLength: nil, text: "v2")])
        #expect(!doc.hasPendingChange)

        // Server died: reopen with a still-higher version.
        doc.markClosedOnServer()
        doc.update(text: "v3")
        let whileClosed = doc.makeChange()
        #expect(whileClosed == nil)
        let reopen = doc.makeOpen()
        #expect(reopen.textDocument.version == 3)
    }

    // MARK: - Definition responses

    @Test func decodesAllDefinitionResponseShapes() throws {
        let range = #"{"start":{"line":3,"character":4},"end":{"line":3,"character":9}}"#
        let name = #"{"start":{"line":3,"character":6},"end":{"line":3,"character":9}}"#
        let single = try decode(#"{"uri":"file:///p/a.py","range":\#(range)}"#)
        let list = try decode(#"[{"uri":"file:///p/a.py","range":\#(range)},{"uri":"file:///p/a.py","range":\#(range)}]"#)
        let links = try decode(
            #"[{"targetUri":"file:///p/b.py","targetRange":\#(range),"targetSelectionRange":\#(name)}]"#
        )
        let empty = try decode("null")

        let a = PCodeLSPDefinitionTarget(uri: "file:///p/a.py", range: LSPRange(startPair: (3, 4), endPair: (3, 9)))
        #expect(PCodeLSPDefinitions.targets(from: single) == [a])
        #expect(PCodeLSPDefinitions.targets(from: list) == [a]) // duplicates dropped
        #expect(PCodeLSPDefinitions.targets(from: links) == [
            PCodeLSPDefinitionTarget(uri: "file:///p/b.py", range: LSPRange(startPair: (3, 6), endPair: (3, 9))),
        ])
        #expect(PCodeLSPDefinitions.targets(from: empty).isEmpty)
    }

    @Test func mapsDefinitionTargetsToEditorLinks() {
        let current = "import b\n\ndef  foo():\n    pass\n"
        let targets = [
            PCodeLSPDefinitionTarget(uri: "file:///p/a.py", range: LSPRange(startPair: (2, 5), endPair: (2, 8))),
            PCodeLSPDefinitionTarget(uri: "file:///p/b.py", range: LSPRange(startPair: (1, 4), endPair: (1, 7))),
            PCodeLSPDefinitionTarget(uri: "jar:///x", range: .zero),
        ]
        let links = PCodeLSPDefinitions.links(
            for: targets, currentPath: "/p/a.py", currentText: current,
            textForPath: { $0 == "/p/b.py" ? "x = 1\n    def bar(): ...\n" : nil }
        )
        #expect(links.count == 2)
        // Same file: no URL, an NSRange the editor selects in place.
        #expect(links[0].url == nil)
        #expect(links[0].targetRange.range == NSRange(location: 15, length: 3))
        #expect(links[0].sourcePreview == "def  foo():")
        #expect(links[0].label == "a.py:3")
        // Other file: URL plus a 1-based line/column for openLink.
        #expect(links[1].url == URL(fileURLWithPath: "/p/b.py"))
        #expect(links[1].targetRange.start.line == 2)
        #expect(links[1].targetRange.start.column == 5)
        #expect(links[1].sourcePreview == "def bar(): ...")
    }

    private func decode(_ json: String) throws -> DefinitionResponse {
        try JSONDecoder().decode(DefinitionResponse.self, from: Data(json.utf8))
    }

    // MARK: - Manager

    @Test @MainActor func missingServerMarksLanguageUnavailable() async throws {
        let config = PCodeLSPServerConfig(
            id: "fake", displayName: "Fake", languageIDsByExtension: ["fakelang": "fake"],
            commands: [PCodeLSPCommand("pcode-no-such-language-server")], rootMarkers: []
        )
        let manager = PCodeLSPManager(
            sessionDirectory: "/tmp",
            registry: PCodeLSPRegistry(servers: [config]),
            environment: PCodeLSPEnvironment(capture: { _ in ["PATH": "/nonexistent"] }),
            folderTrust: .alwaysTrustedForTesting()
        )
        #expect(manager.status(forPath: "/tmp/a.fakelang") == nil)
        #expect(manager.definitionProvider(forPath: "/tmp/a.txt") == nil)
        manager.syncOpenBuffers([Self.buffer(path: "/tmp/a.fakelang", text: "x")])
        #expect(manager.status(forPath: "/tmp/a.fakelang") == .starting)
        try await waitUntil { manager.status(forPath: "/tmp/a.fakelang") != .starting }
        #expect(manager.status(forPath: "/tmp/a.fakelang") == .unavailable(.notInstalled(["pcode-no-such-language-server"])))
        #expect(manager.definitionProvider(forPath: "/tmp/a.fakelang") == nil)
        let links = await manager.definitionLinks(path: "/tmp/a.fakelang", utf16Offset: 0, text: "x")
        #expect(links == nil)
    }

    // MARK: - Real server (skipped when gopls isn't installed)

    static let loginEnvironment: [String: String]? = PCodeLSPEnvironment.capture(in: NSTemporaryDirectory())
    static let hasGopls: Bool = {
        guard let env = loginEnvironment else { return false }
        return PCodeExternalEditor.resolveExecutable("gopls", environment: env) != nil
            && PCodeExternalEditor.resolveExecutable("go", environment: env) != nil
    }()

    @Test(.enabled(if: PCodeLSPTests.hasGopls)) @MainActor
    func goplsJumpsToDefinitionAcrossFiles() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("pcode-lsp-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        try "module example.com/demo\n\ngo 1.21\n".write(to: dir.appendingPathComponent("go.mod"), atomically: true, encoding: .utf8)
        try "package main\n\n// helper says hi.\nfunc helper() int {\n\treturn 1\n}\n"
            .write(to: dir.appendingPathComponent("util.go"), atomically: true, encoding: .utf8)
        let mainText = "package main\n\nfunc local() int { return 2 }\n\nfunc main() {\n\t_ = helper() + local()\n}\n"
        try mainText.write(to: dir.appendingPathComponent("main.go"), atomically: true, encoding: .utf8)

        let goOnly = PCodeLSPRegistry(servers: PCodeLSPRegistry.builtIn.servers.filter { $0.id == "go" })
        let env = try #require(Self.loginEnvironment)
        let manager = PCodeLSPManager(
            sessionDirectory: dir.path,
            registry: goOnly,
            environment: PCodeLSPEnvironment(capture: { _ in env }),
            folderTrust: .alwaysTrustedForTesting()
        )
        let store = PCodeInspectorFilesStore(sessionDirectory: dir.path, lsp: manager)
        let mainPath = try #require(store.openFile(path: "main.go")?.path)
        try await waitUntil(seconds: 30) {
            if case .running = manager.status(forPath: mainPath) { return true }
            return false
        }

        // Cross-file: `helper` in main.go -> util.go line 4, opened through the store.
        let helperOffset = (mainText as NSString).range(of: "helper").location
        var links: [JumpToDefinitionLink] = []
        // gopls may still be loading the package; retry briefly.
        for _ in 0..<20 {
            links = await manager.definitionLinks(path: mainPath, utf16Offset: helperOffset, text: mainText) ?? []
            if !links.isEmpty { break }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        let link = try #require(links.first)
        #expect(link.url?.lastPathComponent == "util.go")
        #expect(link.targetRange.start.line == 4)
        #expect(link.sourcePreview == "func helper() int {")
        manager.open(link)
        #expect(store.activeBuffer?.basename == "util.go")
        #expect(store.activeBuffer?.pendingJumpLine == 4)

        // Same file, after an unsaved edit shifts `local` down a line: the request must
        // see the edited text.
        store.selectFile(path: mainPath)
        let edited = "package main\n\n// moved\nfunc local() int { return 2 }\n\nfunc main() {\n\t_ = helper() + local()\n}\n"
        store.updateText(edited, for: mainPath)
        let localOffset = (edited as NSString).range(of: "local()", options: .backwards).location
        let sameFile = await manager.definitionLinks(path: mainPath, utf16Offset: localOffset, text: edited) ?? []
        let local = try #require(sameFile.first)
        #expect(local.url == nil)
        let declaration = (edited as NSString).range(of: "local").location
        #expect(local.targetRange.range == NSRange(location: declaration, length: 5))

        store.closeFile(path: mainPath)
        manager.reloadRegistry(PCodeLSPRegistry(servers: []))
    }

    // MARK: - Folder Trust & Secret Scrubbing (PCODE-05)

    @Test func folderTrustConfigDirectoryResolution() {
        let pcodeOverride = PCodeFolderTrust(
            environment: { ["PCODE_CONFIG_DIR": "~/custom-pcode", "XDG_CONFIG_HOME": "/tmp/xdg"] },
            homeDirectory: { "/Users/tester" }
        )
        #expect(pcodeOverride.configDirectoryURL.path == "/Users/tester/custom-pcode")

        let xdgOverride = PCodeFolderTrust(
            environment: { ["XDG_CONFIG_HOME": "/tmp/xdg"] },
            homeDirectory: { "/Users/tester" }
        )
        #expect(xdgOverride.configDirectoryURL.path == "/tmp/xdg/pcode")

        let defaultDir = PCodeFolderTrust(
            environment: { [:] },
            homeDirectory: { "/Users/tester" }
        )
        #expect(defaultDir.configDirectoryURL.path == "/Users/tester/.config/pcode")
    }

    @Test func folderTrustPreferencesOffAndExplicitDecisions() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("pcode-trust-pref-\(UUID().uuidString)", isDirectory: true)
        let configDir = root.appendingPathComponent("config", isDirectory: true)
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        try fm.createDirectory(at: configDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let trust = PCodeFolderTrust(
            configDirectory: configDir,
            environment: { [:] },
            homeDirectory: { root.path },
            notificationCenter: NotificationCenter()
        )

        // Default is folder_trust = "on" -> undecided folder is untrusted.
        #expect(trust.isFolderTrustEnforced() == true)
        #expect(trust.isTrusted(workspace.path) == false)

        // Setting folder_trust = "off" in preferences.json treats undecided folders as trusted.
        try #"{"folder_trust": "off"}"#.write(to: trust.preferencesURL, atomically: true, encoding: .utf8)
        #expect(trust.isFolderTrustEnforced() == false)
        #expect(trust.isTrusted(workspace.path) == true)

        // Explicit `false` decision still overrides `folder_trust = "off"`.
        let denied = trust.setTrust(for: workspace.path, trusted: false)
        #expect(denied.decision == false)
        #expect(denied.trusted == false)
        #expect(trust.isTrusted(workspace.path) == false)

        // Switching back to "on" enforces trust again.
        try #"{"folder_trust": "on"}"#.write(to: trust.preferencesURL, atomically: true, encoding: .utf8)
        #expect(trust.isFolderTrustEnforced() == true)
    }

    @Test func folderTrustGitRepoWorktreesAndSpoofedCommondir() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("pcode-trust-git-\(UUID().uuidString)", isDirectory: true)
        let configDir = root.appendingPathComponent("config", isDirectory: true)
        let mainRepo = root.appendingPathComponent("main-repo", isDirectory: true)
        let nestedDir = mainRepo.appendingPathComponent("src/pkg", isDirectory: true)
        let nestedRepo = mainRepo.appendingPathComponent("sub-repo", isDirectory: true)
        let worktree = root.appendingPathComponent("wt-valid", isDirectory: true)
        let spoofedRepo = root.appendingPathComponent("spoofed", isDirectory: true)
        let fakeGit = spoofedRepo.appendingPathComponent(".fakegit", isDirectory: true)

        try fm.createDirectory(at: configDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: mainRepo.appendingPathComponent(".git/worktrees/wt-valid"), withIntermediateDirectories: true)
        try fm.createDirectory(at: nestedRepo.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try fm.createDirectory(at: worktree, withIntermediateDirectories: true)
        try fm.createDirectory(at: fakeGit, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let trust = PCodeFolderTrust(
            configDirectory: configDir,
            environment: { [:] },
            homeDirectory: { root.path },
            notificationCenter: NotificationCenter()
        )
        let resolvedMain = trust.resolvePath(mainRepo.path)

        // Wire bidirectional worktree metadata matching `git worktree add`.
        let wtGitdir = mainRepo.appendingPathComponent(".git/worktrees/wt-valid")
        let wtDotGit = worktree.appendingPathComponent(".git")
        try "gitdir: \(wtGitdir.path)\n".write(to: wtDotGit, atomically: true, encoding: .utf8)
        try "../..\n".write(to: wtGitdir.appendingPathComponent("commondir"), atomically: true, encoding: .utf8)
        try "\(wtDotGit.path)\n".write(to: wtGitdir.appendingPathComponent("gitdir"), atomically: true, encoding: .utf8)

        // Wire spoofed `.git` + `.fakegit/commondir` pointing at mainRepo's `.git` without
        // bidirectional registration under `main-repo/.git/worktrees/`.
        try "gitdir: .fakegit\n".write(to: spoofedRepo.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        try "\(mainRepo.appendingPathComponent(".git").path)\n"
            .write(to: fakeGit.appendingPathComponent("commondir"), atomically: true, encoding: .utf8)

        // Main repo, subdirectory, and valid worktree all share mainRepo's scope.
        #expect(trust.resolveScope(for: mainRepo.path) == PCodeFolderTrustScope(path: resolvedMain, isGitRepo: true, persistable: true))
        #expect(trust.resolveScope(for: nestedDir.path).path == resolvedMain)
        #expect(trust.resolveScope(for: worktree.path) == PCodeFolderTrustScope(path: resolvedMain, isGitRepo: true, persistable: true))

        // Trust main repo -> subdir and valid worktree become trusted; nested repo and spoofed repo do NOT.
        trust.setTrust(for: mainRepo.path, trusted: true)
        #expect(trust.isTrusted(mainRepo.path) == true)
        #expect(trust.isTrusted(nestedDir.path) == true)
        #expect(trust.isTrusted(worktree.path) == true)
        #expect(trust.isTrusted(nestedRepo.path) == false)
        #expect(trust.isTrusted(spoofedRepo.path) == false)
        #expect(trust.resolveScope(for: spoofedRepo.path).path != resolvedMain)
    }

    @Test func folderTrustNonGitParentsAndNonPersistableHome() throws {
        let fm = FileManager.default
        let fakeHome = fm.temporaryDirectory.appendingPathComponent("pcode-trust-home-\(UUID().uuidString)", isDirectory: true)
        let configDir = fakeHome.appendingPathComponent(".config/pcode", isDirectory: true)
        let projects = fakeHome.appendingPathComponent("projects", isDirectory: true)
        let child = projects.appendingPathComponent("notes/sub", isDirectory: true)
        let sibling = fakeHome.appendingPathComponent("downloads", isDirectory: true)
        try fm.createDirectory(at: configDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: child, withIntermediateDirectories: true)
        try fm.createDirectory(at: sibling, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: fakeHome) }

        let trust = PCodeFolderTrust(
            configDirectory: configDir,
            environment: { [:] },
            homeDirectory: { fakeHome.path },
            notificationCenter: NotificationCenter()
        )

        // $HOME and / are non-persistable: grants stay session-only and are never written or inherited.
        let homeScope = trust.resolveScope(for: fakeHome.path)
        #expect(homeScope.persistable == false)
        let homeStatus = trust.setTrust(for: fakeHome.path, trusted: true)
        #expect(homeStatus.trusted == true)
        #expect(homeStatus.sessionOnly == true)
        #expect(!fm.fileExists(atPath: trust.trustURL.path))
        // Subdirectories of $HOME do NOT inherit $HOME's session grant.
        #expect(trust.isTrusted(sibling.path) == false)

        // Even if someone manually places $HOME or / in trust.json, loadTrustStore ignores them.
        let resolvedHome = trust.resolvePath(fakeHome.path)
        let rawJSON = #"{"\#(resolvedHome)": true, "/": true}"#
        try rawJSON.write(to: trust.trustURL, atomically: true, encoding: .utf8)
        #expect(trust.loadTrustStore().isEmpty)
        #expect(trust.isTrusted(sibling.path) == false)

        // Outside a git repo, trusting a persistable parent covers its child directories.
        trust.setTrust(for: projects.path, trusted: true)
        #expect(trust.isTrusted(projects.path) == true)
        #expect(trust.isTrusted(child.path) == true)
        #expect(trust.isTrusted(sibling.path) == false)
    }

    @Test func folderTrustWrites0600AtomicallyAndRejectsSymlink() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("pcode-trust-io-\(UUID().uuidString)", isDirectory: true)
        let configDir = root.appendingPathComponent("config", isDirectory: true)
        let workspace = root.appendingPathComponent("repo", isDirectory: true)
        try fm.createDirectory(at: configDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: workspace.appendingPathComponent(".git"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let trust = PCodeFolderTrust(
            configDirectory: configDir,
            environment: { [:] },
            homeDirectory: { root.path },
            notificationCenter: NotificationCenter()
        )
        trust.setTrust(for: workspace.path, trusted: true)

        var st = stat()
        #expect(lstat(trust.trustURL.path, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o600)
        #expect(trust.isTrusted(workspace.path) == true)

        // Replace trust.json with a symlink pointing to an external file -> O_NOFOLLOW rejects it.
        let decoy = root.appendingPathComponent("decoy.json")
        try fm.moveItem(at: trust.trustURL, to: decoy)
        try fm.createSymbolicLink(at: trust.trustURL, withDestinationURL: decoy)
        #expect(trust.loadTrustStore().isEmpty)
        #expect(trust.isTrusted(workspace.path) == false)
    }

    @Test @MainActor func managerPausesUntrustedWorkspaceAndUnpausesOnTrust() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("pcode-lsp-trust-\(UUID().uuidString)", isDirectory: true)
        let configDir = root.appendingPathComponent("config", isDirectory: true)
        let repo = root.appendingPathComponent("repo", isDirectory: true)
        try fm.createDirectory(at: configDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: repo.appendingPathComponent(".git"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let trust = PCodeFolderTrust(
            configDirectory: configDir,
            environment: { [:] },
            homeDirectory: { root.path },
            notificationCenter: NotificationCenter()
        )
        let captures = PCodeLSPCounter()
        let config = PCodeLSPServerConfig(
            id: "fake", displayName: "Fake", languageIDsByExtension: ["fakelang": "fake"],
            commands: [PCodeLSPCommand("pcode-no-such-language-server")], rootMarkers: [".git"]
        )
        let manager = PCodeLSPManager(
            sessionDirectory: repo.path,
            registry: PCodeLSPRegistry(servers: [config]),
            environment: PCodeLSPEnvironment(capture: { _ in
                captures.increment()
                return ["PATH": "/nonexistent"]
            }),
            folderTrust: trust,
            notificationCenter: NotificationCenter()
        )
        defer { manager.reloadRegistry(PCodeLSPRegistry(servers: [])) }

        let filePath = repo.appendingPathComponent("main.fakelang").path
        let expectedScope = trust.resolvePath(repo.path)
        manager.syncOpenBuffers([Self.buffer(path: filePath, text: "x")])

        #expect(manager.status(forPath: filePath) == .pausedUntrusted(scopePath: expectedScope))
        #expect(manager.definitionProvider(forPath: filePath) == nil)
        #expect(manager.completionProvider(forPath: filePath) == nil)
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(captures.value == 0)

        // Trusting the folder immediately unpauses LSP and starts environment capture.
        manager.trustFolder(scopePath: expectedScope)
        try await waitUntil {
            manager.status(forPath: filePath) == .unavailable(.notInstalled(["pcode-no-such-language-server"]))
        }
        #expect(captures.value == 1)
        #expect(trust.isTrusted(repo.path) == true)
    }

    @Test @MainActor func managerRecheckTrustStartsAndStopsOnExternalTrustJsonChange() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("pcode-lsp-recheck-\(UUID().uuidString)", isDirectory: true)
        let configDir = root.appendingPathComponent("config", isDirectory: true)
        let repo = root.appendingPathComponent("repo", isDirectory: true)
        try fm.createDirectory(at: configDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: repo.appendingPathComponent(".git"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let trust = PCodeFolderTrust(
            configDirectory: configDir,
            environment: { [:] },
            homeDirectory: { root.path },
            notificationCenter: NotificationCenter()
        )
        let captures = PCodeLSPCounter()
        let config = PCodeLSPServerConfig(
            id: "fake", displayName: "Fake", languageIDsByExtension: ["fakelang": "fake"],
            commands: [PCodeLSPCommand("pcode-no-such-language-server")], rootMarkers: [".git"]
        )
        let manager = PCodeLSPManager(
            sessionDirectory: repo.path,
            registry: PCodeLSPRegistry(servers: [config]),
            environment: PCodeLSPEnvironment(capture: { _ in
                captures.increment()
                return ["PATH": "/nonexistent"]
            }),
            folderTrust: trust,
            notificationCenter: NotificationCenter()
        )
        defer { manager.reloadRegistry(PCodeLSPRegistry(servers: [])) }

        let filePath = repo.appendingPathComponent("main.fakelang").path
        let expectedScope = trust.resolvePath(repo.path)
        manager.syncOpenBuffers([Self.buffer(path: filePath, text: "x")])
        #expect(manager.status(forPath: filePath) == .pausedUntrusted(scopePath: expectedScope))
        #expect(captures.value == 0)

        // Simulate `/trust` writing trust.json from the terminal.
        let payload = #"{"\#(expectedScope)": true}"#
        try payload.write(to: trust.trustURL, atomically: true, encoding: .utf8)
        manager.recheckTrustAndSync()
        try await waitUntil {
            manager.status(forPath: filePath) == .unavailable(.notInstalled(["pcode-no-such-language-server"]))
        }
        #expect(captures.value == 1)

        // Simulate `/untrust` revoking trust.
        let revoked = #"{"\#(expectedScope)": false}"#
        try revoked.write(to: trust.trustURL, atomically: true, encoding: .utf8)
        manager.recheckTrustAndSync()
        #expect(manager.status(forPath: filePath) == .pausedUntrusted(scopePath: expectedScope))
    }

    @Test func folderTrustResolvePathResolvesSymlinkBeforeParentCollapse() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("pcode-trust-sym-\(UUID().uuidString)", isDirectory: true)
        let dirA = root.appendingPathComponent("dirA", isDirectory: true)
        let dirB = root.appendingPathComponent("dirB", isDirectory: true)
        let childB = dirB.appendingPathComponent("child", isDirectory: true)
        try fm.createDirectory(at: dirA, withIntermediateDirectories: true)
        try fm.createDirectory(at: childB, withIntermediateDirectories: true)
        let link = dirA.appendingPathComponent("link-to-b")
        try fm.createSymbolicLink(at: link, withDestinationURL: childB)
        defer { try? fm.removeItem(at: root) }

        let trust = PCodeFolderTrust(
            configDirectory: root.appendingPathComponent("config", isDirectory: true),
            environment: { [:] },
            homeDirectory: { root.path },
            notificationCenter: NotificationCenter()
        )
        let throughLinkParent = link.path + "/.."
        #expect(trust.resolvePath(throughLinkParent) == trust.resolvePath(dirB.path))
        #expect(trust.resolvePath(throughLinkParent) != trust.resolvePath(dirA.path))
    }

    @Test @MainActor func managerTypingInUntrustedBufferDoesNotRepublishStatus() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("pcode-lsp-untrusted-edit-\(UUID().uuidString)", isDirectory: true)
        let configDir = root.appendingPathComponent("config", isDirectory: true)
        let repo = root.appendingPathComponent("repo", isDirectory: true)
        try fm.createDirectory(at: configDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: repo.appendingPathComponent(".git"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let trust = PCodeFolderTrust(
            configDirectory: configDir,
            environment: { [:] },
            homeDirectory: { root.path },
            notificationCenter: NotificationCenter()
        )
        let config = PCodeLSPServerConfig(
            id: "fake", displayName: "Fake", languageIDsByExtension: ["fakelang": "fake"],
            commands: [PCodeLSPCommand("pcode-no-such-language-server")], rootMarkers: [".git"]
        )
        let manager = PCodeLSPManager(
            sessionDirectory: repo.path,
            registry: PCodeLSPRegistry(servers: [config]),
            environment: PCodeLSPEnvironment(capture: { _ in ["PATH": "/nonexistent"] }),
            folderTrust: trust,
            notificationCenter: NotificationCenter()
        )
        manager.debounceInterval = 0.01
        defer { manager.reloadRegistry(PCodeLSPRegistry(servers: [])) }

        let filePath = repo.appendingPathComponent("main.fakelang").path
        let expectedScope = trust.resolvePath(repo.path)
        manager.syncOpenBuffers([Self.buffer(path: filePath, text: "a")])
        #expect(manager.status(forPath: filePath) == .pausedUntrusted(scopePath: expectedScope))

        var publishCount = 0
        let cancellable = manager.objectWillChange.sink { _ in
            publishCount += 1
        }
        defer { cancellable.cancel() }

        // Typing multiple times in the untrusted buffer should not fire redundant @Published updates.
        manager.syncOpenBuffers([Self.buffer(path: filePath, text: "ab")])
        try await Task.sleep(nanoseconds: 40_000_000)
        manager.syncOpenBuffers([Self.buffer(path: filePath, text: "abc")])
        try await Task.sleep(nanoseconds: 40_000_000)
        #expect(publishCount == 0)
        #expect(manager.status(forPath: filePath) == .pausedUntrusted(scopePath: expectedScope))
    }

    @Test func environmentScrubsLLMApiKeysAndPCodeTokensWhilePreservingToolchains() async {
        let raw: [String: String] = [
            "PATH": "/opt/mise/shims:/usr/bin",
            "GOPATH": "/Users/dev/go",
            "CARGO_HOME": "/Users/dev/.cargo",
            "VIRTUAL_ENV": "/proj/.venv",
            "MISE_DATA_DIR": "/Users/dev/.local/share/mise",
            "ASDF_DIR": "/Users/dev/.asdf",
            "ANTHROPIC_API_KEY": "sk-ant-secret",
            "ANTHROPIC_AUTH_TOKEN": "tok-secret",
            "OPENAI_API_KEY": "sk-openai-secret",
            "GEMINI_API_KEY": "gemini-secret",
            "GOOGLE_API_KEY": "google-secret",
            "OPENROUTER_API_KEY": "or-secret",
            "GROK_API_KEY": "grok-secret",
            "XAI_API_KEY": "xai-secret",
            "PCODE_HOST_TOKEN": "internal-token",
            "PCODE_CONFIG_DIR": "/tmp/cfg",
        ]

        let scrubbed = PCodeLSPEnvironment.scrubbingSecrets(raw)
        #expect(scrubbed["PATH"] == "/opt/mise/shims:/usr/bin")
        #expect(scrubbed["GOPATH"] == "/Users/dev/go")
        #expect(scrubbed["CARGO_HOME"] == "/Users/dev/.cargo")
        #expect(scrubbed["VIRTUAL_ENV"] == "/proj/.venv")
        #expect(scrubbed["MISE_DATA_DIR"] == "/Users/dev/.local/share/mise")
        #expect(scrubbed["ASDF_DIR"] == "/Users/dev/.asdf")
        #expect(scrubbed["ANTHROPIC_API_KEY"] == nil)
        #expect(scrubbed["ANTHROPIC_AUTH_TOKEN"] == nil)
        #expect(scrubbed["OPENAI_API_KEY"] == nil)
        #expect(scrubbed["GEMINI_API_KEY"] == nil)
        #expect(scrubbed["GOOGLE_API_KEY"] == nil)
        #expect(scrubbed["OPENROUTER_API_KEY"] == nil)
        #expect(scrubbed["GROK_API_KEY"] == nil)
        #expect(scrubbed["XAI_API_KEY"] == nil)
        #expect(scrubbed["PCODE_HOST_TOKEN"] == nil)
        #expect(scrubbed["PCODE_CONFIG_DIR"] == nil)

        let envActor = PCodeLSPEnvironment(capture: { _ in raw })
        let returned = await envActor.environment(for: "/tmp/project")
        #expect(returned["GOPATH"] == "/Users/dev/go")
        #expect(returned["ANTHROPIC_API_KEY"] == nil)
        #expect(returned["OPENAI_API_KEY"] == nil)
        #expect(returned["PCODE_HOST_TOKEN"] == nil)
    }

    // MARK: - Helpers

    static func buffer(path: String, text: String) -> PCodeOpenFileBuffer {
        PCodeOpenFileBuffer(
            id: path, path: path, displayPath: (path as NSString).lastPathComponent,
            basename: (path as NSString).lastPathComponent, text: text, diskText: text
        )
    }

    @MainActor
    private func waitUntil(seconds: Double = 10, _ condition: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            if Date() > deadline {
                Issue.record("timed out waiting")
                return
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }
}
