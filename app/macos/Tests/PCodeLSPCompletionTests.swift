import CodeEditSourceEditor
import Foundation
import LanguageServerProtocol
import Testing
@testable import Ghostty

struct PCodeLSPCompletionTests {
    // MARK: - Snippet stripping

    @Test func stripsSnippetsCleanly() {
        #expect(PCodeLSPSnippet.strip("plainText") == "plainText")
        #expect(PCodeLSPSnippet.strip("foo($0)") == "foo()")
        #expect(PCodeLSPSnippet.strip("foo($1, $2)$0") == "foo(, )")
        #expect(PCodeLSPSnippet.strip("foo(${1:bar}, ${2:baz})") == "foo(bar, baz)")
        #expect(PCodeLSPSnippet.strip("foo(${1:outer(${2:inner})})") == "foo(outer(inner))")
        #expect(PCodeLSPSnippet.strip("${0}${12}ok") == "ok")
        #expect(PCodeLSPSnippet.strip("price is \\$100") == "price is $100")
        #expect(PCodeLSPSnippet.strip("\\${1:literal}") == "${1:literal}")
        #expect(PCodeLSPSnippet.strip("${1:a\\}b}") == "a}b")
        #expect(PCodeLSPSnippet.strip("a\\\\b") == "a\\b")
        #expect(PCodeLSPSnippet.strip("${1|one,two,three|}") == "one")
        #expect(PCodeLSPSnippet.strip("${1|a\\,b,c|}") == "a,b")
        // Non-snippet escapes and template identifiers stay intact.
        #expect(PCodeLSPSnippet.strip(#"fmt.Printf("%s\n", ${1:s})"#) == #"fmt.Printf("%s\n", s)"#)
        #expect(PCodeLSPSnippet.strip("${userName} $HOME") == "${userName} $HOME")
        // Malformed unclosed placeholder does not loop or crash.
        #expect(PCodeLSPSnippet.strip("foo(${1:abc") == "foo(abc")

        let withCursor = PCodeLSPSnippet.stripWithCursorOffset("call(${1:arg})$0;")
        #expect(withCursor.text == "call(arg);")
        #expect(withCursor.cursorUTF16Offset == 9)

        let insideParens = PCodeLSPSnippet.stripWithCursorOffset("fn($0)")
        #expect(insideParens.text == "fn()")
        #expect(insideParens.cursorUTF16Offset == 3)
    }

    // MARK: - CompletionItem mapping

    @Test func mapsCompletionItemToEntry() {
        let item = CompletionItem(
            label: "Println",
            kind: .function,
            detail: "func(a ...any)\n  (n int, err error)",
            documentation: .optionB(MarkupContent(kind: .markdown, value: "  Formats using default formats.\n")),
            deprecated: true,
            preselect: true,
            sortText: "0001",
            filterText: "Println"
        )
        let entry = PCodeLSPCompletionEntry(item: item, originalIndex: 3)
        #expect(entry.label == "Println")
        #expect(entry.detail == "func(a ...any) (n int, err error)")
        #expect(entry.documentation == "Formats using default formats.")
        #expect(entry.symbolName == "f.square.fill")
        #expect(entry.deprecated == true)
        #expect(entry.preselect == true)
        #expect(entry.sortText == "0001")
        #expect(entry.filterText == "Println")
        #expect(entry.originalIndex == 3)

        // Falls back to labelDetails when detail is nil, and handles plain string docs.
        let labeled = CompletionItem(
            label: "readFile",
            labelDetails: CompletionItemLabelDetails(detail: "(path)", description: "fs"),
            kind: .method,
            documentation: .optionA("Reads a file")
        )
        let labeledEntry = PCodeLSPCompletionEntry(item: labeled)
        #expect(labeledEntry.detail == "(path) fs")
        #expect(labeledEntry.documentation == "Reads a file")
        #expect(labeledEntry.symbolName == "m.square.fill")
        #expect(labeledEntry.deprecated == false)
        #expect(labeledEntry.sortText == "readFile")
        #expect(labeledEntry.filterText == "readFile")

        // Blank documentation collapses to nil; nil kind gets default badge.
        let minimal = CompletionItem(label: "x", documentation: .optionA("   \n  "))
        let minimalEntry = PCodeLSPCompletionEntry(item: minimal)
        #expect(minimalEntry.detail == nil)
        #expect(minimalEntry.documentation == nil)
        #expect(minimalEntry.symbolName == "dot.square.fill")

        // Every CompletionItemKind maps to a non-empty SF Symbol name.
        for kind in CompletionItemKind.allCases {
            #expect(!PCodeLSPCompletionEntry.icon(for: kind).symbolName.isEmpty)
        }
    }

