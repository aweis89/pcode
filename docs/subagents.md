# Sub-agents

Sub-agents let the main agent split separable, parallel, or context-heavy work across clean worker contexts without crowding your main conversation. Each worker is a full tool-using agent with its own plan and context window, returning a structured report when it finishes.

You control sub-agents through two independent choices: **usage** (how readily the main agent delegates) and **workers** (which model they run on, and how hard it thinks). Both belong to the session you set them in, and new sessions start with your defaults from **Settings → Agents**.

## Usage and model policies

Usage and model are independent. You can delegate heavily on the same model to keep context clean, delegate only when practical onto a faster model, or turn delegation off for a single session without changing your model settings.

### Usage (`off`, `auto`, `prefer`)

- **`auto` (default):** practical delegation. The main agent handles small, tightly coupled work directly and delegates when tasks split cleanly, benefit from running in parallel, or would pull large reads and command output into the main context.
- **`prefer`:** lean toward delegating implementation, broad exploration, and separable work to workers while the main session focuses on planning, coordination, and review.
- **`off`:** disable sub-agent delegation.

### Worker model

Every session has a **lead** (the model you talk to) and **workers**. Workers are either **Same as lead**, so they follow the session's model when you switch it, or fixed to a model of their own. With one subscription you might lead with your strongest model and hand the implementation to a cheaper one in the same plan:

```text
❯ /model claude:claude-fable-5-2
❯ /agents model claude:claude-opus-5-5
```

This session's workers now run on Opus, whatever model leads it. Other sessions don't change.

