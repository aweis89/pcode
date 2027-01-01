import SwiftUI

/// A turn's work in one line, which opens the list of its steps.
struct WorkLine: View {
    let work: Work
    let open: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Button(action: open) {
                HStack(spacing: 7) {
                    if work.isRunning { RunningDot() }
                    Text(work.title).fontWeight(work.isRunning ? .medium : .regular)
                        .foregroundStyle(work.isRunning ? .primary : .secondary)
                        .lineLimit(1)
                    if !work.summary.isEmpty {
                        Text("· \(work.summary)").foregroundStyle(.secondary).lineLimit(1)
                            .monospacedDigit()
                            .layoutPriority(1)
                    }
                    if !work.steps.isEmpty {
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
                    }
                }
                .font(.footnote)
                .frame(minHeight: 44)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(work.steps.isEmpty)
            .accessibilityIdentifier("work")
            .accessibilityLabel(work.summary.isEmpty ? work.title : "\(work.title), \(work.summary)")
            .accessibilityHint(work.steps.isEmpty ? "" : "Shows the steps")
            ForEach(work.inlineThoughts) { thought in
                if thought.captions.isEmpty {
                    ThoughtCard(row: thought.first)
                } else {
                    ThoughtTitles(titles: thought.captions)
                }
            }
            if let progress = work.progress {
                Text(MarkdownText.inline(progress, codeFont: .footnote.monospaced()))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .padding(.bottom, 6)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The same line, before there is any work to open.
struct WorkingLine: View {
    let title: String

    var body: some View {
        HStack(spacing: 7) {
            RunningDot().accessibilityHidden(true)
            Text(title).fontWeight(.medium)
        }
        .font(.footnote)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("work")
    }
}

/// Everything a turn did, in order.
struct WorkSteps: View {
    let work: Work
    @Environment(\.openURL) private var openURL

    var body: some View {
        List {
            if work.omitted > 0 {
                Text("\(work.omitted) earlier steps are on your Mac.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(work.listed) { listed in
                let step = listed.step
                if step.kind == "tool" {
                    if let source = step.sources?.first {
                        Button { openURL(source.url) } label: { toolRow(listed, opens: true) }
                            .buttonStyle(.plain)
                            .accessibilityHint("Opens the file")
                    } else {
                        toolRow(listed)
                    }
                } else if step.kind == "thinking" {
                    if let caption = step.thoughtCaption {
                        Text(caption).fontWeight(.medium).foregroundStyle(.secondary)
                    } else {
                        ThoughtCard(row: step)
                    }
                } else {
                    MarkdownText(markdown: step.text, isStreaming: step.state == "running", media: step.media, sources: step.sources)
                        .foregroundStyle(.secondary)
                }
            }
            .font(.subheadline)
        }
        .listStyle(.plain)
    }

    private func toolRow(_ listed: Work.Listed, opens: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            StepMark(state: listed.step.state)
            Text(listed.step.name).lineLimit(4)
            if listed.times > 1 {
                Text("×\(listed.times)").foregroundStyle(.secondary).monospacedDigit()
                    .accessibilityLabel("\(listed.times) times")
            }
            if opens {
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold)).foregroundStyle(.tertiary).accessibilityHidden(true)
            }
        }
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }
}

private struct StepMark: View {
    let state: String?

    var body: some View {
        switch state {
        case "running": RunningDot()
        case "failed":
            Image(systemName: "xmark").foregroundStyle(.red).accessibilityLabel("Failed")
        case "stopped":
            Image(systemName: "stop").foregroundStyle(.secondary).accessibilityLabel("Stopped")
        default:
            Image(systemName: "checkmark").foregroundStyle(.tertiary).accessibilityLabel("Done")
        }
    }
}

/// A live title replaces its predecessor rather than stacking another card above the answer.
private struct ThoughtTitles: View {
    let titles: [String]
    @State private var expanded = false

    var body: some View {
        if let latest = titles.last {
            VStack(alignment: .leading, spacing: 0) {
                if titles.count == 1 {
                    Text(latest).fontWeight(.medium).padding(.bottom, 6)
                } else {
                    Button { expanded.toggle() } label: {
                        HStack(spacing: 6) {
                            if expanded {
                                Text("\(titles.count) steps")
                            } else {
                                Text(latest).fontWeight(.medium).lineLimit(1)
                                Text(titles.count == 2 ? "· 1 earlier step" : "· \(titles.count - 1) earlier steps")
                                    .font(.footnote).layoutPriority(1)
                            }
                            Image(systemName: expanded ? "chevron.down" : "chevron.right")
                                .font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
                        }
                        .frame(minHeight: 44)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(expanded ? "Expanded" : "Collapsed")
                    if expanded {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(titles.indices, id: \.self) { index in
                                Text(titles[index])
                            }
                        }
                        .padding(.leading, 12)
                        .overlay(alignment: .leading) { Rectangle().fill(.quaternary).frame(width: 2) }
                        .padding(.bottom, 6)
                    }
                }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
    }
}

/// A written-out thought: small grey text that runs on from its label, as on the Mac
/// (`ThinkingCardView`).
private struct ThoughtCard: View {
    private static let labelGap: CGFloat = 5

    let row: Row
    @Environment(\.dynamicTypeSize) private var typeSize

    private var label: String {
        let name = row.state == "running" ? "Thinking" : "Thought"
        return ([name] + (row.seconds.map { [Work.duration($0)] } ?? [])).joined(separator: " ")
    }

    /// What the text makes room for: at least the widest usual label, so it doesn't rewrap
    /// when "Thinking" becomes "Thought 6s".
    private var labelWidth: CGFloat {
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(typeSize))
        let size = UIFont.preferredFont(forTextStyle: .footnote, compatibleWith: traits).pointSize
        let font = UIFont.systemFont(ofSize: size, weight: .medium)
        return ["Thought 44s", label].map { ceil(($0 as NSString).size(withAttributes: [.font: font]).width) }.max() ?? 0
    }

    /// A list, a quote or code goes under the label, and so does any text at the largest sizes,
    /// where the label leaves no room for a word.
    private var runsIn: Bool {
        if typeSize.isAccessibilitySize { return false }
        let opening = row.text.trimmingCharacters(in: .newlines).components(separatedBy: "\n\n")[0]
        guard case .text = MarkdownBlock.parse(opening, isStreaming: row.state == "running").first else { return false }
        return true
    }

    var body: some View {
        let runsIn = runsIn
        let layout = runsIn ? AnyLayout(ZStackLayout(alignment: .topLeading)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
        layout {
            Text(label).fontWeight(.medium).foregroundStyle(.secondary)
            MarkdownText(markdown: row.text, isStreaming: row.state == "running").equatable()
                .environment(\.thoughtIndent, runsIn ? labelWidth + Self.labelGap : 0)
        }
        .font(.footnote)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, 10)
        .environment(\.quoteSource, .activity)
    }
}
