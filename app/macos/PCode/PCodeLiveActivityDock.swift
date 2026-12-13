import AppKit
import SwiftUI

/// A projection of the inspector, not a second job lifecycle. Keep the original
/// call ID for navigation even when a later watch refers to the same job.
struct PCodeDockActivityRow: Identifiable {
    let id: String
    let callID: String
    let isAgent: Bool
    let title: String
    let detail: String
    let waiting: Bool
    let start: Date?
    let order: Int

    var height: CGFloat { detail.isEmpty ? 26 : 42 }

    @MainActor static func live(
        agents: [PCodeInspectorAgentItem], commands: [PCodeInspectorCommandItem]
    ) -> [Self] {
        var rows: [Self] = []
        for agent in agents where agent.isActive {
            let title = PCodeInspectorActivityView.cleanAgentTitle(for: agent)
            let waiting = agent.status == .waiting
            let phase = waiting ? "Waiting for an answer" : agent.activityPhase
            rows.append(Self(
                id: "agent:\(agent.id)", callID: agent.id, isAgent: true, title: title,
                detail: phase == title ? "" : phase, waiting: waiting,
                start: agent.startedAt, order: agent.createdSequence))
        }
        for command in commands where command.isRunning && command.isBackgroundJob
            && command.toolKind == .shell && command.parentCallID.isEmpty {
            let job = command.jobID ?? PCodeInspectorCommandsStore.registryJobID(for: command.id)
            rows.append(Self(
                id: "job:\(job)", callID: command.id, isAgent: false,
                title: command.displayTitle.isEmpty ? "Background job" : command.displayTitle,
                detail: "", waiting: false, start: command.startedAt, order: command.createdSequence))
        }
        var seen = Set<String>()
        return rows.sorted { $0.order < $1.order }.filter { seen.insert($0.id).inserted }
    }
}

struct PCodeLiveActivityDock: View {
    @ObservedObject var agents: PCodeInspectorAgentsStore
    @ObservedObject var commands: PCodeInspectorCommandsStore
    let inspector: PCodeInspectorState
    let heightLimit: CGFloat
    @State private var expanded = true

    var body: some View {
        let rows = PCodeDockActivityRow.live(agents: agents.agents, commands: commands.commands)
        if !rows.isEmpty {
            let waiting = rows.filter(\.waiting).count
            let listHeight = min(max(26, heightLimit - 38), rows.reduce(CGFloat.zero) { $0 + $1.height })
            VStack(spacing: 0) {
                Button { expanded.toggle() } label: {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small).frame(width: 16)
                        Text("Live activity").fontWeight(.semibold)
                        Spacer(minLength: 0)
                        if waiting > 0 {
                            Text("\(waiting) waiting").foregroundStyle(.orange)
                        }
                        if rows.count > waiting {
                            Text("\(rows.count - waiting) running").foregroundStyle(.secondary)
                        }
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .frame(height: 32)
                    .contentShape(Rectangle())
                }
                .accessibilityHint(expanded ? "Collapse activity" : "Expand activity")
                if expanded {
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(rows) { row in activityButton(row) }
                        }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(height: listHeight)
                    .padding(.bottom, 6)
                }
            }
            .buttonStyle(.plain)
            .font(.system(size: 12))
            .lineLimit(1)
            .padding(.horizontal, 12)
            .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.primary.opacity(0.09)))
        }
    }

    private func activityButton(_ row: PCodeDockActivityRow) -> some View {
        Button {
            if row.isAgent {
                inspector.openAgent(callID: row.callID)
            } else {
                inspector.openCommand(callID: row.callID)
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: row.isAgent ? "arrow.triangle.branch" : "terminal")
                    .foregroundStyle(row.waiting ? Color.orange : Color.accentColor)
                    .frame(width: 16)
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.title)
                    if !row.detail.isEmpty {
                        Text(row.detail).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                if let start = row.start {
                    PCodeAppKitElapsedLabel(startedAt: start, minWidth: 30, alignment: .right) { elapsed in
                        PCodeElapsedLabelStyle(
                            text: PCodePeekToolCall.formatDuration(elapsed), fontSize: 11,
                            weight: .regular, color: .secondaryLabelColor)
                    }.fixedSize()
                }
            }
            .frame(height: row.height)
            .contentShape(Rectangle())
        }
        .help(row.title)
        .accessibilityHint("Open in Activity inspector")
    }
}