- **Pcode.app:** open the model picker (`⌘L`), switch to **Workers** with `Tab`, and pick. The model pill then shows `Lead → Worker`. See [the composer](app/composer.md#lead-and-workers).
- **CLI and composer:** `/agents model SPEC`, or `/agents model same` to follow the lead again. A bare model name (`claude-opus-5-5`) takes the session's provider when that provider lists it.
- **Effort:** `/agents effort low|medium|high|xhigh` sets how hard workers think, and `default` leaves it to the worker model's own `/effort`. Picking another worker model resets it. It doesn't apply to a chain, since each member has its own.

To start new sessions the same way, add `--save` (`/agents model SPEC --save`), click **Use for New Sessions** in the picker, or set the default in **Settings → Agents**. Sessions that already exist keep the workers they have.

### How the worker model is chosen

When the lead delegates, pcode picks the first of these that applies:

1. **The session's worker model**, when it's fixed.
2. **Quota spill**, when workers are Same as lead, you turned spill on, and it applies right now.
3. **The session's own model.**

In a session running a [model team](model-teams.md#model-teams), the team's worker takes the place of the session's own model.

The lead is told to name a different model for a delegation only when you ask for one ("have Neon review this"). To limit which models it can use at all, set `allowed_models`. If the model workers get by default isn't on that list, pcode refuses to start one on it and tells the lead to name a model that is. When the lead sends a finished worker a follow-up without naming a model, the worker stays on the model it was already using. `/agents status` shows which step decided and why.

### Quota spill (optional)

Quota spill is for when a plan runs hot. Turn it on in Pcode.app under **Settings → Agents → Advanced** ("When a plan runs hot, send workers to…") and pick the worker models you're willing to spill onto. While the lead subscription is ahead of pace or near its reserve, new workers go to an opted-in model with more headroom; otherwise they stay put. Spill only moves workers that are Same as lead, never ones you fixed to a model. For a ChatGPT lead, spill applies when live meters are available via a matching `codex login`; otherwise ChatGPT workers don't spill.

## Global and per-session controls

### In Pcode.app

- **Global defaults:** open **Settings → Agents** (`⌘,`) to configure usage, the default workers, the optional quota spill, concurrency limit, optional worker token budget, and optional `allowed_models` list. Changes write `~/.config/pcode/agents.json` (or `$PCODE_CONFIG_DIR/agents.json`). See [Settings → Agents](app/settings.md#agents).
- **One session:** pick its workers with `⌘L` → **Workers**, or use the `/agents` subcommands below. They're saved in `<saved session directory>/agents.json`.

### In the CLI and composer (`/agents`)

Bare `/agents` opens the [Sub-agent Overview](app/agents.md#sub-agent-overview) for the session's most recent team in Pcode.app, or the live worker dashboard in the terminal.

Use `/agents` subcommands to inspect or override policy for the current session:

```text
❯ /agents status
❯ /agents prefer
❯ /agents off
❯ /agents auto
❯ /agents inherit
❯ /agents model same
❯ /agents model anthropic:claude-sonnet-5
❯ /agents model anthropic:claude-sonnet-5 --save
❯ /agents effort low
```

- `/agents off|auto|prefer|inherit` sets the session's usage policy, or clears the session override (`inherit`) so it falls back to global defaults.
- `/agents model same|SPEC` sets this session's workers, and `/agents model inherit` goes back to what new sessions use now.
- `/agents effort low|medium|high|xhigh|default` sets how hard they think.
- Add `--save` to `model` or `effort` to also make it the default for new sessions. With no value, `/agents model --save` saves the workers this session has now.
- `/agents status` prints the effective policy for the session (usage, the worker model and why, concurrency, token budget, and any `allowed_models` list) along with where each value comes from.

## Configuration files (`agents.json`)

Sub-agent policy is stored in JSON so Pcode.app and the CLI share the same settings:

- Global defaults: `~/.config/pcode/agents.json` (or `$PCODE_CONFIG_DIR/agents.json`)
- Per-session overrides: `<saved session directory>/agents.json`

All keys are optional. Missing keys in a session file inherit from global `agents.json`.

```json
{
  "usage": "auto",
  "model": "claude:claude-opus-5-5",
  "worker_effort": "low",
  "max_concurrent": 10,
  "token_budget": 0,
  "allowed_models": []
}
```

- `usage`: `"off"`, `"auto"`, or `"prefer"`.
- `model`: `"same"` (the default) or a `provider:model` or `chain:NAME` spec. A new session copies the global `model` and `worker_effort` into its own file, so changing the default later doesn't affect it. `"auto"` from older files means `"same"`.
- `worker_effort`: `"low"`, `"medium"`, `"high"`, `"xhigh"`, or `"default"` for the worker model's own effort.
- `max_concurrent`: maximum concurrent workers per session (default `10`; `0` means unlimited).
- `token_budget`: optional worker token cap per session (default `0`, unlimited). When reached, the agent stops launching new workers and finishes with what it has.
- `allowed_models`: optional list of exact `provider:model` specs that restricts which models delegated workers may run on. This controls worker model selection only; it does not change what tools, MCP servers, or main-session providers can see.

## Automatic review gates

When a plan step is linked to a delegated worker, pcode automatically applies review gates: the lead reviews the worker's diff and verification before accepting the worker and checking off that plan step. You do not need to enable `/manager` to get review discipline on linked work.

By default, sub-agent runs do not create project-level memory files. Cross-session `.pcode/manager/decisions.md` and `.pcode/manager/lessons.md` files remain part of legacy [`/manager`](manager.md) only.

## Watching, steering, and isolating workers

- **Live visibility:** In Pcode.app, use `/agents` to open the [Sub-agent Overview](app/agents.md#sub-agent-overview). Open [Activity](app/activity.md) (`⌥⌘2`) for the full session history. In the terminal, use `/agents`. Workers can nest up to three levels deep (`w1.1`, `w1.1.1`).
- **Direct steering:** answer a question or send a message from a worker's card without interrupting the parent turn. In the terminal dashboard, press `a` to answer or `m` to message. See [talking to workers](tools.md#talking-to-workers).
- **Worktree isolation:** workers share the session's checkout by default. To give each editing worker its own git worktree and branch so parallel edits never collide, enable `worktree` and `worker_isolation`. See [worker worktrees](tools.md#worker-worktrees) and [parallel agents](guide/parallel.md).

## Compatibility with older workflows

Older commands and configurations continue to work alongside `agents.json`:

- **Legacy `/manager`:** still available if you explicitly want project-level `.pcode/manager/decisions.md` and `.pcode/manager/lessons.md` memory across managed turns. See [Manager mode (legacy)](manager.md).
- **Model teams (`team:NAME`) and `/team`:** still work. See [Advisor and model teams](model-teams.md).
- **Worker pairings (`workers`, `worker_efforts`):** older versions kept a worker model for each lead. The one for your default model became your default workers; the others no longer apply.
- **Standing model list (`/subagents`):** still lets you register extra models the agent can pick from on its own. See [sub-agents on other models](tools.md#sub-agents-on-other-models).
- **Quota spill (`implementation-routing.json`):** no longer a `model` setting; it's the optional spill toggle described above.
- **`/advisor`:** separate from sub-agents. Keeps a single model driving the session while letting it consult a stronger model on hard decisions without spawning workers. See [Advisor](model-teams.md#advisor).
