# Conductor

Conductor is a coordinator for your other sessions. Ask it what your agents are
up to, have it open or start sessions for you, mark them read or done, and
steer work that is already running. Point it at one project when you want that
project's picture, or at all of them when you want the whole fleet.

It is an agent like any other, with one difference: its job is the sessions,
not the code. It reads, asks and delegates; the editing happens in the project
sessions it manages.

![Docked Conductor card scoped to acme-api showing fleet counts and quick actions](../assets/screenshots/app/conductor-docked-light.png#only-light)
![Docked Conductor card scoped to acme-api showing fleet counts and quick actions](../assets/screenshots/app/conductor-docked-dark.png#only-dark)

*Conductor docked on the right, scoped to acme-api, with fleet status and one-click actions like Summarize Inbox.*

## Opening it for one project or for all of them

| To open Conductor | Do this | Scope you get |
| --- | --- | --- |
| From anywhere | `⌥⌘K`, **View > Conductor**, or the sparkles button in the title bar | The scope you used last (**All projects** the first time) |
| For one project | Hover the project's header in the sidebar and click the sparkles button (**Open Conductor for acme-api**), or choose **Open in Conductor** from the project's menu | That project |
| From the Task Board | **Summarize Inbox** on the [board](board.md) | The board's project |

The scope chip at the left of Conductor's header shows where it is pointed:
**All projects**, or a project's name. Click it to switch. The menu lists
**All projects** and then every project in Conductor's profile.

When you open Conductor with `⌥⌘K` and it is not in the middle of a turn, it
follows the window: it switches to the profile of the project you are looking
at, and if its scope is a project, that project becomes the one in view (the
open Task Board's project, otherwise the selected session's). Opening it from a
project's header always pins that project.

You can also set the starting scope in **Settings > General > Conductor**, under
**Scope**: **All projects** or **Current project**.

### What the scope changes

The scope is a focus, not a fence. It decides what Conductor counts, what its
shortcuts ask, and what it assumes you mean:

- The counts under the header (**unread**, **running**, **needs you**) cover
  only the scoped project.
- The quick actions and **Summarize Inbox** name the project: "Summarize Inbox
  for acme-api" rather than a summary across your projects.
- **Mark all N unread as read** only touches that project's sessions.
- Each message you send carries the current scope, the session you have
  selected, and the live counts, so "this project" and "this session" mean what
  is on screen.

Conductor can still reach another project if you name it. With **All
projects**, it is also told which project is in the window, so "start a session
here" still works.

Conductor works inside one account profile at a time and lists that profile's
projects. If you have more than one profile, switch from the **…** menu
(**Profile**), or from the profile chip when Conductor is in its own window.
Each profile keeps its own Conductor conversation.

## Summarize Inbox

Your Inbox is every session that is unread, waiting for input, or failed.
**Summarize Inbox** asks Conductor to read those sessions and tell you which
are finished and which still need you, so you don't have to open each one.

You find it in five places: the checkmark icon in Conductor's header (orange
when something is waiting or failed, accent-coloured when there is only unread
work), the **…** menu, the first quick action on an empty Conductor (with the
Inbox count as a badge), the **Summarize Inbox** button in Conductor's own
window, and the [Task Board](board.md).

Clicking it sends a fixed prompt into the current Conductor conversation, as if
you had typed it. Conductor then:

1. Lists the sessions in scope as the sidebar shows them.
2. Checks the ones flagged as needing attention, failed turns, and unread or
   open idle sessions by reading their transcripts. With more than three, it
   hands the reading to parallel read-only workers.
3. Asks a session a read-only side question only when its last turn leaves it
   unclear whether the code, git or pull request work finished.
4. Reports in three groups: **Needs you** (questions, blockers, failures),
   **Not actually done** (unfinished work or missed repository rules), and
   **Ready to mark read/done**. Each item gets one or two lines.
5. Offers to mark the finished ones read or done, or to nudge the unfinished
   ones.

Nothing is marked or nudged until you say so. The button is disabled while
Conductor is working on a turn.

![Docked Conductor after running Summarize Inbox on acme-api showing Needs you, Still running, and Ready to mark done groups](../assets/screenshots/app/conductor-summarize-inbox-light.png#only-light)
![Docked Conductor after running Summarize Inbox on acme-api showing Needs you, Still running, and Ready to mark done groups](../assets/screenshots/app/conductor-summarize-inbox-dark.png#only-dark)

*Summarize Inbox triages every session in scope into Needs you, Still running, and Ready to mark done.*

## The card, the window, and closing it

Conductor docks as a card on the right of the window, beside the session you
are in, so you can keep working on the left. In a narrow window it floats over
the session instead. Drag the card's left edge to resize it. It uses the same
edge as a session's [side thread](../side-questions.md) card, so opening one
closes the other.

| Action | How |
| --- | --- |
| Close the card | `Esc` with the cursor in Conductor, the collapse button, or `⌥⌘K` |
| Move it to its own window | **…** menu > **Pop out into window** |
| Dock it again | The dock button in the window's header |
| Start over | **…** menu > **Clear conversation** (the eraser button in the window) |

Closing the card only hides it. A turn in progress keeps running, and the title
bar button stays highlighted until it finishes. With Conductor in its own
window, `⌥⌘K` brings the window forward, or closes it when it is already in
front.

Before the first message, Conductor shows quick actions built from what is
going on: **Summarize Inbox**, **Give me the lowdown for acme-api**, **What's
blocked or waiting on me?**, **Overview of active agents**, and **Mark all N
unread as read**. The **unread** and **needs you** counts under the header are
buttons too: each asks Conductor about exactly those sessions.

## What it can do

| You want | Conductor does |
| --- | --- |
| A picture of everything | Lists sessions as the sidebar has them: unread, running, waiting, failed, flagged for attention, starred, and any linked board task |
| To know what one session is doing | Reads its transcript, or its live plan and running jobs |
| An answer from a session without disturbing it | Asks it a side question against its full context. The session's own conversation is untouched and a running turn is not interrupted |
| To give a session more work | Sends it a prompt. If the session is mid-turn the prompt steers that turn; otherwise it starts a new one |
| New sessions | Starts them in any project, with the model and effort you name, optionally linked to a board task and opened as a pane |
| To wait for results | Waits for several sessions to finish, all of them or whichever is first |
| To tidy up | Marks sessions read or unread, stars them, closes panes, and stops idle sessions |
| A session in front of you | Opens and selects it in the main window |
| A repository that isn't a project yet | Clones or creates it, adds it to the sidebar, then starts a session there |
| Recurring work | Creates [schedules](../schedules.md) in any project |
| The [Task Board](board.md) | Lists, creates, edits and deletes tasks in any project, starts a session from one, and marks a session's task done |
| Help with pcode itself | Searches the documentation that ships with your version |

It can also read code, logs, and git or pull request state in any repository,
which is how it checks whether a session that says it is done really is.

## What it does not do

- It doesn't write your code. Changes, builds, tests and commits are handed to
  project sessions, which keep their worktrees and their link to the board.
- Its own workers are read-only. When it fans out to read many sessions at
  once, those workers gather facts and report back.
- It won't stop a session that is busy or that has a terminal attached unless
  you tell it to force that. Stopping a session never deletes its worktree.
- It can't manage itself: Conductor never appears in its own lists and can't be
  opened as a project session.
- It doesn't start your default MCP servers.

## Example prompts

All of these are on the fictional `acme-api` project.

```text
Which sessions are waiting on me?
```

Conductor lists the sessions that asked a question, are blocked or failed, and
says in a line each what they need. Follow with "open the first one" and it
selects that session in the main window.

```text
Ask the discount-rounding session whether it ran the migration tests.
```

The question goes to that session as a side question. The session answers from
everything it has done so far, its main conversation gains nothing, and if it
is mid-turn it carries on.

```text
Start three sessions in acme-api, one for each failing test module under
tests/orders, on claude:claude-sonnet-5+high. Tell me when they are done.
```

Conductor starts three sessions with that model and effort, each with its own
prompt, waits for all three, and reports what each one concluded. Your saved
default model does not change.

```text
Tell the order-export session to cover refunds as well.
```

If that session is working, the instruction joins its current turn at the next
step. If it is idle, it starts a new turn.

```text
Mark the finished ones done and close their panes.
```

Each session's linked board task moves to Done, its unread mark clears, and its
pane closes. Sessions with no board task are just marked read, and Conductor
says which those were.

```text
Every weekday at 9, start a session in acme-api that checks for failed
nightly jobs and files a task for each.
```

Conductor creates a schedule in `acme-api`. Each run starts a new session
there; see [scheduled prompts](../schedules.md).

## The model it uses

Conductor has its own model and reasoning effort, separate from your project
sessions, so you can run it on something fast while your coding sessions use
something else.

| Setting | Default | Meaning |
| --- | --- | --- |
| `conductor_model` | empty | Conductor's model. Empty uses your default session model |
| `conductor_effort` | `default` | `low`, `medium`, `high`, `xhigh` or `default` |
| `conductor_profile` | empty | The account profile Conductor uses. Empty is the Default profile |

Change them in **Settings > General > Conductor**: type a model or pick one from
the menu (**Use default session model** clears it), and choose **Effort**,
**Scope** and, with more than one profile, **Profile**. Or change the model
from inside Conductor with `⌘L`, as in any composer; a model picked there
becomes Conductor's model from then on. `⌥⌘N` and `⌥⌘P` step the effort up
and down. See [configuration](../configuration.md) for setting them from the
command line.

## Where the conversation lives

Conductor is a session, but it belongs to no project. It runs in a directory
of its own, `~/.local/state/pcode/conductor` (each extra profile gets a
subdirectory), with no worktree. That is why it never shows up in the sidebar
and never counts toward your unread sessions.

The app remembers Conductor's conversation and reopens it the next time you
open Conductor, so you can pick up where you left off. **Clear conversation**
starts a fresh one.

Compared with a session in a project, Conductor has the file, search and shell
tools for looking around, plus the tools for sessions, schedules and the board.
It does not load a repository's instructions, because it is not working in one.

## Conductor, Manager mode, and sub-agents

These three all split work up, at different sizes.

| | Works across | Who does the work | Use it when |
| --- | --- | --- | --- |
| Sub-agents | One session | Workers inside the session, each with a clean context | A task splits into pieces within one conversation. See [working in parallel](../guide/parallel.md) |
| [Manager mode](../manager.md) | One session | The same workers, with the main agent only planning and checking | One large job would otherwise flood a single context |
| Conductor | Every session in every project | Separate, full sessions that you can open, read and take over | You have many pieces of work going and want one place to see and steer them |

Sub-agents report to their parent and disappear. The sessions Conductor starts
stay in the sidebar with their own transcripts, worktrees and board tasks.

## Sessions can do some of this too

An ordinary session has the cross-session tools as well: it can list and
inspect other sessions, ask one a side question, send one a prompt, wait for
several, stop one, and start new ones. So you can ask the session you are
already in to "start a session for the docs and tell me when it is done"
without opening Conductor. That is covered in
[working with many agents](agents.md) and, for the terminal, under
[orchestrating other sessions](../sessions.md#conductor-orchestrating-other-sessions).

What only Conductor has is the view of the app itself: the sidebar's unread and
attention state, opening and closing panes, marking sessions read or done, the
task boards of every project, and adding projects.
