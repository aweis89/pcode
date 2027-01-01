import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Pcode

@MainActor
struct SettingsPreviewTests {
    private func freshDefaults() -> UserDefaults {
        let name = "PCodeSettingsPreviewTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    // MARK: Appearance

    /// The sample really is syntax-coloured code and a diff, not plain text.
    @Test func appearanceSampleCoversCodeAndDiffKinds() {
        #expect(AppearanceSample.code.map(AppearanceSample.text) == [
            "// Code blocks follow the code font",
            "let font = typography.codeNSFont(scale: 0.92)",
        ])
        let kinds = Set(AppearanceSample.code.flatMap { $0.map(\.kind) }
            + AppearanceSample.diff.flatMap { $0.tokens.map(\.kind) })
        for kind: SyntaxToken.Kind in [.comment, .keyword, .function, .number, .string] {
            #expect(kinds.contains(kind), "missing \(kind)")
        }
        #expect(AppearanceSample.diff.map(\.inserted) == [false, true])
    }

    /// The theme's palette tells keywords and diff markers apart from plain text.
    @Test func appearancePaletteDistinguishesSampleKinds() {
        let theme = SettingsPreviewCard<EmptyView>.fallbackTheme
        let palette = SyntaxPalette.make(background: theme.codeBackground, foreground: theme.foreground)
        #expect(palette.color(for: .keyword) != palette.color(for: .plain))
        #expect(palette.color(for: .inserted) != palette.color(for: .deleted))
    }

    // MARK: Transcript

    private typealias Model = TranscriptPreviewModel

    @Test func ungroupedToolsShowOnePerRow() {
        let rows = Model.rows(groupTools: false, demoteNotes: false, autoExpand: [.edits])
        #expect(rows.count == Model.before.count + 1 + Model.after.count)
        #expect(rows.contains(.note(Model.note, dimmed: true, nested: false)))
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
        #expect(split[1] == .note(Model.note, dimmed: true, nested: false))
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
        #expect(Set(categories) == Set(AutoExpand.allCases))
    }

    @Test func transcriptPreviewStateReflectsFoldingCrossFadeAndSpinnerStyle() {
        let folded = Model.state(
            groupTools: true,
            demoteNotes: false,
            autoExpand: [],
            foldFinishedWork: true,
            foldSections: true,
            foldSummaryFade: true,
            spinnerStyle: .astrolabe)
        #expect(folded.finishedRows == [
            .collapsed(summary: Model.workSummary), .note(Model.note, dimmed: true, nested: false),
            .collapsed(summary: Model.lastWorkSummary)])
        #expect(folded.runningRows.first == .collapsed(summary: Model.workSummary))
        #expect(folded.runningRows.count == 3)
        #expect(folded.usesSummaryCrossFade)
        #expect(folded.spinnerStyle == .astrolabe)

        let sectionsUnfolded = Model.state(
            groupTools: true,
            demoteNotes: false,
            autoExpand: [],
            foldFinishedWork: true,
            foldSections: false,
            foldSummaryFade: false,
            spinnerStyle: .nebula)
        #expect(sectionsUnfolded.finishedRows == folded.finishedRows)
        #expect(sectionsUnfolded.runningRows == Model.rows(groupTools: true, demoteNotes: false, autoExpand: []))
        #expect(!sectionsUnfolded.usesSummaryCrossFade)
        #expect(sectionsUnfolded.spinnerStyle == .nebula)

        let finishedUnfolded = Model.state(
            groupTools: false,
            demoteNotes: false,
            autoExpand: [],
            foldFinishedWork: false,
            foldSections: true,
            foldSummaryFade: true,
            spinnerStyle: .arc)
        #expect(finishedUnfolded.finishedRows == Model.rows(groupTools: false, demoteNotes: false, autoExpand: []))
        #expect(finishedUnfolded.runningRows.isEmpty)
        // Cross-fade only applies when tool grouping is enabled.
        #expect(!finishedUnfolded.usesSummaryCrossFade)
        #expect(finishedUnfolded.spinnerStyle == .arc)

        let summary = Model.accessibilitySummary(
            promptStyle: .rightPill,
            state: folded,
            demoteNotes: false,
            foldFinishedWork: true,
            foldSections: true)
        #expect(summary.contains("Astrolabe"))
        #expect(summary.contains("finished work folded"))
        #expect(summary.contains("earlier steps folded"))
        #expect(summary.contains("summary cross-fade on"))
    }

    // MARK: Editor

    @Test func emacsHintsHaveNoModeBadge() {
        let settings = ViSettings(enabled: false)
        #expect(EditorPreviewModel.modeBadge(settings) == nil)
        #expect(EditorPreviewModel.hints(settings).first?.keys == ["⌃A", "⌃E"])
    }

    @Test func viHintsFollowLeaderSequenceAndWrapping() {
        let plain = ViSettings(enabled: true, leader: nil, escapeSequence: nil, wrappedRows: false)
        #expect(EditorPreviewModel.modeBadge(plain) == "NORMAL")
        #expect(EditorPreviewModel.hints(plain) == [
            .init(keys: ["Esc"], action: "normal mode"),
            .init(keys: ["j", "k"], action: "by line"),
        ])

        let full = ViSettings(enabled: true, leader: " ", escapeSequence: "jk", wrappedRows: true)
        #expect(EditorPreviewModel.hints(full) == [
            .init(keys: ["Esc", "jk"], action: "normal mode"),
            .init(keys: ["Space", "key"], action: "/bind shortcut"),
            .init(keys: ["j", "k"], action: "by wrapped row"),
        ])
        #expect(EditorPreviewModel.hints(.init(enabled: true, leader: ","))[1].keys == [",", "key"])
    }

    // MARK: Scope

    @Test func scopeNotesNameWhoCanOverride() {
        #expect(SettingsScope.userWithProjectOverride.text.contains(".pcode/preferences.json can override"))
        #expect(SettingsScope.userOnly.text.contains("can't change it"))
        #expect(!SettingsScope.appOnly.text.contains("preferences.json"))
    }

    // MARK: Shortcut conflicts

    private func warnings(
        _ store: ShortcutStore, _ globals: GlobalHotkeys, includesGlobals: Bool = true
    ) -> ShortcutWarnings {
        ShortcutWarnings(store: store, globals: globals, includesGlobals: includesGlobals, menuTitle: { _ in nil })
    }

    @Test func noConflictsByDefault() {
        let defaults = freshDefaults()
        let found = warnings(ShortcutStore(defaults: defaults), GlobalHotkeys(defaults: defaults, live: false))
        #expect(found.count == 0)
        #expect(found.flaggedActions.isEmpty)
    }

    @Test func sharedChordFlagsBothActions() {
        let defaults = freshDefaults()
        let store = ShortcutStore(defaults: defaults)
        store.set(store.shortcut(for: .modelPicker), for: .toggleShell)
        let found = warnings(store, GlobalHotkeys(defaults: defaults, live: false))
        #expect(Set(found.flaggedActions) == [.modelPicker, .toggleShell])
        #expect(found.warning(for: .toggleShell) == "Also used by \(ShortcutAction.modelPicker.title)")
        #expect(found.count == 2)
    }

    @Test func menuClashAndGlobalClashCount() {
        let defaults = freshDefaults()
        let store = ShortcutStore(defaults: defaults)
        let globals = GlobalHotkeys(defaults: defaults, live: false)
        let chord = Shortcut("j", [.command, .option, .control])
        globals.set(GlobalHotkey(shortcut: chord, keyCode: 38), for: .space(.sessions))
        globals.set(GlobalHotkey(shortcut: chord, keyCode: 38), for: .question)

        #expect(Set(warnings(store, globals).flaggedGlobals) == [.space(.sessions), .question])
        // Outside workspace mode the global rows (and their conflicts) aren't listed.
        #expect(warnings(store, globals, includesGlobals: false).flaggedGlobals.isEmpty)

        let menu = ShortcutWarnings(
            store: store, globals: GlobalHotkeys(defaults: freshDefaults(), live: false),
            includesGlobals: false,
            menuTitle: { $0 == store.shortcut(for: .modelPicker) ? "Other Item" : nil })
        #expect(menu.flaggedActions == [.modelPicker])
        #expect(menu.warning(for: .modelPicker) == "Also the menu shortcut for Other Item")
    }
}
