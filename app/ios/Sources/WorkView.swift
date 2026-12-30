import SwiftUI

/// A turn's work in one line, which opens the list of its steps.
struct WorkLine: View {
    let work: Work
    let open: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Button(action: open) {
                HStack(spacing: 7) {
                    if work.isRunning { ProgressView().controlSize(.mini) }
                    Text(work.title).fontWeight(work.isRunning ? .medium : .regular)
                        .foregroundStyle(work.isRunning ? .primary : .secondary)
                        .lineLimit(1)
                    if !work.summary.isEmpty {
                        Text("· \(work.summary)").foregroundStyle(.secondary).lineLimit(1)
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
            .accessibilityHint(work.steps.isEmpty ? "" : "Shows the steps")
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
            ProgressView().controlSize(.mini)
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

    var body: some View {
        List {
            if work.omitted > 0 {
                Text("\(work.omitted) earlier steps are on your Mac.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(work.listed) { listed in
                let step = listed.step
                if step.kind == "tool" {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        StepMark(state: step.state)
                        Text(step.name).lineLimit(4)
                        if listed.times > 1 {
                            Text("×\(listed.times)").foregroundStyle(.secondary).monospacedDigit()
                                .accessibilityLabel("\(listed.times) times")
                        }
                    }
                    .accessibilityElement(children: .combine)
                } else {
                    MarkdownText(markdown: step.text, isStreaming: step.state == "running", media: step.media)
                        .foregroundStyle(.secondary)
                }
            }
            .font(.subheadline)
        }
        .listStyle(.plain)
    }
}

private struct StepMark: View {
    let state: String?

    var body: some View {
        switch state {
        case "running": ProgressView().controlSize(.mini).accessibilityLabel("Running")
        case "failed":
            Image(systemName: "xmark").foregroundStyle(.red).accessibilityLabel("Failed")
        case "stopped":
            Image(systemName: "stop").foregroundStyle(.secondary).accessibilityLabel("Stopped")
        default:
            Image(systemName: "checkmark").foregroundStyle(.tertiary).accessibilityLabel("Done")
        }
    }
}
