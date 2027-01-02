# Settings, profiles and usage

**Pcode Settings** (`⌘,` or `/config`) lets you isolate work and personal credentials by folder tree, configure global sub-agent defaults under **Agents**, set automatic cross-provider rate-limit backups, and customize typography, sandboxing, and language servers. A slim **Plan Usage** panel (`⇧⌘U`) tracks your Claude and Antigravity subscription limits and can stay open beside the transcript.

Use the search field in Settings or press `⌘K` from a session to find a control. For example, searching for `sandbox` shows **Sandbox new sessions** under General and **Let agents use the GUI Sandbox** under Agents. The first restricts what a session can change; the second lets agents launch and drive apps on a private display. Settings opens the first match and highlights its control. Use the arrow keys or click another result to show it.

To see what you've customized, click the filter button beside the search field. The sidebar then lists every setting that isn't at its default, as `default → yours` (such as **Key bindings**, `Emacs → Vi`). Pick one to jump to its control; the list stays up so you can go through them, and a setting drops off once it is back at its default. Logins, folders, secrets and MCP servers aren't listed, and `pcode config diff` covers the terminal's own settings.

Appearance, Transcript, and Editor include previews. In **Keyboard Shortcuts**, choose **Conflicts** to see only bindings that clash.

## Providers: connect a model

The first time you open Pcode.app without a default model, it asks you to connect a provider. Sign in with a plan you already pay for or paste an API key, check the model new sessions start on, then open a project or let [Conductor](conductor.md) walk you through the rest. **Skip for Now** leaves a reminder above the project list.

