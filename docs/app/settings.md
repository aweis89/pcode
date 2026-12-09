# Settings, profiles and usage

Pcode.app keeps your visual preferences, account profiles, browser rules, and language servers in one native **Pcode Settings** window (`⌘,`). You can separate personal and work folders with distinct subscriptions, API keys, MCP logins, and browser cookies, while watching your live Claude, Codex, and Antigravity plan limits right in the title bar.

## Opening Settings

Press `⌘,`, choose **Pcode > Settings…** from the menu bar, or type `/config` in [the composer](composer.md). Press `Esc` or `⌘W` to close the window. Settings remembers the last tab you visited and reopens there next time.

The window has five tabs:

| Tab | What it configures |
| --- | --- |
| **General** | Typography, light and dark themes, transcript presentation, streaming effects, default sandbox, Model Access, Keep Awake, Conductor defaults, and experimental features |
| **Profiles** | Named identities for folders, AI provider logins, rate-limit backups, MCP servers, environment variables and secrets, and browser isolation |
| **Browser** | Where clicked links open, which sites the agent can visit without asking, and the address bar's search engine |
| **Language Servers** | Built-in language servers for go to definition and completions in the [Files](files.md) editor |
| **Advanced** | Composer and terminal prompt editing mode (**Emacs** / **Vi**), vi leader key, leave-insert escape sequence, and wrapped-row `j` / `k` movement |

