import AppKit
import SwiftUI

/// Settings › Appearance: fonts, size, line width and the Pcode themes, with a live
/// preview of the transcript text they produce.
struct AppearanceSettingsPane: View {
    @ObservedObject private var typography: Typography = .shared
    @Environment(\.colorScheme) private var colorScheme

    @State private var monoFamilies: [String] = Typography.cachedSystemFontFamilies?.monospace ?? []
    @State private var allFamilies: [String] = Typography.cachedSystemFontFamilies?.all ?? []
    /// Line width while its slider is dragged. Each change re-lays out every transcript,
    /// so the drag applies once, on release.
    @State private var proseWidthDraft: Double?
    /// Whether the colors of the appearance that isn't on screen are unfolded.
    @State private var showsOtherColors = false

    /// Installed families plus the explicit system-font (SF Pro) choice, since the
    /// default (`nil`) prose family is Avenir.
    private var proseFamilies: [String] {
        [Typography.systemProseFamily] + allFamilies
    }

    /// The appearance on screen: the one setting, or on System what macOS shows now.
    private var current: AppTheme.Appearance {
        typography.fixedAppearance ?? (colorScheme == .light ? .light : .dark)
    }

    var body: some View {
        Form {
            Section {
                AppearancePreview(typography: typography)
            } footer: {
                SettingsScopeNote(.appOnly)
            }

            Section {
                Picker("Appearance", selection: $typography.canvasMode) {
                    ForEach(Typography.CanvasMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .settingsAnchor("appearance.windowAppearance")

                PaletteSettings(typography: typography, current: current, showsOther: $showsOtherColors)

                Toggle(isOn: $typography.matchesModel) {
                    SettingLabel(
                        "Match model",
                        detail: "Each session's messages, buttons and status marks suit its model: Ember for Claude, "
                            + "Jade for GPT, Cobalt for Gemini, Graphite for Grok. Everything else keeps the colors above.")
                }
                .settingsAnchor("appearance.matchesModel")

                LabeledContent {
                    Picker("", selection: $typography.proseColor) {
                        ForEach(ProseColor.allCases) { option in
                            Text(option.label).tag(option)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                } label: {
                    SettingLabel("Agent prose", detail: "Your messages, headings and code keep the full text color.")
                }
                .settingsAnchor("appearance.proseColor")
            } header: {
                Text("Theme")
            } footer: {
                Text((current == .light ? typography.lightPalette : typography.darkPalette).detail)
                    .settingsFooter()
            }

            Section {
                Picker("Style", selection: $typography.style) {
                    ForEach(Typography.Style.allCases) { option in
                        Text(option.label).tag(option)
                    }
                }
                .pickerStyle(.segmented)
                .fixedSize()
                .settingsAnchor("appearance.style")

                LabeledContent("Code font") {
                    FontFamilyPicker(
                        selection: $typography.codeFamily,
                        defaultLabel: typography.isCodeFamilyAvailable
                            ? "JetBrains Mono (Bundled)"
                            : "System Monospaced",
                        defaultFamily: typography.isCodeFamilyAvailable
                            ? Typography.defaultCodeFamily : nil,
                        primaryFamilies: monoFamilies,
                        allFamilies: allFamilies,
                        supportsMonospaceFilter: true
                    )
                }
                .settingsAnchor("appearance.codeFont")

                LabeledContent {
                    FontFamilyPicker(
                        selection: $typography.proseFamily,
                        defaultLabel: "\(Typography.defaultProseFamily) (Default)",
                        defaultFamily: Typography.defaultProseFamily,
                        primaryFamilies: proseFamilies,
                        allFamilies: proseFamilies,
                        supportsMonospaceFilter: false
                    )
                    .disabled(typography.style == .mono)
                    // Its plain button style doesn't dim when disabled.
                    .opacity(typography.style == .mono ? 0.5 : 1)
                } label: {
                    SettingLabel(
                        "Prose font",
                        detail: typography.style == .mono ? "Mono style uses the code font everywhere." : nil)
                }
                .settingsAnchor("appearance.proseFont")

                Picker("Weight", selection: $typography.weight) {
                    ForEach(Typography.Weight.allCases) { option in
                        Text(option.label).tag(option)
                    }
                }
                .pickerStyle(.segmented)
                .fixedSize()
                .settingsAnchor("appearance.weight")

                LabeledContent {
                    SettingSlider(
                        value: $typography.size,
                        range: Typography.minSize...Typography.maxSize,
                        step: 1
                    ) { "\(Int($0.rounded())) pt" }
                } label: {
                    SettingLabel("Size", detail: "⌘+, ⌘− and ⌘0 change it from anywhere.")
                }
                .settingsAnchor("appearance.size")

                LabeledContent {
                    SettingSlider(
                        value: proseWidthBinding,
                        range: Typography.minProseWidth...Typography.maxProseWidth,
                        step: 2,
                        onEditingChanged: { editing in
                            if editing {
                                proseWidthDraft = typography.proseWidth
                            } else if let draft = proseWidthDraft {
                                proseWidthDraft = nil
                                typography.proseWidth = draft
                            }
                        }
                    ) { "\(Int($0.rounded())) ch" }
                } label: {
                    SettingLabel("Line width", detail: "The most characters a line of prose holds.")
                }
                .settingsAnchor("appearance.lineWidth")
            } header: {
                Text("Text")
            }

            Section {
                Button("Open Ghostty Config…") {
                    (NSApp.delegate as? AppDelegate)?.ghostty.openConfig()
                }
                .settingsAnchor("appearance.ghosttyConfig")
            } header: {
                Text("Terminal")
            } footer: {
                Text("Terminal splits use Pcode’s colors. Edit Ghostty’s config for keybindings, scrollback and cursor style.")
                    .settingsFooter()
            }

            Section {
                SettingsResetRow(
                    title: "Reset appearance",
                    detail: "Return fonts, sizes, colors and themes to their defaults.",
                    disabled: isAtDefaults
                ) { typography.reset() }
            }
        }
        .formStyle(.grouped)
        // On the form: an offscreen row may not be mounted when search opens it.
        .settingsDisclosure(current.other.colorsAnchor, isExpanded: $showsOtherColors)
        .task {
            guard allFamilies.isEmpty else { return }
            let discovered = await Typography.loadSystemFontFamilies()
            allFamilies = discovered.all
            monoFamilies = discovered.monospace
        }
    }

    /// Writes to the draft mid-drag, and straight through otherwise (keyboard, VoiceOver).
    private var proseWidthBinding: Binding<Double> {
        Binding(
            get: { proseWidthDraft ?? typography.proseWidth },
            set: { value in
                if proseWidthDraft != nil {
                    proseWidthDraft = value
                } else {
                    typography.proseWidth = value
                }
            })
    }

    private var isAtDefaults: Bool {
        Self.isAtDefaults(typography)
    }

    static func isAtDefaults(_ typography: Typography) -> Bool {
        typography.style == .sansAndMono
            && typography.size == Typography.defaultSize
            && typography.weight == .medium
            && typography.proseFamily == nil
            && typography.codeFamily == nil
            && typography.proseWidth == Typography.defaultProseWidth
            && (typography.windowAppearance == nil || typography.windowAppearance == .system)
            && typography.palette == .standard
            && !typography.matchesModel
            && typography.proseColor == .defaultValue
            && typography.darkCanvas == .dark
    }
}

/// Searchable system font family picker presented in a popover.
private struct FontFamilyPicker: View {
    @Binding var selection: String?
    let defaultLabel: String
    /// Family the default (`nil`) row renders in; picking it explicitly stores `nil`.
    let defaultFamily: String?
    let primaryFamilies: [String]
    let allFamilies: [String]
    let supportsMonospaceFilter: Bool

    @State private var isPresented = false
    @State private var query = ""
    @State private var showAllFonts = false

    private var activeFamilies: [String] {
        let source = (supportsMonospaceFilter && !showAllFonts) ? primaryFamilies : allFamilies
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return source }
        return source.filter { $0.localizedCaseInsensitiveContains(trimmed) }
    }

    private var buttonTitle: String {
        selection ?? defaultLabel
    }

    var body: some View {
        Button {
            if !isPresented {
                query = ""
                if supportsMonospaceFilter, let selection, !primaryFamilies.contains(selection) {
                    showAllFonts = true
                }
            }
            isPresented.toggle()
        } label: {
            HStack(spacing: 6) {
                Text(buttonTitle)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .frame(width: 240, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("Search fonts…", text: $query)
                        .textFieldStyle(.plain)
                        .font(.callout)
                    if !query.isEmpty {
                        Button {
                            query = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)

                if supportsMonospaceFilter {
                    HStack {
                        Toggle("Show all system fonts", isOn: $showAllFonts)
                            .toggleStyle(.pcodeSettingsCheckbox)
                            .font(.caption)
                        Spacer()
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 6)
                }

                Divider()

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            fontRow(label: defaultLabel, family: nil, isSelected: selection == nil)
                            Divider().padding(.vertical, 3)
                        }

                        if activeFamilies.isEmpty {
                            Text("No matching fonts")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 12)
                        } else {
                            ForEach(activeFamilies, id: \.self) { family in
                                fontRow(
                                    label: family,
                                    family: family,
                                    isSelected: selection == family
                                        || (selection == nil && family == defaultFamily)
                                )
                            }
                        }
                    }
                    .padding(6)
                }
                .frame(height: 260)
            }
            .frame(width: 280)
        }
    }

    private func fontRow(label: String, family: String?, isSelected: Bool) -> some View {
        Button {
            selection = family == defaultFamily ? nil : family
            isPresented = false
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "checkmark")
                    .font(.caption.weight(.semibold))
                    .opacity(isSelected ? 1 : 0)
                    .frame(width: 12)

                Text(label)
                    .font(previewFont(for: family ?? defaultFamily))
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(isSelected ? Color.accentColor.opacity(0.16) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func previewFont(for family: String?) -> Font {
        guard let family else { return .callout }
        if let nsFont = TypographySnapshot.resolveFamilyNSFont(
            family: family, size: 13, weight: .regular, italic: false)
        {
            return Font(nsFont as CTFont)
        }
        return .callout
    }
}
