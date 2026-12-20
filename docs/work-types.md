# Work Types

Use a work type when you want a session to keep track of an outcome, even after the agent stops working. Try this in a saved session:

> /work investigation Why is the quick start slow? Find the most likely cause and recommend one change. Don't edit files.

The agent starts a **work item** and records its findings on it. Ask a follow-up later in the same session, or run `pcode work items` from the project to see the result. A follow-up question alone doesn't reopen finished work.

A **work type** is the reusable brief behind that item. It's a `WORK.md` file that says what to deliver, when to check back and when to involve you. A [skill](workspace.md#skills-as-slash-commands) can teach the agent *how* to do a step. An ordinary prompt needs neither.

## Choose a type

Type `/work` to list available types or `/work investigation` to read the effective file and see its path. Add a request after the slug to start work, including partway through a conversation. In Pcode.app, click the list icon beside **Sessions** for the selected session, or right-click any session and choose **Work Types…**. Select a type, enter the request and click **Start Work**.

| Built-in | Example request |
| --- | --- |
| `investigation` | `/work investigation Compare the two startup traces. Separate observations from guesses and recommend the next test.` |
| `implementation` | `/work implementation Handle empty input in the importer. Add a regression test and report what passed.` |
| `pull-request` | `/work pull-request Follow the current branch's PR through CI. Report failed checks and unresolved comments. Don't merge.` |
| `code-review` | `/work code-review Review this branch against main. Give file locations and reproduction steps. Keep the review private.` |
| `deployment` | `/work deployment Observe the staging rollout already in progress. Report the revision and health checks. Ask before intervening.` |

These are instructions for the agent, not integrations. The agent still needs access to the evidence and permission for each action. Starting a deployment item, for example, doesn't authorize a deployment or rollback.

## Follow the result

One session can track several outcomes. Ask the agent to keep a change and its eventual PR on the same item, but track an independent investigation separately. Attachments such as file paths and PR links are references, not copies of files or additional tasks. One kind is special: an attachment of kind `check` names a command that decides whether the work is done. The session's result lists only those commands, each with the outcome Pcode observed when it ran, so a brief can say which checks to attach (for example "attach `make lint` as a check").

