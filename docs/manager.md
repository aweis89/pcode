# Manager mode

Manager mode turns the main agent into a coordinator for large, separable work.
Instead of filling one context window with file reads and command output, it
plans the job, writes self-contained briefs for [workers](tools.md#sub-agents),
reviews every diff before accepting it, and keeps the main conversation focused
on architecture and decisions.

```text
❯ /manager on migrate the billing, auth and search services to the new config loader
```

You don't have to remember to invoke it yourself. When a request is large and
splits into loosely coupled pieces, the agent can enter manager mode on its own
and tell you why. Saying "don't use manager mode for this" works just as well as
`/manager off`.

## What changes while it's on

- Plan steps have a diff review gate. The manager inspects each worker's diff,
  runs a focused test or delegates a reviewer worker, and marks the worker
  accepted or rejected. A plan step linked to a worker cannot be checked off
  until that worker is accepted, so a checked box means someone verified it.
- Lessons carry across sessions in `.pcode/manager/lessons.md`. When manager
  mode ends, the agent writes down what worked and what went wrong (briefs that
  missed context, splits that caused conflicts) in the project's main checkout.
  Every future managed turn on that project reads those lessons back, across
  sessions and worktrees.
- Shared choices stay in `.pcode/manager/decisions.md` ("exports use CSV",
  "keep the old flag as an alias") and get passed into each brief. You can edit
  that file yourself between turns.
- Independent workers run in parallel in clean contexts while the manager keeps
  coordinating and talking to you; dependent steps receive earlier workers'
  reports in their briefs. The manager can still make small fixes itself.

Watch workers live, answer their questions, or steer them mid-turn from
`/agents` (see [parallel agents](guide/parallel.md#see-and-steer-every-worker-live-agents)
and [talking to workers](tools.md#talking-to-workers)).

## When to use it

Manager mode shines on multi-service migrations, features spanning API/CLI/docs,
or broad investigations that would otherwise trigger heavy compaction. Skip it
for small fixes or tightly coupled edits where one agent working straight
through is faster.

## Workers in their own worktrees

With [`worktree`](workspace.md#one-git-worktree-per-session) on, manager mode
gives every worker its own checkout and branch (just like
[`worker_isolation`](tools.md#worker-worktrees)) so parallel workers cannot
collide. The manager commits a checkpoint before delegating and merges each
accepted worker's branch into the session branch. Isolated workers cannot be
resumed, so rejected work goes to a fresh worker briefed with the review notes.
With `worktree` off, workers share the session's checkout, and `/manager status`
says so.

## Cost controls

Parallel workers burn tokens quickly. Two settings keep spend predictable:

```sh
pcode config set manager_token_budget 2000000                     # stop delegating after ~2M worker tokens
pcode config set manager_worker_model anthropic:claude-sonnet-5   # default model for workers
```

Once the budget runs out, the manager stops launching new workers, finishes with
what it has, and tells you so you can raise the cap if needed. Both settings are
read on each delegation with no reload required (see
[configuration](configuration.md#tools-and-sub-agents)).

[Model teams](model-teams.md#model-teams) (`team:NAME`) pair a lead and worker
model without manager mode's review gates or budget. When you use `/manager` on
top of a team, the team's worker model wins over `manager_worker_model`.

## Commands

- `/manager on [request]` (or bare `/manager request`) turns manager mode on and
  optionally sends the first request.
- `/manager status` shows why it's on, every worker's state, review status, and
  tokens, budget used, worker model, and worktree isolation.
- `/manager off` turns it off for the current session. To disable manager mode
  and automatic self-entry permanently, run `/extensions off manager` and
  `/reload`.

Manager mode persists in `.pcode/manager/` across `/reload` and restarts until
turned off (the live worker list and token counter reset on reload/restart). It
pairs cleanly with [`/plan`](commands.md): plan first, then let manager mode
execute it. Side questions and workers themselves are unaffected.
