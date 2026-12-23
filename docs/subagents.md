# Sub-agents

Sub-agents let the main agent split separable, parallel, or context-heavy work across clean worker contexts without crowding your main conversation. Each worker is a full tool-using agent with its own plan and context window, returning a structured report when it finishes.

You control sub-agents through two independent choices: **usage** (how readily the main agent delegates) and **model** (which model workers run on). The usual way to pick the worker model is a **pairing**: "when my lead is Fable, workers use Opus". Usage can be set globally in **Settings → Agents** or overridden for a single session with `/agents`.

## Usage and model policies

Usage and model are independent. You can delegate heavily on the same model to keep context clean, delegate only when practical onto a faster model, or turn delegation off for a single session without changing your model settings.

### Usage (`off`, `auto`, `prefer`)

- **`auto` (default):** practical delegation. The main agent handles small, tightly coupled work directly and delegates when tasks split cleanly, benefit from running in parallel, or would pull large reads and command output into the main context.
- **`prefer`:** lean toward delegating implementation, broad exploration, and separable work to workers while the main session focuses on planning, coordination, and review.
- **`off`:** disable sub-agent delegation.

### Worker model pairings ("Fable → Opus")

A pairing ties a worker model to the lead model you're running. With one subscription you might lead with your strongest model and hand the implementation to a cheaper one in the same plan:

```text
❯ /model claude:claude-fable-5-2
❯ /agents model claude:claude-opus-5-5 --save
Saved pairing: when the lead is claude:claude-fable-5-2, workers use claude:claude-opus-5-5.
```

