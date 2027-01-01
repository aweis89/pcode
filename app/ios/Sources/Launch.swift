import SwiftUI

/// A session the Mac was asked for and hasn't made yet. That takes seconds, so its conversation
/// is on screen meanwhile, and becomes the session's own once there is one (`Gateway.launch`).
struct Launch: Identifiable, Equatable {
    enum Source: Equatable {
        case new(Project)
        /// `rows` are of the conversation it goes on from, as far as this device has them.
        case fork(ForkTarget, rows: [Row])
    }

    /// Stands in for the session's until it has one.
    var id = "launch:\(UUID().uuidString)"
    let source: Source
    /// Empty for a fork that waits for its first message.
    var text = ""
    var files: [Attachment] = []
    /// As picked in the sheet.
    var choice = ModelChoice()
    /// What the Mac said a new session gets for whatever wasn't picked, if it had by then.
    var options: StartOptions?
    /// Of a new session, as set in the sheet.
    var settings = StartSettings()
    /// The computer it is on.
    var server: UUID?
    /// Why it didn't start.
    var problem: String?

    var hasMessage: Bool { !files.isEmpty || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var title: String {
        if case .fork(let target, _) = source { return target.title }
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        return line.isEmpty ? "New Session" : line
    }

    /// What it will run on, as far as this device can tell.
    var expectedChoice: ModelChoice? {
        if case .fork(let target, _) = source, !target.isChoiceExact, choice.model == target.choice.model { return nil }
        let expected = choice.filled(from: options)
        return expected.model.isEmpty ? nil : expected
    }

    var progress: String {
        if case .new = source { "Starting" } else { "Forking" }
    }

    var rows: [Row] {
        if case .fork(_, let rows) = source { rows } else { [] }
    }

    /// The part of `rows` that a fork of `target` starts with.
    static func rows(of target: ForkTarget, in rows: [Row], hasMessage: Bool) -> [Row] {
        if let turn = target.turn {
            guard let answer = rows.lastIndex(where: { $0.kind == "answer" && $0.turn == turn }) else { return [] }
            return Array(rows[...answer])
        }
        // The prompt of a running turn goes back into the message box.
        if target.isWorking, !hasMessage, let prompt = rows.lastIndex(where: { $0.kind == "prompt" }) {
            return Array(rows[..<prompt])
        }
        return rows
    }
}

/// One of them in the list, to come back to.
struct LaunchRow: View {
    let launch: Launch
    @Environment(Gateway.self) private var gateway

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            if launch.problem == nil {
                RunningDot().accessibilityHidden(true)
            } else {
                Image(systemName: "exclamationmark.circle.fill").font(.caption).foregroundStyle(.red)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(launch.title).font(.callout).lineLimit(2)
                Text([gateway.project(of: launch), launch.problem == nil ? launch.progress : "Not started"]
                    .compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// Under the conversation of a fork without a message that failed: no bubble says so.
struct LaunchProblem: View {
    let problem: String
    let retry: () -> Void
    let edit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Not forked. \(problem)", systemImage: "exclamationmark.circle.fill").foregroundStyle(.red)
            HStack(spacing: 20) {
                Button("Edit", action: edit)
                Button("Try Again", action: retry).fontWeight(.semibold)
            }
            .frame(minHeight: 32)
        }
        .font(.caption)
        .padding(.top, 14)
    }
}
