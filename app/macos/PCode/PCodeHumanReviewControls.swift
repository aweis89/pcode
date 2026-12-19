import SwiftUI

extension PCodeReviewSelection {
    // A missing GitHub approval can itself block merge. Review eligibility must
    // not depend on canMerge or imply that any delivery gate has been met.
    func humanTarget(current: PCodeReviewItem?, policy: PCodeCompletionPolicy,
                     showingDelta: Bool) -> PCodeGitHubHumanTarget? {
        let work = item.snapshot
        guard isCurrent(current), !showingDelta, full?.since == "", full?.complete == true,
              work.source == .pullRequest, [.review, .blocked, .waiting].contains(work.status),
              work.prState == "OPEN", work.prDraft == false, !work.revision.isEmpty,
              policy.validReviewLogins, let bot = policy.botLogin, let human = policy.humanLogin,
              work.viewer?.lowercased() == bot.lowercased(), work.prAuthor?.lowercased() == bot.lowercased(),
              work.remoteBaseOID == work.baseOID, work.head != work.baseOID,
              [work.head, work.baseOID].allSatisfy({ $0.wholeMatch(of: #/[0-9a-f]{40}/#) != nil }),
              work.branch != work.base, [work.branch, work.base].allSatisfy({ branch in
                  !branch.isEmpty && !branch.contains(where: { $0.isWhitespace || $0.isNewline })
              }), work.number > 0, let url = work.prURL else { return nil }
        let parts = url.pathComponents
        guard parts.count == 5, PCodeCompletionPolicy.validLogin(parts[1]),
              parts[2].wholeMatch(of: #/[A-Za-z0-9_.-]+/#) != nil, ![".", ".."].contains(parts[2]) else { return nil }
        let repo = "\(parts[1])/\(parts[2])"
        guard work.url == "https://github.com/\(repo)/pull/\(work.number)" else { return nil }
        return PCodeGitHubHumanTarget(repository: repo, number: work.number, headSHA: work.head,
                                     baseSHA: work.baseOID, headBranch: work.branch, baseBranch: work.base,
                                     bot: bot, human: human)
    }
}

struct PCodeHumanReviewControls: View {
    @ObservedObject var workspace: PCodeWorkspace
    let selection: PCodeReviewSelection
    let current: PCodeReviewItem?
    let showingDelta: Bool
    let unavailable: Bool
    @Binding var submitting: Bool
    @State private var confirmation: Confirmation?
    @State private var status: String?
    @State private var submitted = false

    private struct Confirmation: Identifiable {
        let id = UUID()
        let item: PCodeReviewItem
        let target: PCodeGitHubHumanTarget
        let request: Bool
    }

    private var policy: PCodeCompletionPolicy { .load(project: selection.item.project) }
    private var target: PCodeGitHubHumanTarget? {
        guard !unavailable else { return nil }
        return selection.humanTarget(current: current, policy: policy, showingDelta: showingDelta)
    }

    var body: some View {
        if selection.item.snapshot.source == .pullRequest, let human = policy.humanLogin {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Label("GitHub review as @\(human)", systemImage: "person.badge.shield.checkmark")
                    Spacer()
                    Button("Approve…") { present(request: false) }
                    Button("Request Changes on GitHub…") { present(request: true) }
                }.disabled(target == nil || submitting || submitted)
                if let status {
                    Text(status).font(.callout).textSelection(.enabled)
                } else if showingDelta {
                    Text("Switch to the full diff to review on GitHub.").font(.caption)
                } else if target == nil && !submitting {
                    Text("Requires the current full diff of an open, non-draft PR authored and viewed by the pinned bot, with matching branches and revisions.").font(.caption)
                }
            }
            .sheet(item: $confirmation) { choice in
                HumanReviewConfirmation(target: choice.target, request: choice.request,
                                        cancel: { confirmation = nil },
                                        submit: { submit(choice, feedback: $0) })
            }
        }
    }

    private func present(request: Bool) {
        guard let target, !submitting, !submitted else { return }
        confirmation = Confirmation(item: selection.item, target: target, request: request)
    }

    private func submit(_ choice: Confirmation, feedback: String?) {
        guard confirmation?.id == choice.id, !submitting, !submitted else { return }
        confirmation = nil
        guard selection.isCurrent(choice.item), let target,
              choice.target.human == target.human, choice.target.bot == target.bot else {
            status = "Review changed. Refresh and inspect it again."
            return
        }
        let decision: PCodeGitHubHumanDecision
        if choice.request {
            guard let feedback, !feedback.isEmpty else { return }
            decision = .requestChanges(feedback)
        } else { decision = .approve }
        submitting = true
        status = "Checking the revision and submitting to GitHub…"
        Task {
            defer { submitting = false }
            do {
                try await workspace.validateHumanReview(selection.item)
                guard policy.humanLogin == target.human, policy.botLogin == target.bot else {
                    throw PCodeGitHubHumanError.stale
                }
                let receipt = try await PCodeGitHubHumanService().submit(target: target, decision: decision)
                submitted = true
                let result = "GitHub: \(receipt.state) by @\(receipt.login) on \(receipt.commitSHA.prefix(12))."
                status = result
                do {
                    try await workspace.humanReviewSubmitted(selection.item, feedback: feedback)
                } catch {
                    status = result + (feedback == nil ? " Refresh the review." : " Check the session: feedback delivery not confirmed.")
                }
            } catch PCodeGitHubHumanError.unconfirmed {
                submitted = true
                status = PCodeGitHubHumanError.unconfirmed.localizedDescription
            } catch let failure as PCodeGitHubHumanError {
                status = failure.localizedDescription
            } catch {
                status = "Could not validate this review. Refresh before trying again."
            }
        }
    }
}

private struct HumanReviewConfirmation: View {
    let target: PCodeGitHubHumanTarget
    let request: Bool
    let cancel: () -> Void
    let submit: (String?) -> Void
    @State private var feedback = ""

    var body: some View {
        let message = feedback.trimmingCharacters(in: .whitespacesAndNewlines)
        VStack(alignment: .leading, spacing: 12) {
            Text(request ? "Request changes as @\(target.human)?" : "Approve as @\(target.human)?").font(.headline)
            Text("\(target.repository)#\(target.number) by @\(target.bot)")
            Text("\(target.headBranch) → \(target.baseBranch)")
            Text("Head: \(target.headSHA)\nBase: \(target.baseSHA)").font(.system(.callout, design: .monospaced))
            if request {
                Text("Feedback will be posted to GitHub and sent to the original session.")
                TextField("Required feedback", text: $feedback, axis: .vertical)
                    .lineLimit(3...8).textFieldStyle(.roundedBorder)
            }
            Text("This submits a GitHub review only. It does not merge the PR or mark the task done.").foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button(request ? "Request Changes on GitHub" : "Approve on GitHub") {
                    submit(request ? message : nil)
                }.disabled(request && message.isEmpty)
            }
        }.padding(20).frame(width: 490).interactiveDismissDisabled()
    }
}
