# Sub-agents

Sub-agents let the main agent split separable, parallel, or context-heavy work across clean worker contexts without crowding your main conversation. Each worker is a full tool-using agent with its own plan and context window, returning a structured report when it finishes.

You control sub-agents through two independent choices: **usage** (how readily the main agent delegates) and **model** (which model workers run on). Both can be set globally in **Settings → Agents** or overridden for a single session from the composer's **Agents** control or `/agents`.

## Usage and model policies

Usage and model are independent. You can delegate heavily on the same model to keep context clean, delegate only when practical onto a faster model, or turn delegation off for a single session without changing your model settings.

### Usage (`off`, `auto`, `prefer`)

- **`auto` (default):** practical delegation. The main agent handles small, tightly coupled work directly and delegates when tasks split cleanly, benefit from running in parallel, or would pull large reads and command output into the main context.
- **`prefer`:** lean toward delegating implementation, broad exploration, and separable work to workers while the main session focuses on planning, coordination, and review.
- **`off`:** disable sub-agent delegation.

### Model (`same`, `auto`, or a specific model)

- **`same`:** workers inherit the session's current model. Pcode does not route workers across providers without opt-in.
- **`auto`:** quota-aware selection using your configured worker list in `implementation-routing.json`. When the lead subscription is ahead of pace or near its reserve, pcode routes new workers to an opted-in worker model with more headroom, falling back to `same` when no worker applies or usage data is unavailable.
- **`<model spec>`:** default workers to a specific `provider:model` (such as `anthropic:claude-sonnet-5` or `openai-codex:gpt-5.6-sol`).

An explicit `provider:model` requested in a prompt or delegation still applies unless restricted by `allowed_models`.

## Global and per-session controls

### In Pcode.app

- **Global defaults:** open **Settings → Agents** (`⌘,`) to configure usage, worker model policy (including your opted-in worker list for `model: auto`), concurrency limit, optional worker token budget, and optional `allowed_models` list. Changes write `~/.config/pcode/agents.json` (or `$PCODE_CONFIG_DIR/agents.json`). See [Settings → Agents](app/settings.md#agents).
- **Per-session overrides:** click **Agents** in [the composer](app/composer.md#session-agents-override) to override usage or worker model for the current session only, or reset either back to inheriting your global defaults. Session overrides are saved in `<saved session directory>/agents.json`.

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
❯ /agents model auto
❯ /agents model anthropic:claude-sonnet-5
❯ /agents model inherit
```

- `/agents off|auto|prefer|inherit` sets the session's usage policy, or clears the session override (`inherit`) so it falls back to global defaults.
- `/agents model same|auto|inherit|SPEC` sets the session's worker model policy independently of usage, or clears the session override (`inherit`).
- `/agents status` prints the effective policy for the session (usage, model, concurrency, token budget, and any `allowed_models` list) along with where each value comes from.

## Configuration files (`agents.json`)

Sub-agent policy is stored in JSON so Pcode.app and the CLI share the same settings:

- Global defaults: `~/.config/pcode/agents.json` (or `$PCODE_CONFIG_DIR/agents.json`)
- Per-session overrides: `<saved session directory>/agents.json`

All keys are optional. Missing keys in a session file inherit from global `agents.json`; keys left unset globally preserve existing legacy routing, team, or manager defaults.

```json
{
  "usage": "auto",
  "model": "same",
  "max_concurrent": 10,
  "token_budget": 0,
  "allowed_models": []
}
```

- `usage`: `"off"`, `"auto"`, or `"prefer"`.
- `model`: `"same"`, `"auto"`, or a `provider:model` spec.
- `max_concurrent`: maximum concurrent workers per session (default `10`; `0` means unlimited).
- `token_budget`: optional worker token cap per session (default `0`, unlimited). When reached, the agent stops launching new workers and finishes with what it has.
- `allowed_models`: optional list of exact `provider:model` specs that restricts which models delegated workers may run on. This controls worker model selection only; it does not change what tools, MCP servers, or main-session providers can see.

## Automatic review gates

When a plan step is linked to a delegated worker, pcode automatically applies review gates: the lead reviews the worker's diff and verification before accepting the worker and checking off that plan step. You do not need to enable `/manager` to get review discipline on linked work.

By default, sub-agent runs do not create project-level memory files. Cross-session `.pcode/manager/decisions.md` and `.pcode/manager/lessons.md` files remain part of legacy [`/manager`](manager.md) only.

## Watching, steering, and isolating workers

- **Live visibility:** Pcode.app opens the [Sub-agent Overview](app/agents.md#sub-agent-overview) automatically on delegation. Open [Activity](app/activity.md) (`⌥⌘2`) for the full session history. In the terminal, use `/agents`. Workers can nest up to three levels deep (`w1.1`, `w1.1.1`).
- **Direct steering:** answer a question or send a message from a worker's card without interrupting the parent turn. In the terminal dashboard, press `a` to answer or `m` to message. See [talking to workers](tools.md#talking-to-workers).
- **Worktree isolation:** workers share the session's checkout by default. To give each editing worker its own git worktree and branch so parallel edits never collide, enable `worktree` and `worker_isolation`. See [worker worktrees](tools.md#worker-worktrees) and [parallel agents](guide/parallel.md).

## Compatibility with older workflows

Older commands and configurations continue to work alongside `agents.json`:

- **Legacy `/manager`:** still available if you explicitly want project-level `.pcode/manager/decisions.md` and `.pcode/manager/lessons.md` memory across managed turns. See [Manager mode (legacy)](manager.md).
- **Model teams (`team:NAME`) and `/team`:** remain supported for compatibility if you prefer picking a named lead-plus-worker pair in `/model`. When `agents.json` leaves `model` unset, a team's worker model still applies. See [Advisor and model teams](model-teams.md).
- **Standing model list (`/subagents`):** still lets you register extra models the agent can pick from on its own. See [sub-agents on other models](tools.md#sub-agents-on-other-models).
- **Quota-aware routing (`implementation-routing.json`):** powers `model: "auto"` and continues to work when `agents.json` is unset.
- **`/advisor`:** separate from sub-agents. Keeps a single model driving the session while letting it consult a stronger model on hard decisions without spawning workers. See [Advisor](model-teams.md#advisor).
