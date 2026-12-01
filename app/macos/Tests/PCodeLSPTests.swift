import CodeEditSourceEditor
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
            environment: PCodeLSPEnvironment(capture: { _ in ["PATH": "/nonexistent"] })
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
            sessionDirectory: dir.path, registry: goOnly, environment: PCodeLSPEnvironment(capture: { _ in env })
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