**Settings > Providers** has the same controls any time after that, for each [profile](#profiles-isolated-logins-secrets-and-mcp-per-folder):

- **Connected** lists what this profile can use, and its **⋯** menu signs in again, replaces a key, or disconnects.
- **Default model** is what new sessions start on. If none is set, connecting a provider picks one for you.
- **Use a plan you already have** signs in to Claude, ChatGPT, Antigravity, or Grok Build. **Install…** opens the guide for a provider whose command-line tool is missing.
- **API keys, cloud and local models** covers the rest, from Anthropic and OpenRouter to Bedrock and Ollama. Where the provider supports it, Pcode checks a key before saving it.

Saved keys are the same variables as **Settings > Profiles > Environment & Secrets**, and commands the agent runs can't see them. A key already set in your shell wins over a saved one, and shows as **Set in your shell environment**.

## Profiles: isolated logins, secrets, and MCP per folder

Profiles keep work, client, and personal setups completely separate inside one Pcode.app window. Each profile isolates its own AI provider logins, rate-limit backups, default model and provider order, MCP server sign-ins and defaults, environment variables and secrets, whether it shares [global memory](../workspace.md#memory-shared-between-sessions-memory), and [Conductor](conductor.md) conversations.

Profile rules live in `~/.config/pcode/profiles.json`, so Pcode.app and the `pcode` CLI share the exact same folder mappings and credentials.

![Pcode Settings Profiles tab showing the Default profile](../assets/screenshots/app/settings-profiles-light.png#only-light){ .shot-medium }
![Pcode Settings Profiles tab showing the Default profile](../assets/screenshots/app/settings-profiles-dark.png#only-dark){ .shot-medium }

*Settings > Profiles groups folders, rate-limit backups, MCP servers, and secrets per profile. AI logins now have their own Providers page.*

Attach one or more root directories (such as `~/work` or `~/clients/acme`) to a profile, and any repo inside automatically uses that profile for sessions and `/usage`. When folders nest, the deepest match wins. You can override a single repository from its sidebar header (**Project Settings…**), including opting it back into **Default**; non-default repos show their profile badge in the sidebar and in Plan Usage. Deleting a non-default profile removes its stored logins, browser data, and Conductor history (**Default** cannot be deleted).

### AI logins on personal or work subscriptions

Under **Settings > Providers**, sign in directly to **Claude**, **ChatGPT** (OpenAI Codex), **Antigravity** (Google AI Pro/Ultra), and **Grok Build** using existing subscriptions. You can mix them all in one session or delegate sub-agents across them (see [working with many agents](agents.md)) while keeping work and personal accounts separated by profile.

Each provider authenticates through its official CLI, SDK, or OAuth flow rather than scraping a web UI:

| Provider | Model prefix | How sign-in and requests work |
| --- | --- | --- |
| **Claude** | `claude:` | Uses `claude auth login` via the bundled Claude Code CLI and Claude Agent SDK, scoped per non-default profile via `CLAUDE_CONFIG_DIR`. Clears `ANTHROPIC_API_KEY` and cloud route vars so runs stay on your subscription. |
| **ChatGPT** | `openai-codex:` | [Sign in with ChatGPT](../providers.md#authentication). Each profile needs its own sign-in. No CLI or API-key fallback. |
| **Antigravity** | `antigravity:` | Runs Google's official `agy acp --login` / `agy acp` (requires `agy` on `PATH`), isolating each non-default profile's data directory and clearing Gemini/GCP API-key vars. |
| **Grok Build** | `grok:` | Runs `grok login` from xAI's official CLI (requires `grok` on `PATH`). The CLI keeps one login for the whole machine, so every profile shares it. |

On **Default**, **Sign Out** is hidden for shared CLI credentials so Pcode never removes logins owned by standalone CLIs. For API-key providers (`anthropic:`, `openai:`, `google:`, `openrouter:`, `bedrock:`), add keys under **Settings > Providers** or save named accounts with `/login PROVIDER@PROFILE` (see [providers and models](../providers.md)).

### Automatic rate-limit backups and model teams

Under **Rate-Limit Backups**, build an ordered fallback list of models (`provider:model`, such as `claude:claude-opus-5-5`, `antigravity:gemini-4-neon`, or `openai-codex:gpt-6.2-sol`) or named `/chain`s (`chain:NAME`). Whenever a turn hits a rate limit or quota wall, pcode automatically rolls over to the next backup in order, skipping the model that just failed.

Under **Model Teams** (compatibility), you can still pair a lead model with a worker model under one name (`team:NAME`), even across providers. Saved teams are shared across profiles, while saving a model or team for new sessions inside a non-default profile changes that profile's model preferences without touching **Default**. For most setups, configuring worker behavior in **Settings → Agents** (below) is simpler; see [Sub-agents](../subagents.md) and [Advisor and model teams](../model-teams.md).

### MCP server and secret isolation

MCP server definitions live in one shared `mcp.json`, while OAuth sign-ins and **Default on** toggles are stored per profile. Work and personal profiles can sign into the same remote server as different accounts and enable different defaults, with non-default profiles inheriting `mcp.json` until overridden (see [MCP profiles](../mcp.md#profiles)).

**Environment & Secrets** stores per-profile API keys, tokens, and `${VAR}` MCP secrets owner-only under `~/.config/pcode/profiles/` so you do not need secrets in dotfiles or `.envrc` (values are never displayed again after saving). By default, **Visible to shell commands** stays off (matching `/env set` without `--shell`): pcode and `mcp.json` can read the variable, while commands the agent runs in your shell cannot. Enable it per variable (equivalent to `--shell`) only when shell commands should inherit that variable; provider API keys stay hidden from shell commands either way, and variables already in the process environment still take precedence (see [Profile variables and secrets](../configuration.md#profile-variables-and-secrets)).

## Agents

Open **Settings → Agents** (`⌘,`) to configure global defaults for [sub-agents](../subagents.md) across every session. Settings are stored in `~/.config/pcode/agents.json` (shared with the `pcode` CLI). Any session can override them with `/agents` without changing the global defaults.

- **Usage:**
  - **Auto (default):** practical delegation. The main agent handles small, tightly coupled work directly and delegates separable, parallel, or context-heavy pieces when it helps.
  - **Prefer:** lean toward delegating implementation, exploration, and separable work to workers while the main session plans and reviews.
  - **Off:** disable sub-agent delegation.
- **New Sessions → Workers:** the model and effort sub-agents use in sessions you start from now on. **Same as lead** (the default) follows each session's own model. Or pick a model, and an effort if you like; **Auto** is the worker model's own. Sessions you already have keep their workers. Change one from [`⌘L` → **Workers**](composer.md#lead-and-workers). Pcode never moves workers to another provider unless you choose to.
- **Limits:** `max_concurrent` (default `10`, `0` for unlimited) and an optional worker `token_budget` (`0` for unlimited).
- **Advanced:** click to reveal quota spill, **Allowed Worker Models** (an optional list of exact `provider:model` specs that delegated workers are limited to), and legacy **Model Teams**.

The composer's model pill shows the worker model whenever it differs from the lead. See [how it's chosen](../subagents.md#how-the-worker-model-is-chosen).

### Quota spill

Under **Advanced**, turn on **When a plan runs hot, send workers to:** and list the models workers may spill to. It's off by default, and it only moves workers that are **Same as lead**, never ones you fixed to a model. It never switches the lead model.

When quota spill is on, pcode conserves a lead subscription when usage is ahead of pace or remaining quota reaches your **Reserve**. It picks the opted-in worker in your configured list (`implementation-routing.json`) with the most quota to spare, as long as it has more headroom than the lead and is outside its own reserve, even if that worker is a little ahead of pace too. List order breaks ties and ranks models without usage data. Once a route starts, it stays until the lead is comfortably back under the line so it does not flip back and forth.

Each profile uses its own quota data, and the app keeps syncing it while the window is hidden for up to an hour after you last used that profile. Without recent usage for the lead, or when no worker has headroom (or you are logged out of it), workers stay on the lead's model. Quota spill never changes workers already running, and it does not change how much the lead delegates. Only add providers to your worker list that you want workers to use. A worker ending in `-latest`, such as `claude:claude-opus-latest`, always means the newest model of that family that pcode knows.

## Live Plan Usage meters (`⇧⌘U`)

Pcode.app tracks subscription quotas for **Claude**, **ChatGPT**, **AGY** (Antigravity), and **Grok** in the slim **Plan Usage** card (`⇧⌘U`, bare `/usage`, or the gauge in the title bar, which appears once you are signed in to one of them). It rests inset in the top-right margin beside the transcript and grows with it, so a wider window gives you wider meters. ChatGPT's plan API doesn't expose limits directly: when the Codex CLI (`codex`) is installed and signed into the same account, pcode reads live meters from it; otherwise its row links to **Manage usage** in ChatGPT's settings with a reminder to run `codex login` for live meters. You can leave it open: only content that runs wider than the text column passes under it. Side panels such as the Inspector, `/btw` and Conductor open over it, and it comes back when they close.

Each plan gets a name and one thin bar per limit window (`5h`, `Wk`, or a monthly limit), with the percent used and the time until reset. The active session's plan carries an accent dot. Hover a row for the rest: the exact usage or spend, reset time, pace, remaining budget per hour or day, and a run-out forecast.

![Plan Usage panel showing Claude Code, Codex, and Antigravity progress bars, even-pace markers, and reset timers](../assets/screenshots/app/usage-popover-light.png#only-light){ .shot-compact }
![Plan Usage panel showing Claude Code, Codex, and Antigravity progress bars, even-pace markers, and reset timers](../assets/screenshots/app/usage-popover-dark.png#only-dark){ .shot-compact }

*Press ⇧⌘U or click the title-bar gauge to show or hide Plan Usage.*

Each bar carries a tick mark where even spending would sit right now: fill to the left means headroom, and fill past it means you are burning ahead of pace. Colors reflect that **spending pace** rather than raw percentage alone: neutral while on track (or below 25%), orange at 5+ points ahead of even pace, and red at 15+ points ahead or at the limit (falling back to 75% and 90% if no reset time is available). The title-bar gauge takes the same orange or red while the active plan runs ahead, so you get the warning even with the panel closed. Between 5-minute syncs, pcode projects usage locally with a `~` prefix and triggers a fresh sync if usage crosses 80% or drifts 10 points.

Right-click the panel to refresh, see when it last updated, hide or show providers, or choose a profile. **Auto** follows the active session’s profile (switching projects switches the panel too); picking a profile pins its usage across sessions and app restarts without changing credentials or routing. Deleting the pinned profile returns the panel to Auto. A non-default or pinned profile shows its name at the top of the panel.

## General and Advanced

![Pcode Settings General tab showing typography preview, fonts, size, themes, prompt style, tool groups, and streaming](../assets/screenshots/app/settings-general-light.png#only-light){ .shot-medium }
![Pcode Settings General tab showing typography preview, fonts, size, themes, prompt style, tool groups, and streaming](../assets/screenshots/app/settings-general-dark.png#only-dark){ .shot-medium }

*Settings > General controls typography, light and dark themes, prompt style, tool grouping, streaming reveal, sandbox, Model Access, Keep Awake, and Conductor.*

**Settings > Appearance** sets one theme for the whole app: background, text, terminal, code, buttons and status marks are designed together.

- **Appearance** picks **Light**, **Soft Dark**, **Dark** or **Hard Dark** (nearly black). Dark sets a deep session inside a lighter sidebar; Soft Dark is the inverse, a lighter session inside a darker sidebar, for when long scrollback feels too dark. **System** follows macOS and is the default; pick the dark one it uses under **Dark background**.
- **Light colors** and **Dark colors** are separate choices, by default **Ember** for light and **Violet** for dark. The palette cards show each set of colors on its own background, and a click switches every open window. The colors in use now come first; the other mode's are folded below, with a note on when they apply.
- Among the palettes, **Aurora** adds cyan for running work. Several give dark windows a background color of their own: **Midnight** (gold on deep navy; navy ink on cool paper in Light), **Lagoon** (seafoam on deep teal), **Velvet** (orchid on dark plum), **Forest** (moss on deep green, warm stone paper) and **Cobalt** (bright blue on slate). **Ember** (copper, with cream paper in Light), **Jade** (green on near-neutral) and **Rose** change the mood, **Graphite** keeps controls neutral so color only means status, and **Classic Blue** is the original look.
- **Match model** gives each session the colors that suit its model: Ember for Claude, Jade for GPT, Cobalt for Gemini and Graphite for Grok, whichever provider serves it. Other models keep the palette you picked. Only the session's messages, composer and status marks change; the background, sidebar and terminal keep your theme, so side-by-side sessions show at a glance which model you are talking to.
- **Agent prose** colors the agent's answers: **Soft** (the default) is a step gentler than your own messages, **Tinted** leans into the palette, and **Crisp** uses the full text color. Headings and code stay at full strength.

Terminal splits and the shell drawer use the same light and dark colors as the rest of Pcode. **Open Ghostty Config…** lets you change terminal behavior such as keybindings and scrollback. Pcode ignores Ghostty’s colors and `window-theme` without changing how standalone Ghostty looks.

Choose **Sans + Mono** (Avenir + bundled JetBrains Mono) or **Mono** across the transcript, diff viewer, editor, and built-in shell. None of these settings change standalone Ghostty or the CLI. **Settings > Transcript** controls prompt framing, which tool groups open automatically, shortening progress notes (off by default), and streaming reveal pace and effects. See [the transcript](transcript.md).

**Settings > General** controls system and session defaults: whether new sessions start sandboxed (`sandbox`, still toggleable live per session in [the composer](composer.md)), **Move to Done after** (off unless you choose a number of days; how long the [To Do view](sessions.md#sidebar-views) waits before a quiet session counts as done), **Mark done when delivered** and **Mark done after reading** (both off; more ways for a session to leave To Do), **Keep Awake** (**Off**, **While Working**, or **Always**, optionally **Only while plugged in**), **Model Access** (**Off**, **View Only**, or **Full Control** so agents can inspect or drive Pcode.app windows via `pcode app-ui` without macOS Screen Recording or Accessibility permissions; `GHOSTTY_DEBUG_SOCKET` takes precedence; see [Seeing Pcode.app](../tools.md#seeing-pcodeapp)), and dedicated [Conductor](conductor.md) defaults (`conductor_model`, `conductor_effort`, and `conductor_profile`).

## Memory

**Settings > Memory** lists [what agents saved for later sessions](../workspace.md#memory-shared-between-sessions-memory), each with **Edit…** and a delete button. It also sets, for each profile, when agents may save without asking and whether the profile keeps its own global memory.

## Browser

**Settings > Browser** chooses the [browser](browser.md#choose-the-browser) you share with the agent.

## Phone

**Settings > Phone** lets the Pcode app on iPhone or iPad follow your sessions, message them and start new ones. Turn on **Phone access** and it keeps working in the background, also after you restart your Mac. A short checklist says what is missing, such as Tailscale being off.

macOS asks separately before the phone service may read your **Desktop**, **Documents** or **Downloads** folder, even if Pcode.app already can. When you open a project in one of them from your phone, the app tells you to click **Allow** on your Mac; then try again.

Click **Show QR Code**, then tap **Scan the Code** in the app or point your device's camera at it. Each code connects one device, works for 10 minutes and disappears after use.

### Working through sessions on iPhone and iPad

The list is a [To Do list](sessions.md#sidebar-views), shared with the Mac: a session stays until you mark it done, also after you've read it. Swipe left to mark one done, or tap **Mark Done** under the last answer or the checkmark at the top of an open conversation, which takes you back to the list for the next one. **Undo** shows for a few seconds. Done sessions wait in **Done** at the bottom, where a swipe left moves one back, and a new turn brings it back by itself.

Swipe right to pin a session. Swipe partway left to choose **Mark Read** or **Mark Unread** without marking it done. Hold a row, or tap the title of the open conversation, for other actions such as forking it. A blue pin means a reply is unread. Pinned sessions stay in **Pinned** even when they need you or are running: those that need you come first, then unread, running and the rest. A pencil means there's a draft on this device.

If the [Spaces](sessions.md#spaces-and-windows) on your Mac have different projects, tap the name at the top of the list to choose one. The list, its pins and its unread count then cover the same projects as that Space does on the Mac, and **New Session** suggests one of them first. The menu shows what's unread or needs you in each Space, and an orange dot beside the name means a session in another Space needs you. In the menu, the same dot marks which one. Each device remembers its own choice, so it doesn't change when you switch Spaces on the Mac. **All Spaces** lists everything.

Tap **Unread** above the list to see all unread replies, including pins. The folder menu narrows the list to one project. Tap a group heading to fold it. **Done** starts folded. Tap the magnifying glass or pull down at the top of the list on iPhone to search, including inside folded groups. With a keyboard, use the up and down arrows in search to highlight a result without marking it read, then press Return to open it.

The **⋯** menu above the list switches to **Status**, which files sessions by whether you've read them, as on the Mac. There, a swipe left marks a session read or unread. When you switch back to **To Do**, you can mark sessions done to start fresh. The menu's **Mark All Done** does the same at any time. Both leave the ones that [might still need you](sessions.md#sidebar-views) unticked, such as those with unmerged changes or a question. Pinned sessions, drafts and whatever needs you stay. The choice of view belongs to the device, and an older Pcode on your Mac offers only Status.

A reply counts as read after it's been open for a second, so you can glance at a session without clearing its dot. A failure stays in **Needs You** while you read it. You can also clear or restore it on this device from the session menu. In **Running**, a hollow dot means the session's been quiet for a while. An hourglass means the turn ended but a command is still running.

**New Session** also lets you set that session's [context limit](composer.md#context-limit). It begins at your Mac's default for the project and model, which stays as it is.

On iPad, turn to landscape to keep the list beside the conversation. Tap a turn's work or the changed files to inspect them alongside the transcript in a wide window. In a narrower window they open in a sheet. Tap a file for a larger diff, and swipe from there through the rest.

With a hardware keyboard, use `⌘N` to start a session, `⌘K` to search, `⌃⌘←` and `⌃⌘→` to move between sessions, and `⌘Return` to send from the message box. Return by itself inserts a newline. As on Mac, `⌃⌘U` and `⌃⇧⌘U` go to the next and previous unread replies. `⌥⌘U` toggles the current session's read state, and `⇧⌘D` marks it done.

**Relay** lets your iPhone in from anywhere without Tailscale, also over cellular. Enter the address of a relay and click **Connect**. There is no public one yet; for now you [run your own](https://github.com/aweis89/pcode/blob/master/dev/relay.md) on Cloudflare. Phones you connected before learn of it by themselves the next time they connect. The app uses the direct connection while it works and switches to the relay when it doesn't, and back.

Every phone gets a key of its own, and **Phones** lists them with when each was last connected. Whoever has a connected phone can run commands on your Mac, so if you lose one, click **Remove…** beside it: it is cut off at once, and your other phones stay connected. **Reset Access** disconnects all of them.

What your phone and Mac say to each other is end-to-end encrypted: only the two of them can read it, not the network in between. Each checks that the other is the one it was connected to by the code. If the app says your Mac needs an update, or can't reach it after you updated only one of the two, update the other as well.

In the iPhone app, the mark beside your computer's name says whether you can control it right now: a green dot means it is connected and what you see is up to date. If it stops answering, the app says so within about half a minute, grays out what it last received and keeps trying. Tap the name to see all your computers, when each was last seen, and to **Ping** one or switch to it. The app can't wake a sleeping Mac, so turn on [**Keep Mac awake**](sessions.md) on one you want to reach from elsewhere.

A new session or fork opens as soon as you tap **Start** or **Fork**, with your message in it, while your Mac gets it ready. You can write the next message meanwhile. If it can't start, your message stays there with **Edit** and **Try Again**.

Tap **+** beside the message box to add screenshots and photos from your library, an image you copied, or any file up to 25 MB. Images go to the model with your message, and other files are saved on your Mac for it to read.

In an answer, drag the divider between matching screenshots to see what changed, or tap either side to open it full screen. From any picture or file you open, swipe on to the session's others, in the order they came. To start from the first, tap the picture button at the top on iPad, or **Attachments** in the controls menu on iPhone. Videos show a picture of what is in them. Tap to watch: small ones (up to 5 MB) are already loaded by the time you scroll to them, and larger ones download first.

A message leaves the box as soon as you tap Send and shows faded until your Mac has it, so you can keep typing or send another. Without a connection it waits and goes once there is one. If it can't be sent, tap **Try Again** or **Edit** under it.

At the top right of a session you see the lines it added and removed, with an icon for where they stand: uncommitted, not merged, merged, or how its pull request is doing. Tap it for the changed files and pull requests, then tap a file for its diff. Swipe, or use the arrows below, to go on to the next file and read them all in order. Tap a line, and another to pick all the lines between them, then **Add to Message** to ask about them. Long lines scroll sideways, and the button above the diff wraps them instead.

When a session has pushed work, a line under its last answer says whether **CI** is running, passed or failed, as [on the Mac](transcript.md). Tap it to open the checks on GitHub.

The iPhone and iPad app isn't in the App Store yet; for now you [build it from source](https://github.com/aweis89/pcode/blob/master/dev/ios.md).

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
| `popup_view` | `auto` | `auto` renders popups natively over the conversation; `popup` uses full-screen terminal popups |
| `conductor_model` / `conductor_effort` / `conductor_profile` | empty / `default` / empty | Dedicated model, effort, and profile for [Conductor](conductor.md) |
| `default_projects_dir` | `~/Projects` | Base directory where Conductor's `create_project` creates or clones repos when no path is given |
| `paced_scrollback` | `typed` | `rows`, `typed`, or `off`: streaming reveal pace for new sessions |
| `sandbox` | `off` | `on` or `off`: sandbox new sessions by default |
| `task_board` | `off` | `on` or `off`: add the [Board](board.md) extension, with the sidebar Backlog and `/todo` |
| `btw_auto_open` | `on` | `on` or `off`: auto-open the `/btw` side drawer when a background side answer finishes |

For all CLI and per-repository preferences, see [Configuration](../configuration.md), and for keyboard shortcuts, see [keyboard shortcuts](shortcuts.md).
