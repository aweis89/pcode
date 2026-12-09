# Model teams and advisor

You often want a stronger model's judgment without paying its cost or waiting on its latency for every file read, test run, and mechanical edit. pcode gives you two ways to pair a stronger model with a faster or cheaper one inside a single session: **model teams** (`team:NAME`) and **advisor** (`/advisor`).

## Teams vs. advisor

The difference comes down to who drives the session and who decides when the stronger model gets involved.

| | Model teams (`team:NAME`) | Advisor (`/advisor`) |
| --- | --- | --- |
| Who drives the session | The stronger model (lead) | The faster or cheaper model |
| Stronger model's tokens | Spent on planning, delegation, and review each turn | Zero until consulted |
| Who decides when to escalate | The lead plans and delegates up front | The main model has to realize it needs help (or you ask it to check) |
| Tools and context | Lead runs tools and checks diffs; workers run tools in their own clean contexts | Main model runs tools; advisor only gives advice (no tools) |
| Prompt cache on toggle | Intact (system prompt and tool list stay the same) | Resets once on the next turn (tool list changes) |
| Good fit for | Multi-step changes where you want the stronger model steering architecture and verifying results | Routine work where a cheaper model handles most turns on its own and only occasionally needs a nudge |

With **`/advisor`**, the cheaper model runs the whole session and only calls the stronger model when it hits a hard choice or gets stuck. If a turn never needs help, the stronger model spends no tokens at all. The catch is that the weaker model has to notice when it is out of its depth, or you have to tell it in your prompt ("check with the advisor before you start").

With a **model team**, the stronger model stays in charge from the start. It plans the work, writes self-contained briefs for workers running on the cheaper model, and reads their diffs and test results before reporting done. You pay lead tokens for orchestration and verification, while heavy exploration and implementation run on the worker model in fresh contexts that do not bloat the main conversation.

You can combine these with other workflows too. Turning on [Manager mode](manager.md) on top of a model team adds strict diff-review gates and a worker token budget, and you can even set an `/advisor` alongside a team's lead (though a team itself cannot be chosen as an advisor).

## Model teams

A model team pairs a **lead** model with a **worker** model under a short name like `team:duo`.

### Setting up a team

In **Pcode.app**, open **Settings > Profiles > Model Teams** (`⌘,`) and click **Add Team…**. Give the team a name (letters, digits, hyphens, or underscores) and pick a **Lead** and a **Worker** from any configured provider or fallback chain (`chain:NAME`). Use the pencil button to edit a team's models or `×` to remove it.

From the composer or terminal, use `/team`:

```text
❯ /team add duo anthropic:claude-opus-5-5 openai:gpt-5.4
Saved model team team:duo: anthropic:claude-opus-5-5 -> openai:gpt-5.4.
❯ /team list
❯ /team show duo
❯ /team remove duo
```

Lead and worker can come from different providers, such as Claude leading Codex or Antigravity, or either side can be a fallback chain (`chain:NAME`) so rate limits roll over automatically. Teams cannot nest inside other teams.

### Picking and switching

Once saved, a team appears anywhere you choose a session model:

- In Pcode.app, press `⌘L` (or click the model pill in the composer) and pick the team row (`Team · duo`, with `lead → worker` underneath), or type `team:duo` directly. You can also pick a team on a Task Board card.
- In the composer or terminal, run `/model team:duo` or `/team use duo`.
- From the shell, launch with `pcode -m team:duo`.

While a team is active, the Pcode.app composer and titlebar show the pair (`lead → worker`), and `/status` lists both models. Switching to a plain model or a fallback chain clears the team. Run `/team off` to drop the team while staying on its lead model.

### How a team runs