![Pcode Settings General tab showing typography preview, fonts, size, themes, prompt style, tool groups, and streaming](../assets/screenshots/app/settings-general-light.png#only-light){ .shot-medium }
![Pcode Settings General tab showing typography preview, fonts, size, themes, prompt style, tool groups, and streaming](../assets/screenshots/app/settings-general-dark.png#only-dark){ .shot-medium }

*Settings > General controls typography, light and dark themes, prompt style, tool grouping, streaming reveal, sandbox, Model Access, Keep Awake, and Conductor.*

## General tab

### Appearance and typography

The **Preview** card at the top updates live as you change fonts, weight, or size. Typography settings apply across the transcript, popups, diff viewer, source editor, and built-in shell.

| Setting | Default | Options and behavior |
| --- | --- | --- |
| **Style** | **Sans + Mono** | **Sans + Mono** uses a proportional font for prose and a monospace font for code and tool rows; **Mono** uses your **Code Font** everywhere |
| **Code Font** | **JetBrains Mono (Bundled)** | Searchable picker showing installed monospace families (falls back to **System Monospaced** if unavailable); check **Show all system fonts** to include proportional families |
| **Prose Font** | **Avenir (Default)** | Searchable picker listing **System (SF Pro)** and all installed font families; disabled while **Style** is **Mono** |
| **Weight** | **Medium** | **Regular**, **Medium**, **Semibold**, **Bold** |
| **Size** | `15 pt` | Slider from `11 pt` to `22 pt`; also controlled anywhere in the window with `⌘+` (or `⌘=`), `⌘-`, and `⌘0` |
| **Light Theme** | **Ghostty Config (default)** | Featured light themes followed by every bundled light Ghostty theme |
| **Dark Theme** | **Ghostty Config (default)** | Featured dark themes followed by every bundled dark Ghostty theme |

Themes picked in **Light Theme** and **Dark Theme** apply only inside Pcode.app. Your standalone Ghostty terminal keeps its own theme untouched. If you set only one side (for example, a custom **Dark Theme**) and leave the other on **Ghostty Config (default)**, that side continues to follow your Ghostty configuration.

At the bottom of the **General** tab, **Reset to Defaults** restores typography and both theme pickers to their defaults, and **Open Ghostty Config…** opens your Ghostty config file in your default editor.

### Transcript and streaming

These controls adjust how messages, tool rows, and streaming output appear in [the transcript](transcript.md):

| Setting | Default | Options and behavior |
| --- | --- | --- |
| **Prompt Style** | **Full-Bleed Band** | **Full-Bleed Band**, **Left Soft Wash**, **Right Soft Pill**, or **Accent Bar** (also changeable from the transcript context menu or `/prompt-style`) |
| **Tool Groups** | Fold on; cross-fade off | **Fold consecutive tool calls into one row** collapses runs of settled tool calls into an expandable summary pill; **Cross-fade the summary as a call folds in** softens summary updates (requires folding on) |
| **Notes** | On | **Dim and shorten notes between tool calls** dims short mid-turn progress text and clamps it to two lines with an expand chevron while keeping the final answer at full size |
| **Streaming** | **Rows** (effects off) | Pace picker: **Rows** (rolls settled blocks in by row), **Typed** (types prose out), or **Off** (blocks appear at once). Writes `paced_scrollback`; pace changes apply to sessions opened afterwards |

When **Streaming** pace is **Rows** or **Typed**, three reveal-effect toggles become available (all off by default):

- **Blur and rise** sharpens incoming text out of a blur as it lifts into place.
- **Accent tint** adds a glow in your system accent color at the reveal edge.
- **Also on diffs, code and tool output** extends whichever effects are on to block rows (needed to see effects in **Rows** pace; in **Typed** pace, prose uses them on its own).

Turning on **Blur and rise** or **Accent tint** reveals tuning sliders that update open transcripts immediately: **Edge width** (`16`–`160 pt`, default `48 pt`), **Blur** (`0`–`8 pt`, default `3.5 pt`), **Rise** (`-6.0` to `+6.0 pt`, default `+3.0 pt`), and **Tint** (`0%`–`100%`, default `85%`), along with **Reset Sliders**. Click **Preview…** (or choose **Window > Text Reveal Playground**) to experiment with the animation in a sandboxed preview window.

### Sandbox, Model Access and Keep Awake

| Setting | Default | Options and behavior |
| --- | --- | --- |
| **Sandbox** | Off | **Sandbox new sessions by default** writes `sandbox` in `preferences.json`. Sandboxed sessions limit writes to the repository, caches, and temp directories and hide credential files. Toggle per session in the composer toolbar or with `/sandbox on\|off` |
| **Model Access** | **Off** | **Off**, **View Only**, or **Full Control**. Lets agents inspect Pcode.app's windows via `pcode app-ui` without macOS Screen Recording or Accessibility permission. **View Only** allows snapshots, layout dumps, view trees, and reading terminal text; **Full Control** also allows typing, clicking, and menu actions for debugging Pcode. Applies immediately; if Pcode.app was started with `GHOSTTY_DEBUG_SOCKET`, that takes precedence. See [Seeing Pcode.app](../tools.md#seeing-pcodeapp) |
| **Keep Awake** | **Off** | **Off**, **While Working**, or **Always**. Prevents macOS idle system sleep so long turns and background jobs keep running while the display can still dim and lock. Turn on **Only while plugged in** (off by default, disabled in **Off** mode) to pause automatically on battery |

### Conductor

Configure defaults for [Conductor](conductor.md) (`⌥⌘K`) without changing your regular project sessions:

| Control | Default | Behavior |
| --- | --- | --- |
| Model field and menu | Empty (default session model) | Type a `provider:model` name or pick one from the dropdown; choose **Use default session model** to clear (`conductor_model`) |
| **Effort** | **Default** | **Default**, **Low**, **Medium**, **High**, or **XHigh** (`conductor_effort`) |
| **Scope** | **All projects** | Starting scope when opening Conductor: **All projects** or **Current project** |
| **Profile** | **Default** | Shown once you have more than one profile; selects which profile's credentials and projects Conductor uses (`conductor_profile`) |

### Experimental

Toggle **Show unfinished features** (off by default, equivalent to `pcode config set experimental on`). Enabling it reveals entry points for unfinished features without restarting. Currently this gates the [Task Board](board.md) (`⌥⌘B`), its sidebar Backlog section, and `/todo`.

## Profiles and AI logins

Profiles let you keep separate work and personal setups side by side in one Pcode.app window. Each profile isolates its own AI provider logins, rate-limit backups, default model and provider order, MCP server sign-ins and default-on choices, environment variables and API keys, browser cookies and history, and [Conductor](conductor.md) conversations.

Profile definitions live in `~/.config/pcode/profiles.json`, so sessions started in Pcode.app and from the `pcode` CLI share the exact same folder rules and credentials.

![Pcode Settings Profiles tab showing Default profile and Claude, OpenAI Codex, and Antigravity AI Logins](../assets/screenshots/app/settings-profiles-light.png#only-light){ .shot-medium }
![Pcode Settings Profiles tab showing Default profile and Claude, OpenAI Codex, and Antigravity AI Logins](../assets/screenshots/app/settings-profiles-dark.png#only-dark){ .shot-medium }

*Settings > Profiles groups folders, AI Logins (Claude, OpenAI Codex, and Antigravity), rate-limit backups, MCP servers, and secrets per profile.*

Click `+` below the profile list to create a new profile, edit its **Name** and press `Return` (or click **Save**), and click `-` to delete the selected profile. The built-in **Default** profile cannot be deleted and acts as the catch-all for projects that do not match any other profile. Deleting a non-default profile deletes its stored AI logins, MCP sign-ins, browser cookies, site data, browsing history, and Conductor history.

### Folders and per-project overrides

On any non-default profile, click **Add Folder…** to attach one or more root directories (such as `~/work` or `~/clients/acme`). Any repository inside an attached folder automatically uses that profile for new sessions, `/usage`, and new browser tabs.

- When folders are nested, the deepest matching folder wins.
- Attaching a folder already owned by another profile moves it to the new profile.
- To override a single repository, right-click the project header in the sidebar, choose **Project Settings…**, and pick a profile (or **Default** to opt a repository out of a parent folder rule). Running sessions adopt profile changes on restart.
- Projects assigned to a non-default profile display their profile name as a tag in the sidebar and in the **Plan Usage** header.

### AI logins on personal subscriptions

Under **AI Logins**, Pcode.app lets you sign in directly to **Claude**, **OpenAI Codex** (ChatGPT), and **Antigravity** (Google AI Pro/Ultra) using your existing personal or work subscriptions. You can use all three providers in the same session, switch models mid-conversation, or delegate sub-agents across providers (see [working with many agents](agents.md)) while keeping work and personal accounts isolated in separate profiles.

Each subscription provider authenticates through its own official CLI, SDK, or OAuth flow rather than scraping a web UI or extracting session cookies:

| Provider | Model prefix | How sign-in and requests work |
| --- | --- | --- |
| **Claude** | `claude:` | Signs in via `claude auth login` using the bundled Claude Code CLI and Claude Agent SDK. Pcode never reads or stores Claude's credential; the CLI manages its own login (scoped per non-default profile via `CLAUDE_CONFIG_DIR`). Pcode clears `ANTHROPIC_API_KEY` and cloud route variables on `claude:` runs so they stay on your Claude subscription. |
| **OpenAI Codex** | `openai-codex:` | Signs in with your ChatGPT account through browser OAuth PKCE (local callback on port `1455`) and stores refreshed tokens owner-only per profile. On **Default**, if pcode has no login of its own, it falls back read-only to the Codex CLI's `auth.json`. Never falls back to `OPENAI_API_KEY`. |
| **Antigravity** | `antigravity:` | Runs Google's official Antigravity CLI (`agy acp --login` to sign in and `agy acp` unmodified for turns; requires `agy` on `PATH`). Pcode never sees or stores the credential, isolates each non-default profile's Antigravity data directory, and clears Gemini and Google Cloud API-key variables so turns use your Google AI subscription. |

To sign in to a provider in a profile:

1. Select the profile on the left and click **Sign In** (or **Re-authenticate** to switch accounts) next to **Claude**, **OpenAI Codex**, or **Antigravity**.
2. Complete the sign-in flow in your browser. For **Antigravity**, paste the authorization code or callback URL into the field that appears below the provider list and click **Submit**.
3. Use **Sign Out** to remove a profile's stored login, or click the refresh button next to **AI Logins** to re-check status.

On **Default**, **Sign Out** is hidden when **OpenAI Codex** is falling back to the Codex CLI's `auth.json` or for **Antigravity**'s shared CLI login, so Pcode never removes credentials owned by those standalone CLIs. See [providers and models](../providers.md) for full details on [Claude Code](../providers.md#claude-code-provider) and [Antigravity](../providers.md#antigravity-provider).

### Rate-limit backups, per-profile models and API keys

Under **Rate-Limit Backups**, click **Add Backup…** to build an ordered list of backup models (`provider:model`, such as `claude:claude-opus-5-5`, `antigravity:gemini-4-neon`, or `openai-codex:gpt-6.2-sol`) or named `/chain`s (`chain:NAME`). You can pick from the profile's available models and chains or type a custom spec, then reorder entries with the up/down arrows or remove them with `×`. When a turn hits a rate limit or quota error, pcode automatically tries these backups in order, skipping the model that just failed.

Under **Model Teams**, click **Add Team…** to pair a lead model with a worker model under one name. The lead plans the work, hands pieces of it to the worker, and checks the results, so you can put a strong model in charge while a faster or cheaper one does most of the typing. Lead and worker can come from different providers, and each can be a model or a `chain:NAME`. Saved teams are shared across profiles (like `/chain`s), while picking a team in the model picker (`⌘L` or `/model team:NAME`) saves `team` as that profile's default. Use the pencil to change a team's models or `×` to remove it. Teams can't be used as rate-limit backups or as a member of another team. See [Model teams and advisor](../model-teams.md) for how teams compare with `/advisor`.

Switching models with `⌘L` (or `/model`) inside a non-default profile saves `model`, `team`, `model_providers`, `advisor_model`, `subagent_models`, `manager_worker_model`, and the `/model` picker's recent-provider order for that profile only, without touching **Default** or other profiles. A profile with no saved model falls back to the global default.

API-key providers (`anthropic:`, `openai:`, `google:`, `openrouter:`, `bedrock:`, and the rest) use environment variables rather than browser sign-in. Add keys such as `ANTHROPIC_API_KEY` or `GEMINI_API_KEY` under that profile's **Environment & Secrets** section so you do not need shell exports or `direnv`. You can also save named API-key accounts with `/login PROVIDER@PROFILE`; see [providers and models](../providers.md).

### MCP servers

Server definitions live in one shared `mcp.json` across all profiles, while OAuth sign-ins and which servers start on by default are stored per profile:

- Click **Add Remote Server…** to add a remote HTTP/SSE MCP server to `mcp.json` (enter **Name**, **URL**, optional **Description**, and optionally enable **Uses OAuth sign-in** with a **Client ID** and a **Client secret variable** picked from the profile's **Environment & Secrets**).
- Click **Open mcp.json** to edit local (`stdio`) servers or advanced options directly.
- Toggle **Default on** on any row to choose whether that server starts enabled in new sessions for this profile. On **Default**, this edits `mcp.json` (which other profiles inherit unless they override it); on non-default profiles, click **Reset** (or **Reset Default to Inherited** in the `…` menu) to go back to inheriting from `mcp.json`.
- For OAuth servers, click **Sign In** or **Sign Out** per profile so work and personal profiles can authenticate to the same server as different accounts.
- Choose **Remove…** from a row's `…` menu to remove that server from `mcp.json` for every profile.

See [MCP servers](../mcp.md) and [MCP profiles](../mcp.md#profiles) for full configuration syntax.

### Environment & Secrets

Store per-profile API keys, tokens, and environment variables without putting secrets in dotfiles or `.envrc`:

1. Click **Add Variable…**, enter the variable **Name** (for example `GITHUB_TOKEN` or `ANTHROPIC_API_KEY`) and **Value**, and click **Add**.
2. Leave **Visible to shell commands** off (the default) for credentials that only pcode itself needs, such as provider API keys and `${VAR}` references in `mcp.json`. Toggle it on per row only when commands the agent runs should inherit that variable (provider API keys stay hidden from shell commands either way).
3. Click **Edit…** to replace a variable's value, or click the trash button to delete it.

Values are stored owner-only under `~/.config/pcode/profiles/` and are never displayed again after you save them. Changes apply to new sessions; variables already set in the process environment (such as from `.envrc`) take precedence. See [Profile variables and secrets](../configuration.md#profile-variables-and-secrets).

### Browser

Each profile owns a separate WebKit cookie store, site storage, and browsing history:

- **Allow agent to control this profile's browser tabs** (on by default): turn this off to keep a profile's signed-in tabs completely off-limits to agent browser tools.
- **Clear Browsing History…**: clears address-bar suggestions for this profile while keeping cookies and logins intact.

See [the built-in browser](browser.md) for how browser profiles work in tabs and the Global Browser.

## Plan Usage and title-bar meters

Pcode.app tracks your subscription quota across **Claude**, **Codex** (ChatGPT), and **AGY** (Antigravity) side by side in the window title bar and in a dedicated **Plan Usage** panel (`⇧⌘U`).

![Title-bar close-up showing +10 -1 change chip and Claude, Codex, and AGY usage meters side by side](../assets/screenshots/app/usage-light.png#only-light){ .shot-medium }
![Title-bar close-up showing +10 -1 change chip and Claude, Codex, and AGY usage meters side by side](../assets/screenshots/app/usage-dark.png#only-dark){ .shot-medium }

*The title bar keeps Claude, Codex, and Antigravity (AGY) session and weekly limits visible at a glance.*

### Reading the title-bar meters

The capsule in the title bar shows your active session's provider in bold alongside any other non-hidden subscription providers you have used in the past 14 days. Providers stay in a fixed order (**Claude**, **Codex**, **AGY**) so the meters do not jump around as you switch sessions.

- The active provider shows its window labels (such as `5h` and either `wk` or a compact reset countdown like `6d5h`) plus each window's percentage used (or dollar spend such as `$5.23/$800` on monthly spend-capped plans). Other recently used providers appear in compact percentage form while keeping weekly reset countdowns when available.
- When the window gets narrower, the pill automatically collapses to the first provider plus `+N`, and then to a single gauge icon.
- Numbers are color-coded by **spending pace** against each window's reset time, not raw percentage alone. Usage stays neutral while on track (or below `25%` used), turns **orange** at 5 or more percentage points ahead of even pace, and turns **red** at 15 or more points ahead or once the limit is reached. When a reset time is unavailable, orange and red kick in at `75%` and `90%`.
- Between live syncs (every 5 minutes by default), Pcode projects quota percentages forward from its local usage ledger and prefixes projected numbers with `~` (for example `~42%`). Crossing `80%` or drifting 10 points from the last sync triggers a fresh sync automatically. A pill dims slightly if a sync is overdue.

### The Plan Usage panel (`⇧⌘U`)

Click the title-bar usage pill, press `⇧⌘U`, or type `/usage` in [the composer](composer.md) to toggle the **Plan Usage** panel. (Running `/usage` with an explicit provider name such as `/usage claude` prints a text report in the transcript instead.) Press `⇧⌘U` again or click `×` to close it.

![Plan Usage panel showing Claude Code, Codex, and Antigravity progress bars, even-pace markers, reset timers, and all-time API value](../assets/screenshots/app/usage-popover-light.png#only-light){ .shot-compact }
![Plan Usage panel showing Claude Code, Codex, and Antigravity progress bars, even-pace markers, reset timers, and all-time API value](../assets/screenshots/app/usage-popover-dark.png#only-dark){ .shot-compact }

*Click the title-bar pill or press ⇧⌘U to open Plan Usage with even-pace ticks, reset countdowns, and estimated API value.*

The panel is non-modal so you can leave it open while working. When the transcript has enough clear right margin, **Plan Usage** docks quietly inside that margin without covering your conversation; on narrower windows or when another right-hand panel (Inspector, Conductor, `/btw`, Global Browser, or Task Board) is open, it floats near the top-right.

Each provider card shows its provider name (**Claude Code**, **Codex**, or **Antigravity**), an **Active** badge on the current session's provider, the signed-in account email when reported, and an eye button (**Hide from titlebar** / **Show in titlebar**) that removes a provider from the title bar and moves its card to the bottom of the panel.

| Provider card | Windows shown |
| --- | --- |
| **Claude Code** | **Session (5h)** and **Weekly**, plus **Extra usage** (or **Monthly limit** on spend-capped plans) with exact currency spend such as `$5.23 of $800.00` |
| **Codex** | **Session (5h)** and **Weekly** rolling windows |
| **Antigravity** | Grouped by model family (such as Gemini vs. Claude/GPT), each with its own **Session (5h)** and **Weekly** windows; the title-bar pill tracks whichever group matches your active model |

Each window bar carries a vertical tick mark showing where even spending would sit right now: fill to the left means headroom, and fill past it means you are burning faster than an even pace. Below the bar you see the reset countdown (`resets in 2h 14m`, or `resets Dec 31` for monthly windows more than 24 hours away) alongside the estimated standard API credit value of your pcode usage in that window (`~$142.30 API value`). Hover any row for a tooltip with the exact pace delta, last synced percentage when estimated, and API-value note.

When your active project uses a non-default profile, the **Plan Usage** header shows a badge with that profile's name and automatically switches limits, account emails, and totals to match that profile.

At the bottom of the panel, **All-time API value** totals the estimated standard API cost of your pcode subscription usage for the current profile (with a per-provider breakdown when two or more providers contributed, or the start date otherwise). The footer shows when data was last refreshed and includes a **Refresh all providers** button in the top-right header to force an immediate sync.

## Browser tab

The **Browser** tab configures the side-pane browser and Global Browser across all sessions:

| Setting | Default | Options |
| --- | --- | --- |
| **Profiles** | — | **Manage Profiles…** jumps to **Settings > Profiles** for per-profile browser isolation and history clearing |
| **Open Links In** | **Default Browser** | **Default Browser** (your macOS default browser) or **Pcode Browser** (a tab in the session's side-pane browser using its profile) |
| **Agent Sites** | **Ask for New Sites** | **Ask for New Sites** or **Allow All but Blocked**, plus **Trusted** and **Blocked** host lists (subdomains covered; `localhost`, `127.0.0.1`, and `[::1]` always allowed; manual browsing never checked) |
| **Search** | **Google** | **Google**, **DuckDuckGo**, **Bing**, **Kagi**, or **Custom** (URL template with `%s`) |

See [the built-in browser](browser.md) for details on agent handoff, site prompts, and browser profiles.

## Language Servers tab

The **Language Servers** tab manages the six built-in language server definitions (**Python**, **TypeScript/JavaScript**, **Go**, **Rust**, **Swift**, and **C/C++/Objective-C**) that power `⌘`-click go to definition and symbol completions in the [Files](files.md) editor.

![Pcode Settings Language Servers tab showing Python, TypeScript/JS, Go, Rust, Swift, and C/C++ configuration](../assets/screenshots/app/settings-language-servers-light.png#only-light){ .shot-medium }
![Pcode Settings Language Servers tab showing Python, TypeScript/JS, Go, Rust, Swift, and C/C++ configuration](../assets/screenshots/app/settings-language-servers-dark.png#only-dark){ .shot-medium }

*Settings > Language Servers auto-detects installed language servers and lets you override or toggle each language.*

- Use each language's checkbox to turn its server on or off.
- Leave the command field empty to auto-detect the built-in server on your login shell's `PATH`, or type a custom executable and flags (for example `pylsp --verbose`) to override it.
- Check the status dot under each row to see which executable resolved (green) or how to install a missing server (orange), and click **Check Again** after installing one.
- Click **Reset** on any row to restore its built-in command, re-enable it, and re-show any dismissed editor hint.

Changes restart open Files editors' servers immediately. See [language servers in Pcode.app](../language-servers.md) for install commands, root markers, and per-project environment detection.

## Advanced tab

The **Advanced** tab configures vi editing for Pcode.app's composer and shares the same preferences (`editing_mode`, `vi_key_prefix`, `vi_escape_sequence`, `vi_wrapped_rows`) with the terminal prompt:

- **Editing**: switch between **Emacs** (default) and **Vi**. Open composers switch right away; the terminal prompt picks it up on its next launch.
- **Leader**: choose **Off**, **Space**, or a custom **Key** (`vi_key_prefix`).
- **Leave Insert**: optionally configure a two-key escape sequence such as `jj` or `jk` (`vi_escape_sequence`).
- **j / k**: move by wrapped visual row (`Move by wrapped row, as vim's gj / gk`, on by default) or whole line (`vi_wrapped_rows`).

See [Vi editing in Pcode.app](../keybindings.md#vi-editing-in-pcodeapp) for supported motions and leader mappings.

## Ghostty configuration and app config keys

Pcode.app embeds Ghostty for its terminal surfaces and built-in shell drawer (`⌘J`), so it reads your standard Ghostty configuration (`~/.config/ghostty/config`, or `$XDG_CONFIG_HOME/ghostty/config`) automatically.

On top of your Ghostty config, Pcode.app layers a managed override so the built-in shell and terminal surfaces match your **Code Font** (default **JetBrains Mono** at `15 pt`, scaled with `⌘+` / `⌘-` / `⌘0`) and any **Light Theme** or **Dark Theme** you picked in **Settings > General**. When both theme pickers stay on **Ghostty Config (default)**, your Ghostty colors apply untouched. Your standalone Ghostty app is never modified.

Click **Open Ghostty Config…** in **Settings > General** to edit `~/.config/ghostty/config` (cursor style, scrollback, shell integration, `macos-option-as-alt`, or terminal keybinds), then press `⇧⌘,` (**Pcode > Reload Configuration**) to reload it without restarting.

Most agent and workflow defaults live in `~/.config/pcode/preferences.json` and can be changed with `pcode config set KEY VALUE` in a shell or `/config set KEY VALUE` in [the composer](composer.md). These keys are especially relevant to Pcode.app:

| Key | Default | Values and effect in Pcode.app |
| --- | --- | --- |
| `native_composer` | `on` | `on`, `off`: use Pcode.app's native composer box; `off` runs the terminal editor in newly opened session panes (`PCODE_NATIVE_COMPOSER=1\|0` overrides) |
| `popup_view` | `auto` | `auto`, `popup`, `overlay`: `auto` renders popups and pickers natively over the conversation; `popup` uses full-screen terminal popups |
| `conductor_model` | empty | `provider:model` for [Conductor](conductor.md); empty follows the default session model (also in **Settings > General**) |
| `conductor_effort` | `default` | `default`, `low`, `medium`, `high`, `xhigh`: reasoning effort for Conductor (also in **Settings > General**) |
| `conductor_profile` | empty | Account profile ID for Conductor; empty uses **Default** (also in **Settings > General**) |
| `default_projects_dir` | `~/Projects` | Base directory where Conductor's `create_project` tool creates or clones repositories when no path is given |
| `experimental` | `off` | `on`, `off`: reveals unfinished features such as the [Task Board](board.md) (also in **Settings > General**) |
| `paced_scrollback` | `rows` | `rows`, `typed`, `off`: streaming pace for new sessions (also in **Settings > General > Streaming**) |
| `sandbox` | `off` | `on`, `off`: sandbox new sessions by default (also in **Settings > General > Sandbox**) |
| `btw_auto_open` | `on` | `on`, `off`: automatically open the `/btw` side chat when a background side answer finishes |
| `editing_mode` | `emacs` | `emacs`, `vi`: enables vi editing in Pcode.app's composer alongside `vi_escape_sequence`, `vi_key_prefix`, and `vi_wrapped_rows`; see [Vi editing in Pcode.app](../keybindings.md#vi-editing-in-pcodeapp) |

For the complete list of CLI and per-repository preferences, see [Configuration](../configuration.md).