From then on, every session led by Fable sends its workers to Opus, while sessions on other models keep their own pairing (or the session's own model). Pairings are global, so they follow you into new sessions, the CLI, and Pcode.app alike.

- **Pcode.app:** open the model picker (`⌘L`) and pick the current lead's worker on the **Workers** tab. The model pill in the composer then shows `Lead → Worker`.
- **CLI and composer:** `/agents model SPEC --save` pairs `SPEC` with the current lead; `/agents model same --save` removes the pairing (and pins the lead to itself if another provider's pairing for the same model would still apply). `--save` also clears this session's `/agents model` override so the pairing takes effect. A bare model name (`claude-opus-5-5`) takes the session's provider when that provider lists it.
- A pairing matches the lead's exact `provider:model`. If none matches exactly, a pairing for the same model name under another provider or account still applies, so a pairing saved on `claude:` also covers `anthropic:`.
- **Worker effort:** a lead can also pin the thinking effort its workers run at (Low, Medium, High, Extra high), set from the `⌘L` **Workers** tab or **Settings → Agents**. Without one, workers use their model's own `/effort`. The effort belongs to the lead and stays with it if you pair it with another model. It applies only while workers run on the paired model (or on the lead, for Same as lead), so a different model passed explicitly for a second opinion keeps its own effort. Chains are skipped, since each member has its own. `/agents status` shows it.

### How the worker model is chosen

When the lead delegates without naming a model, pcode picks the first of these that applies:

1. **This session's override** (`/agents model SPEC` or `same`).
2. **The pairing for the current lead.** A pairing back to the lead itself means "same as lead".
3. **A global worker model** (a `provider:model` set as `model` in global `agents.json`), or an explicit global `same`, which keeps workers on the session's model.
4. Otherwise (global `model` unset or `auto`): **quota spill** if you turned it on and it applies right now, then a legacy [model team](model-teams.md#model-teams)'s worker, then [`manager_worker_model`](manager.md), and finally the session's own model.

A model the lead names on a delegation always wins, subject to `allowed_models`. When the lead sends a finished worker a follow-up without naming a model, the worker stays on the model it was already using, even if the session's model or these settings have changed since. `/agents status` shows which step decided and why.

### Quota spill (optional)

Quota spill is for when a plan runs hot. Turn it on in Pcode.app under **Settings → Agents → Advanced** ("When a plan runs hot, send workers to…") and pick the worker models you're willing to spill onto. While the lead subscription is ahead of pace or near its reserve, new workers go to an opted-in model with more headroom; otherwise they stay put. Spill only kicks in when nothing above it chose a worker, so a pairing or a session override is never overridden by spill.

The old "manual" routing mode, which pinned every worker to one model for a while, is gone: a pairing does the same job permanently and per lead. An old routing file set to manual now simply reads as off.

## Global and per-session controls

### In Pcode.app

- **Global defaults:** open **Settings → Agents** (`⌘,`) to configure usage, worker pairings, the optional quota spill, concurrency limit, optional worker token budget, and optional `allowed_models` list. Changes write `~/.config/pcode/agents.json` (or `$PCODE_CONFIG_DIR/agents.json`). See [Settings → Agents](app/settings.md#agents).
- **Per-session overrides:** use `/agents` subcommands (below) to override usage or worker model for the current session only, or `inherit` to fall back to your global defaults. Session overrides are saved in `<saved session directory>/agents.json`.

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
❯ /agents model same --save
❯ /agents model inherit
```

- `/agents off|auto|prefer|inherit` sets the session's usage policy, or clears the session override (`inherit`) so it falls back to global defaults.
- `/agents model same|inherit|SPEC` sets this session's worker model independently of usage, or clears the session override (`inherit`).
- `/agents model SPEC --save` saves `SPEC` as the pairing for the current lead (and clears this session's override so the pairing takes effect); `/agents model same --save` removes it. A session running a `team:NAME` can't save a pairing; switch `/model` to the lead model first.
- `/agents status` prints the effective policy for the session (usage, the pairing for this lead, the effective worker model and why, concurrency, token budget, and any `allowed_models` list) along with where each value comes from.

## Configuration files (`agents.json`)

Sub-agent policy is stored in JSON so Pcode.app and the CLI share the same settings:

- Global defaults: `~/.config/pcode/agents.json` (or `$PCODE_CONFIG_DIR/agents.json`)
- Per-session overrides: `<saved session directory>/agents.json`

All keys are optional. Missing keys in a session file inherit from global `agents.json`.

```json
{
  "usage": "auto",
  "workers": {
    "claude:claude-fable-5-2": "claude:claude-opus-5-5"
  },
  "worker_efforts": {
    "claude:claude-fable-5-2": "low"
  },
  "max_concurrent": 10,
  "token_budget": 0,
  "allowed_models": []
}
```

- `usage`: `"off"`, `"auto"`, or `"prefer"`.
- `model`: unset (the default), `"same"`, or a `provider:model` spec. `same` means "workers use this session's model": in a session file it beats any pairing, and globally it applies to leads without a pairing and skips quota spill and the legacy defaults. Leave it unset globally to let quota spill and the legacy defaults decide. `"auto"` is still accepted from older files and means the same as unset; `/agents model auto` clears the session override like `inherit`.
- `workers`: pairings from lead model to worker model, each an exact `provider:model` (or `chain:NAME`). Global file only; a `workers` key in a session file is ignored, and a malformed entry is skipped rather than blocking delegation.
- `worker_efforts`: the effort each lead's workers run at (`"low"`, `"medium"`, `"high"`, or `"xhigh"`), matched to the lead the same way as `workers` and applied only while workers run on the paired model (never a chain). `"default"` means the worker model's own effort and stops another provider's entry for the same model from applying. Global file only.
- `max_concurrent`: maximum concurrent workers per session (default `10`; `0` means unlimited).
- `token_budget`: optional worker token cap per session (default `0`, unlimited). When reached, the agent stops launching new workers and finishes with what it has.
- `allowed_models`: optional list of exact `provider:model` specs that restricts which models delegated workers may run on. This controls worker model selection only; it does not change what tools, MCP servers, or main-session providers can see.

## Automatic review gates

When a plan step is linked to a delegated worker, pcode automatically applies review gates: the lead reviews the worker's diff and verification before accepting the worker and checking off that plan step. You do not need to enable `/manager` to get review discipline on linked work.

By default, sub-agent runs do not create project-level memory files. Cross-session `.pcode/manager/decisions.md` and `.pcode/manager/lessons.md` files remain part of legacy [`/manager`](manager.md) only.

## Watching, steering, and isolating workers

- **Live visibility:** In Pcode.app, click the agent count above the editor to open the [Sub-agent Overview](app/agents.md#sub-agent-overview). Open [Activity](app/activity.md) (`⌥⌘2`) for the full session history. In the terminal, use `/agents`. Workers can nest up to three levels deep (`w1.1`, `w1.1.1`).
- **Direct steering:** answer a question or send a message from a worker's card without interrupting the parent turn. In the terminal dashboard, press `a` to answer or `m` to message. See [talking to workers](tools.md#talking-to-workers).
- **Worktree isolation:** workers share the session's checkout by default. To give each editing worker its own git worktree and branch so parallel edits never collide, enable `worktree` and `worker_isolation`. See [worker worktrees](tools.md#worker-worktrees) and [parallel agents](guide/parallel.md).

## Compatibility with older workflows

Older commands and configurations continue to work alongside `agents.json`:

- **Legacy `/manager`:** still available if you explicitly want project-level `.pcode/manager/decisions.md` and `.pcode/manager/lessons.md` memory across managed turns. See [Manager mode (legacy)](manager.md).
- **Model teams (`team:NAME`) and `/team`:** still work. The first time pcode starts after this change, each saved team's lead and worker become a pairing (unless that lead already had one), so the same split applies even when you pick the lead model directly. See [Advisor and model teams](model-teams.md).
- **Standing model list (`/subagents`):** still lets you register extra models the agent can pick from on its own. See [sub-agents on other models](tools.md#sub-agents-on-other-models).
- **Quota spill (`implementation-routing.json`):** no longer a `model` setting; it's the optional spill toggle described above.
- **`/advisor`:** separate from sub-agents. Keeps a single model driving the session while letting it consult a stronger model on hard decisions without spawning workers. See [Advisor](model-teams.md#advisor).