- The session runs on the lead model. Once per user turn, pcode appends a short reminder telling the lead it is steering the team, to delegate implementation and broad exploration to workers with self-contained briefs, and to check each worker's diff and focused tests before calling it done. Small edits the lead can still make itself.
- Every `delegate_task` call for a worker with no explicit `model` uses the team's worker model instead of the lead. If you (or the lead) name another model for a specific worker, that explicit model wins. Side threads (`/side`, `/btw`) and nested sub-agents are untouched.
- Switching to or from a team, even mid-turn, does not change the system prompt or tool list, so your prompt cache prefix stays intact.
- Team definitions live in `teams.json` inside your pcode config directory and are shared across profiles (like `/chain`s). Picking `team:NAME` saves `team` as the default for the current profile only.
- Each session records its resolved lead and worker in its manifest, so `/resume` and background hosts restore the pair even if you later edit or delete the team.
- If you turn on [Manager mode](manager.md) while a team is active, the team's worker model takes precedence over `manager_worker_model`, while manager mode still enforces its review gates and `manager_token_budget`.

Teams are only for whole sessions. Anywhere pcode needs a single model (`/btw` and `/side`, `/advisor`, `/subagents`, fallback chains, rate-limit backups, Conductor, or `$MODEL` single-turn overrides), `team:NAME` is refused.

## Advisor

An advisor is a stronger model the session's model can consult mid-turn before committing to an approach, when it is stuck, or before calling complex work done. Most of the work stays on the cheaper, faster model, and the advisor only runs when asked. A common pairing is Opus 5.5 doing the work with Claude Fable 5.2 advising:

```text
❯ /advisor anthropic:claude-fable-5-2
Advisor: anthropic:claude-fable-5-2 (next turn).
```

- `/advisor` alone opens the model picker. `/advisor off` removes the advisor.
- The choice carries across `/new` and `/resume`, and the session remembers it, so resuming that session later (or moving it into a background host) brings it back. Resuming a session that picked its own advisor, or turned it off, restores that session's choice even if your saved default changed since.
- Add `--save` to make it the default for future launches (`/advisor anthropic:claude-fable-5-2 --save`), or set it from the shell with `pcode config set advisor_model anthropic:claude-fable-5-2`. `/advisor off --save` clears the default.
- Changes apply from the next turn. Adding or removing an advisor changes the model's tool list, so that turn starts without the prompt cache.
- The main model decides when to consult. Because a smaller or faster model may not always recognize when it needs help, mention it in your prompt ("check with the advisor before you start" or "have the advisor review the plan") when you want a check at a specific point.
- `/status` shows the advisor while one is set. Only the session's own model gets one; sub-agents and workflow workers do not. A [`/btw`](side-questions.md) side question sees the same tools so it can share the prompt cache, is refused if it calls a separately run advisor, and cannot be stopped from using Anthropic's built-in one.

### How advice is produced

- **Anthropic API model advised by a Claude model** (`anthropic:` or `claude:` name): Anthropic's built-in advisor tool runs inside the same request. The advisor reads the full conversation and is billed at its own rates. Newer advisors, Fable 5.2 among them, return encrypted advice so pcode cannot display the text. A Fable 5.2 or Mythos 5.2 session only accepts a 5.2 advisor this way; other advisors use the separate request below.
- **Every other pairing**, including a Claude Code (`claude:`) session: the advisor runs as a separate request on pcode's own login for that model, the way a [`/btw` question on another model](side-questions.md#choosing-the-model) does. It sees only the question and context the session's model sends it, not the full conversation.

`/advisor` refuses a model pcode cannot use (an unknown provider, a provider you are not signed in to, a `team:NAME`, or a Claude name missing from the `/model` catalog) before changing anything. `pcode config set advisor_model` saves the name without checking it, and a separately run advisor is looked up again each turn so a `/logout` omits it instead of failing the turn.

## How they fit with `/subagents` and Manager mode

All four tools let you mix models or split work inside a single session, at different levels of structure:

| Tool | What it gives you |
| --- | --- |
| [Advisor](#advisor) (`/advisor`) | Cheaper model leads; consults a stronger model only when it asks (zero tokens otherwise, no tools for the advisor) |
| [Model teams](#model-teams) (`team:NAME`) | Stronger model leads and checks diffs; delegated workers default to a faster/cheaper model |
| [`/subagents`](tools.md#sub-agents-on-other-models) | Keeps one session model, and gives it a standing list of extra models to pick from on demand |
| [Manager mode](manager.md) (`/manager`) | Turns the main agent into a strict coordinator with diff-review gates, `decisions.md`/`lessons.md`, and a worker token budget (works standalone or on top of a team) |
