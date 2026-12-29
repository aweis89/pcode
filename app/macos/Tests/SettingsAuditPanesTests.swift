import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Pcode

@MainActor
struct SettingsAuditPanesTests {
    // MARK: - ST2: Restore Defaults (Transcript & Editor)

    @Test func transcriptDefaultsDetectionAndRestore() throws {
        let scratch = ScratchDefaults("transcript-defaults")
        defer { scratch.remove() }
        let configDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-transcript-defaults-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: configDir) }
        let env = ["PCODE_CONFIG_DIR": configDir.path]

        let prefs = TranscriptPreferences(defaults: scratch.defaults)
        var spinner = ActivitySpinnerStyle.defaultStyle.rawValue
        var pace = StreamingPaceMode.loadDefaultFromPreferences(Preferences.load(environment: env))

        #expect(TranscriptSettingsPane.isAtDefaults(prefs: prefs, spinnerStyle: spinner, streamingPace: pace))

        // Mutate every transcript setting and verify isAtDefaults flips false.
        prefs.promptStyle = .band
        spinner = ActivitySpinnerStyle.nebula.rawValue
        prefs.groupTools = false
        prefs.foldSummaryFade = true
        prefs.demoteNotes = true
        prefs.foldFinishedWork = false
        prefs.foldSections = false
        prefs.autoExpand = [.edits, .shells]
        pace = .rows
        Preferences.set("paced_scrollback", value: pace.rawValue, environment: env)
        prefs.revealBlurRise = true
        prefs.revealEdgeTint = true
        prefs.revealEffectOnBlocks = true
        prefs.revealParams.blurRadius = 6.0
        #expect(!TranscriptSettingsPane.isAtDefaults(prefs: prefs, spinnerStyle: spinner, streamingPace: pace))

        TranscriptSettingsPane.restoreDefaults(
            prefs: prefs,
            setSpinnerStyle: { spinner = $0 },
            setStreamingPace: { pace = $0 },
            environment: env)

        #expect(TranscriptSettingsPane.isAtDefaults(prefs: prefs, spinnerStyle: spinner, streamingPace: pace))
        #expect(spinner == ActivitySpinnerStyle.defaultStyle.rawValue)
        #expect(pace == .typed)
        #expect(Preferences.load(environment: env)["paced_scrollback"] == nil)
    }

    @Test func editorDefaultsDetection() {
        let defaults = ViSettings()
        #expect(EditorSettingsPane.isAtDefaults(
            saved: defaults,
            enabled: false,
            leaderChoice: .off,
            useSequence: false,
            wrappedRows: true,
            composerStyle: .classic,
            placement: .aboveEditor))

        #expect(!EditorSettingsPane.isAtDefaults(
            saved: defaults,
            enabled: true,
            leaderChoice: .off,
            useSequence: false,
            wrappedRows: true,
            composerStyle: .classic,
            placement: .aboveEditor))

        #expect(!EditorSettingsPane.isAtDefaults(
            saved: defaults,
            enabled: false,
            leaderChoice: .custom,
            useSequence: false,
            wrappedRows: true,
            composerStyle: .classic,
            placement: .aboveEditor))

        #expect(!EditorSettingsPane.isAtDefaults(
            saved: defaults,
            enabled: false,
            leaderChoice: .off,
            useSequence: true,
            wrappedRows: true,
            composerStyle: .classic,
            placement: .aboveEditor))

        #expect(!EditorSettingsPane.isAtDefaults(
            saved: defaults,
            enabled: false,
            leaderChoice: .off,
            useSequence: false,
            wrappedRows: true,
            composerStyle: .pill,
            placement: .aboveEditor))

        #expect(!EditorSettingsPane.isAtDefaults(
            saved: defaults,
            enabled: false,
            leaderChoice: .off,
            useSequence: false,
            wrappedRows: true,
            composerStyle: .classic,
            placement: .titleBar))
    }

    // MARK: - ST8: Vi Custom Leader & Escape Sequence Validation

    @Test func viLeaderValidationWarnsWhenEmptyOrInvalid() {
        #expect(EditorSettingsPane.leaderValidation(choice: .off, customLeader: "") == nil)
        #expect(EditorSettingsPane.leaderValidation(choice: .space, customLeader: "") == nil)
        #expect(EditorSettingsPane.leaderValidation(choice: .custom, customLeader: ",") == nil)

        let emptyWarning = EditorSettingsPane.leaderValidation(choice: .custom, customLeader: "")
        #expect(emptyWarning != nil)
        #expect(emptyWarning?.isError == false)
        #expect(emptyWarning?.text.contains("empty") == true)

        let multiCharError = EditorSettingsPane.leaderValidation(choice: .custom, customLeader: ",,")
        #expect(multiCharError?.isError == true)

        let whitespaceError = EditorSettingsPane.leaderValidation(choice: .custom, customLeader: " ")
        #expect(whitespaceError?.isError == true)
    }

    @Test func viEscapeSequenceValidationWarnsWhenEmptyOrInvalid() {
        #expect(EditorSettingsPane.escapeSequenceValidation(useSequence: false, sequence: "") == nil)
        #expect(EditorSettingsPane.escapeSequenceValidation(useSequence: true, sequence: "jj") == nil)

        let emptyWarning = EditorSettingsPane.escapeSequenceValidation(useSequence: true, sequence: "")
        #expect(emptyWarning != nil)
        #expect(emptyWarning?.isError == false)
        #expect(emptyWarning?.text.contains("Escape") == true)

        let reservedError = EditorSettingsPane.escapeSequenceValidation(useSequence: true, sequence: "escape")
        #expect(reservedError?.isError == true)

        let spaceError = EditorSettingsPane.escapeSequenceValidation(useSequence: true, sequence: "j k")
        #expect(spaceError?.isError == true)
    }

    // MARK: - N13: Profile Rename Commit & ProviderValuesSaveController Cancellation

    @Test func commitPendingProfileNamePersistsRenamesAndHandlesEdgeCases() {
        let store = ProfileStore(
            fileURL: nil,
            configDirURL: FileManager.default.temporaryDirectory,
            onDelete: { _ in })
        let work = store.addProfile(name: "Work")

        // Pending rename commits cleanly with trimmed whitespace.
        let committed = ProfilesSettingsPane.commitPendingName(draft: "  Platform Team  ", for: work.id, in: store)
        #expect(committed == "Platform Team")
        #expect(store.profile(id: work.id)?.name == "Platform Team")

        // Empty/whitespace draft preserves existing name instead of blanking it out.
        let kept = ProfilesSettingsPane.commitPendingName(draft: "   ", for: work.id, in: store)
        #expect(kept == "Platform Team")
        #expect(store.profile(id: work.id)?.name == "Platform Team")

        // Deleted profile ID safely returns nil without crashing or mutating others.
        store.deleteProfile(work.id)
        #expect(ProfilesSettingsPane.commitPendingName(draft: "Ghost", for: work.id, in: store) == nil)
    }

    @Test func providerValuesSaveControllerCancelsInFlightSaveAndIgnoresLateCompletion() async {
        let controller = ProviderValuesSaveController()
        var successCount = 0
        var failureCount = 0
        var observedCancellation = false

        var resumeOperation: CheckedContinuation<String?, Never>?
        controller.start(
            operation: {
                let result = await withTaskCancellationHandler {
                    await withCheckedContinuation { continuation in
                        resumeOperation = continuation
                    }
                } onCancel: {
                    // Handled below via Task.isCancelled once resumed.
                }
                observedCancellation = Task.isCancelled
                return result
            },
            onSuccess: { successCount += 1 },
            onFailure: { failureCount += 1 })

        // Let the task suspend at the continuation.
        var yields = 0
        while resumeOperation == nil, yields < 50 {
            await Task.yield()
            yields += 1
        }
        #expect(resumeOperation != nil)
        #expect(controller.saving)
        #expect(controller.hasInFlightTask)

        // Cancel before the in-flight verify finishes.
        controller.cancel()
        #expect(!controller.saving)
        #expect(!controller.hasInFlightTask)

        // Deliver a late completion callback; it must be ignored completely.
        resumeOperation?.resume(returning: "Late rejected key")
        yields = 0
        while !observedCancellation, yields < 50 {
            await Task.yield()
            yields += 1
        }

        #expect(observedCancellation)
        #expect(controller.error == nil)
        #expect(successCount == 0)
        #expect(failureCount == 0)
    }

    @Test func providerValuesSaveControllerReportsSuccessAndFailureNormally() async {
        let controller = ProviderValuesSaveController()
        var succeeded = false
        var failed = false

        controller.start(
            operation: { nil },
            onSuccess: { succeeded = true },
            onFailure: { failed = true })
        var yields = 0
        while controller.saving, yields < 50 {
            await Task.yield()
            yields += 1
        }
        #expect(succeeded && !failed && !controller.saving && controller.error == nil)

        succeeded = false
        controller.start(
            operation: { "Invalid API key" },
            onSuccess: { succeeded = true },
            onFailure: { failed = true })
        yields = 0
        while controller.saving, yields < 50 {
            await Task.yield()
            yields += 1
        }
        #expect(!succeeded && failed && !controller.saving && controller.error == "Invalid API key")
    }

    // MARK: - R3-12: Editor segmented rows span full card width for .settingsAnchor

    @Test func editorSegmentedRowsSpanFullWidthForAnchorHighlight() {
        let containerWidth: CGFloat = 520

        func measureWidth<Selection: Hashable, Options: View>(
            title: String,
            detail: String,
            selection: Selection,
            @ViewBuilder options: @escaping () -> Options
        ) -> CGFloat {
            var measured: CGFloat = 0
            let row = EditorSettingsPane.SegmentedRow(
                title: title,
                detail: detail,
                selection: .constant(selection),
                options: options
            )
            .background(GeometryReader { proxy in
                let _ = measured = proxy.size.width
                Color.clear
            })
            .frame(width: containerWidth, height: 64)

            let host = NSHostingView(rootView: row)
            host.frame = NSRect(x: 0, y: 0, width: containerWidth, height: 64)
            host.layoutSubtreeIfNeeded()
            return measured
        }

        let keyBindingsWidth = measureWidth(
            title: "Key bindings",
            detail: "For the composer and the terminal prompt (editing_mode).",
            selection: false
        ) {
            Text("Emacs").tag(false)
            Text("Vi").tag(true)
        }
        #expect(keyBindingsWidth == containerWidth)

        let placementWidth = measureWidth(
            title: "Model and effort",
            detail: "Panes without a dedicated title bar keep these controls with the editor.",
            selection: ModelPlacement.aboveEditor
        ) {
            Text(ModelPlacement.aboveEditor.label).tag(ModelPlacement.aboveEditor)
            Text(ModelPlacement.titleBar.label).tag(ModelPlacement.titleBar)
        }
        #expect(placementWidth == containerWidth)
    }

    @Test func editorSettingsAnchorsDoNotImmediatelyFollowFixedSize() throws {
        let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let file = here.appendingPathComponent("../Sources/EditorSettingsPane.swift").standardizedFileURL
        let source = try String(contentsOf: file, encoding: .utf8)

        #expect(source.contains(#".settingsAnchor("editor.keyBindings")"#))
        #expect(source.contains(#".settingsAnchor("editor.modelPlacement")"#))

        let badOrderPattern = try NSRegularExpression(
            pattern: #"\.fixedSize\([^)]*\)\s*\.settingsAnchor\("#
        )
        let range = NSRange(source.startIndex..., in: source)
        #expect(badOrderPattern.firstMatch(in: source, range: range) == nil)
    }

    @Test func editorValidationColorsMeetContrastInLightAndDarkModes() throws {
        let lightCard = NSColor(
            srgbRed: CGFloat(0xF7) / 255, green: CGFloat(0xF7) / 255, blue: CGFloat(0xF7) / 255, alpha: 1
        )
        let darkCard = NSColor(
            srgbRed: CGFloat(0x28) / 255, green: CGFloat(0x2C) / 255, blue: CGFloat(0x34) / 255, alpha: 1
        )
        func contrast(_ a: NSColor, _ b: NSColor) throws -> Double {
            let ca = try #require(a.usingColorSpace(.sRGB))
            let cb = try #require(b.usingColorSpace(.sRGB))
            func luminance(_ color: NSColor) -> Double {
                func linear(_ v: CGFloat) -> Double {
                    v <= 0.04045 ? Double(v) / 12.92 : pow((Double(v) + 0.055) / 1.055, 2.4)
                }
                return 0.2126 * linear(color.redComponent)
                    + 0.7152 * linear(color.greenComponent)
                    + 0.0722 * linear(color.blueComponent)
            }
            let (low, high) = (min(luminance(ca), luminance(cb)), max(luminance(ca), luminance(cb)))
            return (high + 0.05) / (low + 0.05)
        }

        for isError in [false, true] {
            let color = EditorSettingsPane.validationColor(isError: isError)
            for palette in [AppPalette.standard] + AppPalette.all {
                #expect(try contrast(color.resolved(isDark: false, palette: palette), lightCard) >= 4.5)
                #expect(try contrast(color.resolved(isDark: true, palette: palette), darkCard) >= 4.5)
            }
        }
    }
}
