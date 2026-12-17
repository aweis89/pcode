import AppKit
import SwiftUI

/// Settings › Appearance: fonts, size, line width and the Pcode themes, with a live
/// preview of the transcript text they produce.
struct PCodeAppearanceSettingsPane: View {
    @ObservedObject private var typography: PCodeTypography = .shared

    @State private var monoFamilies: [String] = []
    @State private var allFamilies: [String] = []
    /// Line width while its slider is dragged. Each change re-lays out every transcript,
    /// so the drag applies once, on release.
    @State private var proseWidthDraft: Double?

    /// Installed families plus the explicit system-font (SF Pro) choice, since the
    /// default (`nil`) prose family is Avenir.
    private var proseFamilies: [String] {
        [PCodeTypography.systemProseFamily] + allFamilies
    }

    var body: some View {
        Form {
            Section {
                preview
            }

            Section {
                Picker("Style", selection: $typography.style) {
                    ForEach(PCodeTypography.Style.allCases) { option in
                        Text(option.label).tag(option)
                    }
                }
                .pickerStyle(.segmented)
                .fixedSize()
                .settingsAnchor("appearance.style")

                LabeledContent("Code font") {
                    PCodeFontFamilyPicker(
                        selection: $typography.codeFamily,
                        defaultLabel: typography.isCodeFamilyAvailable
                            ? "JetBrains Mono (Bundled)"
                            : "System Monospaced",
                        defaultFamily: typography.isCodeFamilyAvailable
                            ? PCodeTypography.defaultCodeFamily : nil,
                        primaryFamilies: monoFamilies,
                        allFamilies: allFamilies,
                        supportsMonospaceFilter: true
                    )
                }
                .settingsAnchor("appearance.codeFont")

                LabeledContent {
                    PCodeFontFamilyPicker(
                        selection: $typography.proseFamily,
                        defaultLabel: "\(PCodeTypography.defaultProseFamily) (Default)",
                        defaultFamily: PCodeTypography.defaultProseFamily,
                        primaryFamilies: proseFamilies,
                        allFamilies: proseFamilies,
                        supportsMonospaceFilter: false
                    )
                    .disabled(typography.style == .mono)
                    // Its plain button style doesn't dim when disabled.
                    .opacity(typography.style == .mono ? 0.5 : 1)
                } label: {
                    PCodeSettingLabel(
                        "Prose font",
                        detail: typography.style == .mono ? "Mono style uses the code font everywhere." : nil)
                }
                .settingsAnchor("appearance.proseFont")

                Picker("Weight", selection: $typography.weight) {
                    ForEach(PCodeTypography.Weight.allCases) { option in
                        Text(option.label).tag(option)
                    }
                }
                .pickerStyle(.segmented)
                .fixedSize()
                .settingsAnchor("appearance.weight")

                LabeledContent {
                    PCodeSettingSlider(
                        value: $typography.size,
                        range: PCodeTypography.minSize...PCodeTypography.maxSize,
                        step: 1
                    ) { "\(Int($0.rounded())) pt" }
                } label: {
                    PCodeSettingLabel("Size", detail: "⌘+, ⌘− and ⌘0 change it from anywhere.")
                }
                .settingsAnchor("appearance.size")

                LabeledContent {
                    PCodeSettingSlider(
                        value: proseWidthBinding,
                        range: PCodeTypography.minProseWidth...PCodeTypography.maxProseWidth,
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
                    PCodeSettingLabel("Line width", detail: "The most characters a line of prose holds.")
                }
                .settingsAnchor("appearance.lineWidth")
            } header: {
                Text("Text")
            }

            Section {
                Picker("Appearance", selection: $typography.windowAppearance) {
                    Text("Default (Dark unless configured)").tag(PCodeTheme.WindowAppearance?.none)
                    Text("System").tag(PCodeTheme.WindowAppearance?.some(.system))
                    Text("Light").tag(PCodeTheme.WindowAppearance?.some(.light))
                    Text("Dark").tag(PCodeTheme.WindowAppearance?.some(.dark))
                }
                .settingsAnchor("appearance.windowAppearance")
                LabeledContent("Light theme") {
                    PCodeThemePicker(selection: $typography.lightTheme, appearance: .light)
                }
                .settingsAnchor("appearance.lightTheme")
                LabeledContent("Dark theme") {
                    PCodeThemePicker(selection: $typography.darkTheme, appearance: .dark)
                }
                .settingsAnchor("appearance.darkTheme")
            } header: {
                Text("Theme")
            } footer: {
                HStack(alignment: .firstTextBaseline) {
                    Text("Themes Pcode only; your Ghostty terminal keeps its own.")
                        .settingsFooter()
                    Spacer()
                    Button("Open Ghostty Config…") {
                        if let delegate = NSApp.delegate as? AppDelegate {
                            delegate.ghostty.openConfig()
                        }
                    }
                    .controlSize(.small)
                }
            }

            Section {
                HStack {
                    Spacer()
                    Button("Restore Defaults") { typography.reset() }
                        .disabled(isAtDefaults)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            if allFamilies.isEmpty {
                let discovered = PCodeTypography.discoverSystemFontFamilies()
                allFamilies = discovered.all
                monoFamilies = discovered.monospace
            }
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
        typography.style == .sansAndMono
            && typography.size == PCodeTypography.defaultSize
            && typography.weight == .medium
            && typography.proseFamily == nil
            && typography.codeFamily == nil
            && typography.proseWidth == PCodeTypography.defaultProseWidth
            && typography.windowAppearance == nil
            && typography.lightTheme == nil
            && typography.darkTheme == nil
    }

    /// Sample transcript text in the chosen fonts: prose with inline code, then a code line.
    private var preview: some View {
        VStack(alignment: .leading, spacing: 8) {
            (Text("Updated ")
                .font(typography.proseFont())
                + Text("PCodeTypography")
                .font(typography.codeFont(scale: typography.inlineCodeScale))
                + Text(" to keep scrollback and popups consistent.")
                .font(typography.proseFont()))
                .lineLimit(2)

            Text("let font = typography.codeNSFont(scale: 0.92)")
                .font(typography.codeFont(scale: typography.codeBlockScale))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.primary.opacity(0.05))
                )
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Menu of Ghostty themes for one appearance: the user's config, featured themes, then
/// every other bundled theme classified as that appearance.
struct PCodeThemePicker: View {
    @Binding var selection: String?
    let appearance: PCodeTheme.Appearance

    var body: some View {
        let options = PCodeTheme.pickerOptions(for: appearance, themes: PCodeTheme.bundledThemes)
        Picker("", selection: $selection) {
            Text("Ghostty Config (default)").tag(String?.none)
            Divider()
            ForEach(options.featured, id: \.self) { Text($0).tag(String?.some($0)) }
            Divider()
            ForEach(options.others, id: \.self) { Text($0).tag(String?.some($0)) }
            // Keep a stored choice selectable even if it's no longer bundled.
            if let selection, !options.featured.contains(selection),
               !options.others.contains(selection)
            {
                Divider()
                Text(selection).tag(String?.some(selection))
            }
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .fixedSize()
    }
}

/// Searchable system font family picker presented in a popover.
private struct PCodeFontFamilyPicker: View {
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
                            .toggleStyle(.checkbox)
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
        if let nsFont = PCodeTypographySnapshot.resolveFamilyNSFont(
            family: family, size: 13, weight: .regular, italic: false)
        {
            return Font(nsFont as CTFont)
        }
        return .callout
    }
}
