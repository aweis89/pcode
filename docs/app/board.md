# Task Board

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
| **Running** | Active sessions working right now | A task started, or a session began a new turn |
| **Inbox** | Sessions waiting for a look | The session finished a turn, asked a question, or failed |
| **Done** | Finished work | Marked done, finished with `/worktree finish`, or met the project's completion rule |

Only **Backlog** is yours to arrange. **Running**, **Inbox**, and **Done** track live sessions automatically, including sessions that never started from a task.

Inbox cards carry a status chip and sort by urgency: **Waiting** (needs input), **Question** / **Blocked** / **Incomplete** (flagged for attention with the agent's message on the card), **Failed**, **Unread**, and **Review** (seen and idle, not yet marked or verified done).

- **Merge**: Any card whose session has a worktree gets a **Merge** button that opens the session and runs `/worktree finish`. When that succeeds, the task moves to **Done** automatically.
- **Summarize Inbox**: Hands the project's Inbox column to [Conductor](conductor.md) scoped to that project, which checks transcripts and real git/PR state to separate sessions that need you from ones that aren't actually done or are ready to mark done.

## Choose when work moves to Done

Open the sliders button in the board toolbar, choose **Move to Done**, and click **Save**. The setting is local to this project. While the board is open, it checks existing and new Inbox cards in batches. Changing the rule doesn't undo past completions.

| Rule | What the board checks |
| --- | --- |
| **Committed** | The session's changes are committed and reachable in Git. |
| **Pushed** | A branch on `origin` contains the session commits. |
| **PR opened** | An open or merged GitHub PR targets the baseline and matches the session tip. |
| **Merged** (default) | The local baseline contains the session commits, even if you merged outside the app. |
| **Manual** | Skip automatic checks. You can still mark cards done or finish a worktree. |

Leave the baseline blank to use `origin/HEAD`'s branch name, falling back to `main` or `master`, or enter a local branch name. **Require push** adds a live `origin` check (on the baseline for Merged). **Require passing CI** checks GitHub Actions on the relevant commit, or the baseline tip for Merged. PR and CI checks need an authenticated `gh`. The board doesn't fetch or push. If your local refs are stale, update them before relying on the check.

A dedicated worktree must be clean. In a shared checkout, unrelated dirty files don't count against you. The board looks for evidence of the session's own commits and edits, not just a clean checkout. Missing evidence, rewritten commits such as squash merges, unresolved requests, and failures can leave a card in Inbox for review. **Auto-complete read-only sessions** separately covers successful questions and investigations with no detected write activity.

Done cards show why they moved and keep their unread badge. Starting a new turn reopens an automatically completed card. To keep a result in Inbox for review, right-click it and choose **Reopen** or **Reopen Task**.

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

See [keyboard shortcuts](shortcuts.md) for Task Board shortcuts (`⌥⌘B`, `⇧⌘T`, `⌘E`, `⌘↩`). To hide the board and `/todo` while keeping your tasks, turn off **Settings > General > Task Board** or run `pcode config set task_board off`.
