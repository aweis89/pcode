# Pcode.app tour

Pcode.app is a native macOS app for running many coding agents at once across
repositories. It uses the same agent, sessions, logins, and settings as the
`pcode` CLI, so anything you start in a terminal can be picked up in the app
and vice versa.

![Pcode.app workspace on acme-api with sidebar, transcript, composer, Files diff inspector, and title-bar usage meters](../assets/screenshots/app/hero-light.png#only-light)
![Pcode.app workspace on acme-api with sidebar, transcript, composer, Files diff inspector, and title-bar usage meters](../assets/screenshots/app/hero-dark.png#only-dark)

*One native window: projects and unread sessions on the left, transcript and composer in the middle, live diffs on the right, and subscription usage meters in the title bar.*

## Why a native Mac app instead of terminal tabs

Pcode.app is written in Swift and AppKit on top of
[Ghostty](https://ghostty.org/)'s terminal core. There is no Electron and no
web view for your conversation (the only web view is the optional built-in
browser).

- **Smooth native rendering:** crisp typography, syntax-highlighted code blocks,
  smooth text reveal, and a layout engine built so visible answer text never
  jumps upward when tool rows above fold or settle.
- **Fleet visibility with Peek:** the sidebar groups sessions in the current
  Space by status (Inbox/waiting on top, running below, idle after that), and
  hovering any row floats a **Peek** card where you can read the latest reply
  and send a follow-up without switching sessions.
- **Command palette:** `⌘K` finds sessions, projects, tasks, and browser tabs
  in this Space. You can also jump to Settings panes or run an app action
  and see its shortcut.
- **Side-by-side observability:** live diffs render in **Files** (`⌥⌘1`) as the
  agent writes them, sub-agent streams and command outputs run live in
  **Activity** (`⌥⌘2`), and a docked **Browser** (`⌥⌘3`) handles localhost
  testing with private login handoff.
- **Cross-provider orchestration:** run Claude, Antigravity, and ChatGPT
  subscriptions together with live title-bar usage meters (`⇧⌘U`), cross-provider
  sub-agents, side threads, [Conductor](conductor.md), and the
  [Task Board](board.md). See [working with many agents](agents.md).

## Persistent sessions and restarts

Each session runs in its own background [session host](../sessions.md#background-sessions),
and the window is a view onto it. Sessions started from a terminal
(`pcode --host`) or by a schedule appear in the sidebar too, and clicking one
attaches the window to it.

| Action | What happens to your sessions |
| --- | --- |
| Switch to another session | The one you left keeps running |
| Leave a session idle and out of view | Put to sleep after five minutes to free memory and revived when selected (running turns and sessions with an open shell are left alone) |
| Close a session (`⌘W`) | Its process stops; the saved conversation stays in the sidebar |
| Close a window | Running turns continue in the background |
| **Pcode > Restart Pcode…** | Moves sessions (including running turns) to the background, restarts the app after an update, and reattaches them; only open bottom shells and empty drafts are dropped |

## Layout at a glance

- **[Spaces and windows](sessions.md#spaces-and-windows):** group projects and
  tabs into Spaces like Work and Personal. Switch Spaces at the bottom of the
  sidebar or open them in separate windows. At the top, choose a surface:
  Sessions, Browser, Board, or Terminal (`⌃⌘1`–`4`).
- **Sidebar (`⌥⌘S`):** projects, status-grouped sessions, Unread filter
  (`⌃⌘U`), session search (`⇧⌘O`), and floating **Peek** cards. See
  [projects and sessions](sessions.md).
- **Conversation & composer:** **Activity | Split | Results** at the top of the main
  session ([transcript](transcript.md): live Activity while a turn runs,
  artifact-native Results once it settles), [composer](composer.md) with
  model/effort/sandbox controls and inline `$provider:model` overrides, `/side`
  drawer (`Ctrl+Q`), and conversation tree (`⌥⌘T`).
- **Inspector (`⌘I`, expand with `⇧⌘F`):**
  - **Files (`⌥⌘1`, Quick Open `⌘P`):** pre-disk live diffs, branch review,
    native source editor with [language servers](../language-servers.md), and
    `⌘L` line references. See [files and changes](files.md).
  - **Activity (`⌥⌘2`):** live plan progress, cross-provider sub-agents you can
    answer or steer directly, and full shell/job output. See
    [activity and sub-agents](activity.md).
  - **Browser (`⌥⌘3`):** browse beside a session. Run `/browser` to share a tab
    or stop sharing. See [the built-in browser](browser.md).
- **Shell under the session (`⌘J`):** a per-session Ghostty shell opened in the
  session's worktree for running your own commands without leaving the window
  (`⌘J` hides and shows it without ending it; `⌘W` inside it closes the shell).
- **Quick access:** [Conductor](conductor.md) (`⌥⌘K`),
  [Task Board](board.md) (`⌥⌘B`), and [Browser](browser.md) (`⌥⌘G`).

## Install

Requires an Apple Silicon Mac on macOS 15 or later:

```sh
brew install --cask aweis89/tap/pcode
```

That installs both Pcode.app and the `pcode` CLI. Sign in under **Settings >
Profiles > AI Logins** (`⌘,`) and press `⇧⌘N` to open a repository. See
[getting started](../getting-started.md) and
[settings, profiles and usage](settings.md).

!!! note "Using the terminal editor inside the app"
    Set `pcode config set native_composer off` if you prefer pcode's terminal
    editor over the native composer.
