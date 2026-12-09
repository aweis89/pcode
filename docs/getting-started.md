# Getting started

## Install

### Pcode.app (macOS)

On Apple Silicon Macs (macOS 15 or later), install **Pcode.app** with
[Homebrew](https://brew.sh/). The cask installs the native macOS app alongside
the `pcode` CLI, `shfmt` for command formatting, and
[delta](https://dandavison.github.io/delta/) for
[richer terminal diffs](transcript.md#diffs-with-delta):

```sh
brew install --cask aweis89/tap/pcode
```

To update or remove it:

```sh
brew upgrade --cask aweis89/tap/pcode    # without --cask, upgrades only the CLI
brew uninstall --cask pcode              # leaves the CLI; `brew uninstall pcode` removes it
```

Open **Pcode** from Applications or Spotlight. It opens straight into a native
workspace window with a project sidebar, natively rendered transcript and
composer, and a right-hand inspector for live diffs, sub-agents, commands and a
built-in browser. See [Tour of Pcode.app](app/index.md) for a walkthrough.

Pcode.app installs beside stock Ghostty, reads your Ghostty config for its
embedded shell (`⌘J`), and updates through Homebrew. Because the app is ad-hoc
signed rather than notarized, the cask clears its quarantine flag on install; a
copy downloaded by hand is blocked by Gatekeeper. Its Files editor also supports
[language servers](language-servers.md) for jump to definition and completions.

### Terminal CLI (macOS and Linux)

pcode requires Python 3.14 or newer. The installers below use Python 3.15;
CI tests both on Linux and macOS.

With [Homebrew](https://brew.sh/) (CLI only):

```sh
brew install aweis89/tap/pcode           # add --HEAD to track master
brew update && brew upgrade aweis89/tap/pcode
brew uninstall pcode && brew untap aweis89/tap
```

### With uv

pcode is on [PyPI](https://pypi.org/project/pcode/), so
[uv](https://docs.astral.sh/uv/) can install the CLI into its own environment:

```sh
uv tool install --python 3.15 'pcode[claude]'    # `claude` adds Claude subscription support
uv tool upgrade pcode
uv tool uninstall pcode
```

Leave out `[claude]` if you don't use a Claude subscription: it bundles the
Claude Code CLI, over 200 MB installed. Homebrew also adds `shfmt` and delta, which uv
doesn't; install them yourself if you want them.

To install from a checkout instead, see [run from source](#run-from-source).

## Sign in and pick a model

Use personal subscriptions you already have — **Claude**, **Antigravity**
(Gemini), and **ChatGPT (Codex)** — through each provider's official SDK or
CLI, or connect any of 25+ API providers. You can mix providers in the same
window, switch models mid-turn, and delegate sub-agents across providers.

**In Pcode.app:** open **Settings…** (`⌘,`) → **Profiles** → **AI Logins** to
sign into Claude, Antigravity, or ChatGPT, or configure API keys per profile.
Press `⌘L` in any session to pick a model across every connected provider. See
[Settings, profiles and usage](app/settings.md).

**In the terminal:** run `/login claude`, `/login antigravity` (requires the
`agy` CLI), or `/login openai-codex` inside pcode, or launch directly with `-m`:

```sh
pcode -m claude:claude-sonnet-5          # Claude subscription, via Claude Code's own login
pcode -m antigravity:gemini-4-neon       # Antigravity subscription, via the `agy` CLI
pcode -m openai-codex:gpt-5.6-luna       # ChatGPT subscription
pcode -m anthropic:claude-sonnet-5       # with ANTHROPIC_API_KEY set; other providers work the same way
```

Ctrl+L (or `/model`) opens a model picker at any time, and the model you pick
is saved, so later a bare `pcode` is enough. See
[providers and models](providers.md) for every provider.

## Your first session

**In Pcode.app:** click a folder or press `⇧⌘N` to open a project in the
sidebar, press `⌘T` (or `⌘N`) for a new session, pick a model with `⌘L`, and
send a prompt. While the agent works, open the side panel (`⌘I`) to watch live
diffs in **Files** (`⌥⌘1`) and every sub-agent and command in **Activity**
(`⌥⌘2`), or press `⌥⌘K` to open **Conductor**.

**In the terminal:** pcode works in the current directory. Start it in a
repository, or point it at one with `-C`:

```sh
cd ~/src/my-app && pcode
pcode -C ~/src/my-app "What does this repository do? Cite the relevant files."
```

A prompt on the command line is sent as the first message, then the editor
opens as usual. You can start typing straight away, before the editor has
finished loading. If pcode asks whether to trust the repository, that's about
running code the repository ships (its extensions and setup scripts); see
[trusting a repository's own code](configuration.md#trusting-a-repositorys-own-code).

!!! warning "The agent acts with your permissions"
    There is no approval prompt: the agent edits files and runs commands as
    you. Turn on the opt-in OS-level sandbox anytime with
    `/extensions on sandbox` ([write policy and shell sandbox](tools.md#write-policy-and-shell-sandbox-opt-in)),
    and see [tool permissions](tools.md#tool-permissions).

A few things worth knowing on day one:

- **Enter while the agent is working** steers the running turn with your
  message. `Ctrl+C` (with an empty composer, or clicking the red **Stop** button
  in Pcode.app) cancels it.
- **Inspector (`⌘I`)** in Pcode.app shows live diffs in **Files** (`⌥⌘1`),
  every sub-agent and shell command in **Activity** (`⌥⌘2`), and a built-in
  **Browser** (`⌥⌘4`). In the terminal, use **`/tools`**, **`/diffs`**, and
  **Ctrl+G** ([scrollback and transparency](guide/scrollback.md)).
- **`/side MESSAGE`** (or `/btw MESSAGE`, `Ctrl+Q`) opens a side thread beside
  the running turn without interrupting it, for quick questions, second-opinion
  discussions with main (optionally on another model), or managing other
  sessions.
- **Peek & Unread (`⌃⌘U`)** in Pcode.app let you jump straight to sessions
  waiting on you, preview another session over the current one, and send it a
  quick reply without switching away ([projects and sessions](app/sessions.md)).
- **Conductor (`⌥⌘K`)** coordinates sessions for one project or across all of
  your projects, with **Summarize Inbox** to triage what needs you
  ([Conductor](app/conductor.md)).
- **`/help`** lists every command.

For terminal Shift+Enter newlines, tmux configuration, and 24-bit color (which
the default `frame_style shaded` relies on), see [terminal setup](terminal.md).

Conversations save automatically once you send the first prompt.
`pcode --continue` resumes the latest one in this directory, and `/resume`
browses them all.

## Pick a workspace with `--launch`

`pcode --launch` lists the projects you have sessions in, newest first, with
how many sessions each has and how many are running in the background. It's for
the moments you aren't in a project yet, such as a terminal window that just
opened in your home directory.

```text
pcode

› ~/p/pcode     12 sessions · 2 running · 5m ago
  ~/p/website   3 sessions · 2d ago

enter new session  c continue  o open folder  q quit
```

- **Enter** starts a new session in the selected project.
- **`c`** continues the project's newest session, even one that ran in a
  worktree or subdirectory, attaching if it's running in a
  [background host](sessions.md#background-sessions).
- **`o`** asks for any other folder. Tab completes, and a folder dragged in
  from Finder works too.

The current directory is listed first unless it's your home directory.
Sessions from a git worktree count toward their repository. Sessions that never
got a prompt aren't counted, and scratch directories under `/tmp` or the system
temp folder are left out unless you start from one. With no sessions yet, the
screen says so and **Enter** asks for a folder.

If direnv is installed and an `.envrc` applies to the project, pcode starts
through `direnv exec`, so the project's variables are there even though no shell
prompt ever loaded them. It does the same when the shell you launched from has
another project's variables loaded, so they don't leak across. A blocked
`.envrc` stops the launch with direnv's message; run `direnv allow` there.

`--model`, `--host`, `--worktree`, `--no-save` and `--session-dir` pass through
to the session it starts (only `--host` and `--session-dir` when continuing,
since a session keeps its own model).

To make it what a terminal opens with, use `pcode --launch shell` as the
terminal's launch command. That adds **`s`** for a plain shell in the selected
project, and leaves you in a login shell there when pcode quits (even by
Ctrl-C) instead of closing the window. Quitting the picker gives you a shell
where you started. In Ghostty:

```ini
initial-command = /bin/zsh -lc 'pcode --launch shell'
```

## Recommended: a worktree per session

If you'll run more than one session on a repository, give each its own git
worktree so they can't trample each other's edits:

```sh
pcode config project set worktree on   # this repository
pcode config set worktree on           # every repository
```

See [parallel agents](guide/parallel.md).

## Scripting with `--print`

`-p`/`--print` skips the editor: the reply goes to stdout, tool activity and
errors to stderr, and the exit status says whether the turn succeeded. Without
a prompt argument it reads one from stdin.

```sh
pcode -p "Which files handle sessions?" > answer.md
git diff | pcode -p --no-save "Review this diff"
pcode -p --continue "And the tests for those?"
```

On a terminal the reply is rendered Markdown; piped or redirected it's the
Markdown source, streamed as it arrives. With `--attach`, `--print` sends the
prompt to a running background session instead; see
[scripting a running host](sessions.md#scripting-a-running-host).

## Shell completion

`pcode --completions SHELL` prints a completion script for `zsh`, `fish`, or
`bash`. It's generated from the installed version, so regenerate after
upgrading. `--attach` completes the IDs of running sessions.

```sh
pcode --completions zsh > ~/.zsh/completions/_pcode   # directory must be on $fpath
pcode --completions fish > ~/.config/fish/completions/pcode.fish
echo 'eval "$(pcode --completions bash)"' >> ~/.bashrc
```

## Run from source

With [uv](https://docs.astral.sh/uv/), from a checkout:

```sh
make install                                           # lockfile-constrained editable install as `pcode` everywhere
uv run pcode -m openai-codex:gpt-5.6-luna              # or run directly from this checkout
```

`make install` constrains dependencies to `uv.lock`, whereas a bare
`uv tool install --python 3.15 --editable '.[claude]'` resolves dependencies
afresh from PyPI. The `claude` extra adds
[`claude:` models](providers.md#claude-code-provider) and bundles the Claude
Code CLI (over 200 MB installed). Leave it out with `make install EXTRAS=` (or
`uv tool install --python 3.15 --editable .`) if you don't need them. Install
`shfmt` yourself for formatted commands in `/tools`; without it, pcode uses a
simpler built-in formatter. Likewise, install
[delta](https://dandavison.github.io/delta/) for
[richer diffs](transcript.md#diffs-with-delta); without it, diffs use Rich.
