# Parallel agents

!!! tip "In Pcode.app"
    Pcode.app adds a status-grouped sidebar, floating Peek cards with quick
    replies, live sub-agent trees in [Activity](../app/activity.md), and
    [Conductor](../app/conductor.md) (`⌥⌘K`). See
    [Working with many agents](../app/agents.md).

pcode is built for running more than one agent at a time: independent sessions
across worktrees and repositories, plus sub-agents fanning out inside a single
session.

## Delegation vs. handoff

| Pattern | How | When to use it |
| --- | --- | --- |
| **Delegation** | Sub-agents (`delegate_task`) | The current session stays responsible, and each worker's report comes back into its context. |
| **Handoff** | New sessions (`start_session`, `/new`, `/fork`) | Independent work that gets its own model, worktree, and transcript; nothing comes back by default, though the caller can check in later. |

## Several sessions on one repo

Two agents in one checkout step on each other. Turn on worktrees and every
session gets its own git worktree and branch under `.worktrees/`:

```sh
pcode config project set worktree on   # every session in this repo
pcode --worktree fix-flaky-test        # or just this one, with a readable name
```

File tools, the shell, and the saved session all point at that worktree. When
the work is ready, `/worktree merge` merges main into the worktree first (so
conflicts are resolved there, never in your main checkout) and fast-forwards
main; `/worktree finish` merges, cleans up, and exits. Add a `worktree-setup`
hook to install dependencies or copy untracked files like `.envrc`. See
[one git worktree per session](../workspace.md#one-git-worktree-per-session).

### Background hosts and terminal fleet view

`/detach` moves a session into a background host (`pcode --host` starts one
directly), so closing a terminal never stops a running turn. `/attach` switches
hosts, `/new PROMPT` starts another, `/fork PROMPT` branches the current
conversation onto another approach in its own worktree, and `Ctrl+^` flips back
to the last one.

In supporting terminals, pcode also sets the tab title to the session name and
drives the terminal's native progress bar from plan completion (weighted by
step size, with paused and error states), so even terminal tabs show fleet
status at a glance. See [background sessions](../sessions.md#background-sessions)
and [terminal setup](../terminal.md).

## Any session can drive other sessions

Every ordinary session ships with cross-session tools enabled by default, not
just Conductor. From any session (or any [`/side`](../side-questions.md)
thread), you can ask the agent to hand off work to another session, check on
running hosts, or query another session's context across repositories:

```text
❯ Start a new session in acme-web on openai-codex:gpt-5.6-sol to update the checkout form, and ask last week's billing session what rounding rule it used.
```

- `start_session` hands off a task to a new session in this repo or another
  project, with its own model, effort, worktree, and optional board task.
- `ask_host` runs a headless side question against another session's full
  context without interrupting its turn, and automatically revives a saved
  session in its original workspace if you pass a historical ID.
- `send_to_host`, `wait_for_hosts`, `list_hosts`, `inspect_host`, and
  `stop_host` let one session fan out prompts across worktrees, steer running
  turns, and wait for results.

See [orchestrating other sessions](../sessions.md#conductor-orchestrating-other-sessions)
for the full tool table and disabling the extension.

## Sub-agents in parallel

Inside one session, the agent delegates self-contained tasks to **workers**:
full tool-using sub-agents with clean contexts and their own plans. Several run
at once, keeping the files a worker reads and its command output out of your
main conversation:

```text
❯ add input validation to the three API handlers, one worker per handler
❯ investigate why each of these four tests is flaky and report back
```

Workers can nest up to three levels deep (`w1.1`, `w1.1.1`) and can ask the
parent questions when blocked. Control how readily the agent delegates
(`off`, `auto`, `prefer`) and which model workers run on (`same`, `auto`, or a
specific model) independently in **Settings → Agents**, the composer's
**Agents** control, or `/agents`. See [Sub-agents](../subagents.md).

### See and steer every worker live: `/agents`

In Pcode.app, the [Sub-agent Overview](../app/agents.md#sub-agent-overview)
opens below the conversation when work is delegated. Use `/agents` to reopen it.

In the terminal, `/agents` opens a live dashboard of every worker's plan, streamed output, tool
calls, and reasoning (`Ctrl+T`), even mid-turn:

![The /agents live dashboard showing running workers, their plans, and tool calls](../assets/screenshots/agents.svg)

Press **`a`** to answer a worker's question directly, **`m`** to steer it
before its next step without interrupting the parent, or **`r`** to read its
full report ([talking to workers](../tools.md#talking-to-workers)).

To inspect or override sub-agent policy for the active session from the prompt,
use `/agents status`, `/agents off|auto|prefer|inherit`, and
`/agents model same|auto|inherit|SPEC` (see [Sub-agents](../subagents.md)).

### Delegate across providers

Name any `provider:model` in plain English ("have `openai-codex:gpt-5.6-sol`
review this diff and `antigravity:gemini-4-neon` write edge-case tests") and
the worker runs on that subscription or API login. This works across
subscriptions in either direction, including Antigravity sessions delegating to
Claude or Codex workers and vice versa.

To default workers to another model (or enable quota-aware routing with
`model: auto`), configure **Model** in **Settings → Agents** or run
`/agents model ...` (pcode never routes across providers without opt-in). You
can also register a standing list of extra models the agent can pick from on
its own with `/subagents`:

```text
❯ /subagents openai-codex:gpt-5.6-sol antigravity:gemini-4-neon
```

In Pcode.app, the activity strip above the composer shows which models are working while a delegation runs. Each worker's transcript row shows its model at the right, beside the clock, and keeps it after completion. Hover over the model for the full provider and model, the lead, and how the worker was selected. Older sessions without recorded model information don't show one. Expand a worker to see its own tool calls underneath, joined to it by a guide line.

For keeping one model driving while consulting a stronger model only when
stuck, see [`/advisor`](../model-teams.md#advisor) (legacy
[model teams](../model-teams.md#model-teams) also remain supported).

### Isolated worker worktrees

Workers share the session's checkout by default. For parallel editing without
collisions, turn on `worker_isolation` alongside `worktree`:

```sh
pcode config project set worktree on
pcode config project set worker_isolation on
```

Each editing worker gets its own branch from the parent commit, and the main
agent reviews and merges or discards the branch instead of letting workers
overwrite each other. See [worker worktrees](../tools.md#worker-worktrees).

### Automatic review gates

When a plan step is linked to a worker, pcode automatically enforces review
gates: the lead reviews the worker's diff and verification before accepting it
and checking off that plan step, with no extra setup or memory files written by
default. See [Sub-agents](../subagents.md#automatic-review-gates). If you
specifically want cross-session `.pcode/manager/` memory (`decisions.md` and
`lessons.md`), legacy [`/manager`](../manager.md) remains available.
