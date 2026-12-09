# Task Board

The Task Board is a Kanban board for each project: a backlog of things to do,
and the sessions working on them. You write tasks down as they occur to you,
agents add the side issues they come across, and each task starts a session
with one click when you are ready for it.

!!! note "Experimental"
    The Task Board is unfinished, so it is hidden until you turn on
    experimental features: **Settings > General > Experimental > Show
    unfinished features**, or `pcode config set experimental on`. Its menu
    items, shortcuts, sidebar section and `/todo` in the app all appear with
    that switch. Turning it off hides them again and keeps your tasks.

![Task Board for acme-api showing Backlog with an agent-filed card, Running, Inbox, and Done columns](../assets/screenshots/app/board-overview-light.png#only-light)
![Task Board for acme-api showing Backlog with an agent-filed card, Running, Inbox, and Done columns](../assets/screenshots/app/board-overview-dark.png#only-dark)

*The Task Board (⌥⌘B) for acme-api: Backlog with an agent-filed card tagged with its source session, Running, Inbox cards ready for review, and Done.*

## Agents file side issues so they don't get buried

Halfway through fixing discount rounding, an agent notices that the refund
endpoint has no test. It shouldn't stop to fix that, and it shouldn't forget
it either. So it files a task.

Every session can add to its project's backlog, and so can the sub-agents it
hands work to. Sessions are told to do this whenever they spot an unrelated
bug, a follow-up cleanup, or a review finding that doesn't block the work in
hand, instead of ignoring it or widening the change they are making.

What the agent files is a title, optional Markdown details (file paths, how to
reproduce it, why it matters), and optionally the tasks it has to wait for. It
lands in **Backlog**, never anywhere else, and nothing starts by itself.

The card remembers where it came from. A task an agent filed carries a
**from a1b2c3** chip with the first characters of the session's ID. Click the
chip to open that session and read what the agent was doing when it noticed
the problem. The task's own window shows the same link as **From a1b2c3d4**.

To turn one into work, click **Start** on the card. A new session opens with
the task as its first prompt, and the card follows that session across the
board. See [starting a task](#starting-a-task).

Agents file tasks whether or not the board is visible, so the first time you
turn it on there may already be a backlog waiting.

## Opening the board

| To | Do this |
| --- | --- |
| Show or hide the board | `⌥⌘B`, **View > Task Board**, or the board button in the sidebar toolbar |
| Open a specific project's board | The project's menu in the sidebar > **Open Task Board** |
| Switch project | The project menu in the board's header. A number after a name is that project's unstarted tasks |
| Find a card | **Filter cards…** matches titles, the preview line, task IDs and worktree names |
| Go back to your sessions | **Sessions** in the header, or `⌥⌘B` |

The board takes the place of the session area. The header also shows how many
cards are running and how many need you.

## The columns

| Column | What is in it | How a card gets there |
| --- | --- | --- |
| **Backlog** | Tasks nobody has started | You or an agent created it, or you reopened a finished task |
| **Running** | Sessions that are working right now | A task was started, or its session began a new turn |
| **Inbox** | Sessions that have stopped and want a look | The session finished a turn, asked you something, or failed |
| **Done** | Finished tasks | You marked it done, or its worktree was merged |

Only Backlog is yours to arrange. The other three follow the sessions: a card
moves between Running and Inbox as its session works and stops, with no action
from you.

The board is also a second view of the sessions you already have. A session
that didn't start from a task still shows up in Running while it works, and in
Inbox when it is open, unread, waiting, or failed.

You can drag a task that has no session yet: onto **Running** to start it
(you stay on the board), onto **Done** to mark it done, or from Done back onto
**Backlog** to reopen it. Nothing can be dropped on Inbox.

Click a card in Running or Inbox to open its session. Click one in Backlog or
Done to open the task.

### Why a card is in Inbox

Each Inbox card carries a chip saying why it is there, and the column sorts
them in this order:

| Chip | Meaning |
| --- | --- |
| **Waiting** | The session is waiting for your input |
| **Question**, **Blocked**, **Incomplete** | The agent flagged the session for your attention, with its message shown on the card |
| **Failed** | The last turn failed |
| **Unread** | The session finished and you haven't read it |
| **Review** | The session is idle and you have seen it. The task is still open until you mark it done or merge it |

A card whose session has a worktree gets a **Merge** button, which opens the
session and runs `/worktree finish`. When that succeeds the task moves to
Done.

### Summarize Inbox

When Inbox fills up, **Summarize Inbox** in the header (or the checkmark icon
on the Inbox column) hands the reading to [Conductor](conductor.md). It opens
scoped to the board's project, goes through the Inbox sessions, and reports
which need you, which claim to be finished but aren't, and which are ready to
mark done. It offers to mark those for you; nothing changes until you agree.
The button is disabled while Conductor is busy with something else.

## Creating a task

Press `⇧⌘T` anywhere, or use **File > New Task…**, **New Task** in the board's
header, the **+** on the Backlog column, or **Add Task to Backlog…** in a
project's menu.

| Field | What it is |
| --- | --- |
| Project | Which project's backlog. Starts on the current project |
| **What needs doing?** | The title. `Return` adds the task |
| **Add notes** | Opens a Markdown notes field for the details |
| Model | The model the task's session starts with. Leave it for the default |

A task's title and notes together are the prompt its session receives, so
write them as you would write a prompt.

## Reading and editing a task

Opening a task shows it as a formatted document. The header has its status
(**Backlog**, **Blocked**, **In Session** or **Done**), its ID (click to
copy), the project, the model if you chose one, **From …** if an agent filed
it, and **Session …** once it has one. Both of those open the session.

Press `⌘E` or click **Edit** to change it:

| Field | Notes |
| --- | --- |
| **Title** | Required |
| **Prompt (Markdown)** | What the session should do. It is sent after the title |
| Model and effort | What the session starts with. Either can stay on default |
| **Done** | Tick to finish the task, untick to reopen it |
| **Blocked by…** | Tick the other open tasks in this project that must finish first |

`⌘S` saves and `⌘E` returns to the preview. The footer has **Delete**, **Copy**
(the title and body, ready to paste somewhere else), and **Mark Done** or
**Reopen**. `Esc` closes the task when nothing is unsaved.

![Task detail sheet open in read mode showing status pill, ID, project, Markdown body, prompt box, and Mark Done](../assets/screenshots/app/board-task-sheet-light.png#only-light){ .shot-medium }
![Task detail sheet open in read mode showing status pill, ID, project, Markdown body, prompt box, and Mark Done](../assets/screenshots/app/board-task-sheet-dark.png#only-dark){ .shot-medium }

*Opening a card shows its status pill, task ID, project, Markdown notes, a box to add instructions before starting, and Mark Done.*

## Starting a task

**Start** on a Backlog card opens a new session for the task, in its own
[worktree](../workspace.md#one-git-worktree-per-session) when the project is a
git repository, and takes you to it. The session starts on the task's model
and effort and receives the title and body as its first prompt.

To say more first, open the task. Under the document is a box to **add to the
prompt for this session**. Whatever you type there is appended to the task's
body before the session starts, so the card keeps a record of everything the
session was told. Pick a model or effort there too, then press `⌘↩`.

From then on the task and the session are linked. The card shows the session's
plan progress and worktree, sits in Running or Inbox according to what the
session is doing, and opens the session when clicked.

A task won't start while it is blocked, already starting, or already has a
session; in that last case the app opens the session instead.

### Blocked tasks

A task with unfinished blockers shows a **Blocked (N)** chip, and its Start
button is disabled. Hover either to see which tasks it is waiting for. It
unblocks by itself when those are marked done.

## Finishing, reopening and deleting

| Action | How | Result |
| --- | --- | --- |
| Finish | **Mark Done** in the card's menu or the task, drag to Done, or **Merge** | Moves to Done |
| Reopen | **Reopen Task** in the card's menu, or untick **Done** | Back to Backlog, or to its session's column if it has one |
| Delete | **Delete Task** in the card's menu, or **Delete** in the task | Removes the task for good. The session is not touched |
| Hide | Archive the task's session | The card leaves the board and comes back if you restore the session |

Right-click any card for these, plus **Edit Task…**, **Start in New Worktree
Session**, **Start with Prompt…**, **Open Session** and **Copy Task ID**.

## The backlog in the sidebar

A project with unstarted tasks gets a **Backlog** line under its sessions in
the sidebar, with the count. Click it to fold or unfold the list, which shows
up to eight tasks. Hover a task for a preview and its start button, click it
to open it, and use the two buttons on the Backlog line to add a task or open
the board.

## `/todo`

`/todo` is the board from the composer.

| Command | What it does |
| --- | --- |
| `/todo cap stacked discounts at 60%` | Adds that to the project's backlog straight away |
| `/todo` | Opens **Project Tasks**: add a task, filter the backlog, **Start** one in a new session, or **Take here** to give it to the session you are in |

**Take here** links the task to the current session and sends it as the next
prompt, which suits a small task that doesn't need its own worktree.

The terminal has `/todo` as well, with the same two forms.

## Conductor and the board

[Conductor](conductor.md) can work the board in any project. Ask it to list a
project's tasks, add or edit one, set blockers, start a session from a task
(the two are linked the same way as when you click Start), or mark a session
done, which finishes its task. "Start the three oldest backlog tasks in
acme-api" is one message.

## Where tasks are stored

Each task is a Markdown file on your machine, under
`~/.local/state/pcode/tasks/` (or `$PCODE_TASK_DIR`), in a folder per project.
They are kept outside
the repository, so they are never committed, and every worktree of a
repository shares one backlog. The board picks up changes as they happen,
whoever made them.

`pcode task` manages the same tasks from a shell: `add`, `list`, `show`,
`edit`, `done`, `reopen` and `delete`.
