import SwiftUI

/// Settings › Transcript: how a session's transcript lays out tool calls and notes,
/// and how replies stream in.
struct TranscriptSettingsPane: View {
    @ObservedObject private var transcriptPrefs: TranscriptPreferences = .shared
    @AppStorage(ActivitySpinnerStyle.defaultsKey)
    private var spinnerStyle = ActivitySpinnerStyle.defaultStyle.rawValue
    @State private var streamingPace: StreamingPaceMode = StreamingPaceMode.loadDefaultFromPreferences()

    var body: some View {
        Form {
            Section {
                TranscriptPreview(prefs: transcriptPrefs)
            } footer: {
                SettingsScopeNote(.appOnly)
            }

            Section("Layout") {
                Picker("Prompt style", selection: $transcriptPrefs.promptStyle) {
                    ForEach(PromptStyle.cycleOrder) { style in
                        Text(style.title).tag(style)
                    }
                }
                .settingsAnchor("transcript.promptStyle")
                Picker("Activity spinner", selection: $spinnerStyle) {
                    ForEach(ActivitySpinnerStyle.allCases, id: \.rawValue) { style in
                        Text(style.label).tag(style.rawValue)
                    }
                }
                .settingsAnchor("transcript.activitySpinner")
                Toggle(isOn: $transcriptPrefs.groupTools) {
                    SettingLabel("Group tool calls", detail: "Folds consecutive tool calls into one row.")
                }
                .settingsAnchor("transcript.groupTools")
                Toggle("Cross-fade the summary as a call folds in", isOn: $transcriptPrefs.foldSummaryFade)
                    .disabled(!transcriptPrefs.groupTools)
                    .settingsAnchor("transcript.foldSummaryFade")
                Toggle(isOn: $transcriptPrefs.demoteNotes) {
                    SettingLabel(
                        "Shorten progress notes",
                        detail: "Cuts what the model writes between tool calls to two lines and folds it in "
                            + "with the calls around it. Off, short notes are dimmed but shown in full.")
                }
                .settingsAnchor("transcript.demoteNotes")
                Toggle(isOn: $transcriptPrefs.foldThoughts) {
                    SettingLabel(
                        "Collapse finished thoughts",
                        detail: "Folds a thought and its commands away once the next thought starts. Click them "
                            + "to open them. Off, every thought shows, and finished work stays open "
                            + "with them. The session info card can also hide thinking.")
                }
                .settingsAnchor("transcript.foldThoughts")
                Toggle(isOn: $transcriptPrefs.foldFinishedWork) {
                    SettingLabel(
                        "Fold finished work",
                        detail: "Once a turn ends, shows the commands and thoughts between two messages as "
                            + "one line. What the model wrote stays. Click the line to see the work.")
                }
                .settingsAnchor("transcript.foldFinishedWork")
                Toggle(isOn: $transcriptPrefs.foldSections) {
                    SettingLabel(
                        "Fold earlier steps while working",
                        detail: "When the model writes its next message, folds the commands before it into a "
                            + "single line. Needs Group tool calls and Fold finished work, with Shorten progress "
                            + "notes off.")
                }
                .disabled(!transcriptPrefs.foldFinishedWork || !transcriptPrefs.groupTools
                    || transcriptPrefs.demoteNotes)
                .settingsAnchor("transcript.foldSections")
            }

            Section {
                ForEach(AutoExpand.allCases, id: \.self) { category in
                    Toggle(category.title, isOn: Binding(
                        get: { transcriptPrefs.autoExpand.contains(category) },
                        set: { enabled in
                            if enabled { transcriptPrefs.autoExpand.insert(category) }
                            else { transcriptPrefs.autoExpand.remove(category) }
                        }))
                    .settingsAnchor(SettingsSearch.Anchor.autoExpand(category))
                }
            } header: {
                Text("Auto-expand tool groups")
            } footer: {
                Text("Show these tools as their own rows; other calls in the same group stay folded. "
                    + "Edits and writes also opens short live diffs "
                    + "while a turn runs; historical diffs and command output stay folded.")
            }
            .disabled(!transcriptPrefs.groupTools)

            Section {
                Picker(selection: paceBinding) {
                    Text("Rows").tag(StreamingPaceMode.rows)
                    Text("Typed").tag(StreamingPaceMode.typed)
                    Text("Off").tag(StreamingPaceMode.off)
                } label: {
                    SettingLabel(
                        "Pace",
                        detail: "Applies to sessions opened afterwards. Unlike the rest of this pane, terminal "
                            + "pcode shares it and a project's .pcode/preferences.json can override it "
                            + "(paced_scrollback).")
                }
                .pickerStyle(.segmented)
                .fixedSize()
                .settingsAnchor("transcript.pace")

                let effectsEnabled = streamingPace != .off
                let anyEffect = transcriptPrefs.revealBlurRise || transcriptPrefs.revealEdgeTint
                Toggle("Blur and rise", isOn: $transcriptPrefs.revealBlurRise)
                    .disabled(!effectsEnabled)
                    .settingsAnchor("transcript.blurRise")
                Toggle("Accent tint", isOn: $transcriptPrefs.revealEdgeTint)
                    .disabled(!effectsEnabled)
                    .settingsAnchor("transcript.accentTint")
                Toggle("Also on diffs, code and tool output", isOn: $transcriptPrefs.revealEffectOnBlocks)
                    .disabled(!effectsEnabled || !anyEffect)
                    .settingsAnchor("transcript.effectOnBlocks")
            } header: {
                Text("Streaming")
            } footer: {
                HStack(alignment: .firstTextBaseline) {
                    Text(revealCaption).settingsFooter()
                    Spacer()
                    Button("Preview…") { RevealPlaygroundWindow.shared.show() }
                        .controlSize(.small)
                        .help(RevealPlaygroundMenu.title)
                }
            }

            let tuningActive = streamingPace != .off && (transcriptPrefs.revealBlurRise || transcriptPrefs.revealEdgeTint)
            let blurRiseActive = streamingPace != .off && transcriptPrefs.revealBlurRise
            let tintActive = streamingPace != .off && transcriptPrefs.revealEdgeTint
            Section {
                revealSlider("Edge width", \.featherWidth, RevealEffectParams.featherWidthRange, step: 4) {
                    "\(Int($0)) pt"
                }
                .disabled(!tuningActive)
                .opacity(tuningActive ? 1 : SettingsToggleDimming.disabledOpacity)
                .settingsAnchor("transcript.effectEdgeWidth")
                revealSlider("Blur", \.blurRadius, RevealEffectParams.blurRadiusRange, step: 0.5) {
                    String(format: "%.1f pt", $0)
                }
                .disabled(!blurRiseActive)
                .opacity(blurRiseActive ? 1 : SettingsToggleDimming.disabledOpacity)
                .settingsAnchor("transcript.effectBlur")
                revealSlider("Rise", \.rise, RevealEffectParams.riseRange, step: 0.5) {
                    String(format: "%+.1f pt", $0)
                }
                .disabled(!blurRiseActive)
                .opacity(blurRiseActive ? 1 : SettingsToggleDimming.disabledOpacity)
                .settingsAnchor("transcript.effectRise")
                revealSlider("Tint", \.tintStrength, RevealEffectParams.tintStrengthRange, step: 0.05) {
                    "\(Int(($0 * 100).rounded()))%"
                }
                .disabled(!tintActive)
                .opacity(tintActive ? 1 : SettingsToggleDimming.disabledOpacity)
                .settingsAnchor("transcript.effectTint")
                HStack {
                    Spacer()
                    Button("Reset Tuning") { transcriptPrefs.revealParams = RevealEffectParams() }
                        .disabled(transcriptPrefs.revealParams == RevealEffectParams())
                }
            } header: {
                Text("Effect Tuning")
            } footer: {
                if !tuningActive {
                    Text("Turn on Streaming pace and Blur and rise or Accent tint above to tune the effect.")
                        .settingsFooter()
                }
            }

            Section {
                SettingsResetRow(
                    title: "Reset transcript",
                    detail: "Return layout, grouping, spinner and streaming settings to their defaults.",
                    disabled: isAtDefaults
                ) {
                    restoreDefaults()
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { streamingPace = StreamingPaceMode.loadDefaultFromPreferences() }
        .onReceive(NotificationCenter.default.publisher(for: SettingsChanges.didReset)) { _ in
            streamingPace = StreamingPaceMode.loadDefaultFromPreferences()
        }
        .onReceive(NotificationCenter.default.publisher(for: Preferences.didChange)) { _ in
            streamingPace = StreamingPaceMode.loadDefaultFromPreferences()
        }
    }

    private var isAtDefaults: Bool {
        Self.isAtDefaults(
            prefs: transcriptPrefs,
            spinnerStyle: spinnerStyle,
            streamingPace: streamingPace)
    }

    private func restoreDefaults() {
        Self.restoreDefaults(
            prefs: transcriptPrefs,
            setSpinnerStyle: { spinnerStyle = $0 },
            setStreamingPace: { streamingPace = $0 })
    }

    static func isAtDefaults(
        prefs: TranscriptPreferences,
        spinnerStyle: String,
        streamingPace: StreamingPaceMode
    ) -> Bool {
        prefs.promptStyle == .defaultStyle
            && ActivitySpinnerStyle.resolve(spinnerStyle) == .defaultStyle
            && prefs.groupTools
            && !prefs.foldSummaryFade
            && !prefs.demoteNotes
            && prefs.foldFinishedWork
            && prefs.foldSections
            && prefs.autoExpand.isEmpty
            && streamingPace == StreamingPaceMode.loadDefaultFromPreferences([:])
            && !prefs.revealBlurRise
            && !prefs.revealEdgeTint
            && !prefs.revealEffectOnBlocks
            && prefs.revealParams == RevealEffectParams()
    }

    static func restoreDefaults(
        prefs: TranscriptPreferences,
        setSpinnerStyle: (String) -> Void,
        setStreamingPace: (StreamingPaceMode) -> Void,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        prefs.promptStyle = .defaultStyle
        setSpinnerStyle(ActivitySpinnerStyle.defaultStyle.rawValue)
        prefs.groupTools = true
        prefs.foldSummaryFade = false
        prefs.demoteNotes = false
        prefs.foldFinishedWork = true
        prefs.foldSections = true
        prefs.autoExpand = []
        Preferences.set("paced_scrollback", value: nil, environment: environment)
        setStreamingPace(StreamingPaceMode.loadDefaultFromPreferences([:]))
        prefs.revealBlurRise = false
        prefs.revealEdgeTint = false
        prefs.revealEffectOnBlocks = false
        prefs.revealParams = RevealEffectParams()
    }

    private var paceBinding: Binding<StreamingPaceMode> {
        Binding(
            get: { streamingPace },
            set: { next in
                streamingPace = next
                Preferences.set("paced_scrollback", value: next.rawValue)
            })
    }

    /// One tuning slider; changes reach open transcripts immediately.
    private func revealSlider(
        _ label: String,
        _ key: WritableKeyPath<RevealEffectParams, CGFloat>,
        _ range: ClosedRange<CGFloat>,
        step: CGFloat,
        format: @escaping (CGFloat) -> String
    ) -> some View {
        let base = RevealEffectParams()[keyPath: key]
        return LabeledContent(label) {
            SettingSlider(
                value: Binding(
                    get: { Double(transcriptPrefs.revealParams[keyPath: key]) },
                    // Snap here rather than with `step:`, which draws a tick mark per step.
                    // Snapping back onto the default lands on it exactly (0.85 isn't 17 × 0.05 in binary).
                    set: {
                        let snapped = (CGFloat($0) / step).rounded() * step
                        transcriptPrefs.revealParams[keyPath: key] = abs(snapped - base) < 0.001 ? base : snapped
                    }),
                range: Double(range.lowerBound)...Double(range.upperBound)
            ) { format(CGFloat($0)) }
        }
    }

    private var revealCaption: String {
        switch streamingPace {
        case .off:
            return "Blocks appear at once, so there is nothing to animate."
        case .typed:
            return "Prose sharpens and lifts into place, or glows in your accent colour, as it types out. "
                + "Turn both on to combine them."
        case .rows:
            return "Rows rolls whole blocks in, so the effects show only with “Also on diffs” on. "
                + "Typed adds them to prose as it types out."
        }
    }
}
