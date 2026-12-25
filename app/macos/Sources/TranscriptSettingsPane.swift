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
                        "Dim progress notes",
                        detail: "Shrinks what the model writes between tool calls to two dim lines "
                            + "and folds it in with the calls around it.")
                }
                .settingsAnchor("transcript.demoteNotes")
                Toggle(isOn: $transcriptPrefs.foldFinishedWork) {
                    SettingLabel(
                        "Fold finished work",
                        detail: "Once a turn ends, shows everything between your prompt and the answer "
                            + "as one line. Click it to see the work.")
                }
                .settingsAnchor("transcript.foldFinishedWork")
                Toggle(isOn: $transcriptPrefs.foldSections) {
                    SettingLabel(
                        "Fold earlier steps while working",
                        detail: "When the model moves on to its next step, shrinks the last one to a single "
                            + "line. Needs Group tool calls and Fold finished work, with Dim progress notes off.")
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

            if streamingPace != .off && (transcriptPrefs.revealBlurRise || transcriptPrefs.revealEdgeTint) {
                Section("Effect Tuning") {
                    revealSlider("Edge width", \.featherWidth, RevealEffectParams.featherWidthRange, step: 4) {
                        "\(Int($0)) pt"
                    }
                    if transcriptPrefs.revealBlurRise {
                        revealSlider("Blur", \.blurRadius, RevealEffectParams.blurRadiusRange, step: 0.5) {
                            String(format: "%.1f pt", $0)
                        }
                        revealSlider("Rise", \.rise, RevealEffectParams.riseRange, step: 0.5) {
                            String(format: "%+.1f pt", $0)
                        }
                    }
                    if transcriptPrefs.revealEdgeTint {
                        revealSlider("Tint", \.tintStrength, RevealEffectParams.tintStrengthRange, step: 0.05) {
                            "\(Int(($0 * 100).rounded()))%"
                        }
                    }
                    HStack {
                        Spacer()
                        Button("Reset Tuning") { transcriptPrefs.revealParams = RevealEffectParams() }
                            .disabled(transcriptPrefs.revealParams == RevealEffectParams())
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { streamingPace = StreamingPaceMode.loadDefaultFromPreferences() }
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
