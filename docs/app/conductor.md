# Conductor

Conductor (`⌥⌘K`) is a coordinator for your other sessions, pointed at one project or across all of them. It reads transcripts, checks real git and PR state, opens or steers sessions, clones repositories into new projects, and sets up schedules without writing code itself.

![Docked Conductor card scoped to acme-api showing fleet counts and quick actions](../assets/screenshots/app/conductor-docked-light.png#only-light)
![Docked Conductor card scoped to acme-api showing fleet counts and quick actions](../assets/screenshots/app/conductor-docked-dark.png#only-dark)

*Conductor docked on the right, scoped to acme-api, with fleet status and one-click actions like Summarize Inbox.*

## Every ordinary session has cross-session tools too

You do not need to open Conductor just to coordinate across sessions or repos. Every regular session ships with cross-session tools enabled by default, alongside sub-agent delegation:

| Pattern | Mechanism | When to use it |
| --- | --- | --- |
| **Delegation** | Sub-agents (`delegate_task`) | A task splits into pieces inside one conversation. Workers run in clean contexts (or isolated worktrees), get automatic review gates on linked plan steps, report back to the parent, and disappear. See [Sub-agents](../subagents.md). |
| **Handoff** | New sessions (`start_session`) | Independent work belongs in its own long-lived session (own model, worktree, sidebar row, even in another repository). Nothing blocks the caller unless it waits. |
| **Side query** | `ask_host` | Ask another session a headless side question against its full context without mutating its main conversation or waiting behind an active turn, or revive a saved session in its original workspace to ask what it decided. |

Regular sessions can also inspect live hosts (`list_hosts`, `inspect_host`), steer another session mid-turn (`send_to_host`), wait for several to finish (`wait_for_hosts`), and stop idle ones (`stop_host`). Ask the session you are already in to *"start a session for the docs and tell me when it is done"* without leaving it. See [working with many agents](agents.md) and [orchestrating other sessions](../sessions.md#conductor-orchestrating-other-sessions).

What only Conductor adds is the view and controls of the app itself: the sidebar's unread and attention state, opening and closing panes, marking sessions read or done, managing every project's [Task Board](board.md), cloning and adding projects to the sidebar, and running **Summarize Inbox**.

## Coordinate work across sessions

A job that just needs its turn stays in the original session. Pcode’s `shell` tool can wait in FIFO order for a named resource shared across the project’s Git worktrees. When multiple sessions want the same **outcome**, such as installing their merged changes, `request_conductor` lets Conductor decide whether one operation can cover them. Neither path requires script or `AGENTS.md` changes. Keep existing locks and deployment gates: commands outside Pcode do not participate in this queue.

For example, ask a project session:

> Coordinate with Conductor to get my merged change live in staging. Keep the usual approval gate and verify the rollout.

If a deployment is already running, Conductor leaves it alone. Three more sessions can submit requests for the same service and environment. Conductor can reserve one follow-up batch if a single approved revision covers all three changes. Requests with different constraints must stay separate. Independent worktree tests get their own runs even when they share a build directory.

While work is active, click the project’s coordination row in the sidebar to open **Project activity** in Conductor. A worker and the requests it covers count once in the sidebar. Use `/coordination` to see outstanding requests across the current profile, or `/coordination all` to include closed requests.

The Project activity header tells you what's inside, for example "Running · app-build · 1 failing". Expand it to see:

- **Active**: running and waiting jobs and requests, with their wait and run times. Click **Details** for IDs, batch, worker, revision and evidence.
- **Recent results**: one row per session, not one per run. Click the session's title to open it, or use the chevron to list its runs. Kind badges separate installs, test runs, builds and Conductor requests.

Only the latest run counts. If a session's tests fail a few times and then pass, the row says "passed after 3 failed attempts" and the earlier failures are greyed out. A failure only shows in red when it's the newest run on that resource in that session. Installs and Conductor requests track separately from routine test and build jobs, so a failed install stays red until a later install succeeds.

Results age out on their own. Successes disappear after an hour. A failure nobody has fixed stays for a day. When nothing recent is left, the header drops to "Nothing recent" while older runs remain from the last day, and hides once the last day is empty. **Clear** hides everything currently listed, and the **×** on a row hides that session's results. A session's next run shows up again, and active work is never hidden. Dismissals stay in Pcode.app and never change the coordination records. **Show older** lists the last seven days, including runs you've cleared.

For a straightforward operation, Conductor uses `delegate_operation` without another model turn for an executor. If the result needs diagnosis, it can instead use `delegate_task` with the `operation` sub-agent. Conductor specifies the batch, command and checkout once. The worker’s Pcode tool takes no arguments and can run that command only once. Conductor still verifies the outcome. Provider-native tools outside Pcode’s bridge aren't restricted by this grant; use the direct operation path for a bounded command without a second agent.

- `list_coordination` shows the originating session and worktree, revision, execution IDs, timing and evidence. `claim_requests` reserves one batch per nonempty target and project in the profile. `delegate_operation` runs a bounded command in the trusted main checkout or requesting worktree. This is an owned job, not another project conversation.
- Choose `exact` for a specific requested revision, `includes` when a newer approved artifact may satisfy the request, or `independent` to forbid combining work. Older requests with a revision retain their original approved-pin matching rule.
- Revision work needs a pin, approval reference and coverage per request. If the observed revision differs from the pin, only `includes` can succeed, with new evidence for the observed artifact for **each** remaining requester. Git ancestry alone isn't proof of the build inputs. Conductor must check approvals, artifact provenance and rollout health with existing tools. Pcode stores those attestations, not provider-specific approval decisions.
- Results are saved before notifying live requesters. `my_requests(include_closed=True)` retrieves detailed evidence. `cancel_request` withdraws one requester. The last withdrawal stops an owned job and holds its reservation until shutdown is confirmed. Never retry an interrupted operation without reconciling it first.
- `request_conductor` saves the request, then wakes the matching profile’s Conductor in the background without opening a panel. Concurrent requests share one host. Open Conductor to join that conversation. A detached host stays awake while requests are pending or active, then follows the normal idle timeout.
- Configure provider credentials and custom tool paths in the account profile, not a project’s shell. Whether the app or a request starts Conductor, it uses the profile over a minimal environment rather than inheriting project keys or virtual environments.
- Notices queue behind ongoing turns. If startup fails or delivery is uncertain, the request stays saved. Check `my_requests` or open Conductor under the same profile before retrying. Cancel pending work before taking it over. Results never restart stopped requesters.

## Summarize Inbox

Your Inbox is every session that is unread, waiting for input, or failed. **Summarize Inbox** tells Conductor to triage those sessions so you do not have to click through them one by one.

Conductor reads the transcripts of every waiting, failed, unread, or open idle session in scope (fanning out to parallel read-only workers when there are more than three). Because it can read repository code, logs, and real git or pull request state, it sends a read-only side question whenever a session's last turn leaves it ambiguous whether the work actually landed, then groups the report into three buckets:

- **Needs you**: questions, blockers, and failed turns.
- **Not actually done**: sessions that claimed they finished but left uncommitted work, failing checks, or missed repository rules.
- **Ready to mark read/done**: finished sessions you can clear out.

Conductor offers to mark finished sessions read or done and nudge unfinished ones, changing nothing until you confirm.

![Docked Conductor after running Summarize Inbox on acme-api showing a grouped triage report](../assets/screenshots/app/conductor-summarize-inbox-light.png#only-light)
![Docked Conductor after running Summarize Inbox on acme-api showing a grouped triage report](../assets/screenshots/app/conductor-summarize-inbox-dark.png#only-dark)

*Conductor scoped to acme-api after running Summarize Inbox, summarizing each session in scope and offering to mark finished work done.*

## What else Conductor handles

Beyond triaging your Inbox, Conductor can run operations across your whole workspace from plain prompts:

- Clone or create a repository, add it to the sidebar, and spin up a session there in one step.
- Describe a recurring job in plain English to create a [schedule](../schedules.md) in any project.
- Fan out multiple sessions with specific models and efforts, steer running turns at their next step, wait for all or the first one to finish, and open any session in front of you.
- List, create, edit, block, start, or mark tasks done on any project's [Task Board](board.md).
- Review pending [memory](../workspace.md#memory-shared-between-sessions-memory) requests for your active profile, clear stale or duplicate ones, and summarize the rest for you to confirm.
- Search the bundled pcode documentation shipped with your version.

### Example prompts

```text
Ask the discount-rounding session whether it ran the migration tests.
```

Runs `ask_host` as a side question against that session's full context; its main conversation is untouched and a running turn keeps going.

```text
Start three sessions in acme-api, one for each failing test module under
tests/orders, on claude:claude-sonnet-5+high. Tell me when they are done.
```

Spawns three project sessions on that model and effort (leaving your saved default model untouched), waits for all three, and summarizes their results.

```text
Mark the finished ones done and close their panes.
```

Moves each linked [Task Board](board.md) card to Done, clears unread marks, and closes their panes (marking unlinked sessions read and noting which ones they were).

```text
Every weekday at 9, start a session in acme-api that checks for failed
nightly jobs and files a task for each.
```

Creates a recurring [schedule](../schedules.md) in `acme-api` where each run starts a fresh session.

## Scope, profiles, and guardrails

Click the wand (**Conductor**) in the title bar above the Sessions sidebar or press `⌥⌘K` to toggle Conductor across **All projects**. When idle it also follows the active project's profile, and while a turn is running it keeps its current scope. Click the Conductor button on a project's sidebar header to pin that project, or use the scope chip in Conductor's header to switch.

Scope is a focus, not a fence: header counts, quick actions, **Summarize Inbox**, **Mark all unread as read**, and "this project" / "this session" references follow the active scope, while Conductor can still reach any other project you name. Each account profile keeps its own Conductor conversation.

Conductor docks beside your session (sharing the right edge with [side threads](../side-questions.md)) or pops out into its own window. Hiding it never stops a turn in progress.

What Conductor intentionally does not do:

- Code changes and commits belong to project sessions with their own worktrees and board links. Use a claimed operation for a bounded project command, not for ongoing development.
- General triage workers remain read-only. They cannot claim or close requests.
- It refuses to stop a busy or terminal-attached session unless you tell it to force that, and stopping never deletes a worktree.
- It runs in `~/.local/state/pcode/conductor` (one subdirectory per extra profile) with no worktree, no repo instructions, and no default MCP servers, so it never shows up in the sidebar or unread counts.

## Dedicated model and effort

Conductor has its own model, reasoning effort, and profile settings (`conductor_model`, `conductor_effort`, `conductor_profile`), separate from your coding sessions, so you can run a fast model for coordination while coding sessions stay on heavier ones.

Change them in **Settings > General > Conductor**, from inside Conductor with `⌘L` (model) and `⌥⌘N` / `⌥⌘P` (effort), or via [configuration](../configuration.md). See [keyboard shortcuts](shortcuts.md) for Conductor shortcuts.
