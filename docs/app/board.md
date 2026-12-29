# Task Board

The board is an extension that is off until you add it: click the puzzle piece (**Add Extension**) in the title bar above the sidebar, or open **Settings > Extensions**, and turn on **Board**.

The Task Board (`⌥⌘B`) is a Kanban board for each project that also acts as a second view of every session running in that project. Agents file side discoveries straight into **Backlog** tagged with the session that spotted them, and any backlog card launches into its own [git worktree](../workspace.md#one-git-worktree-per-session) session with one click, or in batches from a single prompt.

![Task Board for acme-api showing Backlog with an agent-filed card, Running, Inbox, and Done columns](../assets/screenshots/app/board-overview-light.png#only-light)
![Task Board for acme-api showing Backlog with an agent-filed card, Running, Inbox, and Done columns](../assets/screenshots/app/board-overview-dark.png#only-dark)

*The Task Board (⌥⌘B) for acme-api: Backlog with an agent-filed card tagged with its source session, Running, Inbox cards ready for review, and Done.*

In a narrow split, the Board folds empty lanes or shows one lane at a time. Use the lane names and counts to switch lanes, or click the **in Inbox** count to jump to that lane. The **+** button adds a task without leaving the split.

## Agents file side discoveries straight to Backlog

Halfway through fixing discount rounding, an agent notices that the refund endpoint has no test. Rather than derailing the current diff or forgetting about it, the agent files a task.

Every session and its sub-agents can file unrelated bugs, follow-up cleanups, or non-blocking review findings into the project's backlog with a title, Markdown notes (file paths, repro steps, rationale), and optional blockers. Agent-filed tasks always land in **Backlog** and never start on their own.

Click the **from** label to read the session where the agent noticed the issue. It shows the session title when available. Open the task to copy its IDs, copy the original Markdown, or choose **Start Session**.

## Import Jira Cloud tickets

Choose **Import → Jira** on the board. Search your assigned work, the current sprint, recent tickets, text, keys or URLs, or enter JQL. Preview the description, select tickets and import them into the current project's Backlog. Importing never starts a session or writes to Jira. Tickets already on this project's board (including Done and archived tasks) are skipped, even if their keys have changed.

Set `JIRA_URL` (the site root, such as `https://example.atlassian.net`), `JIRA_EMAIL`, and `JIRA_API_TOKEN` in the project's launch environment. Use an [Atlassian API token](https://id.atlassian.com/manage-profile/security/api-tokens) for the site API, not your password. Load it from a secret manager, not a tracked file. The app uses the same login shell and project direnv setup as session launches.

The ticket key links back to Jira. **Refresh** in the task updates the local snapshot without replacing your notes or a locally renamed title. Starting the task sends the snapshot, including the description, and your notes to the selected model. Comments and attachments aren't imported. Marking a task Done doesn't close the issue.

From a shell, pass one or more keys or browse URLs. Refresh with the **local task ID** from `pcode task list`:

```sh
pcode task import jira EX-42 EX-43
pcode task import jira --refresh abc123
```

## A second view of every session in the project

| Column | What is in it | How a card moves there |
| --- | --- | --- |
| **Backlog** | Unstarted tasks | Created by you or an agent, or reopened from Done |
| **Running** | Active sessions, and work waiting on commands or checks | A task started, a session began a turn, or a command or verification is still running |
| **Inbox** | Sessions waiting for a look | The session finished a turn, asked a question, or failed |
| **Done** | Finished work | Marked done, finished with `/worktree finish`, or met the project's completion rule |

Only **Backlog** is yours to arrange. **Running**, **Inbox**, and **Done** track live sessions automatically, including sessions that never started from a task.

A session whose turn ended while a command it started still runs stays in Running, marked **Waiting on 1 command**. It moves on when the command ends.

Work waiting on checks stays in Running. A failed check puts the card in Inbox. Click **Review** or **Inspect** on a card to see the changes and why the work hasn't moved to Done. For decisions across projects, open the [bell’s Needs you tab](sessions.md#session-work-in-the-inbox).

**Summarize Inbox** asks [Conductor](conductor.md) to check this project's transcripts, Git and PR state and report which sessions need attention.

A session using [Work Types](../work-types.md) shows its tracked outcomes on one card. An item waiting for a check keeps the card out of Done even when the session is idle. **Agent reported done** is the agent's result, not verified Git delivery. Required review and other blockers still apply.

## Choose when work moves to Done

Choose a project on the Board (`⌥⌘B`), click the sliders in the toolbar and set **Delivery** under **Review & completion**. Click **Save**. This applies to open work in this project; the agent gets updated instructions on its next turn.

- **Follow completion rules** (default): Pcode checks the **Automatic target** below and moves verified results to Done without asking for review. The background check never merges or pushes.
- **Review changes before merge**: ask the agent to verify and commit in a dedicated worktree, then stop. You review and merge locally. Keep the main checkout clean and on the baseline branch. This mode isn't compatible with the **PR opened** target.
- **Review GitHub PR before merge**: ask the agent to prepare a PR, pushing and opening or updating it only if authorized, then stop. You review before merging on GitHub.

For one exception, right-click a session in the sidebar and choose **Session Review**. An explicit choice overrides the project, even **Follow completion rules**. Choose **Use Project Setting** to inherit again. Review instructions don't restrict shell access; use branch protection to enforce merge rules.

### Automatic targets

| Rule | What the board checks |
| --- | --- |
| **Committed** | The session's changes are committed and reachable in Git. |
| **Pushed** | A branch on `origin` contains the session commits. |
| **PR opened** | An open or merged GitHub PR targets the baseline and matches the session tip. |
| **Merged** (default) | The baseline contains the session commits, or GitHub confirms the matching PR landed on the target branch. |
| **Manual** | Skip automatic checks. You can still mark cards done or finish a worktree. |

Leave the baseline blank to use the branch the session's worktree was made from, so a repository that lands work on `dev` needs no setup. Without one, Pcode uses `origin/HEAD`'s branch name, then `main` or `master`. You can also enter a local branch name. **Require push to origin** checks the live remote. **Require passing CI** checks GitHub Actions. These requirements can keep work open after a merge. **Auto-complete read-only sessions** (on by default) lets successful investigations with no detected writes go straight to Done.

Pcode checks trusted projects as sessions finish and periodically while the app runs, even with the Board closed. A clean checkout alone isn't proof of delivery. Unanswered requests, failures and incomplete plans can keep a card in Inbox.

Done cards show why they moved and keep their unread badge. Starting a new turn reopens an automatically completed card. To keep a result in Inbox for review, right-click it and choose **Reopen** or **Reopen Task**.

## Review and merge session work

1. Press `⌃⌘R` or click the session's work badge. Check the branch, target and file diffs. For a PR, follow its link to inspect checks and required reviews.
2. To send it back, type feedback and click **Request Changes**. This goes to the original session, not GitHub. When the revision comes back, compare **Since last review** when available or inspect **All changes**.
3. Click **Merge & Complete**. Pcode rechecks the revision, target and requirements, then verifies delivery. It leaves the worktree in place. If someone already merged the change, use **Mark Reviewed** instead.

If the revision changed, refresh with `⌘R` and inspect it again. Partial diffs, binary changes and submodule updates require review outside the app. If the merge succeeded but delivery isn't verified, check the reason before retrying. You may still need to push the baseline or wait for CI.

PR and CI checks need an authenticated `gh` in the project's environment. For PR review, use a GitHub.com `origin` and one same-repository PR matching the exact session commit and baseline. Merging requires write access, an up-to-date local baseline and a clean, mergeable PR. Resolve drafts, failing checks and required approvals on GitHub. Check the GitHub account shown before merging. GitHub can lock the merge to the reviewed head commit but [not the base](https://docs.github.com/en/rest/pulls/pulls#merge-a-pull-request). Pcode checks the target again before merging. Use branch protection to enforce repository rules.

### Agent and human GitHub identities

By default, sessions use the project's configured `gh` account. To keep agent work and your reviews apart, open **Review & completion** for the project:

1. Enter a **Bot login**: a GitHub machine user for the agents. Export its token as `PCODE_BOT_GH_TOKEN` in the project's environment (for example its `.envrc`). Pcode checks the token belongs to that login before each session's first command, then makes agent commits and `gh` calls (including opening PRs) as the bot. If the token is missing or belongs to someone else, commands fail instead of falling back to another account. Pcode also refuses to merge a PR written or viewed by a different account.
2. To review those PRs as yourself, enter a different **Human reviewer login**. Then **Verify & Store** a fine-grained token with *Pull requests: Read and write*. The token is stored in your Keychain behind a Secure Enclave key, never in the project or its environment, so agents can't use it.

A pinned bot's PR then shows **Approve…** and **Request Changes on GitHub…** in the review sheet. They're available only for an open, non-draft PR when you're looking at its full current diff. Pcode asks for Touch ID or your password every time, rechecks the PR's author, branches and exact commit, then submits the review for that commit. Requested changes also go to the session that wrote the PR. Approving doesn't merge the PR or complete the task.

These defaults guide agent commands. They're not a sandbox: a command can still switch accounts on purpose. Agents launched through Claude Code, Codex or Antigravity run their own shells, and commands Conductor runs for a session don't use it either, so neither gets the bot identity. With a bot pinned, the first command of a session fails if GitHub can't confirm the token, for example when you're offline. **Remove…** deletes the stored token from this Mac; revoke it on GitHub as well.

## Starting tasks, taking them here, or launching in batches

Click **Start** on a Backlog card (or drag it onto **Running** to launch it without leaving the board) to open a new worktree session using the task's title, Markdown body, and optional model/effort as its first prompt. From then on the card and session stay linked, showing plan progress and worktree name as the session moves between Running and Inbox.

Open a task card before starting to add extra instructions in the prompt box underneath (appended to the task body so the card keeps the full record), pick a model or effort, or link **Blocked by…** dependencies. Blocked cards show a **Blocked (N)** chip, disable **Start**, and unblock automatically when their blockers are marked done.

![Task detail sheet open in read mode showing status pill, ID, project, Markdown body, prompt box, and Mark Done](../assets/screenshots/app/board-task-sheet-light.png#only-light){ .shot-medium }
![Task detail sheet open in read mode showing status pill, ID, project, Markdown body, prompt box, and Mark Done](../assets/screenshots/app/board-task-sheet-dark.png#only-dark){ .shot-medium }

*Opening a card shows its status pill, task ID, project, Markdown notes, a box to add instructions before starting, and Mark Done.*

### `/todo` and Take here

Work the backlog without leaving the composer (or the terminal UI):

- `/todo cap stacked discounts at 60%` files a task straight into the project's backlog.
- `/todo` with no arguments opens **Project Tasks** to filter the backlog, **Start** a task in a new worktree session, or click **Take here** to link the task to the session you are already in and send it as the next prompt (handy for small follow-ups that do not need a fresh worktree).

### Launching multiple tasks in one prompt

[Conductor](conductor.md) can list, create, block, start, and close tasks in any project. Asking Conductor *"Start the three oldest backlog tasks in acme-api"* launches three linked worktree sessions from a single prompt.

## Sidebar backlog, storage, and CLI

Projects with unstarted tasks show a collapsible **Backlog** section (up to 8 items with hover previews and one-click Start) directly under their sessions in the sidebar. Archiving a task's session hides the card until you restore the session; deleting a task leaves its session untouched.

Each task is stored as a Markdown file outside the repository under `~/.local/state/pcode/tasks/` (or `$PCODE_TASK_DIR`), grouped per project. Because tasks live outside git, they are never committed accidentally and every worktree of a repository shares one live backlog. Manage the same backlog from any shell with `pcode task` (`add`, `list`, `show`, `edit`, `done`, `reopen`, `delete`).

See [keyboard shortcuts](shortcuts.md) for Task Board shortcuts (`⌥⌘B`, `⇧⌘T`, `⌘E`, `⌘↩`). To hide the board and `/todo` while keeping your tasks, turn off **Board** in **Settings > Extensions** or run `pcode config set task_board off`.
