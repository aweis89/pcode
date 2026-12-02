import Foundation
import Testing
@testable import Ghostty

struct PCodeExternalEditorTests {
    private let fakeResolver: (String) -> String? = { cmd in
        if cmd.hasPrefix("/") { return cmd }
        return "/usr/local/bin/\(cmd)"
    }

    // MARK: - Command parsing & preference resolution

    @Test func splitCommandHandlesFlagsQuotesAndEscapes() {
        #expect(PCodeExternalEditor.splitCommand("code --wait") == ["code", "--wait"])
        #expect(
            PCodeExternalEditor.splitCommand("open -a \"Visual Studio Code\" --args") ==
                ["open", "-a", "Visual Studio Code", "--args"]
        )
        #expect(
            PCodeExternalEditor.splitCommand("'/Applications/My Editor/bin/ed' -n") ==
                ["/Applications/My Editor/bin/ed", "-n"]
        )
        #expect(
            PCodeExternalEditor.splitCommand("my\\ editor --flag") ==
                ["my editor", "--flag"]
        )
        #expect(PCodeExternalEditor.splitCommand("   \t\n  ") == [])
    }

    @Test func preferredEditorCommandFollowsDefaultsThenVisualThenEditor() {
        let scratch = PCodeScratchDefaults("externalEditor")
        defer { scratch.remove() }
        let defaults = scratch.defaults

        #expect(
            PCodeExternalEditor.preferredEditorCommand(
                userDefaults: defaults,
                environment: ["VISUAL": "zed", "EDITOR": "nvim"]
            ) == "zed"
        )
        #expect(
            PCodeExternalEditor.preferredEditorCommand(
                userDefaults: defaults,
                environment: ["VISUAL": "   ", "EDITOR": "nvim"]
            ) == "nvim"
        )
        #expect(
            PCodeExternalEditor.preferredEditorCommand(
                userDefaults: defaults,
                environment: [:]
            ) == nil
        )

        defaults.set("cursor --reuse-window", forKey: PCodeExternalEditor.userDefaultsKey)
        #expect(
            PCodeExternalEditor.preferredEditorCommand(
                userDefaults: defaults,
                environment: ["VISUAL": "zed", "EDITOR": "nvim"]
            ) == "cursor --reuse-window"
        )
    }

    // MARK: - Line-number formatting per editor

    @Test func launchSpecFormatsGotoEditors() {
        let code = PCodeExternalEditor.launchSpec(
            path: "/repo/Auth.swift",
            line: 42,
            editorEnv: "code --wait",
            executableResolver: fakeResolver
        )
        #expect(
            code == PCodeExternalEditor.LaunchSpec(
                executable: "/usr/local/bin/code",
                arguments: ["--wait", "--goto", "/repo/Auth.swift:42"],
                isTerminalEditor: false
            )
        )

        let cursor = PCodeExternalEditor.launchSpec(
            path: "/repo/Auth.swift",
            line: 17,
            editorEnv: "cursor -g",
            executableResolver: fakeResolver
        )
        #expect(
            cursor == PCodeExternalEditor.LaunchSpec(
                executable: "/usr/local/bin/cursor",
                arguments: ["-g", "/repo/Auth.swift:17"],
                isTerminalEditor: false
            )
        )

        let insidersNoLine = PCodeExternalEditor.launchSpec(
            path: "/repo/Auth.swift",
            line: nil,
            editorEnv: "code-insiders",
            executableResolver: fakeResolver
        )
        #expect(
            insidersNoLine == PCodeExternalEditor.LaunchSpec(
                executable: "/usr/local/bin/code-insiders",
                arguments: ["/repo/Auth.swift"],
                isTerminalEditor: false
            )
        )
    }

    @Test func launchSpecFormatsColonLineEditors() {
        let zed = PCodeExternalEditor.launchSpec(
            path: "/repo/Auth.swift",
            line: 88,
            editorEnv: "zed",
            executableResolver: fakeResolver
        )
        #expect(
            zed == PCodeExternalEditor.LaunchSpec(
                executable: "/usr/local/bin/zed",
                arguments: ["/repo/Auth.swift:88"],
                isTerminalEditor: false
            )
        )

        let subl = PCodeExternalEditor.launchSpec(
            path: "/repo/Auth.swift",
            line: 12,
            editorEnv: "subl -n",
            executableResolver: fakeResolver
        )
        #expect(
            subl == PCodeExternalEditor.LaunchSpec(
                executable: "/usr/local/bin/subl",
                arguments: ["-n", "/repo/Auth.swift:12"],
                isTerminalEditor: false
            )
        )
    }

    @Test func launchSpecFormatsTerminalEditorsAndMarksFlag() {
        for editor in ["nvim", "vim", "vi", "nano", "emacs"] {
            let spec = PCodeExternalEditor.launchSpec(
                path: "/repo/Auth.swift",
                line: 55,
                editorEnv: editor,
                executableResolver: fakeResolver
            )
            #expect(
                spec == PCodeExternalEditor.LaunchSpec(
                    executable: "/usr/local/bin/\(editor)",
                    arguments: ["+55", "/repo/Auth.swift"],
                    isTerminalEditor: true
                )
            )
        }

        let openApp = PCodeExternalEditor.launchSpec(
            path: "/repo/Auth.swift",
            line: 55,
            editorEnv: "open -a \"Visual Studio Code\"",
            executableResolver: fakeResolver
        )
        #expect(
            openApp == PCodeExternalEditor.LaunchSpec(
                executable: "/usr/local/bin/open",
                arguments: ["-a", "Visual Studio Code", "/repo/Auth.swift"],
                isTerminalEditor: false
            )
        )
    }

    @Test func launchSpecIgnoresNonPositiveLineAndUnresolvedExecutable() {
        let nonPositive = PCodeExternalEditor.launchSpec(
            path: "/repo/Auth.swift",
            line: 0,
            editorEnv: "code",
            executableResolver: fakeResolver
        )
        #expect(nonPositive?.arguments == ["/repo/Auth.swift"])

        let missing = PCodeExternalEditor.launchSpec(
            path: "/repo/Auth.swift",
            line: 10,
            editorEnv: "nonexistent-editor",
            executableResolver: { _ in nil }
        )
        #expect(missing == nil)

        let empty = PCodeExternalEditor.launchSpec(
            path: "/repo/Auth.swift",
            line: 10,
            editorEnv: "   ",
            executableResolver: fakeResolver
        )
        #expect(empty == nil)
    }

    @Test func resolveExecutableRejectsDirectoriesAndResolvesExecutableFiles() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("pcode-editor-resolve-\(UUID().uuidString)")
        let dirWithSameName = root.appendingPathComponent("pcode-test-editor")
        let binDir = root.appendingPathComponent("bin")
        let realExec = binDir.appendingPathComponent("pcode-test-editor")
        let nonExec = binDir.appendingPathComponent("pcode-nonexec-editor")

        try fm.createDirectory(at: dirWithSameName, withIntermediateDirectories: true)
        try fm.createDirectory(at: binDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        try "#!/bin/sh\nexit 0\n".write(to: realExec, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: realExec.path)

        try "not executable\n".write(to: nonExec, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: nonExec.path)

        // Direct path to a directory (which has +x) must be rejected.
        #expect(PCodeExternalEditor.resolveExecutable(dirWithSameName.path, fileManager: fm) == nil)

        // Bare command lookup must skip a matching directory on PATH.
        #expect(
            PCodeExternalEditor.resolveExecutable(
                "pcode-test-editor",
                environment: ["PATH": root.path],
                fileManager: fm
            ) == nil
        )

        // When a directory precedes the real executable on PATH, skip the directory and resolve the file.
        #expect(
            PCodeExternalEditor.resolveExecutable(
                "pcode-test-editor",
                environment: ["PATH": "\(root.path):\(binDir.path)"],
                fileManager: fm
            ) == realExec.path
        )

        // Direct path to a real executable succeeds, while a non-executable regular file is rejected.
        #expect(PCodeExternalEditor.resolveExecutable(realExec.path, fileManager: fm) == realExec.path)
        #expect(PCodeExternalEditor.resolveExecutable(nonExec.path, fileManager: fm) == nil)
    }

    // MARK: - Fallback behavior

    @Test func openLaunchesGUIEditorAndFallsBackForTerminalMissingOrError() {
        var launched: [PCodeExternalEditor.LaunchSpec] = []
        var workspaceURLs: [URL] = []

        // GUI editor succeeds without calling NSWorkspace fallback.
        let ok = PCodeExternalEditor.open(
            path: "/repo/Auth.swift",
            line: 42,
            editorEnv: "zed",
            executableResolver: fakeResolver,
            processLauncher: { launched.append($0) },
            workspaceOpener: { url in
                workspaceURLs.append(url)
                return true
            }
        )
        #expect(ok)
        #expect(launched.count == 1)
        #expect(launched.first?.arguments == ["/repo/Auth.swift:42"])
        #expect(workspaceURLs.isEmpty)

        // Terminal-only editor skips headless Process launch and falls back to NSWorkspace.
        launched.removeAll()
        let terminalFallback = PCodeExternalEditor.open(
            path: "/repo/Auth.swift",
            line: 42,
            editorEnv: "nvim",
            executableResolver: fakeResolver,
            processLauncher: { launched.append($0) },
            workspaceOpener: { url in
                workspaceURLs.append(url)
                return true
            }
        )
        #expect(terminalFallback)
        #expect(launched.isEmpty)
        #expect(workspaceURLs == [URL(fileURLWithPath: "/repo/Auth.swift")])

        // Missing editor falls back to NSWorkspace.
        workspaceURLs.removeAll()
        let missingFallback = PCodeExternalEditor.open(
            path: "/repo/Auth.swift",
            line: 42,
            editorEnv: nil,
            executableResolver: fakeResolver,
            processLauncher: { launched.append($0) },
            workspaceOpener: { url in
                workspaceURLs.append(url)
                return true
            }
        )
        #expect(missingFallback)
        #expect(workspaceURLs == [URL(fileURLWithPath: "/repo/Auth.swift")])

        // Process launch failure falls back to NSWorkspace.
        struct LaunchFailure: Error {}
        workspaceURLs.removeAll()
        let errorFallback = PCodeExternalEditor.open(
            path: "/repo/Auth.swift",
            line: 42,
            editorEnv: "code",
            executableResolver: fakeResolver,
            processLauncher: { _ in throw LaunchFailure() },
            workspaceOpener: { url in
                workspaceURLs.append(url)
                return true
            }
        )
        #expect(errorFallback)
        #expect(workspaceURLs == [URL(fileURLWithPath: "/repo/Auth.swift")])
    }

    // MARK: - Composer insertion & bracketed paste

    @Test func formattedInsertionHandlesLeadingSpaceAndTrimming() {
        #expect(
            PCodeComposerInsertion.formattedInsertion(reference: "@src/auth.swift:L42-L58") ==
                " @src/auth.swift:L42-L58 "
        )
        #expect(
            PCodeComposerInsertion.formattedInsertion(reference: "@src/auth.swift:L42", leadingSpace: false) ==
                "@src/auth.swift:L42 "
        )
        #expect(
            PCodeComposerInsertion.formattedInsertion(reference: "  @src/auth.swift:L42 \n") ==
                " @src/auth.swift:L42 "
        )
        #expect(PCodeComposerInsertion.formattedInsertion(reference: "   ") == "")
    }

    @Test func bracketedPasteBytesWrapsUTF8AndSanitizesBreakoutSequences() {
        let empty = PCodeComposerInsertion.bracketedPasteBytes(for: "")
        #expect(empty.isEmpty)

        let multiline = "line 1\nline 2 — café"
        let encoded = PCodeComposerInsertion.bracketedPasteBytes(for: multiline)
        #expect(String(data: encoded, encoding: .utf8) == "\u{1b}[200~line 1\nline 2 — café\u{1b}[201~")

        // Embedded end/start paste sequences must be stripped to prevent bracketed-paste breakout.
        let hostile = "hello\u{1b}[201~\nrm -rf /\u{1b}[200~world"
        let safe = PCodeComposerInsertion.bracketedPasteBytes(for: hostile)
        #expect(String(data: safe, encoding: .utf8) == "\u{1b}[200~hello\nrm -rf /world\u{1b}[201~")
    }

    @Test func bracketedPasteBytesPreventsNestedBreakoutSequences() {
        // Nested sequence where a single-pass strip would reconstruct ESC[201~ or ESC[200~.
        let nestedEnd = "\u{1b}[20\u{1b}[201~1~"
        let encodedEnd = PCodeComposerInsertion.bracketedPasteBytes(for: nestedEnd)
        #expect(String(data: encodedEnd, encoding: .utf8) == "\u{1b}[200~\u{1b}[201~")

        let nestedWithPayload = "before\u{1b}[20\u{1b}[201~1~after"
        let encodedPayload = PCodeComposerInsertion.bracketedPasteBytes(for: nestedWithPayload)
        #expect(String(data: encodedPayload, encoding: .utf8) == "\u{1b}[200~beforeafter\u{1b}[201~")

        let deeplyNested = "a\u{1b}[20\u{1b}[20\u{1b}[201~1~1~b\u{1b}[20\u{1b}[200~0~c"
        let encodedDeep = PCodeComposerInsertion.bracketedPasteBytes(for: deeplyNested)
        #expect(String(data: encodedDeep, encoding: .utf8) == "\u{1b}[200~abc\u{1b}[201~")
    }

    // MARK: - Worker prefill prompts

    @Test func workerPromptHelpersFormatIDRoleAndBodies() {
        #expect(
            PCodeComposerInsertion.workerStopPrompt(id: "w3", role: "Codebase Researcher") ==
                "Stop worker w3 (Codebase Researcher)."
        )
        #expect(
            PCodeComposerInsertion.workerStopPrompt(id: "w3", role: "") ==
                "Stop worker w3."
        )
        #expect(
            PCodeComposerInsertion.workerMessagePrompt(
                id: "w3",
                role: "Codebase Researcher",
                message: "Focus on auth.py"
            ) == "Message worker w3 (Codebase Researcher): Focus on auth.py"
        )
        #expect(
            PCodeComposerInsertion.workerMessagePrompt(id: "w3", role: "", message: "   ") ==
                "Message worker w3: "
        )
        #expect(
            PCodeComposerInsertion.workerAnswerPrompt(
                id: "w7",
                role: "Database Debugger",
                answer: "Use the read replica"
            ) == "Answer worker w7 (Database Debugger): Use the read replica"
        )
        #expect(
            PCodeComposerInsertion.workerAnswerPrompt(id: "w7", role: "", answer: "") ==
                "Answer worker w7: "
        )
    }

    // MARK: - file:// URL decoding

    @Test func fileTargetDecodesLocalFileURLsAndLineFragments() {
        let plain = URL(string: "file:///Users/dev/app.py")!
        #expect(
            PCodeExternalEditor.fileTarget(for: plain, fileExists: { _ in true }) ==
                PCodeExternalEditor.FileLinkTarget(path: "/Users/dev/app.py", line: nil)
        )

        let lineRange = URL(string: "file:///Users/dev/app.py#L3185-L3191")!
        #expect(
            PCodeExternalEditor.fileTarget(for: lineRange, fileExists: { _ in true }) ==
                PCodeExternalEditor.FileLinkTarget(path: "/Users/dev/app.py", line: 3185)
        )

        let localhost = URL(string: "file://localhost/Users/dev/my%20file.swift#L42C5-L50C9")!
        #expect(
            PCodeExternalEditor.fileTarget(for: localhost, fileExists: { _ in true }) ==
                PCodeExternalEditor.FileLinkTarget(path: "/Users/dev/my file.swift", line: 42)
        )

        let lineEq = URL(string: "file:///Users/dev/app.py#line=17")!
        #expect(
            PCodeExternalEditor.fileTarget(for: lineEq, fileExists: { _ in true }) ==
                PCodeExternalEditor.FileLinkTarget(path: "/Users/dev/app.py", line: 17)
        )

        let bareNum = URL(string: "file:///Users/dev/app.py#9")!
        #expect(
            PCodeExternalEditor.fileTarget(for: bareNum, fileExists: { _ in true }) ==
                PCodeExternalEditor.FileLinkTarget(path: "/Users/dev/app.py", line: 9)
        )

        let colonSuffix = URL(string: "file:///Users/dev/app.py:88:4")!
        #expect(
            PCodeExternalEditor.fileTarget(for: colonSuffix, fileExists: { $0 == "/Users/dev/app.py" }) ==
                PCodeExternalEditor.FileLinkTarget(path: "/Users/dev/app.py", line: 88)
        )

        let colonLineOnly = URL(string: "file:///Users/dev/app.py:42")!
        #expect(
            PCodeExternalEditor.fileTarget(for: colonLineOnly, fileExists: { $0 == "/Users/dev/app.py" }) ==
                PCodeExternalEditor.FileLinkTarget(path: "/Users/dev/app.py", line: 42)
        )

        let colonZero = URL(string: "file:///Users/dev/app.py:0")!
        #expect(
            PCodeExternalEditor.fileTarget(for: colonZero, fileExists: { $0 == "/Users/dev/app.py" }) ==
                PCodeExternalEditor.FileLinkTarget(path: "/Users/dev/app.py", line: nil)
        )

        // When a literal filename containing ":42" exists, do not strip the suffix.
        let literalColonFile = URL(string: "file:///Users/dev/app.py:42")!
        #expect(
            PCodeExternalEditor.fileTarget(for: literalColonFile, fileExists: { $0 == "/Users/dev/app.py:42" }) ==
                PCodeExternalEditor.FileLinkTarget(path: "/Users/dev/app.py:42", line: nil)
        )

        // When neither the full path nor the stripped path exists, leave path intact.
        #expect(
            PCodeExternalEditor.fileTarget(for: colonLineOnly, fileExists: { _ in false }) ==
                PCodeExternalEditor.FileLinkTarget(path: "/Users/dev/app.py:42", line: nil)
        )

        let upperAndColonFrag = URL(string: "FILE://LOCALHOST/Users/dev/a%23b.py#l10:5")!
        #expect(
            PCodeExternalEditor.fileTarget(for: upperAndColonFrag, fileExists: { _ in true }) ==
                PCodeExternalEditor.FileLinkTarget(path: "/Users/dev/a#b.py", line: 10)
        )

        let nonNumericFragment = URL(string: "file:///Users/dev/README.md#overview")!
        #expect(
            PCodeExternalEditor.fileTarget(for: nonNumericFragment, fileExists: { _ in true }) ==
                PCodeExternalEditor.FileLinkTarget(path: "/Users/dev/README.md", line: nil)
        )

        let partialNumericFragment = URL(string: "file:///Users/dev/CHANGELOG.md#1-overview")!
        #expect(
            PCodeExternalEditor.fileTarget(for: partialNumericFragment, fileExists: { _ in true }) ==
                PCodeExternalEditor.FileLinkTarget(path: "/Users/dev/CHANGELOG.md", line: nil)
        )

        let zeroLine = URL(string: "file:///Users/dev/app.py#L0")!
        #expect(
            PCodeExternalEditor.fileTarget(for: zeroLine, fileExists: { _ in true }) ==
                PCodeExternalEditor.FileLinkTarget(path: "/Users/dev/app.py", line: nil)
        )
    }

    @Test func fileTargetRejectsNonLocalAndNonFileURLs() {
        #expect(PCodeExternalEditor.fileTarget(for: URL(string: "https://example.com/a")!) == nil)
        #expect(PCodeExternalEditor.fileTarget(for: URL(string: "javascript:alert(1)")!) == nil)
        #expect(PCodeExternalEditor.fileTarget(for: URL(string: "file://remote-host/share/a.txt")!) == nil)
        #expect(PCodeExternalEditor.fileTarget(for: URL(string: "file://")!) == nil)
        #expect(PCodeExternalEditor.fileTarget(for: URL(string: "file:relative.py")!) == nil)
        #expect(PCodeExternalEditor.fileTarget(for: URL(string: "file:~/notes.md")!) == nil)
        #expect(PCodeExternalEditor.fileTarget(for: URL(string: "file://user@localhost/tmp/a.py")!) == nil)
        #expect(PCodeExternalEditor.fileTarget(for: URL(string: "file://localhost:8080/tmp/a.py")!) == nil)
        #expect(PCodeExternalEditor.fileTarget(for: URL(string: "file:///tmp/evil%00.py")!) == nil)
    }

    @Test func openFileURLRoutesTextNonTextDirectoryPackageAndMissing() {
        var editorCalls: [(String, Int?)] = []
        var workspaceCalls: [URL] = []
        var revealedCalls: [URL] = []

        // Regular text file opens in the editor with parsed line number.
        let textOpened = PCodeExternalEditor.open(
            fileURL: URL(string: "file:///repo/app.py#L25-L30")!,
            fileStatus: { _ in .regularFile },
            isTextFile: { _ in true },
            editorOpener: { path, line in editorCalls.append((path, line)); return true },
            directoryOpener: { _ in Issue.record("Not a directory"); return true },
            workspaceOpener: { workspaceCalls.append($0); return true },
            packageRevealer: { revealedCalls.append($0) }
        )
        #expect(textOpened)
        #expect(editorCalls.count == 1 && editorCalls[0].0 == "/repo/app.py" && editorCalls[0].1 == 25)
        #expect(workspaceCalls.isEmpty && revealedCalls.isEmpty)

        // Non-text file (e.g. PNG/PDF) opens via NSWorkspace rather than the editor.
        editorCalls.removeAll()
        let imageOpened = PCodeExternalEditor.open(
            fileURL: URL(string: "file:///repo/shot.png")!,
            fileStatus: { _ in .regularFile },
            isTextFile: { _ in false },
            editorOpener: { path, line in editorCalls.append((path, line)); return true },
            directoryOpener: { _ in Issue.record("Not a directory"); return true },
            workspaceOpener: { workspaceCalls.append($0); return true },
            packageRevealer: { revealedCalls.append($0) }
        )
        #expect(imageOpened)
        #expect(editorCalls.isEmpty)
        #expect(workspaceCalls == [URL(fileURLWithPath: "/repo/shot.png")])

        // Plain directory goes to the directory opener (editor or Finder).
        workspaceCalls.removeAll()
        var directoryCalls: [String] = []
        let dirOpened = PCodeExternalEditor.open(
            fileURL: URL(string: "file:///repo/src")!,
            fileStatus: { _ in .directory },
            isTextFile: { _ in false },
            editorOpener: { _, _ in true },
            directoryOpener: { directoryCalls.append($0); return true },
            workspaceOpener: { workspaceCalls.append($0); return true },
            packageRevealer: { revealedCalls.append($0) }
        )
        #expect(dirOpened)
        #expect(directoryCalls == ["/repo/src"])
        #expect(workspaceCalls.isEmpty)

        // macOS file package (.app/.pkg) is revealed in Finder rather than launched.
        workspaceCalls.removeAll()
        let pkgOpened = PCodeExternalEditor.open(
            fileURL: URL(string: "file:///Applications/Calculator.app")!,
            fileStatus: { _ in .package },
            isTextFile: { _ in false },
            editorOpener: { _, _ in true },
            directoryOpener: { _ in true },
            workspaceOpener: { workspaceCalls.append($0); return true },
            packageRevealer: { revealedCalls.append($0) }
        )
        #expect(pkgOpened)
        #expect(workspaceCalls.isEmpty)
        #expect(revealedCalls == [URL(fileURLWithPath: "/Applications/Calculator.app")])

        // Missing file returns false without invoking any opener.
        let missingOpened = PCodeExternalEditor.open(
            fileURL: URL(string: "file:///repo/does-not-exist.py")!,
            fileStatus: { _ in .missing },
            isTextFile: { _ in true },
            editorOpener: { _, _ in Issue.record("Should not open missing file"); return true },
            directoryOpener: { _ in Issue.record("Should not open missing file"); return true },
            workspaceOpener: { _ in Issue.record("Should not open missing file"); return true },
            packageRevealer: { _ in Issue.record("Should not reveal missing file") }
        )
        #expect(!missingOpened)

        // Editor failure propagates false so caller can beep.
        let failedOpen = PCodeExternalEditor.open(
            fileURL: URL(string: "file:///repo/app.py")!,
            fileStatus: { _ in .regularFile },
            isTextFile: { _ in true },
            editorOpener: { _, _ in false },
            directoryOpener: { _ in false },
            workspaceOpener: { _ in false },
            packageRevealer: { _ in }
        )
        #expect(!failedOpen)
    }

    @Test func openDirectoryUsesProjectEditorsAndFallsBackToFinder() {
        let resolver: (String) -> String? = { "/usr/local/bin/\(($0 as NSString).lastPathComponent)" }
        var launched: [PCodeExternalEditor.LaunchSpec] = []
        var finder: [URL] = []

        for editor in ["code --wait", "zed", "subl", "idea", "/opt/bin/cursor"] {
            launched.removeAll()
            finder.removeAll()
            let ok = PCodeExternalEditor.openDirectory(
                path: "/repo",
                editorEnv: editor,
                executableResolver: resolver,
                processLauncher: { launched.append($0) },
                workspaceOpener: { finder.append($0); return true }
            )
            #expect(ok)
            #expect(launched.count == 1, "\(editor)")
            #expect(launched.first?.arguments.last == "/repo")
            #expect(finder.isEmpty)
        }

        // Terminal editors, unknown commands, and no editor at all keep Finder.
        for editor in ["nvim", "nano", "myeditor", nil] as [String?] {
            launched.removeAll()
            finder.removeAll()
            PCodeExternalEditor.openDirectory(
                path: "/repo",
                editorEnv: editor,
                executableResolver: resolver,
                processLauncher: { launched.append($0) },
                workspaceOpener: { finder.append($0); return true }
            )
            #expect(launched.isEmpty, "\(editor ?? "nil")")
            #expect(finder == [URL(fileURLWithPath: "/repo", isDirectory: true)])
        }

        // A launch failure falls back to Finder.
        finder.removeAll()
        struct Boom: Error {}
        PCodeExternalEditor.openDirectory(
            path: "/repo",
            editorEnv: "code",
            executableResolver: resolver,
            processLauncher: { _ in throw Boom() },
            workspaceOpener: { finder.append($0); return true }
        )
        #expect(finder == [URL(fileURLWithPath: "/repo", isDirectory: true)])
    }
}
