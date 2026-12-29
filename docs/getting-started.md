# Getting started

## Install

### Pcode.app (macOS)

On Apple Silicon Macs (macOS 15+), install **Pcode.app** with
[Homebrew](https://brew.sh/). The cask includes the native app, the `pcode`
CLI, `shfmt`, and [delta](https://dandavison.github.io/delta/) for
[richer terminal diffs](transcript.md#diffs-with-delta):

```sh
brew install --cask aweis89/tap/pcode    # upgrade later with: brew upgrade --cask aweis89/tap/pcode
```

Open **Pcode** from Applications or Spotlight for a native workspace window with
a project sidebar, transcript and composer, embedded shell (`⌘J`, reading your
Ghostty config), and a right-hand inspector for live diffs, sub-agents,
commands, and a browser you share with the agent. See [Tour of Pcode.app](app/index.md). Its
Files editor also supports [language servers](language-servers.md).

### Terminal CLI (macOS and Linux)

Requires Python 3.14 or newer.

With [Homebrew](https://brew.sh/) (CLI only):

```sh
brew install aweis89/tap/pcode           # add --HEAD to track master
```

With [uv](https://docs.astral.sh/uv/) (from [PyPI](https://pypi.org/project/pcode/)):

```sh
uv tool install --python 3.15 'pcode[claude]'
```

Drop `[claude]` if you don't use a Claude subscription (it bundles the ~200 MB
Claude Code CLI). Install `shfmt` and delta separately if you want them with uv.
To install from a git checkout instead, see [run from source](#run-from-source).

## Sign in and mix providers

Use the personal subscriptions you already pay for (Claude, Antigravity for
Gemini, and ChatGPT for Codex) alongside 25+ API providers in the same window.
You can switch models mid-turn without losing context, send a diff review or
test sweep to a worker on another provider, or open a `/side` thread on a second
model while the main turn keeps running.

**In Pcode.app:** the first launch asks you to connect a provider. Add more in
**Settings…** (`⌘,`) → **Providers**, then press `⌘L` in any session to
pick a model. See [Settings, profiles and usage](app/settings.md).

**In the terminal:** run `/login claude`, `/login antigravity` (requires the
`agy` CLI), or `/login openai-codex`, or launch straight into a model:

```sh
pcode -m claude:claude-sonnet-5          # Claude subscription
pcode -m antigravity:gemini-4-neon       # Antigravity subscription (via `agy`)
pcode -m openai-codex:gpt-5.6-luna       # ChatGPT subscription
pcode -m anthropic:claude-sonnet-5       # API key (ANTHROPIC_API_KEY, etc.)
```

`Ctrl+L` (or `/model`) switches models anytime, for this session. Add `--save` (`/model NAME --save`) to
start new sessions on it too. See [providers and models](providers.md) for the full list and
fallback chains, and [sub-agents](subagents.md) for delegation controls.

Already have work going in Claude Code, Antigravity, Grok Build or Codex? `/import`
[continues one of those sessions](sessions.md#continuing-a-session-from-another-tool) in pcode.

## Your first session

**In Pcode.app:** open a project (`⇧⌘N`), start a session (`⌘N`), pick a model
(`⌘L`), and send a prompt. Open the Inspector (`⌘I`) to watch live diffs in
**Files** (`⌥⌘1`) and sub-agents/commands in **Activity** (`⌥⌘2`), or press
`⌥⌘K` for **Conductor**.

**In the terminal:** start `pcode` inside a repository, or pass `-C` and an
initial prompt:

```sh
cd ~/src/my-app && pcode
pcode -C ~/src/my-app "What does this repository do? Cite the relevant files."
```

If pcode asks whether to trust a repository, that gates code the repo ships
(extensions and setup scripts); see
[trusting a repository's own code](configuration.md#trusting-a-repositorys-own-code).

!!! warning "The agent acts with your permissions"
    There is no approval prompt: the agent edits files and runs commands as
    you. Turn on the OS-level sandbox anytime with `/sandbox on` (or the
    title bar's **ⓘ** button in Pcode.app); see
    [write policy and shell sandbox](tools.md#write-policy-and-shell-sandbox-opt-in)
    and [tool permissions](tools.md#tool-permissions).

Four habits worth picking up on day one:

- Press **Enter** while the agent is working to steer the running turn with a
  correction or follow-up. `Ctrl+C` on an empty composer (or **Stop** in
  Pcode.app) cancels the turn.
- Use **`/side MESSAGE`** (or `/btw MESSAGE`, `Ctrl+Q`) to open a side thread
  beside a running turn without interrupting it. Ask a quick question, pull in a
  second opinion on another model, or hand off work to another session.
- Mix models on the fly: switch mid-turn with `⌘L` / `Ctrl+L`, override one
  prompt inline with `$provider:model+effort`, or ask the agent to delegate a
  review to another provider.
- Watch work live in Pcode.app's Inspector (`⌘I`, and the browser you share with
  the agent, `⌥⌘L`), jump to sessions waiting on you with Peek & Unread (`⌃⌘U`),
  or triage across projects in [Conductor](app/conductor.md) (`⌥⌘K`). In the
  terminal, use `/tools`, `/diffs`, and `Ctrl+G`
  ([scrollback and transparency](guide/scrollback.md)).

Conversations save automatically after your first prompt. `pcode --continue`
resumes the latest one in the current directory, and `/resume` browses them all.
For terminal Shift+Enter newlines, tmux, and 24-bit color, see
[terminal setup](terminal.md).

## Pick a workspace with `--launch`

When you open a fresh terminal outside a project, `pcode --launch` shows your
recent projects with active session counts:

```text
pcode

› ~/p/pcode     12 sessions · 2 running · 5m ago
  ~/p/website   3 sessions · 2d ago

enter new session  c continue  o open folder  q quit
```

Press **Enter** to start a new session, **`c`** to resume or attach to the
project's newest session (including one running in a
[background host](sessions.md#background-sessions)), or **`o`** to pick another
folder (tab completion and Finder drag-and-drop both work). If direnv is
installed and an `.envrc` applies, pcode launches through `direnv exec` so the
project's environment loads cleanly without leaking variables from another
directory.

To make the picker your terminal's startup screen, use `pcode --launch shell`.
That adds **`s`** for a plain shell in the selected project and drops you into a
login shell there when pcode exits instead of closing the window. In Ghostty:

```ini
initial-command = /bin/zsh -lc 'pcode --launch shell'
```

## Recommended: a worktree per session

If you run more than one session on a repository, give each its own git
worktree so agents never step on each other's edits:

```sh
pcode config project set worktree on   # this repository
pcode config set worktree on           # every repository
```

See [parallel agents](guide/parallel.md).

## Scripting with `--print`

`-p` / `--print` skips the interactive editor: the reply streams to stdout
(raw Markdown when piped), tool activity and errors go to stderr, and the exit
code reflects turn status. With no prompt argument it reads from stdin.

```sh
pcode -p "Which files handle sessions?" > answer.md
git diff | pcode -p --no-save "Review this diff"
pcode -p --continue "And the tests for those?"
```

Combine with `--attach` to script a running background session; see
[scripting a running host](sessions.md#scripting-a-running-host).

For shell tab-completion (including live `--attach` session IDs), run
`pcode --completions zsh` (also supports `bash` and `fish`).

## Run from source

From a checkout with [uv](https://docs.astral.sh/uv/):

```sh
make install                                           # lockfile-constrained editable install
uv run pcode -m openai-codex:gpt-5.6-luna              # or run directly from the checkout
```

`make install` pins dependencies to `uv.lock` (unlike a bare `uv tool install`,
which resolves afresh from PyPI). Pass `make install EXTRAS=` to skip the
[`claude:` extra](providers.md#claude-code-provider). Install `shfmt` and
[delta](https://dandavison.github.io/delta/) yourself for formatted shell
commands and [richer diffs](transcript.md#diffs-with-delta).