- Scroll to the end of the session to see tracked work in its [result](app/transcript.md#the-result-at-the-end), below the latest answer, including finished items. You can also right-click the session and choose **Work Types… → Tracked work**. This option appears once the session has an item, even if it’s hidden from both the Board and the bell. Each item has a title, a phase in the agent's own words, a summary and, where relevant, a next step, a question or attachments.
- The [Board](app/board.md) groups items on the existing task or session card. Unfinished work can keep a card in Running even when the agent is idle. A decision can move it to Inbox. **Agent reported done** is not proof of a merge, deployment or passing tests. It doesn't mark a task file done or clear a required review.
- In the [bell](app/sessions.md#session-work-in-the-inbox), search **Session work** for an item or open **Needs you** for outstanding decisions. Choose **Answer in session** and reply there. Suggested answers are labels, not commands or approvals. Reading the question doesn't clear it. The agent updates or completes the item after you answer.

Pcode saves the latest report for each item in the project's task state (`work-items.json`, outside Git), linked by session and item ID. It records the slug, display flags, status, phase, result, next step, pending decision, attachments, revision, update time and any wait reference. The four statuses are `active`, `waiting`, `needs_input` and `done`. They describe the agent's report, independently of live session activity and [Git verification](app/board.md#choose-when-work-moves-to-done).

On later turns, including after resume, the agent gets a compact reminder of outstanding items and their **current** instructions. The brief isn't frozen when work starts. Changing a definition doesn't rewrite past results. For all items, including completed ones, ask the agent to list this session's work or use `pcode work items --json`.

## Make your own type

**From a conversation:** after a process works well, ask for a reusable version in that same session:

> /work-from-session Keep the steps we used to get agreement on the proposal, not the proposal itself.

The focus is optional. The agent is asked to omit private details, identifiers and one-off steps, not replay tool calls. Check the draft for anything specific to the original session before sharing it.

**From a description:**

> /add-work-type Create an rfc-signoff type. Collect objections, revise the draft, ask me about unresolved tradeoffs and link the final document.

Both commands ask for a project definition, not a run of the new type. By default, review the diff under **Work Types… → Proposed changes** and choose **Apply to Project** or **Reject**. Refresh if the draft was sent while the sheet was open. Then try `/work rfc-signoff Get feedback on the draft in docs/proposal.md. Ask before contacting anyone.`

**In the app:** use **From this session** or **From a description** → **Ask for Draft** for the same commands. To write it yourself, choose **New Work Type**, enter a name and objective, then fill in the workflow, when to involve you and the result. Check the slug and destination. Choose **Continue in Markdown** to adjust the generated text, or **Save to Project**. Select an existing type and choose **Edit Markdown** to change it. The editor needs a trusted project. Sending a request also needs the original session's native composer. Pcode waits for the host to confirm the session and checkout. If resuming would open a fork, it won't send the request to the copy.

### Write a file directly

Create `.agents/work-types/rfc-signoff/WORK.md` in your checkout. The entire file can be three lines:

```markdown
Ask who needs to agree and collect their feedback on the draft.
Revise it. If reviewers disagree, show me the tradeoff before choosing.
Link the revised draft and list who agreed and whose answer is missing.
```

For a quieter type, put this in `.agents/work-types/reading-notes/WORK.md`:

```markdown
---
name: Reading notes
description: Summarize a document for later reference.
icon: book
board: false
inbox: false
---
Read the document I name. Give me three takeaways and one open question.
Attach the source path so I can find it later.
```

Try `/work reading-notes Summarize README.md`. Both flags default to `true` and are copied to **new items**. `board: false` excludes this item from Board calculations and display. `inbox: false` excludes it from the bell, including its work questions. Neither hides the session itself, failures, approval requests or review holds.

The header is optional. Use only the five fields shown, once each, one `key: value` per line. Without `name`, the slug becomes the display name. The body must contain instructions. Use a regular UTF-8 file of at most 64 KiB. No special headings, phase list or plugin are required.

### Choose where to save it

The directory name is the slug: 1–64 lowercase ASCII letters or digits, with single hyphens between groups. For each slug, the first valid definition wins:

1. `.agents/work-types/<slug>/WORK.md` in the session's checkout.
2. The same path in the main checkout, if different.
3. `~/.agents/work-types/<slug>/WORK.md` for your personal defaults.
4. The built-in definition.

Files are read again on use. A malformed override or symlink may be skipped, exposing a fallback. Check `/work <slug>` if you get the wrong brief. To customize a built-in or personal type, edit it in the app and save a project override. Remove the override to reveal the next definition. To change a personal default itself, edit the file under your home directory directly.

Linked [worktrees](workspace.md#one-git-worktree-per-session) share items, timers, proposals and edit policy, **not** checkout files. A worktree's own copy wins even if the main checkout has a newer version. Applying a proposal writes to the checkout where you accept it, provided the files still match. Inspect the target before saving. Commit project files normally to share them.

## Wait for a check without polling

In the original session, ask for a **one-time** check on an existing item:

> On the PR item, use work_wait to check CI once in 30m, or sooner on event ci:build-42. Stop polling. At check-in, confirm the revision and read the actual result. If it's still pending, tell me.

The condition is a note for the agent. The timer is a [scheduled prompt](schedules.md) for this item in this session. The event is optional. Nothing watches CI automatically. If you learn the build finished early, run this locally from the same project:

```sh
pcode work signal 'ci:build-42'
```

This tries to start **all** matching pending check-ins in the project immediately, even with the app closed. A signal can wake an overdue timer if the runner hasn't already marked it missed. Use a distinct key per build. Matching is literal and case-sensitive after trimming surrounding whitespace (up to 256 printable characters). The count is timers signaled, not successful turns. A signal isn't saved for future waits, doesn't pass a payload to the model and isn't proof that a check passed. If nothing happens, check the key, project and timer status with `pcode work items --json` and `pcode schedules list`.

### What has to be running?

- For automatic timer delivery, leave Pcode.app open on an awake Mac. It checks again at launch and wake. Without the app, arrange to run `pcode schedules run-due` in the project with the environment the session needs. A signal can start an early run without waiting for an app tick. A one-shot timer over six hours late is missed.
- Use a saved main session, not a worker, side question, Conductor or remote-control profile. Keep the workspace available, resolve project code trust prompts and make sure the session has a usable model. An idle host can receive the prompt; a stopped session can resume. Restart hosts from before Work Types support first: a host that can't check the session and item again before starting will refuse the check-in. If the session is open in a standalone terminal without a host, use `/detach` **before** the timer fires.
- Use one positive whole duration such as `1m`, `2h` or `3d`, at most 30 days. The project limit is ten enabled agent-created schedules, including these waits. A scheduled turn can't set another `work_wait`. Use an ordinary recurring schedule if you need periodic checks.

### Replace, cancel or recover a wait

Ask the agent to replace the wait on the same item. Reporting active progress, requesting input or completing it cancels the pending wait; attaching a reference doesn't. In the app's **Scheduled** list, click the check-in to open its session or use its menu to **Delete** the timer. From the terminal, find the `wake-…` schedule with `pcode schedules list` and use `pcode schedules delete ID`. Work timers can't be edited, paused or run manually. Cancelling a pending wait can't recall a prompt already sent.

The timer and signal share one opportunity to send. Pcode waits for the original session to become idle, with a 60-minute budget for the run including that wait. A busy session, a missed timer or a startup failure can use up the opportunity **without** a successful check. If the agent hasn't already updated the item, it stays active and shows the outcome, such as **Check-in missed** or **Check-in failed**. **Check-in timed out** means the runner stopped waiting for confirmation; it doesn't stop a turn already in progress. Inspect `pcode schedules show ID` and the session transcript before trying again. Fix the problem, then ask in the original session to check now or set a fresh wait. Repeating the signal won't retry a consumed wait.

## Review changes and undo edits

Choose **Agent edits** in Work Types or run `pcode work policy suggest` from the project:

- `suggest` (default) keeps proposals out of the checkout until you accept them.
- `never` refuses agent proposals. You can still edit the files yourself.
- `auto` can apply a proposal directly in a trusted folder. For an existing type, the agent must first read the current definition and any helpers it will change with `work_type_read`. If the source has changed or the agent didn't supply the matching version, you get a proposal to review instead. Choose this only if you're comfortable with edits to both instructions and helpers.

This policy controls the work type proposal tool, not general filesystem permissions. Ask the agent to use `work_type_propose` for maintenance. For example:

> Propose an update to reading-notes. Add a small scripts/count.py helper that counts headings in the supplied local document. Explain when to use it and how to run it. Don't run it yet.

A proposal can include up to eight text helpers under the type's `scripts/` directory, each up to 64 KiB. Use simple filenames such as `count.py`, `check.sh` or `links.js`. Review the helper diff as code. **Discovery never runs scripts.** Saving a helper doesn't install dependencies or authorize execution. Use the appropriate interpreter if you decide to run it. Omitted helpers stay in place.

**History** shows the last 30 managed edits per slug in this checkout, newest first. **Undo Through Here…** undoes the selected edit **and all later edits**, including affected helpers. Undoing creation removes the local definition and can reveal a fallback. A restore is itself recorded. Direct file edits aren't journaled; keep those changes in Git and review your diff before restoring. If a helper changed outside Pcode, reconcile it first.

## CLI reference

Run from the checkout root or put `--project PATH` **before** the subcommand, for example `pcode work --project . catalog`. The CLI manages definitions and inspects items. Use `/work` in a session to start work.

| After `pcode work` | Purpose |
| --- | --- |
| `catalog [--json]` | Effective types, scopes, versions, policy and pending proposal IDs and diffs. |
| `show SLUG` | Print the effective `WORK.md`. |
| `items [--session ID] [--json]` | List reports. JSON includes attachments, event keys and timer IDs. |
| `save SLUG [--version VERSION]` | Read Markdown from standard input. A new slug needs no version. Replacing or overriding a type requires its current catalog version. |
| `policy CHOICE` | Set `never`, `suggest` or `auto`. |
| `accept ID` or `reject ID` | Apply or discard a proposal. |
| `history SLUG [--json]` | List edit IDs and diffs for this checkout. |
| `restore SLUG ID --version VERSION` | Undo through the history ID, using the current catalog version. |
| `signal EVENT` | Bring matching waits forward. |

For example, save the first Markdown example as `brief.md` outside the type directory, then create the type with `pcode work save rfc-signoff < brief.md`. If you get **Work type changed**, refresh the catalog and compare `show` with your draft before using the new version. If a proposal is stale, reject it and request a fresh diff. If the local `WORK.md` is invalid, repair it directly first.

### Agent tools

You don't need to call tools yourself. In a saved main conversation the agent can use `work_start` and `work_list` to start and inspect items, `work_update` to report progress, `work_attach` to add references, `work_wait` for one check-in, `work_request_input` for a decision and `work_complete` for a result. `work_type_read` and `work_type_propose` let the agent read and revise the reusable brief under your edit policy, without changing an item's status.
