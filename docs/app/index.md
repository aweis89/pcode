# Pcode.app tour

Pcode.app is pcode as a native macOS app: one window with your projects and
sessions down the left, the conversation in the middle, and files, activity
and a browser on the right. This page names every region of that window, says
what it is for, and points to the page that covers it in depth.

![Pcode.app workspace on acme-api with sidebar, transcript, composer, Files diff inspector, and title-bar usage meters](../assets/screenshots/app/hero-light.png#only-light)
![Pcode.app workspace on acme-api with sidebar, transcript, composer, Files diff inspector, and title-bar usage meters](../assets/screenshots/app/hero-dark.png#only-dark)

*One native window on acme-api: projects and unread sessions on the left, transcript and composer in the middle, live diffs on the right, and subscription usage meters in the title bar.*

## A native Mac app

Pcode.app is written in Swift on top of [Ghostty](https://ghostty.org/)'s
terminal core. It is not Electron and the conversation is not a web page. The
only web view in the app is the built-in browser. In practice that means:

- **The transcript is drawn natively.** Answers stream in and scroll
  smoothly, and text selects, copies and searches the way it does in any Mac
  app. See [the transcript](transcript.md).
- **The composer is a real text field.** Standard Mac editing keys and undo
  work, and you can start typing before the session has finished starting.
  See [the composer](composer.md).
- **It uses the system's menus, shortcuts and notifications.** Commands are
  in the menu bar, a session that needs you raises a macOS notification, and
  the Dock icon counts unread sessions. See [keyboard shortcuts](shortcuts.md).
- **It follows light and dark appearance**, with a theme for each. See
  [Appearance](#appearance).

The app and the `pcode` command are the same agent with the same sessions,
settings and logins. Anything you start in one can be continued in the other.

### Install

Pcode.app needs an Apple Silicon Mac on macOS 15 or later. Install it with
Homebrew, which also installs the `pcode` command:

```sh
brew install --cask aweis89/tap/pcode
```

Signing in to a model provider is covered in
[getting started](../getting-started.md#pcodeapp-macos) and
[providers](../providers.md).

## How the app runs sessions

Each session runs in its own background process, a
[session host](../sessions.md#background-sessions), and the window is a view
onto it. That is why a turn keeps running while you read another session, and
why closing the window or quitting the app does not end your work.

There is one main window. Sessions are not tabs or separate windows: every
session lives in this window, and picking one in the sidebar swaps which is
shown. The ones you are not looking at keep going.

Sessions the app did not start show up too. One started from a terminal with
`pcode --host`, or by a schedule, is listed in the sidebar as a background
session, and clicking it attaches the window to it.

## The window, region by region

### Title bar

The title bar describes the session you are looking at. From left to right:

| Element | What it does |
| --- | --- |
| Sidebar button | Switches the sidebar between always visible and auto-hide (`⌥⌘S`). When auto-hidden, it slides in when the pointer reaches the window's left edge |
| Project pill | The project's name, and the session's worktree when it has one |
| Session title | The title, with a spinner or status dot while the session is running, waiting on you or failed |
| `+N −M` chip | Lines the session has added and removed. Click it to open the session's changes in the inspector. Shown once the session has edits |
| Usage meters | Percentages of your Claude, Codex and Antigravity subscription limits, for the provider this session uses and any others you used recently. Click, or press `⇧⌘U`, for the **Plan Usage** panel. See [settings, profiles and usage](settings.md) |
| Shell, board and browser buttons | Show the [shell](#a-shell-under-the-session) under this session (`⌘J`), the [Task Board](board.md) (`⌥⌘B`, experimental) and the [Global Browser](browser.md) (`⌥⌘G`) |
| Conductor button | Opens [Conductor](conductor.md) (`⌥⌘K`). It carries a dot when sessions are unread |
| Inspector button | Shows or hides the inspector (`⌘I`) |

With no session open, the title reads `pcode` and the usage meters stay.

### Sidebar

The sidebar lists your projects and, under each, its sessions. It is where
you start, find, fork, pin and archive sessions. Two things in it matter most
when several agents are working:

- **Unread and Inbox.** A session whose turn finished while you were elsewhere
  gets a blue dot, and each project sorts the sessions that need you (a
  question, an approval, a failure, an unread answer) to the top.
- **Peek.** Rest the pointer on a session row to read it in a floating card
  without leaving the session you are in. The card has that session's
  composer, so you can send a quick reply from there.

The toolbar at the top of the sidebar has session search, the **Unread**
filter, the sort control, new session, and open or add project. Drag the sidebar's right edge to resize it; double-click
the edge to reset it. All of this is covered in
[projects and sessions](sessions.md).

![Floating Peek card over the active session showing another session's answer and quick-message composer](../assets/screenshots/app/peek-card-light.png#only-light)
![Floating Peek card over the active session showing another session's answer and quick-message composer](../assets/screenshots/app/peek-card-dark.png#only-dark)

*Peeking at another session floats its latest answer and a ready-to-send composer over your current view.*

### The session

The middle of the window is the session itself. It has three parts.

**The transcript** shows the conversation: your prompts, the agent's answers,
and a row for every tool call, which you can expand to see the command and
its output or the diff of an edit. `⌥⌘3` opens the conversation tree. See
[the transcript](transcript.md).

**The composer** at the bottom is where you write. Type `/` for commands and
`@` for files, press `⌘L` to pick the model, and `⇧Return` for a new line.
Model, effort and access controls are in its toolbar. When the agent asks for
approval, or a turn fails, the notice appears just above it. See
[the composer](composer.md).

**The task strip** sits with the composer and shows the agent's plan as a
progress meter such as `Plan 2/7`. Click it for the checklist. See
[the composer](composer.md) and [activity and sub-agents](activity.md).

### Inspector

The inspector is the panel on the right, opened with `⌘I` or the title bar
button. On a wide window it sits beside the session; on a narrow one it slides
over it. `⇧⌘F` expands it to the full width and back. It has three tabs, each
showing a dot while something in it is live and a count of what it holds.

| Tab | Key | What it is for |
| --- | --- | --- |
| **Files** | `⌥⌘1` | Diffs of what the session changed, updating live as the agent edits, plus the project's file tree and a source viewer and editor. `⌘P` opens a file by name. See [files and changes](files.md) |
| **Activity** | `⌥⌘2` | The plan, every sub-agent and what it is doing, and every command the agent ran with its output, including background jobs. See [activity and sub-agents](activity.md) |
| **Browser** | `⌥⌘4` | A browser the agent can drive and you can take over. See [the built-in browser](browser.md) |

![Inspector open on the Activity tab showing the plan, two cross-provider sub-agents, and shell commands](../assets/screenshots/app/activity-overview-light.png#only-light)
![Inspector open on the Activity tab showing the plan, two cross-provider sub-agents, and shell commands](../assets/screenshots/app/activity-overview-dark.png#only-dark)

*The right-hand inspector with Files, Activity and Browser tabs — here showing the plan, two cross-provider sub-agents, and shell commands.*

### Drawers, cards and overlays

A few things appear over or beside the session when you ask for them:

- **Side threads.** `/btw` or `Ctrl+Q` in the composer opens a side thread in
  a drawer on the right, for a question that should not interrupt the main
  turn. See [side threads](../side-questions.md).
- **Peek cards**, opened from the sidebar as described above.
- **Notification cards** slide in at the top right when a session you are
  not looking at needs you. See [projects and sessions](sessions.md).
- **Plan Usage**, the usage panel (`⇧⌘U`).
- **Pickers and sheets**: the project panel (`⇧⌘N`), session search (`⇧⌘O`),
  the fork sheet (`⇧⌘B`) and the model picker (`⌘L`).

`Esc` closes whichever of these is on top.

## First launch and empty states

### A new window

With no session open, the window shows the **Open a project** panel in place
of a session. It lists the projects pcode already knows about.

1. Type to filter the list, or type a path such as `~/code/acme-api`. `Tab`
   completes the path.
2. Press `Return` to start a session there, or `⌘Return` to add the project to
   the sidebar without starting one.

You can also click **Browse…** to choose a folder, or drop a folder from
Finder onto the panel. Later, `⇧⌘N` brings the same panel up over the session
you are in.

![Open a project launcher panel listing acme-api, acme-web, and acme-infra with keyboard hints](../assets/screenshots/app/open-a-project-light.png#only-light)
![Open a project launcher panel listing acme-api, acme-web, and acme-infra with keyboard hints](../assets/screenshots/app/open-a-project-dark.png#only-dark)

*The Open a project panel lists your recent repositories with keyboard navigation and a Browse… button.*

### A new session

A new session opens as a draft: nothing has been sent, and nothing is saved
until you send the first prompt. In place of a transcript it shows:

- the project's name, with the branch and worktree it will work in;
- **Recent**, up to four of the project's latest sessions, in case you meant
  to continue one of them (click to open it);
- a line of key hints: `/` commands, `@` files, `⌘L` model, `⇧Return` newline.

The inspector's Files tab reads **New session** until the agent makes its
first edit, then shows diffs as they land. A draft you leave without typing
anything is discarded.

![New draft session in acme-api with branch indicator, recent sessions, key hints, and composer](../assets/screenshots/app/new-session-draft-light.png#only-light)
![New draft session in acme-api with branch indicator, recent sessions, key hints, and composer](../assets/screenshots/app/new-session-draft-dark.png#only-dark)

*A new draft session before the first prompt: project and branch, recent sessions to resume, key hints, and the composer below.*

### Trusting a repository

A repository can ship code that runs when a session starts. The first time
you start a session in one that does, a notice above the composer asks **Trust
this repository?** and names what would run. Choose **Trust** to allow it from
now on, or **Not now** to start without it. See
[trusting a repository's own code](../configuration.md#trusting-a-repositorys-own-code).

## Windows, shells and quitting

### Other windows

The main window is the only one that holds sessions. Three things can live in
windows of their own: [Conductor](conductor.md) and the
[Global Browser](browser.md), which each have a pop-out button, and Settings.

### A shell under the session

Press `⌘J`, or click the terminal button in the title bar, to open a
shell along the bottom of the current session. It is a full terminal, opened
in the session's directory, for running the tests or `git status` yourself
without leaving the app.

- Each session has its own shell. `⌘J` hides and shows it without ending it.
- Drag its top edge to resize it.
- `⌘W` with the keyboard in the shell closes the shell, not the session.
- A session with a shell is never put to sleep.

The shell uses your Ghostty configuration if you have one. There are no
terminal tabs or split panes; the app's window is for sessions.

!!! note "Terminal editor in the app"
    `pcode config set native_composer off` makes each session take input in
    pcode's terminal editor instead of the native composer. See
    [configuration](../configuration.md#sessions-and-worktrees).

### Closing, sleeping and quitting

| Action | What happens to your sessions |
| --- | --- |
| Switch to another session | Nothing. The one you left keeps running |
| Leave a session idle and out of view | After five minutes it is put to sleep to free memory. It stays in the sidebar and starts again when you select it. A session with a turn running, or a shell open, is left alone |
| Close a session (`⌘W`, or **Close Session** in its menu) | Its process stops. The conversation is saved and stays in the sidebar |
| Close the window | Sessions keep running. **File > New Window** or clicking the Dock icon brings the window back |
| Quit Pcode | The window's sessions are listed again at next launch, and each starts when you first select it |

How long a session's background process keeps going with nothing attached is
explained in [idle hosts stop](../sessions.md#idle-hosts-stop).

### Restart Pcode…

**Pcode > Restart Pcode…** restarts the app without interrupting work, which
is what you want after an update. Sessions move to the background, running
turns included, the app quits and starts again, and the sessions reopen. Two
things do not survive: shells under sessions, and drafts that have not had a
first turn yet. The confirmation says how many sessions will carry over.

### Updates

Pcode.app updates through Homebrew. **Pcode > Check for Updates...** shows the
command and offers **Copy Command**:

```sh
brew upgrade --cask aweis89/tap/pcode
```

Then use **Restart Pcode…** to move onto the new version.

## App-wide views

These are about all your sessions rather than one, and each is in the **View**
menu.

| View | Key | What it is |
| --- | --- | --- |
| [Conductor](conductor.md) | `⌥⌘K` | An agent that knows about your other sessions. Ask what they are up to, have it open or start sessions, or have it summarize your Inbox. Scope it to **All projects** or to one project |
| [Global Browser](browser.md) | `⌥⌘G` | A browser that belongs to no session. It fills the session area, or pops out into its own window |
| [Task Board](board.md) | `⌥⌘B` | Experimental. A Kanban board of tasks per project, with a backlog that agents can file into. Turn it on in **Settings > General > Experimental** or with `pcode config set experimental on` |

For running several agents at once, including sub-agents on other providers'
models, sessions that coordinate with each other, side threads for a second
opinion and the backlog, see [working with many agents](agents.md).

## Where things are

| To do this | Go here | Page |
| --- | --- | --- |
| See which sessions need you | Sidebar: blue dots, the Inbox at the top of each project, the **Unread** filter | [Projects and sessions](sessions.md) |
| Check on a session without switching to it | Rest the pointer on its sidebar row (Peek) | [Projects and sessions](sessions.md) |
| Reply to a session without switching to it | Type in the Peek card's composer | [Projects and sessions](sessions.md) |
| Find an old session | `⇧⌘O` | [Projects and sessions](sessions.md) |
| Try another approach without losing this one | **File > Fork Session…**, `⇧⌘B` | [Projects and sessions](sessions.md) |
| Review what changed | Inspector **Files** tab (`⌥⌘1`), or the `+N −M` chip in the title bar | [Files and changes](files.md) |
| Open a file by name | `⌘P` | [Files and changes](files.md) |
| See what a sub-agent is doing | Inspector **Activity** tab (`⌥⌘2`) | [Activity and sub-agents](activity.md) |
| See a command's full output | Expand its row in the transcript, or the **Activity** tab | [Activity and sub-agents](activity.md) |
| Follow the agent's plan | The task strip by the composer | [The composer](composer.md) |
| Switch model | `⌘L` | [The composer](composer.md) |
| Change reasoning effort | `⌥⌘N` and `⌥⌘P` | [The composer](composer.md) |
| Ask a side question | `/btw` or `Ctrl+Q` in the composer | [Side threads](../side-questions.md) |
| Go back to an earlier point in the conversation | Conversation tree, `⌥⌘3` | [The transcript](transcript.md) |
| Watch or take over the agent's browser | Inspector **Browser** tab (`⌥⌘4`) | [The built-in browser](browser.md) |
| Ask about all your sessions at once | Conductor, `⌥⌘K` | [Conductor](conductor.md) |
| Use another provider's model for a sub-agent | Name `provider:model` in your prompt (or `/subagents`); watch in Activity (`⌥⌘2`) | [Working with many agents](agents.md) |
| Pair a stronger model with a faster/cheaper one | **Settings > Profiles > Model Teams** + `⌘L`, or `/advisor` | [Model teams and advisor](../model-teams.md) |
| See how much of your plan is left | Usage meters in the title bar, `⇧⌘U` | [Settings, profiles and usage](settings.md) |
| Run a command yourself | Shell under the session, `⌘J` | This page |
| Open the session's folder in your editor | `⌘O` | [Keyboard shortcuts](shortcuts.md) |
| Change fonts, theme or logins | **Pcode > Settings…** | [Settings, profiles and usage](settings.md) |

## Appearance

The app follows the system's light and dark appearance and switches as the
system does. **Settings > General** has a **Light Theme** and a **Dark Theme**
picker, each with a short list of featured themes. Left at **Ghostty Config
(default)**, a picker uses the theme from your Ghostty configuration, and
choosing one here changes Pcode only.

`⌘+` and `⌘-` change the text size across the whole window (transcript,
composer, diffs and shell together) and `⌘0` resets it. Fonts, weight and
transcript style are in [settings, profiles and usage](settings.md).