    // MARK: - Prefix filtering & ranking

    @Test func filtersAndRanksEntriesByPrefix() {
        let items: [PCodeLSPCompletionEntry] = [
            PCodeLSPCompletionEntry(item: CompletionItem(label: "pxrxixnxt"), originalIndex: 0), // subsequence (tier 5)
            PCodeLSPCompletionEntry(item: CompletionItem(label: "myprintx"), originalIndex: 1), // mid-word substring (tier 4)
            PCodeLSPCompletionEntry(item: CompletionItem(label: "xPrintLine"), originalIndex: 2), // word boundary (tier 3)
            PCodeLSPCompletionEntry(item: CompletionItem(label: "print_line"), originalIndex: 3), // case-insensitive prefix (tier 2)
            PCodeLSPCompletionEntry(item: CompletionItem(label: "Print"), originalIndex: 4), // exact match (tier 0)
            PCodeLSPCompletionEntry(item: CompletionItem(label: "Println"), originalIndex: 5), // case-sensitive prefix (tier 1)
            PCodeLSPCompletionEntry(item: CompletionItem(label: "Printf", preselect: true), originalIndex: 6), // case-sensitive prefix + preselect (tier 1)
            PCodeLSPCompletionEntry(item: CompletionItem(label: "unrelated"), originalIndex: 7),
        ]

        let ranked = PCodeLSPCompletionFilter.filter(items, prefix: "Print")
        #expect(ranked.map(\.label) == [
            "Print",
            "Printf",
            "Println",
            "print_line",
            "xPrintLine",
            "myprintx",
            "pxrxixnxt",
        ])

        // CamelCase and snake_case word-boundary matching beats mid-word substring & subsequence.
        let camelItems = [
            PCodeLSPCompletionEntry(item: CompletionItem(label: "apxly"), originalIndex: 0), // subsequence
            PCodeLSPCompletionEntry(item: CompletionItem(label: "apply"), originalIndex: 1), // mid-word substring "pl"
            PCodeLSPCompletionEntry(item: CompletionItem(label: "printLine"), originalIndex: 2), // camelCase word boundary
            PCodeLSPCompletionEntry(item: CompletionItem(label: "print_log"), originalIndex: 3), // snake_case word boundary
        ]
        let camelRanked = PCodeLSPCompletionFilter.filter(camelItems, prefix: "pl")
        #expect(camelRanked.map(\.label) == ["printLine", "print_log", "apply", "apxly"])

        // Acronym word boundary: "xp" -> "XMLParser".
        #expect(PCodeLSPCompletionFilter.matchTier(prefix: "xp", candidate: "XMLParser") == 3)

        // Empty prefix respects preselect then sortText.
        let emptyPrefix = PCodeLSPCompletionFilter.filter([
            PCodeLSPCompletionEntry(item: CompletionItem(label: "b", sortText: "2"), originalIndex: 0),
            PCodeLSPCompletionEntry(item: CompletionItem(label: "a", sortText: "1"), originalIndex: 1),
            PCodeLSPCompletionEntry(item: CompletionItem(label: "c", preselect: true, sortText: "9"), originalIndex: 2),
        ], prefix: "")
        #expect(emptyPrefix.map(\.label) == ["c", "a", "b"])

        // filterText overrides label for matching.
        let filterTextItem = PCodeLSPCompletionEntry(
            item: CompletionItem(label: "  foo()", filterText: "foo"),
            originalIndex: 0
        )
        #expect(PCodeLSPCompletionFilter.filter([filterTextItem], prefix: "foo").count == 1)
    }

    // MARK: - Edit range application

    @Test func appliesTextEditAndAdjustsForTypedPrefix() {
        let requestText = "fmt.P"
        let edit = TextEdit(
            range: LSPRange(startPair: (0, 4), endPair: (0, 5)),
            newText: "Println"
        )
        let item = CompletionItem(label: "Println", textEdit: .optionA(edit))

        // Direct application right after request.
        let direct = PCodeLSPCompletionEditPlan.plan(
            for: item,
            currentText: requestText,
            currentCursorOffset: 5,
            anchorOffset: 4,
            requestText: requestText,
            requestOffset: 5
        )
        #expect(direct.apply(to: requestText) == "fmt.Println")
        #expect(direct.finalCursorUTF16Offset == 11)

        // User typed "ri" while popup was open ("fmt.Pri"): must replace "Pri", not leave "ri" behind.
        let typed = PCodeLSPCompletionEditPlan.plan(
            for: item,
            currentText: "fmt.Pri",
            currentCursorOffset: 7,
            anchorOffset: 4,
            requestText: requestText,
            requestOffset: 5
        )
        #expect(typed.apply(to: "fmt.Pri") == "fmt.Println")
        #expect(typed.finalCursorUTF16Offset == 11)

        // User backspaced from "fmt.Pri" to "fmt.P".
        let wideEdit = TextEdit(
            range: LSPRange(startPair: (0, 4), endPair: (0, 7)),
            newText: "Println"
        )
        let wideItem = CompletionItem(label: "Println", textEdit: .optionA(wideEdit))
        let backspaced = PCodeLSPCompletionEditPlan.plan(
            for: wideItem,
            currentText: "fmt.P",
            currentCursorOffset: 5,
            anchorOffset: 4,
            requestText: "fmt.Pri",
            requestOffset: 7
        )
        #expect(backspaced.apply(to: "fmt.P") == "fmt.Println")
    }

    @Test func appliesInsertReplaceEdit() {
        // Cursor in middle of existing word: `fmt.P|foo()`
        let requestText = "fmt.Pfoo()"
        let insertReplace = InsertReplaceEdit(
            newText: "Println",
            insert: LSPRange(startPair: (0, 4), endPair: (0, 5)),
            replace: LSPRange(startPair: (0, 4), endPair: (0, 8))
        )
        let item = CompletionItem(label: "Println", textEdit: .optionB(insertReplace))

        let plan = PCodeLSPCompletionEditPlan.plan(
            for: item,
            currentText: "fmt.Prfoo()",
            currentCursorOffset: 6,
            anchorOffset: 4,
            requestText: requestText,
            requestOffset: 5
        )
        #expect(plan.apply(to: "fmt.Prfoo()") == "fmt.Println()")
        #expect(plan.finalCursorUTF16Offset == 11)
    }

    @Test func appliesInsertTextAndLabelFallbacksWithSnippetStripping() {
        // insertText with snippet format
        let snippetItem = CompletionItem(
            label: "printf",
            insertText: "printf(${1:fmt}, $0)",
            insertTextFormat: .snippet
        )
        let plan = PCodeLSPCompletionEditPlan.plan(
            for: snippetItem,
            currentText: "  pri",
            currentCursorOffset: 5,
            anchorOffset: 2
        )
        #expect(plan.apply(to: "  pri") == "  printf(fmt, )")
        #expect(plan.finalCursorUTF16Offset == 14)
        #expect(plan.needsExplicitCursor == true)

        // Plaintext insertTextFormat preserves literal `$0`
        let plainItem = CompletionItem(
            label: "dollar",
            insertText: "cost($0)",
            insertTextFormat: .plaintext
        )
        let plainPlan = PCodeLSPCompletionEditPlan.plan(
            for: plainItem,
            currentText: "do",
            currentCursorOffset: 2
        )
        #expect(plainPlan.apply(to: "do") == "cost($0)")

        // Falls back to label when insertText and textEdit are nil.
        let labelOnly = CompletionItem(label: "helper")
        let labelPlan = PCodeLSPCompletionEditPlan.plan(
            for: labelOnly,
            currentText: "x = hel",
            currentCursorOffset: 7
        )
        #expect(labelPlan.apply(to: "x = hel") == "x = helper")
        #expect(labelPlan.finalCursorUTF16Offset == 10)
    }

    @Test func appliesAdditionalTextEditsAndAdjustsCursorOffset() {
        let text = "package main\n\nfunc main() {\n\tfmt.Pr\n}\n"
        let prEnd = (text as NSString).range(of: "fmt.Pr").upperBound
        let prStart = prEnd - 2
        let edit = TextEdit(
            range: LSPRange(
                start: PCodeLSPText.position(utf16Offset: prStart, in: text),
                end: PCodeLSPText.position(utf16Offset: prEnd, in: text)
            ),
            newText: "Println($0)"
        )
        let importEdit = TextEdit(
            range: LSPRange(startPair: (1, 0), endPair: (1, 0)),
            newText: "\nimport \"fmt\"\n"
        )
        let item = CompletionItem(
            label: "Println",
            insertTextFormat: .snippet,
            textEdit: .optionA(edit),
            additionalTextEdits: [importEdit]
        )

        let plan = PCodeLSPCompletionEditPlan.plan(
            for: item,
            currentText: text,
            currentCursorOffset: prEnd,
            anchorOffset: prStart,
            requestText: text,
            requestOffset: prEnd
        )
        let result = plan.apply(to: text)
        #expect(result == "package main\n\nimport \"fmt\"\n\nfunc main() {\n\tfmt.Println()\n}\n")
        #expect(plan.needsExplicitCursor == true)
        let expectedCursor = (result as NSString).range(of: "Println(").upperBound
        #expect(plan.finalCursorUTF16Offset == expectedCursor)
    }

    // MARK: - Provider caching, cursor move, and concurrency guard

    @Test @MainActor func converts1BasedAndRangeCursorPositions() {
        let text = "let x = \"😀\"\nfmt.Pr"
        // 1-based line 2, col 7 -> end of "fmt.Pr"
        let byLineCol = PCodeLSPCompletionProvider.utf16Offset(for: CursorPosition(line: 2, column: 7), in: text)
        #expect(byLineCol == (text as NSString).length)

        // NSRange-based CursorPosition (as sent by SuggestionTriggerCharacterModel)
        let byRange = PCodeLSPCompletionProvider.utf16Offset(
            for: CursorPosition(range: NSRange(location: 16, length: 0)),
            in: text
        )
        #expect(byRange == 16)
    }

    @Test @MainActor func providerFiltersSynchronouslyOnCursorMoveAndDismissesOffWordOrLine() async throws {
        var serverCalls = 0
        let provider = PCodeLSPCompletionProvider(
            path: "/tmp/main.go",
            triggerCharacters: { ["."] },
            fetchCompletion: { _, _, trigger in
                serverCalls += 1
                #expect(trigger == ".")
                return .optionA([
                    CompletionItem(label: "Print"),
                    CompletionItem(label: "Printf"),
                    CompletionItem(label: "Println"),
                    CompletionItem(label: "Sprint"),
                ])
            }
        )

        #expect(provider.completionTriggerCharacters() == ["."])

        // Triggered right after "."
        let initial = try #require(await provider.requestCompletions(
            text: "fmt.\nnext",
            cursorPosition: CursorPosition(line: 1, column: 5)
        ))
        #expect(serverCalls == 1)
        #expect(initial.windowPosition.range == NSRange(location: 4, length: 0))
        #expect(initial.items.count == 4)

        // Typing "Pr" filters synchronously without hitting server.
        let filtered1 = try #require(provider.filterOnCursorMove(
            text: "fmt.Pr\nnext",
            cursorPosition: CursorPosition(line: 1, column: 7)
        ))
        #expect(serverCalls == 1)
        #expect(filtered1.map(\.label) == ["Print", "Printf", "Println", "Sprint"])

        // Typing "Prl" narrows further.
        let filtered2 = try #require(provider.filterOnCursorMove(
            text: "fmt.Prl\nnext",
            cursorPosition: CursorPosition(line: 1, column: 8)
        ))
        #expect(filtered2.map(\.label) == ["Println"])

        // Backspacing back to "fmt." stays open because session started after trigger char.
        let backToDot = try #require(provider.filterOnCursorMove(
            text: "fmt.\nnext",
            cursorPosition: CursorPosition(line: 1, column: 5)
        ))
        #expect(backToDot.count == 4)

        // Typing a space leaves the word -> dismisses (nil).
        let afterSpace = provider.filterOnCursorMove(
            text: "fmt. \nnext",
            cursorPosition: CursorPosition(line: 1, column: 6)
        )
        #expect(afterSpace == nil)

        // Re-populate and test moving to another line -> dismisses (nil).
        _ = await provider.requestCompletions(
            text: "fmt.\nnext",
            cursorPosition: CursorPosition(line: 1, column: 5)
        )
        let otherLine = provider.filterOnCursorMove(
            text: "fmt.\nnext",
            cursorPosition: CursorPosition(line: 2, column: 2)
        )
        #expect(otherLine == nil)
    }

    @Test @MainActor func providerDropsStaleOutOfOrderResponses() async throws {
        var continuations: [CheckedContinuation<CompletionResponse, Never>] = []
        let provider = PCodeLSPCompletionProvider(
            path: "/tmp/a.go",
            triggerCharacters: { ["."] },
            fetchCompletion: { _, _, _ in
                await withCheckedContinuation { cont in
                    continuations.append(cont)
                }
            }
        )

        let task1 = Task { @MainActor in
            await provider.requestCompletions(
                text: "fmt.P",
                cursorPosition: CursorPosition(line: 1, column: 6)
            )
        }
        await Task.yield()
        #expect(continuations.count == 1)

        let task2 = Task { @MainActor in
            await provider.requestCompletions(
                text: "fmt.Pr",
                cursorPosition: CursorPosition(line: 1, column: 7)
            )
        }
        await Task.yield()
        #expect(continuations.count == 2)

        // Resolve second (newer) request first, then first (stale) request.
        continuations[1].resume(returning: .optionA([CompletionItem(label: "Println")]))
        let result2 = try #require(await task2.value)
        #expect(result2.items.map(\.label) == ["Println"])

        continuations[0].resume(returning: .optionA([CompletionItem(label: "StaleItem")]))
        let result1 = await task1.value
        #expect(result1 == nil)

        // Cache still holds the newer request's items.
        let cached = try #require(provider.filterOnCursorMove(
            text: "fmt.Pri",
            cursorPosition: CursorPosition(line: 1, column: 8)
        ))
        #expect(cached.map(\.label) == ["Println"])
    }

    @Test @MainActor func managerRetainsCompletionProviderPerPath() {
        let goOnly = PCodeLSPRegistry(servers: PCodeLSPRegistry.builtIn.servers.filter { $0.id == "go" })
        let manager = PCodeLSPManager(
            sessionDirectory: "/tmp",
            registry: goOnly,
            environment: PCodeLSPEnvironment(capture: { _ in [:] }),
            folderTrust: .alwaysTrustedForTesting()
        )
        #expect(manager.completionProvider(forPath: "/tmp/notes.txt") == nil)
        let p1 = manager.completionProvider(forPath: "/tmp/main.go")
        let p2 = manager.completionProvider(forPath: "/tmp/main.go")
        #expect(p1 != nil)
        #expect(p1 === p2)
    }

    // MARK: - Real server integration (skipped when gopls/go isn't installed)

    @Test(.enabled(if: PCodeLSPTests.hasGopls)) @MainActor
    func goplsProvidesCompletionsAndAppliesCleanly() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("pcode-lsp-comp-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        try "module example.com/compdemo\n\ngo 1.21\n"
            .write(to: dir.appendingPathComponent("go.mod"), atomically: true, encoding: .utf8)
        let mainText = """
        package main

        import "fmt"

        func greetHelper() string { return "hi" }

        func main() {
        \tfmt.
        }
        """
        try mainText.write(to: dir.appendingPathComponent("main.go"), atomically: true, encoding: .utf8)

        let goOnly = PCodeLSPRegistry(servers: PCodeLSPRegistry.builtIn.servers.filter { $0.id == "go" })
        let env = try #require(PCodeLSPTests.loginEnvironment)
        let manager = PCodeLSPManager(
            sessionDirectory: dir.path,
            registry: goOnly,
            environment: PCodeLSPEnvironment(capture: { _ in env }),
            folderTrust: .alwaysTrustedForTesting()
        )
        let store = PCodeInspectorFilesStore(sessionDirectory: dir.path, lsp: manager)
        let mainPath = try #require(store.openFile(path: "main.go")?.path)

        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline {
            if case .running = manager.status(forPath: mainPath) { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        guard case .running = manager.status(forPath: mainPath) else {
            Issue.record("gopls failed to reach running status")
            return
        }

        let provider = try #require(manager.completionProvider(forPath: mainPath))
        #expect(provider.completionTriggerCharacters().contains("."))

        let dotEnd = (mainText as NSString).range(of: "fmt.").upperBound
        let dotCursor = CursorPosition(range: NSRange(location: dotEnd, length: 0))

        // gopls may still be indexing the package; retry briefly.
        var result: (windowPosition: CursorPosition, items: [CodeSuggestionEntry])?
        for _ in 0..<20 {
            result = await provider.requestCompletions(text: mainText, cursorPosition: dotCursor)
            if let r = result, r.items.contains(where: { $0.label == "Println" }) { break }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        let completionResult = try #require(result)
        #expect(completionResult.items.contains(where: { $0.label == "Println" }))

        // After typing "Prl", complete lists filter synchronously; incomplete lists (like
        // gopls's capped member list) return nil so the editor re-queries the server.
        let typedText = mainText.replacingOccurrences(of: "fmt.", with: "fmt.Prl")
        let typedEnd = (typedText as NSString).range(of: "fmt.Prl").upperBound
        let typedCursor = CursorPosition(range: NSRange(location: typedEnd, length: 0))
        let narrowedItems: [CodeSuggestionEntry]
        if provider.cachedSession?.isIncomplete == true {
            #expect(provider.filterOnCursorMove(text: typedText, cursorPosition: typedCursor) == nil)
            narrowedItems = try #require(
                await provider.requestCompletions(text: typedText, cursorPosition: typedCursor)?.items
            )
        } else {
            narrowedItems = try #require(provider.filterOnCursorMove(text: typedText, cursorPosition: typedCursor))
        }
        let printlnEntry = try #require(narrowedItems.first(where: { $0.label == "Println" }) as? PCodeLSPCompletionEntry)

        let plan = provider.planApplication(
            for: printlnEntry,
            currentText: typedText,
            currentCursorOffset: typedEnd
        )
        let applied = plan.apply(to: typedText)
        #expect(applied.contains("fmt.Println"))
        #expect(!applied.contains("fmt.Prl"))

        store.closeFile(path: mainPath)
        manager.reloadRegistry(PCodeLSPRegistry(servers: []))
    }
}
