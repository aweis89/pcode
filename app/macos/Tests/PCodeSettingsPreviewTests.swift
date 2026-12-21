import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Ghostty

@MainActor
struct PCodeSettingsPreviewTests {
    private func freshDefaults() -> UserDefaults {
        let name = "PCodeSettingsPreviewTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    // MARK: Appearance

    /// The sample really is syntax-coloured code and a diff, not plain text.
    @Test func appearanceSampleCoversCodeAndDiffKinds() {
        #expect(PCodeAppearanceSample.code.map(PCodeAppearanceSample.text) == [
            "// Code blocks follow the code font",
            "let font = typography.codeNSFont(scale: 0.92)",
        ])
        let kinds = Set(PCodeAppearanceSample.code.flatMap { $0.map(\.kind) }
            + PCodeAppearanceSample.diff.flatMap { $0.tokens.map(\.kind) })
        for kind: PCodeSyntaxToken.Kind in [.comment, .keyword, .function, .number, .string] {
            #expect(kinds.contains(kind), "missing \(kind)")
        }
        #expect(PCodeAppearanceSample.diff.map(\.inserted) == [false, true])
    }

    /// The theme's palette tells keywords and diff markers apart from plain text.
    @Test func appearancePaletteDistinguishesSampleKinds() {
        let theme = PCodeSettingsPreviewCard<EmptyView>.fallbackTheme
        let palette = PCodeSyntaxPalette.make(background: theme.codeBackground, foreground: theme.foreground)
        #expect(palette.color(for: .keyword) != palette.color(for: .plain))
        #expect(palette.color(for: .inserted) != palette.color(for: .deleted))
    }

    // MARK: Transcript

    private typealias Model = PCodeTranscriptPreviewModel

    @Test func ungroupedToolsShowOnePerRow() {
        let rows = Model.rows(groupTools: false, demoteNotes: false, autoExpand: [.edits])
        #expect(rows.count == Model.before.count + 1 + Model.after.count)
        #expect(rows.contains(.note(Model.note, dimmed: false, nested: false)))
        let dimmed = Model.rows(groupTools: false, demoteNotes: true, autoExpand: [])
        #expect(dimmed.contains(.note(Model.note, dimmed: true, nested: false)))
    }

    /// Demoted notes fold into one group; otherwise the note splits the calls in two.
    @Test func groupingFoldsAroundNotesAsSet() {
        let folded = Model.rows(groupTools: true, demoteNotes: true, autoExpand: [])
        #expect(folded.count == 1)
        guard case let .group(_, children) = folded.first else { Issue.record("expected a group"); return }
        #expect(children.isEmpty)

        let split = Model.rows(groupTools: true, demoteNotes: false, autoExpand: [])
        #expect(split.count == 3)
        #expect(split[1] == .note(Model.note, dimmed: false, nested: false))
    }

    /// Auto-expanded calls get their own rows; the rest of their run stays folded.
    @Test func autoExpandLiftsOnlyMatchingCalls() {
        let rows = Model.rows(groupTools: true, demoteNotes: false, autoExpand: [.edits])
        guard case let .group(_, first) = rows[0] else { Issue.record("expected a group"); return }
        #expect(first.isEmpty)  // read + search
        // Edit + shell: lifting the edit leaves one call, too few to fold.
        #expect(Array(rows.suffix(2)) == Model.after.map { .tool($0, nested: false) })

        let searches = Model.rows(groupTools: true, demoteNotes: false, autoExpand: [.search])
        #expect(Array(searches.prefix(2)) == Model.before.map { .tool($0, nested: false) })
        guard case let .group(_, second) = searches.last else { Issue.record("expected a group"); return }
        #expect(second.isEmpty)  // edit + shell

        let folded = Model.rows(groupTools: true, demoteNotes: true, autoExpand: [.reads])
        guard case let .group(_, children) = folded[0] else { Issue.record("expected a group"); return }
        // Every call, with the dimmed note back between them.
        #expect(children.count == Model.before.count + Model.after.count + 1)
        #expect(children[Model.before.count] == .note(Model.note, dimmed: true, nested: true))
    }

    @Test func sampleToolsMapToAutoExpandCategories() {
        let categories = (Model.before + Model.after).compactMap(\.category)
        #expect(Set(categories) == Set(PCodeAutoExpand.allCases))
    }

    // MARK: Editor

    @Test func emacsHintsHaveNoModeBadge() {
        let settings = PCodeViSettings(enabled: false)
        #expect(PCodeEditorPreviewModel.modeBadge(settings) == nil)
        #expect(PCodeEditorPreviewModel.hints(settings).first?.keys == ["⌃A", "⌃E"])
    }

    @Test func viHintsFollowLeaderSequenceAndWrapping() {
        let plain = PCodeViSettings(enabled: true, leader: nil, escapeSequence: nil, wrappedRows: false)
        #expect(PCodeEditorPreviewModel.modeBadge(plain) == "NORMAL")
        #expect(PCodeEditorPreviewModel.hints(plain) == [
            .init(keys: ["Esc"], action: "normal mode"),
            .init(keys: ["j", "k"], action: "by line"),
        ])

        let full = PCodeViSettings(enabled: true, leader: " ", escapeSequence: "jk", wrappedRows: true)
        #expect(PCodeEditorPreviewModel.hints(full) == [
            .init(keys: ["Esc", "jk"], action: "normal mode"),
            .init(keys: ["Space", "key"], action: "/bind shortcut"),
            .init(keys: ["j", "k"], action: "by wrapped row"),
        ])
        #expect(PCodeEditorPreviewModel.hints(.init(enabled: true, leader: ","))[1].keys == [",", "key"])
    }

    // MARK: Scope

    @Test func scopeNotesNameWhoCanOverride() {
        #expect(PCodeSettingsScope.userWithProjectOverride.text.contains(".pcode/preferences.json can override"))
        #expect(PCodeSettingsScope.userOnly.text.contains("can't change it"))
        #expect(!PCodeSettingsScope.appOnly.text.contains("preferences.json"))
    }

    // MARK: Shortcut conflicts

    private func warnings(
        _ store: PCodeShortcutStore, _ globals: PCodeGlobalHotkeys, includesGlobals: Bool = true
    ) -> PCodeShortcutWarnings {
        PCodeShortcutWarnings(store: store, globals: globals, includesGlobals: includesGlobals, menuTitle: { _ in nil })
    }

    @Test func noConflictsByDefault() {
        let defaults = freshDefaults()
        let found = warnings(PCodeShortcutStore(defaults: defaults), PCodeGlobalHotkeys(defaults: defaults, live: false))
        #expect(found.count == 0)
        #expect(found.flaggedActions.isEmpty)
    }

    @Test func sharedChordFlagsBothActions() {
        let defaults = freshDefaults()
        let store = PCodeShortcutStore(defaults: defaults)
        store.set(store.shortcut(for: .modelPicker), for: .toggleShell)
        let found = warnings(store, PCodeGlobalHotkeys(defaults: defaults, live: false))
        #expect(Set(found.flaggedActions) == [.modelPicker, .toggleShell])
        #expect(found.warning(for: .toggleShell) == "Also used by \(PCodeShortcutAction.modelPicker.title)")
        #expect(found.count == 2)
    }

    @Test func menuClashAndGlobalClashCount() {
        let defaults = freshDefaults()
        let store = PCodeShortcutStore(defaults: defaults)
        let globals = PCodeGlobalHotkeys(defaults: defaults, live: false)
        let chord = PCodeShortcut("j", [.command, .option, .control])
        globals.set(PCodeGlobalHotkey(shortcut: chord, keyCode: 38), for: .sessions)
        globals.set(PCodeGlobalHotkey(shortcut: chord, keyCode: 38), for: .browser)

        #expect(Set(warnings(store, globals).flaggedSpaces) == [.sessions, .browser])
        // Outside workspace mode the global rows (and their conflicts) aren't listed.
        #expect(warnings(store, globals, includesGlobals: false).flaggedSpaces.isEmpty)

        let menu = PCodeShortcutWarnings(
            store: store, globals: PCodeGlobalHotkeys(defaults: freshDefaults(), live: false),
            includesGlobals: false,
            menuTitle: { $0 == store.shortcut(for: .modelPicker) ? "Other Item" : nil })
        #expect(menu.flaggedActions == [.modelPicker])
        #expect(menu.warning(for: .modelPicker) == "Also the menu shortcut for Other Item")
    }
}
