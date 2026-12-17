# Advisor and model teams

!!! note "Prefer Sub-agents for worker delegation"
    For controlling when to delegate and which model workers use, use [Sub-agents](subagents.md): a [worker pairing](subagents.md#worker-model-pairings-fable-opus) such as "Fable → Opus" (set from the `⌘L` model picker's **Workers** row in Pcode.app, or `/agents model SPEC --save`) does what a team does without a separate `team:NAME` to pick. **Model teams** remain supported for compatibility (pcode turns each saved team into a pairing for its lead once, the first time it starts after the change), and **`/advisor`** stays the way to keep one model driving while consulting a stronger model only when stuck.

When you want a flagship model's judgment without paying its cost or latency on every file read, test run, and mechanical edit, pcode offers **`/advisor`** (single-session consultation without workers) and compatibility **model teams** (`team:NAME`). Both work across providers (such as Claude with Codex or Antigravity) and with fallback chains (`chain:NAME`).

## Teams vs. advisor

The difference is who drives the session and who decides when the stronger model steps in.

| | Model teams (`team:NAME`) | Advisor (`/advisor`) |
| --- | --- | --- |
| Who drives | Stronger model (lead) | Faster or cheaper model |
| Stronger model's tokens | Spent on planning, delegation, and review each turn | Zero until consulted |
| When escalation happens | Lead plans and delegates up front | Main model realizes it needs help (or you ask it to check) |
| Tools and context | Lead runs tools and checks diffs; workers run in clean contexts | Main model runs tools; advisor only returns advice (no tools) |
| Prompt cache on toggle | Intact (system prompt and tool list stay unchanged) | Resets once on the next turn (tool list changes) |
| Best fit | Multi-step changes where you want strong steering and diff review | Routine turns a cheaper model handles alone with occasional nudges |

You can combine these with [Sub-agents](subagents.md) (for usage/model policy, concurrency, and token budgets), keep extra models on tap with [`/subagents`](tools.md#sub-agents-on-other-models), attach an `/advisor` to a team's lead, or use legacy [Manager mode](manager.md) if you want `.pcode/manager/` memory files.

## Model teams

A model team pairs a **lead** model with a **worker** model under a short name like `team:duo`. Teams remain supported for compatibility if you prefer picking a named lead-plus-worker pair in `/model`; for most workflows, setting a session model and configuring worker policy in [Sub-agents](subagents.md) is more flexible.

### Setting up a team

In **Pcode.app**, open **Settings > Profiles > Model Teams** (`⌘,`), click **Add Team…**, and pick any configured provider or fallback chain (`chain:NAME`) for **Lead** and **Worker**.

From the composer or terminal, use `/team`:

```text
❯ /team add duo anthropic:claude-opus-5-5 openai-codex:gpt-5.6-sol
Saved model team team:duo: anthropic:claude-opus-5-5 -> openai-codex:gpt-5.6-sol.
❯ /team list
❯ /team show duo
❯ /team remove duo
```

Lead and worker can come from different providers (Claude leading Codex or Antigravity, for example), and either side can be a fallback chain (`chain:NAME`) so rate limits roll over automatically. Teams cannot nest inside other teams.

### Picking and switching

Once saved, a team works anywhere you choose a session model:

- In Pcode.app, press `⌘L` (or click the model pill), pick the team row (`lead → worker`), or assign it on a Task Board card.
- In the composer or terminal, run `/model team:duo` or `/team use duo`.
- From the shell, launch with `pcode -m team:duo`.

The composer, titlebar, and `/status` show the active pair (`lead → worker`). Picking a plain model or chain clears the team; `/team off` drops the team while staying on its lead model.

### How a team runs

- The session runs on the lead model. Each turn, pcode appends a short reminder to delegate implementation and broad exploration to workers with self-contained briefs, and to check each worker's diff and focused tests before calling work done (small edits the lead can still make itself).
- General-purpose workers default to the team's worker model unless something earlier in the [worker model order](subagents.md#how-the-worker-model-is-chosen) applies: a session override, a pairing for the lead model, a global worker model, or quota spill. Since saved teams become pairings for their leads, the result is usually the same model either way. An explicit model on a specific worker wins (unless restricted by `allowed_models`); `/side` threads and nested sub-agents are untouched.
- Switching to or from a team (even mid-turn) leaves the system prompt and tool list identical, so your prompt cache stays intact.
- Definitions live in `teams.json` inside your config directory (shared across profiles, like `/chain`s), while picking `team:NAME` sets the default for the current profile only. Sessions record their resolved lead and worker in their manifest so `/resume` and background hosts restore the pair even if the team is later edited or deleted.
- With legacy [Manager mode](manager.md) active on top of a team, the team's worker model takes precedence over `manager_worker_model`.

Teams are for whole sessions only. Anywhere pcode requires a single model (`/btw`, `/side`, `/advisor`, `/subagents`, fallback chains, rate-limit backups, Conductor, or `$MODEL` single-turn overrides), `team:NAME` is refused.

## Advisor

`/advisor` attaches a stronger model that the session's model can consult mid-turn before committing to an approach, when stuck, or before calling complex work done. A common pairing is Opus 5.5 driving with Claude Fable 5.2 advising:

```text
❯ /advisor anthropic:claude-fable-5-2
Advisor: anthropic:claude-fable-5-2 (next turn).
```

- Run `/advisor` alone to open the picker, or `/advisor off` to remove it. Add `--save` (or `pcode config set advisor_model ...`) to save it as your default; `/advisor off --save` clears the default.
- The choice carries across `/new`, `/resume`, and background hosts, and resuming restores whatever advisor (or `off`) that session last used even if your default changed.
- Toggling an advisor applies on the next turn and resets the prompt cache once because the tool list changes.
- Because a faster model may not notice when it is out of its depth, mention it in your prompt ("check with the advisor before you start") when you want a check at a specific point.
- Only the session's main model gets an advisor (not sub-agents or workflow workers). A [`/btw`](side-questions.md) thread sees the same tools to share the prompt cache; it is refused if it calls a separately run advisor, and cannot be blocked from Anthropic's built-in one.

### How advice is produced

- **Anthropic API model advised by a Claude model** (`anthropic:` or `claude:`): uses Anthropic's built-in advisor tool inside the same request (full conversation, billed at the advisor's rates; Fable 5.2 and Mythos 5.2 return encrypted advice pcode cannot display). A 5.2 session only accepts a 5.2 advisor this way; other advisors use the separate request below.
- **Every other pairing** (including `claude:` subscription sessions): runs as a separate request on pcode's login for that model, seeing only the question and context the main model sends it.

`/advisor` validates the model before changing anything (refusing unknown or unauthenticated providers, `team:NAME`, or unlisted Claude names). A value set via `pcode config set advisor_model` is checked at turn time, so logging out omits a separately run advisor instead of failing the turn.
