# A decision inbox for session work

## Product direction

Sessions are where work happens. The Board shows the plan. The Inbox asks **whose move is it?** Running twenty sessions shouldn't take more attention than running three if they need the same number of human decisions. Unread is not the same as unresolved. An answer can be unread without becoming a task, and reading a request does not resolve it.

An engineer should be able to leave a session to finish, see at a glance whether the result landed, and intervene only when it didn't or when they asked to review it first. Questions, failed turns, permissions and explicit blockers keep priority. Don't invent another feed for every GitHub event, or ask a model to infer whether a merge happened. Project, session, task and PR views should agree.

The useful loop is **inspect → send back to the originating session → inspect the revision → merge and complete**. A local change and a GitHub PR are two ways of delivering that same work, not two Inbox entries. A session can have no review at all. Completion is not permission to delete a worktree, push a branch, or approve a PR as another user.

## First implementation

1. Reuse the Board's per-project completion target (commit, push, PR, merge, or manual), baseline, push, CI and read-only gates. Add a separate review policy, inheritable by sessions: follow completion automatically, stop for a local change review, or stop for a PR review. Keep automatic as the compatibility default. Give the agent the stop condition before it works. This is a workflow instruction, not a sandbox for shell commands; use branch protection for enforcement.
2. Use a small, typed work snapshot shared by the native surfaces. Derive it from settled session evidence and current Git/provider state. Track the source, session, verified revision, status, human-readable reason and available actions. Derive attention separately from lifecycle. Keep provider-specific behavior out of views. No daemon, global credential, new issue tracker or generic workflow language.
3. For local changes, inspect the actual session branch relative to its baseline. For GitHub, match repository, exact head and target; include check/review status and a link. Fail closed on ambiguity. Fetch expensive detail on demand. Never treat a stopped turn, a clean checkout alone, a stale tracking ref, or a successful merge command alone as delivery evidence.
4. Reconcile at settlement and as state changes, not just when the Board is visible. Passing sessions go to Done without an Inbox chore. For unresolved work distinguish waiting on checks, ready to review, and unable to finish. Never hide an explicit question, failure or incomplete plan. Ignore old probes after new turns, policy changes or manual decisions. Keep the reason visible on completed work too.
5. Surface status on session rows and Board cards, with one cross-project decision queue reachable from the bell. Offer a focused review with the actual diff, a way to return feedback and one explicit **Merge & Complete** action. Revalidate the review target, exact head and gates at click time. Reject stale reviews and never force, bypass checks, discard edits or combine unreviewed changes. Verify delivery before resolving; report partial success instead of retrying a mutation blindly. Keep destructive cleanup separate.
6. Validate with disposable repos, fake GitHub responses and native tests. Exercise a successful no-review turn, read-only opt-out, pending/failed checks, changed head/base, a changed policy, manual reopen, a new turn during a probe, conflict and retry. Check the actual native layout and count the app tests.

## Historical links and work in progress

**Past pull requests** in Session work is a read-only index, separate from active reviews. A saved publication receipt identifies a link, not a patch or permission to act. Match a direct GitHub origin locally, collapse repeated receipts by repository and number, and prefer a live review of the same PR. Never replay commands from a transcript. Only a trusted project's own environment may look up current status. Neither a successful lookup nor a merged PR here is a Board decision.

**In progress** uses the same session ID as the eventual review, but never creates a Board decision. Observe the open pane's Session edits while Session work is visible. Don't attribute the Branch diff to a session, especially in shared checkouts. The reader holds a value snapshot and can refresh explicitly. The Files inspector remains the live view. At settlement the usual completion monitor takes over: hand off to a current review for that same session, not a speculative PR match. A running edit is not a reason for attention.

## After the first loop

Prove the attention interface with something that isn't code (plan review is a good candidate) before exposing extension APIs. Keep a PR from outside a session possible but optimize first for handing feedback to the session that made the change. Longer term, add teammate reviews, cross-change dependencies and Conductor triage from the same evidence. A separate GitHub App identity, isolated human credentials and bounded autonomous remediation are distinct security and delivery projects. Never turn a local review decision into a GitHub approval implicitly. A smaller, more accurate Needs you queue is the success metric.
