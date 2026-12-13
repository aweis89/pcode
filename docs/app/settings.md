# Settings, profiles and usage

**Pcode Settings** (`⌘,` or `/config`) lets you isolate work and personal credentials by folder tree, configure automatic cross-provider rate-limit backups, and customize typography, sandboxing, and language servers. Right in the title bar, live **Plan Usage** meters (`⇧⌘U`) track your Claude, Codex, and Antigravity subscription limits side by side.

## Profiles: isolated logins, secrets, MCP, and browser per folder

Profiles keep work, client, and personal setups completely separate inside one Pcode.app window. Each profile isolates its own AI provider logins, rate-limit backups, default model and provider order, MCP server sign-ins and defaults, environment variables and secrets, browser cookies and history, and [Conductor](conductor.md) conversations.

Profile rules live in `~/.config/pcode/profiles.json`, so Pcode.app and the `pcode` CLI share the exact same folder mappings and credentials.

![Pcode Settings Profiles tab showing Default profile and Claude, OpenAI Codex, and Antigravity AI Logins](../assets/screenshots/app/settings-profiles-light.png#only-light){ .shot-medium }
![Pcode Settings Profiles tab showing Default profile and Claude, OpenAI Codex, and Antigravity AI Logins](../assets/screenshots/app/settings-profiles-dark.png#only-dark){ .shot-medium }

*Settings > Profiles groups folders, AI Logins (Claude, OpenAI Codex, and Antigravity), rate-limit backups, MCP servers, and secrets per profile.*

Attach one or more root directories (such as `~/work` or `~/clients/acme`) to a profile, and any repo inside automatically uses that profile for sessions, `/usage`, and browser tabs. When folders nest, the deepest match wins. You can override a single repository from its sidebar header (**Project Settings…**), including opting it back into **Default**; non-default repos show their profile badge in the sidebar and in Plan Usage. Deleting a non-default profile removes its stored logins, browser data, and Conductor history (**Default** cannot be deleted).

### AI logins on personal or work subscriptions

Under **AI Logins**, sign in directly to **Claude**, **OpenAI Codex** (ChatGPT), and **Antigravity** (Google AI Pro/Ultra) using existing subscriptions. You can mix all three in one session or delegate sub-agents across them (see [working with many agents](agents.md)) while keeping work and personal accounts separated by profile.

Each provider authenticates through its official CLI, SDK, or OAuth flow rather than scraping a web UI:

| Provider | Model prefix | How sign-in and requests work |
| --- | --- | --- |
| **Claude** | `claude:` | Uses `claude auth login` via the bundled Claude Code CLI and Claude Agent SDK, scoped per non-default profile via `CLAUDE_CONFIG_DIR`. Clears `ANTHROPIC_API_KEY` and cloud route vars so runs stay on your subscription. |
| **OpenAI Codex** | `openai-codex:` | Browser OAuth PKCE (local callback on port `1455`) with owner-only refreshed tokens per profile. On **Default**, falls back read-only to the Codex CLI's `auth.json`; never falls back to `OPENAI_API_KEY`. |
| **Antigravity** | `antigravity:` | Runs Google's official `agy acp --login` / `agy acp` (requires `agy` on `PATH`), isolating each non-default profile's data directory and clearing Gemini/GCP API-key vars. |

On **Default**, **Sign Out** is hidden for shared CLI credentials so Pcode never removes logins owned by standalone CLIs. For API-key providers (`anthropic:`, `openai:`, `google:`, `openrouter:`, `bedrock:`), add keys under **Environment & Secrets** or save named accounts with `/login PROVIDER@PROFILE` (see [providers and models](../providers.md)).

### Automatic rate-limit backups and model teams

Under **Rate-Limit Backups**, build an ordered fallback list of models (`provider:model`, such as `claude:claude-opus-5-5`, `antigravity:gemini-4-neon`, or `openai-codex:gpt-6.2-sol`) or named `/chain`s (`chain:NAME`). Whenever a turn hits a rate limit or quota wall, pcode automatically rolls over to the next backup in order, skipping the model that just failed.

Under **Model Teams**, pair a lead model (which plans and reviews) with a faster or cheaper worker model under one name (`team:NAME`), even across providers. Saved teams are shared across profiles, while picking a model or team (`⌘L` or `/model`) inside a non-default profile saves that profile's model preferences without touching **Default** (see [Model teams and advisor](../model-teams.md)).

### MCP servers, secrets, and browser isolation

MCP server definitions live in one shared `mcp.json`, while OAuth sign-ins and **Default on** toggles are stored per profile. Work and personal profiles can sign into the same remote server as different accounts and enable different defaults, with non-default profiles inheriting `mcp.json` until overridden (see [MCP profiles](../mcp.md#profiles)).

**Environment & Secrets** stores per-profile API keys, tokens, and `${VAR}` MCP secrets owner-only under `~/.config/pcode/profiles/` so you do not need secrets in dotfiles or `.envrc` (values are never displayed again after saving). By default, **Visible to shell commands** stays off (matching `/env set` without `--shell`): pcode and `mcp.json` can read the variable, while commands the agent runs in your shell cannot. Enable it per variable (equivalent to `--shell`) only when shell commands should inherit that variable; provider API keys stay hidden from shell commands either way, and variables already in the process environment still take precedence (see [Profile variables and secrets](../configuration.md#profile-variables-and-secrets)).

Each profile also owns a separate WebKit cookie store, site storage, and browsing history. You can turn off **Allow agent to control this profile's browser tabs** per profile to keep signed-in tabs off-limits to agent browser tools, or clear browsing history without touching cookies (see [the built-in browser](browser.md)).

## Implementation Routing

To conserve Codex while keeping Astra as your lead, open **Plan Usage** (`⇧⌘U`) and choose **Auto**. Routing starts off, with Antigravity's Gemini 4 Neon and Claude Code's Opus 5.5 ready to use. Click **Configure…** or open **Settings → Routing** to switch to Hydrogen and Sonnet 5 or build your own list. You can also switch modes from the branching icon beside the title-bar meters. This setting applies to **all existing and new sessions**, not just the focused pane.

- **Manual** uses the first model in your list for new worker delegations. Set an end time to turn routing off automatically.
- **Auto** conserves the lead's subscription when usage is ahead of pace or remaining quota reaches your reserve. It picks the worker with the most quota to spare, as long as it has more headroom than the lead, even if that worker is a little ahead of pace too. List order only breaks ties and ranks models without usage data. Once a route starts, it stays until the lead is comfortably back under the line, so it doesn't flip back and forth. Each profile uses its own quota data, and the app keeps syncing it while the window is hidden. Without recent usage for the lead, normal session defaults apply.
- **Off** restores normal delegation immediately, including any [model team](../model-teams.md) or manager worker default.

Routing never switches the lead or changes workers already running, and it doesn't change how much the lead delegates. On the next turn, the lead is told which model its workers default to, and that it can still pick a stronger one for work like code reviews. An explicit model on a delegation wins; specialized agents, nested workers and side questions are unaffected. If the routed model can't be used (for example, you're logged out), delegations fall back to the normal default. Choose only providers you trust with work from every project.

## Live Plan Usage meters (`⇧⌘U`)

Pcode.app tracks subscription quotas for **Claude**, **Codex**, and **AGY** (Antigravity) side by side in the title bar and in the non-modal **Plan Usage** panel (`⇧⌘U` or bare `/usage`).

![Title-bar close-up showing +10 -1 change chip and Claude, Codex, and AGY usage meters side by side](../assets/screenshots/app/usage-light.png#only-light){ .shot-medium }
![Title-bar close-up showing +10 -1 change chip and Claude, Codex, and AGY usage meters side by side](../assets/screenshots/app/usage-dark.png#only-dark){ .shot-medium }

*The title bar keeps Claude, Codex, and Antigravity (AGY) session and weekly limits visible at a glance.*

The title-bar pill keeps providers in a fixed order (**Claude**, **Codex**, **AGY**) so numbers never jump around as you switch sessions, bolding the active session's provider with its window labels (`5h`, `wk`, reset countdown, or dollar spend on spend-capped plans). Colors reflect **spending pace** against the reset window rather than raw percentage alone: neutral while on track (or below 25%), orange at 5+ points ahead of even pace, and red at 15+ points ahead or at the limit (falling back to 75% and 90% if no reset time is available). Between 5-minute syncs, pcode projects usage locally with a `~` prefix and triggers a fresh sync if usage crosses 80% or drifts 10 points.

![Plan Usage panel showing Claude Code, Codex, and Antigravity progress bars, even-pace markers, reset timers, and all-time API value](../assets/screenshots/app/usage-popover-light.png#only-light){ .shot-compact }
![Plan Usage panel showing Claude Code, Codex, and Antigravity progress bars, even-pace markers, reset timers, and all-time API value](../assets/screenshots/app/usage-popover-dark.png#only-dark){ .shot-compact }

*Click the title-bar pill or press ⇧⌘U to open Plan Usage with even-pace ticks, reset countdowns, and estimated API value.*

Each window bar in the **Plan Usage** panel carries a vertical tick mark showing where even spending would sit right now: fill to the left means headroom, and fill past it means you are burning ahead of pace. Below each bar sit the reset countdown and the estimated standard API value of your usage in that window, with an **All-time API value** total at the bottom. You can hide individual providers from the title bar per card; switching to a project on a non-default profile automatically switches the panel to that profile's limits and accounts.

## General, Browser, and Advanced

![Pcode Settings General tab showing typography preview, fonts, size, themes, prompt style, tool groups, and streaming](../assets/screenshots/app/settings-general-light.png#only-light){ .shot-medium }
![Pcode Settings General tab showing typography preview, fonts, size, themes, prompt style, tool groups, and streaming](../assets/screenshots/app/settings-general-dark.png#only-dark){ .shot-medium }

*Settings > General controls typography, light and dark themes, prompt style, tool grouping, streaming reveal, sandbox, Model Access, Keep Awake, and Conductor.*

In **Settings > General**, choose **Sans + Mono** (Avenir + bundled JetBrains Mono) or **Mono** across the transcript, diff viewer, editor, and built-in shell, and pick separate **Light Theme** and **Dark Theme** presets from Ghostty's bundled themes (leaving either side on **Ghostty Config (default)** follows `~/.config/ghostty/config`, without ever modifying standalone Ghostty). Transcript presentation options (prompt framing, tool-call folding, dimmed mid-turn notes, and streaming reveal pace and effects) live here too; see [the transcript](transcript.md).

The same tab controls system and session defaults: whether new sessions start sandboxed (`sandbox`, still toggleable live per session in [the composer](composer.md)), **Task Board** (`task_board`, on by default), **Keep Awake** (**Off**, **While Working**, or **Always**, optionally **Only while plugged in**), **Model Access** (**Off**, **View Only**, or **Full Control** so agents can inspect or drive Pcode.app windows via `pcode app-ui` without macOS Screen Recording or Accessibility permissions; `GHOSTTY_DEBUG_SOCKET` takes precedence; see [Seeing Pcode.app](../tools.md#seeing-pcodeapp)), and dedicated [Conductor](conductor.md) defaults (`conductor_model`, `conductor_effort`, and `conductor_profile`).

The **Browser** tab sets whether clicked links open in your macOS default browser or the side-pane browser, manages **Trusted** and **Blocked** host rules for agent browsing (localhost is always allowed and manual browsing is never gated), and picks the address-bar search engine (see [the built-in browser](browser.md)). The **Advanced** tab toggles **Emacs** or **Vi** editing and vi options for the composer; see [Vi editing in Pcode.app](../keybindings.md#vi-editing-in-pcodeapp).

## Language Servers

**Settings > Language Servers** configures the six built-in language servers (**Python**, **TypeScript/JavaScript**, **Go**, **Rust**, **Swift**, and **C/C++/Objective-C**) powering `⌘`-click go to definition and symbol completions in the [Files](files.md) editor.

![Pcode Settings Language Servers tab showing Python, TypeScript/JS, Go, Rust, Swift, and C/C++ configuration](../assets/screenshots/app/settings-language-servers-light.png#only-light){ .shot-medium }
![Pcode Settings Language Servers tab showing Python, TypeScript/JS, Go, Rust, Swift, and C/C++ configuration](../assets/screenshots/app/settings-language-servers-dark.png#only-dark){ .shot-medium }

*Settings > Language Servers auto-detects installed language servers and lets you override or toggle each language.*

Leave a command field blank to auto-detect the built-in server on your login shell's `PATH`, or enter a custom executable and flags to override it. Changes restart open editors' servers immediately; see [language servers in Pcode.app](../language-servers.md) for install commands and project environment detection.

## Ghostty config and app keys

Because Pcode.app embeds Ghostty for its terminal surfaces and shell drawer (`⌘J`), it reads `~/.config/ghostty/config` automatically and layers your Pcode font and theme choices on top without touching standalone Ghostty. Edit `~/.config/ghostty/config` for cursor style, scrollback, `macos-option-as-alt`, or terminal keybinds, then press `⇧⌘,` to reload without restarting.

Most workflow defaults live in `~/.config/pcode/preferences.json` (`pcode config set KEY VALUE` or `/config set KEY VALUE`). Keys specific to Pcode.app include:

| Key | Default | Effect in Pcode.app |
| --- | --- | --- |
| `native_composer` | `on` | `on` uses the native composer; `off` runs the terminal editor in new panes (`PCODE_NATIVE_COMPOSER=1\|0` overrides) |
| `popup_view` | `auto` | `auto` renders popups natively over the conversation; `popup` uses full-screen terminal popups |
| `conductor_model` / `conductor_effort` / `conductor_profile` | empty / `default` / empty | Dedicated model, effort, and profile for [Conductor](conductor.md) |
| `default_projects_dir` | `~/Projects` | Base directory where Conductor's `create_project` creates or clones repos when no path is given |
| `paced_scrollback` | `rows` | `rows`, `typed`, or `off`: streaming reveal pace for new sessions |
| `sandbox` | `off` | `on` or `off`: sandbox new sessions by default |
| `task_board` | `on` | `on` or `off`: show the [Task Board](board.md), sidebar Backlog, and `/todo` |
| `btw_auto_open` | `on` | `on` or `off`: auto-open the `/btw` side drawer when a background side answer finishes |

For all CLI and per-repository preferences, see [Configuration](../configuration.md), and for keyboard shortcuts, see [keyboard shortcuts](shortcuts.md).
