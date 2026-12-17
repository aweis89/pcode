# Manager mode (legacy)

!!! note "Sub-agents is now the primary workflow"
    You no longer need `/manager` for delegation controls, worker models, token budgets, or review gates. Configure sub-agents in **Settings → Agents** or `/agents` (`off`, `auto`, `prefer`, `model`, `status`), and pcode automatically applies review gates for plan steps linked to workers. See [Sub-agents](subagents.md).

    `/manager` remains supported for compatibility and is the only workflow that maintains project-level `.pcode/manager/decisions.md` and `.pcode/manager/lessons.md` memory files.

Manager mode turns the main agent into a coordinator for large, separable work.
It plans the job, writes self-contained briefs for [workers](tools.md#sub-agents),
reviews every diff before accepting it, and records shared decisions and lessons
under `.pcode/manager/`.

```text
❯ /manager on migrate the billing, auth and search services to the new config loader
```

Run `/manager off` to leave this preset. Use `/agents off` to stop new delegations.

## What legacy `/manager` adds

- **Cross-session memory (legacy `/manager` only):**
  - `.pcode/manager/decisions.md` stores shared choices ("exports use CSV",
    "keep the old flag as an alias") passed into worker briefs. You can edit
    that file yourself between turns.
  - `.pcode/manager/lessons.md` records what worked and what went wrong when
    manager mode ends, stored in the project's main checkout and read back on
    future `/manager` turns across sessions and worktrees.
  - Regular [sub-agent](subagents.md) runs do not create or read these memory
    files by default.
- **Review gates and coordination:** linked plan steps require review and
  acceptance before being checked off (automatic for linked sub-agent work even
  without `/manager`), and independent workers run in parallel in clean contexts
  while dependent steps receive earlier workers' reports.

Watch workers live, answer their questions, or steer them mid-turn from bare
`/agents` (see [parallel agents](guide/parallel.md#see-and-steer-every-worker-live-agents)
and [talking to workers](tools.md#talking-to-workers)).

## Workers in their own worktrees

With [`worktree`](workspace.md#one-git-worktree-per-session) on, manager mode
gives every worker its own checkout and branch (just like
[`worker_isolation`](tools.md#worker-worktrees)) so parallel workers cannot
collide. The manager commits a checkpoint before delegating and merges each
accepted worker's branch into the session branch. Isolated workers cannot be
resumed, so rejected work goes to a fresh worker briefed with the review notes.
With `worktree` off, workers share the session's checkout, and `/manager status`
says so.

## Legacy cost controls and `agents.json`

New setups should configure `token_budget` and `model` in
[Settings → Agents](app/settings.md#agents) (`agents.json`) or via `/agents`.
The legacy preferences remain supported. The token budget applies when
`token_budget` in `agents.json` is unset; the worker model applies only when no
session override, [worker pairing](subagents.md#how-the-worker-model-is-chosen),
global worker model, or quota spill picked one:

```sh
pcode config set manager_token_budget 2000000                     # stop delegating after ~2M worker tokens
pcode config set manager_worker_model anthropic:claude-sonnet-5   # default model for workers
```

Once the budget runs out, the manager stops launching new workers, finishes with
what it has, and tells you so you can raise the cap if needed. Both settings are
read on each delegation with no reload required (see
[configuration](configuration.md#tools-and-sub-agents)).

When you use `/manager` on top of a legacy [model team](model-teams.md#model-teams),
the team's worker model takes precedence over `manager_worker_model`.

## Commands

- `/manager on [request]` (or bare `/manager request`) turns manager mode on and
  optionally sends the first request.
- `/manager status` shows why it's on, every worker's state, review status, and
  tokens, budget used, worker model, and worktree isolation.
- `/manager off` turns it off for the current session. To disable the `manager`
  extension permanently, run `/extensions off manager` and `/reload`.

Manager mode persists in `.pcode/manager/` across `/reload` and restarts until
turned off (the live worker list and token counter reset on reload/restart). It
pairs cleanly with [`/plan`](commands.md): plan first, then execute it. Side
questions and workers themselves are unaffected.
