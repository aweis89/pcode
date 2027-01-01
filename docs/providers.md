# Providers and models

pcode connects to personal subscriptions (Claude, Antigravity/Gemini,
ChatGPT/Codex, and Grok Build) alongside 25+ API providers in one session. You can switch models
mid-turn without losing history, override a single prompt inline, roll over
automatically on rate limits with fallback chains, and delegate workers across
providers in any direction.

## Authentication

For `openai-codex:` models, run `/login openai-codex` and choose **Continue with ChatGPT**.
The browser opens a local consent page and then OpenAI's sign-in flow. Eligible requests
use your ChatGPT plan or credits through the [Responses API](https://developers.openai.com/siwc/token-sharing-open-source/models-and-inference).
Manage usage in ChatGPT settings (or sign into the same account with `codex login`
for live `/usage` meters). No Codex CLI or `OPENAI_API_KEY` is needed to run models.

**Upgrading?** Sign in again on each host and profile. Existing model names still work
if your account offers them. pcode ignores old `codex-credentials.json` files and the
Codex CLI's login. You can remove the old pcode files after signing in.

- The default login is `chatgpt-credentials.json` under `$PCODE_CONFIG_DIR` or
  `$XDG_CONFIG_HOME/pcode` (usually `~/.config/pcode`). `PCODE_CODEX_CREDENTIALS_FILE`
  overrides that path. Keep it private and local. `/logout openai-codex` removes the
  tokens and requests revocation.
- To put another account or workspace in the same login, run `/login openai-codex` again
  and choose **Use a different account** on the page that opens.
- To keep several, use `/login openai-codex@work`, then select
  `openai-codex@work:MODEL`. ChatGPT accounts never rotate. Wildcard selection is
  disabled and fallback chains skip other ChatGPT accounts after the first.
- For a machine of yours without a browser, run `pcode env login NAME openai-codex` on the
  one with it ([remote environments](guide/remote.md)). On a plain SSH connection,
  `/login openai-codex` prints the `ssh -L` command to run first.
- Use only your own runtime, including for remote hosts. Only authorize scheduled
  or background tasks you want charged to your plan. Don't share the runtime or
  use one person's plan for other people's requests.

For API providers, export the provider's key (`OPENAI_API_KEY`,
`ANTHROPIC_API_KEY`, etc.), add it in **Settings > Providers** in
[Pcode.app](app/settings.md#providers-connect-a-model), or save named profiles with
`/login PROVIDER@PROFILE`. Use exact model IDs; pcode does not remap aliases.
Every provider below works out of the box except `claude:` (needs the
[`claude` extra](#claude-code-provider)), `antigravity:` (needs the
[`agy` CLI](#antigravity-provider)), and `grok:` (needs the
[`grok` CLI](#grok-build-provider)).

## Supported providers

Any `provider:model-id` string Pydantic AI accepts works with `--model` and
`/model`. The picker lists a provider whenever its credential file or env var
below exists (it never reads values or makes network calls when opening).
"Catalog" says whether the picker suggests model IDs or expects typed IDs.

| Prefix | Enabled by | Catalog |
| --- | --- | --- |
| `anthropic` | `ANTHROPIC_API_KEY` | yes |
| `openai-codex` | Sign in with ChatGPT | yes (account catalog when available) |
| `openai`, `openai-chat`, `openai-responses` | `OPENAI_API_KEY` | yes |
| `claude` | Claude Code config (`~/.claude`, `~/.claude.json`, or `CLAUDE_CONFIG_DIR`), `claude` on `PATH`, or `PCODE_CLAUDE_AUTH=cli` | yes (Anthropic IDs) |
| `antigravity` | `agy` CLI on `PATH` (sign in with `/login antigravity`) | yes (models offered by your Google AI Pro/Ultra subscription) |
| `grok` | `grok` CLI on `PATH` (sign in with `/login grok`) | yes (models your Grok Build account offers) |
| `google` | `GOOGLE_API_KEY` or `GEMINI_API_KEY` | yes |
| `google-cloud` | `GOOGLE_CLOUD_PROJECT` or `GOOGLE_APPLICATION_CREDENTIALS` | yes |
| `bedrock` | `AWS_BEARER_TOKEN_BEDROCK`, `AWS_ACCESS_KEY_ID`, or `AWS_PROFILE` | yes |
| `bedrock-mantle` | `AWS_BEARER_TOKEN_BEDROCK` | yes |
| `groq` | `GROQ_API_KEY` | yes |
| `xai` | `XAI_API_KEY` | yes |
| `deepseek` | `DEEPSEEK_API_KEY` | yes |
| `cerebras` | `CEREBRAS_API_KEY` | yes |
| `crusoe` | `CRUSOE_API_KEY` | yes |
| `moonshotai` | `MOONSHOTAI_API_KEY` | yes |
| `heroku` | `HEROKU_INFERENCE_KEY` | yes |
| `snowflake` | `SNOWFLAKE_TOKEN` and `SNOWFLAKE_ACCOUNT` | yes |
| `zai` | `ZAI_API_KEY` | yes |
| `azure` | `AZURE_OPENAI_API_KEY` and `AZURE_OPENAI_ENDPOINT` | typed IDs |
| `github-copilot` | `GITHUB_COPILOT_API_KEY` (or `_TOKEN`/`COPILOT_GITHUB_TOKEN`) and `GITHUB_COPILOT_BASE_URL` (or `_API_BASE`/`COPILOT_API_URL`) | typed IDs |
| `openrouter` | `OPENROUTER_API_KEY` | typed IDs |
| `vercel` | `VERCEL_AI_GATEWAY_API_KEY` or `VERCEL_OIDC_TOKEN` | typed IDs |
| `fireworks` | `FIREWORKS_API_KEY` | typed IDs |
| `together` | `TOGETHER_API_KEY` | typed IDs |
| `nebius` | `NEBIUS_API_KEY` | typed IDs |
| `ovhcloud` | `OVHCLOUD_API_KEY` | typed IDs |
| `alibaba` | `ALIBABA_API_KEY` or `DASHSCOPE_API_KEY` | typed IDs |
| `sambanova` | `SAMBANOVA_API_KEY` | typed IDs |
| `ollama` | `OLLAMA_BASE_URL` | typed IDs |
| `vllm` | `VLLM_BASE_URL` | typed IDs |

The catalog is Pydantic AI's static list, not your account's entitlement list.
Older or preview IDs not listed (such as Gemini 2.5) still work when typed in
full, and other Pydantic AI providers (`mistral`, `cohere`, `huggingface`,
`litellm`) work from `--model` once their extra is installed. Gemini models
before 3 search the web through pcode's own tools, since they cannot mix Google
Search with tool calls.

## Switching models, mid-turn and inline

Open the model picker anytime with `/model` (`Ctrl+L` in the terminal, `⌘L` in
Pcode.app) to select any configured provider, fallback chain (`chain:NAME`), or
model team (`team:NAME`), or type any `provider:model-id` directly. In Pcode.app the
same card sets the model's [reasoning effort](#reasoning-effort).

- Switching continues the current conversation: history, plan, tool panel,
  diffs, usage totals, and your draft all stay intact, and the session records
  the new model for `/resume`. Use `/new` to start fresh.
- Switching works mid-turn. Like steering, the change lands on the running
  turn's very next request: the request in flight finishes on the old model and
  the rest of the turn uses the new one (`/effort` works the same way). Cancel
  with `Ctrl+C` if you want to switch immediately.
- Override a single turn inline with `$provider:model` (optionally `+effort`,
  as in `review this diff $openai-codex:gpt-5.6-sol+high`) or a bare `+effort`
  word anywhere in your prompt. That turn runs on the override and the next
  prompt returns to the session's model.
- `/model` and `/effort` change this session only. Add `--save` to start new
  sessions that way too (`/model --save` saves what the session uses now); effort
  is saved per model. The first model you pick becomes the default by itself.
  `-m`/`--model` and `--continue` never change saved defaults;
  `pcode config unset KEY` resets a default.

## Auto: pick by remaining budget

With two or more subscriptions signed in (Claude Code, OpenAI Codex, Antigravity,
Grok Build), the model picker starts with **Auto**. It chooses a model from the one
with room left, so a session doesn't start on a plan that is about to run out:

```text
❯ /model auto
Auto picked antigravity:gemini-4-neon. Antigravity: 70% left (weekly); passed over
claude-opus-5-6 (8% left (5h), resets in 2h 10m). This session only.
```

Auto goes down its list and takes the first model whose plan has at least 20% left in
every limit (5-hour, weekly, monthly). If none does, it takes the one with the most left.

- **It picks once per conversation**: when you choose it, when a session starts on it,
  and again on `/new`. It never moves a conversation midway, which would throw away the
  prompt cache. Choose Auto again to have it check now. If a plan still runs out mid-session,
  your [backups](#fallback-chains-sub-agents-and-advisor) take over.
- **It shows its work.** The transcript says what it picked and what it passed over, and the
  model reads `Auto · …` for as long as Auto is choosing. `/auto` lists each
  model with what its plan has left, and marks the next pick.
- **Any other pick overrides it, here only.** Choose a model from the picker, or run
  `/auto off` to keep the current one. New sessions still start on Auto if that is your default.
- **Make it the default** with `/model auto --save`, or **Use for New Sessions** in
  Pcode.app's picker. Saving another model turns it off.

By default your saved model comes first, then one model from each of your other
subscriptions. Set your own order, best first:

```text
❯ /auto order claude:claude-opus-latest openai-codex:gpt-6.2-sol
❯ /auto order default
```

Antigravity and Grok Build run their own agent loop without some of pcode's tools, so leave
them out of the order if you only want them on request. Usage is read for each provider's
default account, at most every five minutes; a plan that can't be read is only used when
the others are empty. For ChatGPT, Auto uses live limits when a matching `codex login` is
available; without one, Auto counts ChatGPT as having room until it refuses a request, then
passes it over for an hour. An API-key model in the order counts as always having room.

## Fallback chains, sub-agents, and advisor

**Fallback chains (`chain:NAME`)** let a session roll over automatically when a
provider hits a rate limit or quota wall:

```text
❯ /chain add primary claude:claude-opus-5-5 openai-codex:gpt-5.6-sol antigravity:gemini-4-neon
❯ /model chain:primary
```

Use a chain anywhere you pick a model (`/model chain:NAME`, `-m chain:NAME`,
`$chain:NAME`, or in a legacy model team).
You can also set profile-wide **Rate-Limit Backups** with
`/chain backup set MODEL1 MODEL2 ...` or in Pcode.app under
**Settings > Profiles** ([details](app/settings.md)).

If the next model has a smaller context window, sessions compact to fit it
[before your plan runs out](context.md#context-compaction), so the switch doesn't cost
them their earlier work.

**Sub-agents and `/advisor`** combine models inside a single session in two
different ways:

- [Sub-agents](subagents.md) let you configure delegation usage (`off`, `auto`,
  `prefer`) and worker model independently: pick a session's workers with `⌘L` → **Workers** or
  `/agents model SPEC`, and the default for new sessions in **Settings → Agents**. Pcode does not route workers across providers without opt-in.
- [`/advisor`](model-teams.md#advisor) keeps one model driving and lets it
  consult a stronger model only when stuck (zero advisor tokens until asked).

Legacy [model teams](model-teams.md#model-teams) (`team:NAME`) also remain
supported for compatibility. See [Sub-agents](subagents.md) and
[Advisor and model teams](model-teams.md#teams-vs-advisor) for details.

## Reasoning effort

For OpenAI/Codex, Anthropic, Claude Code, Gemini, Antigravity, and Grok Build models,
`Ctrl+N` raises effort and `Ctrl+P` lowers it, or run
`/effort low|medium|high|xhigh` (`/effort default` clears the override). Changes
apply from the next request (mid-turn too) and to this session only; add `--save`
to make the level that model's default.

On `openai:gpt-6.3-astra` and `openai-codex:gpt-6.3-astra`, run
`/effort persistent` or `/persistent on` to let Astra manage its reasoning
against a clock instead of choosing a fixed effort. In the app, choose Persistent
from the effort levels beside the model list (`⌘L`). [Persistent reasoning](https://developers.openai.com/api/docs/guides/persistent-reasoning)
can run for up to 24 hours per turn and use substantially more tokens. Time spent
waiting on tools counts. The picker shows the deadline. OpenAI issues it with
the hosted clock. Codex uses a local clock and developer instructions instead.
Pcode stops before the next step on expiry rather than renewing automatically.

`/persistent` toggles the mode; `/persistent off` returns to the previous effort. This choice is only
for the current session. Picking a fixed effort, running `/effort default`,
switching models, restarting the session host, or starting a new conversation
also ends persistent mode.

- From the provider default, `Ctrl+N` starts at `high` and `Ctrl+P` starts at
  `low`.
- On Anthropic and Claude Code, effort applies to models that support it (such
  as Opus 4.5+ and Sonnet 4.6+), mapping `xhigh` to `max` where there is no
  native `xhigh`.
- On Gemini (`google:` and `google-cloud:`), effort maps to the nearest
  thinking level the model offers (`xhigh` maps to `high` on Vertex AI) and
  returns thinking summaries; non-thinking models like Gemma have no effort
  control.
- On Antigravity (`antigravity:`) and Grok Build (`grok:`), effort sets the
  nearest level the chosen model offers.

## Claude Code provider

By default a `claude:` model uses your Claude subscription through Claude Code's own login,
with no proxy to install or run:

```sh
pcode -m claude:claude-sonnet-5   # then /login claude if not signed in
```

The Claude Code CLI is bundled (no Node.js or separate `claude` install needed).
Because the bundle is over 200 MB installed, it ships as the optional `claude`
extra (included in Homebrew and `make install`; elsewhere install
`pcode[claude]`). pcode keeps one Claude Code process per conversation and runs
every tool itself, so tool rounds never spawn new processes. See
[Anthropic provider options](https://github.com/aweis89/pcode/blob/master/dev/anthropic-providers.md#direct-sdk-provider)
for the design and measurements.

### Signing in

`/login claude` runs `claude auth login` in your browser and writes Claude
Code's usual login (`CLAUDE_CONFIG_DIR` honored), so an existing sign-in works
immediately. pcode never reads or stores the credential. You can switch accounts
mid-turn with `/login claude` (or `claude auth login` in another terminal);
Claude Code rereads its login roughly every 30 seconds.

By default (`PCODE_CLAUDE_AUTH=subscription`), `/login claude` requests a
subscription login and pcode clears `ANTHROPIC_API_KEY`, `ANTHROPIC_AUTH_TOKEN`,
`ANTHROPIC_BASE_URL` and Claude Code's cloud routing variables for `claude:`
requests. Exporting an API key for `anthropic:` won't redirect those requests.

### Using Claude Code's API or cloud credentials

To let the bundled CLI use its normal credentials and routing environment,
start pcode with `PCODE_CLAUDE_AUTH=cli`. **This can bill an API account or
cloud project instead of your subscription.** For example, with your AWS
credentials and region already configured:

```sh
PCODE_CLAUDE_AUTH=cli CLAUDE_CODE_USE_BEDROCK=1 pcode -m claude:sonnet
```

The same opt-in works with `ANTHROPIC_API_KEY`, a gateway or
`CLAUDE_CODE_USE_VERTEX=1`. No browser login is needed for environment
credentials. `/login claude` runs plain `claude auth login` in this mode;
environment credentials may take precedence. For a Console login, use a
separate Claude Code config directory so the saved login won't also be used
for subscription sessions:

```sh
CLAUDE_CONFIG_DIR="$HOME/.claude-console" claude auth login --console
CLAUDE_CONFIG_DIR="$HOME/.claude-console" PCODE_CLAUDE_AUTH=cli pcode -m claude:claude-sonnet-5
```

The first command requires `claude` on `PATH`. The opt-in changes authentication,
not tools or instructions: pcode still runs its own tools and doesn't load
Claude Code settings files. `/usage claude` checks subscription limits, not API
or cloud spend.

### What carries over

Conversations keep a warm prompt cache across restarts, `--continue`, `/tree`,
retries, `/btw`, and model or effort changes. Switching from another provider
or compacting replays history once to warm the cache again.

- Memory: the first active Claude Code process uses ~300 MB and each additional
  one ~110-135 MB. Finished processes stay warm for 10 minutes
  (`claude_idle_processes`, `claude_idle_minutes`), capped at 3 across open
  sessions (`claude_idle_total`), or up to 30 minutes while waiting on
  delegated tasks. Under low free memory (<10%) or on exit, idle processes stop
  automatically.
- Transcripts live in Claude Code's own store (`~/.claude/projects/`), and
  your Claude Code settings (such as `cleanupPeriodDays`) are not loaded.
- Use full model IDs like `claude:claude-sonnet-5` so pcode knows the context
  window (set `PCODE_CONTEXT_WINDOW` if using an alias like `claude:opus`).
  Output limits pass through via `CLAUDE_CODE_MAX_OUTPUT_TOKENS`.
- Tools appear to the model as `mcp__pcode__<name>` (displayed normally in
  pcode). Claude Code's WebSearch and WebFetch handle web search/fetch (see
  [web search](tools.md#web-search)); Anthropic server code execution is not
  available. Thinking displays in summarized form.

## Antigravity provider

An `antigravity:` model uses your Google AI Pro or Ultra subscription through
Google's [Antigravity CLI](https://antigravity.google/docs/cli/) (`agy`):

```sh
pcode -m antigravity:gemini-4-neon
```

Sign in with `/login antigravity` (or `agy acp --login`). Whenever `agy` is on
`PATH`, `antigravity:` appears in `/model` and the phone app's model picker,
with the models your account offers (checked once a day and after `/login`).

Unlike other providers, pcode runs Google's unmodified `agy acp` server as a
front end, the setup Google
[permits for subscription use](https://discuss.ai.google.dev/t/tos-clarification-is-t3-code-official-antigravity-acp-agent-permitted-under-the-antigravity-terms-of-service/192027).
Antigravity runs turns with its own built-in coding tools, rules, and skills
while pcode streams its edits and bridges pcode's own capabilities over ACP MCP.

**Bidirectional delegation across providers:** Antigravity and pcode's other
providers delegate to each other seamlessly. Through pcode's ACP MCP bridge, an
Antigravity session gets `delegate_task`, `manage_worker`, and `task_worktree`,
so it can spin up workers on its own model (each in an isolated `agy` session),
call a Claude reviewer or Codex worker, or invoke pcode's `browser` sub-agent.
In the other direction, any Claude, Codex, or API session can delegate to an
`antigravity:` model (via `delegate_task` or `/subagents`), running that worker
in its own isolated `agy acp` session. All workers show up live in `/agents` and
the Activity panel, and long foreground workers automatically move to the
background before `agy`'s 3-minute MCP call timeout so Antigravity picks up the
result when they finish.

How the rest of pcode maps onto `agy acp`:

- Built-in file, shell, web search, and plan tools stay on Antigravity's own
  implementations (not duplicated). pcode bridges its unique tools over MCP:
  delegation, `/advisor`, `/browser`, the [GUI Sandbox](app/gui-sandbox.md),
  `session_history`, `conductor`, spilled tool-output handles
  (`read_tool_result`, `grep_tool_result`),
  [shared secrets](guide/sharing-secrets.md) (with a shell only for
  commands that use one), any extension
  setting `pcode.bridge_to_acp = True`, and every `/mcp enable` server using
  pcode's connections and sign-ins.
- Mid-turn steering, queued messages, finished background jobs, and worker
  results all reach Antigravity normally. When background work or a sub-agent
  wakes Antigravity later, pcode opens a continuation turn automatically so
  edits and replies stream cleanly.
- Side uses (`/btw`, `/side`, session titles, summaries, and `antigravity:`
  advisors) run in separate `agy acp` sessions so they never disturb the main
  conversation. `/btw` and delegated workers receive scoped pcode MCP tools.
- `/plan`, `/compact`, and `/autocompact` delegate to Antigravity's native plan
  mode and compaction.
- pcode launches `agy` with `--dangerously-skip-permissions` so background
  sub-agents never stall on prompts, and strips `GEMINI_API_KEY`,
  `GOOGLE_API_KEY`, `GOOGLE_APPLICATION_CREDENTIALS`, and `GOOGLE_*` env vars so
  turns always bill your subscription. pcode's own guardrails do not intercept
  Antigravity's built-in tool calls.
- Prompts accept text and images (other attachments are refused).

Each session keeps one `agy` process (~150 MB), resumed on `--continue` and
stopped after 10 idle minutes (`antigravity_idle_minutes`) or memory pressure
(never while background work is running). Rewinding, branching in `/tree`, or
switching from another provider replays the conversation as text into a fresh
Antigravity session once. A long conversation is trimmed to fit, oldest tool
output first, and pcode says so. Interrupting a turn cancels it in Antigravity too.

## Grok Build provider

A `grok:` model uses your Grok Build account through xAI's own
[`grok` CLI](https://docs.grok.com/build), with pcode as the front end:

```sh
curl -fsSL https://x.ai/cli/install.sh | bash
pcode -m grok:grok-4.7   # then /login grok if not signed in
```

If you already use `grok` in a terminal, there is nothing to set up: pcode uses
the same sign-in, and `/login grok` just runs `grok login`. pcode never reads or
stores the credential. `/model` lists every model your
account offers, not just Grok: Claude, GPT, Gemini, and others show up as
`grok:claude-opus-5-6` and so on. pcode refreshes the list daily.

Grok works with its own file, shell, search, and web tools, and pcode shows its
edits, commands, and answers like any other session's. Messages you send while it
works join the running turn. `/compact`, `/effort`, plan mode, `/btw`, and
`--continue` work as usual, and a background command that finishes later opens a
follow-up turn.

It also gets pcode's own tools (`delegate_task`, `/advisor`, `/browser`, and your
enabled MCP servers), so Grok can hand work to a Claude or Codex worker, and
sessions on other providers can delegate to `grok:` models.

- `grok:` always uses your account: `XAI_API_KEY` is hidden from the CLI, so a
  key can't be billed by accident. To pay by API key, use `xai:` models instead.
- pcode runs Grok without permission prompts, as it does its own tools. pcode's
  guardrails don't cover Grok's built-in tools.
- Questions and plans arrive as text in the answer, and you reply in the prompt.
- pcode profiles share one Grok sign-in, so `/usage` shows the same Grok limits in
  every profile.
- Idle processes stop after `antigravity_idle_minutes`, which covers both CLIs.

## Model-only HTTP proxy

Set `PCODE_LLM_PROXY` to route `openai-codex:` model and catalog requests (including
delegated workers), and sign-in and token refresh, through an HTTP/HTTPS proxy without
affecting other providers, Exa, or shell commands:

```sh
PCODE_LLM_PROXY=http://127.0.0.1:8080 pcode --model openai-codex:gpt-5.6-sol
```

These requests ignore `NO_PROXY` and environment TLS variables when
`PCODE_LLM_PROXY` is set, so use a proxy that tunnels HTTPS without requiring a
custom CA from the environment. Keep proxy URLs with credentials out of prompts
and diagnostics.
