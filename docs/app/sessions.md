# Projects and sessions

The sidebar on the left of the Pcode.app window lists your projects and, under
each one, its sessions. It is where you start work, see which sessions are
running or waiting on you, look into one without leaving another, and tidy up
when a session is done.

![Sidebar showing acme-api, acme-web, and acme-infra projects with Unread filter, running spinner, unread dots, pinned session, IDLE divider, Backlog, and Archived footer](../assets/screenshots/app/sidebar-overview-light.png#only-light){ .shot-compact }
![Sidebar showing acme-api, acme-web, and acme-infra projects with Unread filter, running spinner, unread dots, pinned session, IDLE divider, Backlog, and Archived footer](../assets/screenshots/app/sidebar-overview-dark.png#only-dark){ .shot-compact }

*The sidebar across three projects: Unread filter at the top, running and unread sessions above the IDLE divider, a pinned session, Backlog count, and Archived footer.*

## What's waiting on you

With several sessions going at once, the question is always which one needs you
next. The sidebar answers it in two ways: unread markers, and an inbox at the
top of each project.

### Unread

A session becomes unread when a turn finishes while you are not looking at it.
That includes turns that finish while the app is in the background or closed.
An unread session shows a blue dot in front of its title, its project header
shows a count, and the Dock icon shows the total (up to `99+`).

A session counts as read once it has been the selected session in the active
window for about a second, or when you send it a prompt.

| Action | How |
| --- | --- |
| Show only unread sessions | Click **Unread** in the sidebar toolbar (a filter icon and count when the sidebar is narrow) |
| Go to the next unread session | **Window > Next Unread**, `⌃⌘U` |
| Go to the previous unread session | **Window > Previous Unread**, `⌃⇧⌘U` |
| Mark the selected session unread or read | **Window > Mark as Unread** / **Mark as Read**, `⌥⌘U` |
| Mark any session read | Hover its row and click the open-envelope button, or use **Mark as Read** in its menu |

The **Unread** filter replaces the project list with one flat list of unread
sessions from every project, oldest response first, each row naming its
project. The session you open from the list stays in it until you pick another,
so the list does not shift under your pointer. When nothing is left it says
**All caught up**, with a **Show All Sessions** link.

Next Unread and Previous Unread walk the sessions in the order the sidebar
draws them and wrap around. With nothing unread, the Unread button gives a
short shake instead.

### Inbox, Running, Idle

By default each project's sessions are grouped by status, so the ones that need
you rise to the top:

1. **Pinned**: pinned sessions, whatever they are doing, oldest first. They
   stay put while their turns start and finish, and their row marks still show
   when one is running or needs you.
2. **Inbox**: sessions that need you.
3. **Running**: sessions with a turn in progress, the longest-running first.
4. **Idle**: everything else, the most recent first.

Inbox and Running have no label of their own. Their status marks say which is
which, and a thin **IDLE** divider separates them from the rest. Under pinned
sessions, the first of them gets a divider too, so the pinned rows end clearly.
A project with nothing in Inbox or Running shows no dividers at all.

A session is in Inbox when any of these is true:

| Reason | Mark on the row |
| --- | --- |
| The agent flagged it with a question, a blocker or an incomplete result (see [Notifications](#notifications)) | The flag's icon: orange question mark, red hand, or yellow warning triangle |
| A turn is paused on your input, such as an approval | Orange dot, "Waiting for your input" |
| Its last turn failed, was interrupted, or the session ended mid-turn | Red dot; hover it for the reason |
| It has a response you have not read | Blue dot |

Waiting sessions come first, in the order they started waiting. Failed and
unread sessions follow, in the order they finished. So the top of the Inbox is
the session that has been waiting on you longest.

A session leaves Inbox when the reason goes away: you answer or dismiss the
flag, the turn resumes, you read the response, or you choose **Clear Error**
from the row's menu (**Restore Error** brings a cleared failure back). Sending
a prompt clears all of them. The session you have selected stays where it is in
Inbox while you read it, even after it counts as read, so it does not jump away
mid-read.

Forks travel with the session they were forked from: if any member of the
family needs you, the whole family sits in Inbox.

To switch grouping, click the sort button (up and down arrows) in the sidebar
toolbar and choose **Group by Status** or **Open, Then Recent**, or toggle
**View > Group Sessions by Status**. **Open, Then Recent** lists drafts, pinned
sessions, open sessions, sessions running in the background, then saved ones.

Click the **IDLE** divider to hide a project's idle sessions; click it again to
show them. While hidden, it shows how many sessions are behind it.

## Peek at a session

Peek shows another session in a floating card beside the sidebar, without
leaving the session you are in. Use it to check on a running agent, read an
answer, or send a quick reply.

![Floating Peek card over the main session showing a session's latest answer and quick-message composer](../assets/screenshots/app/peek-card-light.png#only-light)
![Floating Peek card over the main session showing a session's latest answer and quick-message composer](../assets/screenshots/app/peek-card-dark.png#only-dark)

*Peek floats a session's conversation and composer right over the active pane so you can check progress or reply without losing your place.*

To open it:

- Rest the pointer on a session row for a moment. Sweeping across rows opens
  nothing.
- Hold `⌥` while pointing at a row to open it at once.
- Right-click a row (or use its `…` button) and choose **Peek**.

The row being peeked gets an accent outline. The card opens on the session's
latest answer and you can scroll back through the whole conversation.

A hover Peek closes when the pointer leaves both the row and the card. Moving
to another row switches the card to that session. A Peek opened from the menu,
or one you have clicked or typed in, stays open until you press `Esc` or click
the close button in its header. Clicking the row itself, or the **Switch to
session** button in the card's header (**Open session** for one that is not
open), makes it the main session.

### Send a message from Peek

The card has the session's own composer at the bottom, with the same model,
effort and access controls as the full view.

1. Open Peek on the session.
2. Click in the composer at the bottom of the card and type. From here on the
   card stays open on its own.
3. Press `Return` to send.
4. Press `Esc` to close the card. You are back in the session you never left.

If the session is in the middle of a turn, your message is handled the way the
composer handles any message sent mid-turn. By default it steers: the agent
receives it at its next step and the turn carries on. See
[the composer](composer.md) for queueing and interrupting instead.

If the session is closed or asleep, the card shows its saved transcript.
Clicking the composer, or any of its controls, starts the session in place so
you can send the message.

## Notifications

A session can ask for you. The agent raises a notification when it cannot
finish, hits a wall, or needs a decision, and stays quiet for routine finished
work (that is what [unread](#unread) is for).

| Kind | Meaning | Mark | Puts the session in Inbox |
| --- | --- | --- | --- |
| **Question** | The agent needs a decision or an answer | Orange question mark | Yes |
| **Blocked** | Something outside the agent's reach stopped it, such as missing credentials or permissions | Red hand | Yes |
| **Incomplete** | It finished only part of the request, or could not meet a project rule | Yellow warning triangle | Yes |
| **Notice** | A heads-up that needs no action | Bell | No |

A scheduled run that fails, times out or is missed raises an **Incomplete**
notification too.

Where it shows depends on where you are:

- **Pcode is in the background.** A macOS notification, with sound, titled with
  the session's name and the kind. Click it to open the session.
- **Pcode is in front.** A card slides in at the top right of the window. It
  stays for ten seconds, or for as long as the pointer is on it, and at most
  three show at once. Click it to open the session, or dismiss it with its
  close button.
- **You are already looking at that session.** No card for a Question, Blocked
  or Incomplete: the banner below is in front of you. A Notice still shows as a
  card.

Question, Blocked and Incomplete also leave a flag on the session until you
deal with it. The sidebar row shows the kind's icon (hover it for the message),
and a banner sits in the session itself with the message and the question.

To act on one:

- **Pick a suggested answer.** When the agent offers choices, they appear as
  buttons on the card and on the banner. One click opens the session and sends
  that answer as your next prompt.
- **Answer in your own words.** Open the session and reply in the composer.
  Sending any prompt clears the flag.
- **Dismiss it.** The close button on the banner clears the flag without
  replying.

Turns that fail do not raise a notification. They show as a red dot on the row
and put the session in Inbox. Approvals show as an orange dot the same way.

!!! tip "Keep the Mac awake for long runs"
    **Keep Awake** in Settings stops the Mac from idle-sleeping, either **While
    Working** (any session has a turn running) or **Always** (whenever Pcode is
    open), optionally **Only while plugged in**. The display can still dim and
    lock. It is **Off** by default.

## Projects

A project is a folder. It appears in the sidebar once it has a session, or when
you add it yourself.

To add or open a project, press `⇧⌘N` or click the folder button in the sidebar
toolbar. The **Open a project** panel lists your projects with how many
sessions each has open and saved. Type to filter, or type a path such as
`~/code/acme-api`.

| Key | Action |
| --- | --- |
| `Return` | Start a session in the selected project |
| `⌘Return` | Add the project to the sidebar without starting a session |
| `⌘O` | Open the project in your editor |
| `Tab` | Complete the path you are typing |
| `↑` `↓` (or `Ctrl+P` `Ctrl+N`) | Move the selection |
| `Esc` | Clear the filter, then close the panel |

**Browse…** opens a folder chooser instead. You can also drop a folder from
Finder onto the panel or onto the sidebar. With no session open, the panel
fills the window rather than floating over it.

### The project header

Click a project's name to collapse or expand it. A collapsed project still
shows a spinner, an orange dot or a red dot when a session inside is running,
waiting or failed, plus its unread count. Hover the name for the full path.

A project that uses a profile other than your default shows the profile's name
as a small badge after its name. Profiles decide which logins and browser
profile a project's sessions use; see [settings and profiles](settings.md).

Hovering a header reveals four buttons:

| Button | Action |
| --- | --- |
| Magnifier | Search this project's sessions |
| Conductor | Open [Conductor](conductor.md) for this project |
| `+` | New session in this project |
| `…` | The project menu (also on right-click) |

The project menu:

| Item | Action |
| --- | --- |
| **New Session** | Start a session in this project |
| **Open in Conductor** | Open Conductor with this project in view |
| **Add Task to Backlog…**, **Open Task Board** | Experimental; see [Task Board](board.md) |
| **New Schedule…** | Schedule a prompt in this project |
| **Project Settings…** | Choose the project's profile, or leave it inherited |
| **Reset Section Height** | Shown after you have resized the project's section |
| **Reveal in Finder**, **Copy Path** | The project folder |
| **Remove from Sidebar** | Hide the project. Offered only when it has no open, background or pinned sessions. Nothing is deleted, and `⇧⌘N` still finds it |

### Order, active and inactive

Projects with an open or running session are *active* and stay at the top.
The rest fold behind an **Inactive** line with a count; click it to show them.
(With no active project there is no line, and all of them show.)
Inactive projects are grouped under their profile's name when they use one.

Drag a project by its header to reorder it among the other active (or
inactive) projects. Starting sessions or receiving replies never reshuffles
them.

A long project can be capped: drag the bottom edge of its section up to limit
its height, and its sessions scroll inside. Double-click the edge to fit it to
its contents again.

### Trusting a repository

The first time you start a session in a repository that ships code which runs
at launch, the session asks **Trust this repository?** with **Trust** and
**Not now**. Nothing of the repository's runs until you choose **Trust**. See
[trusting a repository's own code](../configuration.md#trusting-a-repositorys-own-code).

## Start a session

| How | What it does |
| --- | --- |
| **File > New Session**, `⌘T` | New session in the current session's project |
| **File > New Window**, `⌘N` | The same, and brings the window back if it was closed |
| Compose button in the sidebar toolbar | The same |
| `+` on a project header, or **New Session** in its menu | New session in that project |
| `⇧⌘N` | Pick or add a project, then start there |
| **File > New Task…**, `⇧⌘T` | Experimental: adds a task to the [Task Board](board.md) backlog rather than starting a session |

With no session open, New Session opens the project panel instead.

A new session opens as a draft: an empty conversation with the composer ready.
Above the composer it shows where it will run (the project, its branch and
worktree) and the project's recent sessions, in case you meant to continue one.
Choose the model, effort and access in [the composer](composer.md) before you
send; they start from your saved defaults.

In the sidebar a draft has a compose icon and is titled **New session**, or
with the first line of what you have typed. Each project keeps one draft at a
time, so pressing `⌘T` again returns to it. A draft you leave without
typing anything is discarded.

Whether a new session gets its own git worktree follows your `worktree`
setting; see [one git worktree per session](../workspace.md#one-git-worktree-per-session).

!!! note "Experimental features"
    The Task Board and its menu items are hidden unless experimental features
    are on: Settings > General, or `pcode config set experimental on`.

## Reading a session row

| Element | Meaning |
| --- | --- |
| Title | The session's title. A short one is generated from your first message; `/rename NAME` replaces it. See [session titles](../sessions.md#session-titles) |
| Spinner | A turn is running |
| Orange dot or coloured icon | Waiting on you (see [Inbox](#inbox-running-idle)) |
| Red dot | The last turn failed or did not finish |
| Blue dot | An unread response. A running, waiting or failed mark takes its place |
| Compose icon | A draft you have not sent yet |
| Age at the right edge | Time since the session last answered: `now`, `4m`, `3h`, `2d`, then weeks |
| Pin | You pinned it |
| Clock | It is a run of a scheduled prompt; hover for the schedule's name |
| Globe | The session has a [browser](browser.md) open; click to show it |
| Indented row with a connector | A fork, nested under the session it came from |

Click a row to open that session. Hovering a row swaps the age for quick
buttons: mark as read (when unread), pin, archive, and `…` for the menu.

Sessions you are not viewing take a few forms, and the row menu differs a
little between them:

- **Open** sessions are loaded in the window.
- **Asleep** sessions are open but their process was stopped to save memory.
  Clicking one starts it again where it left off.
- **Background** sessions are running outside this window, for example a
  scheduled run or one started from a terminal. Clicking one attaches to it.
- **Saved** sessions are closed. A project lists its five most recent, then
  **Show more…**.

### The session menu

Right-click a row, or click `…` while hovering it.

| Item | Action |
| --- | --- |
| **Peek** | Open the session in a [Peek](#peek-at-a-session) card that stays open |
| **Open** / **Attach** | Open a saved session, or attach to a background one |
| **Mark as Read** / **Mark as Unread** | Change its unread state |
| **Clear Error** / **Restore Error** | Hide a failed turn's red dot, or bring it back. Shown only after a failure |
| **Pin Session** / **Unpin Session** | Keep it listed and first among idle sessions |
| **Fork Session…** | Start a copy; see [Forking](#fork-a-session) |
| **Schedule a Prompt…** | Send this session a prompt later or on a repeat |
| **Close Session** | Stop the session and unload it. It stays in the list as a saved session |
| **Archive Session** | Hide it; see [Archiving](#archive-restore-and-delete) |
| **Reveal Directory in Finder** | The folder the session works in |
| **Copy Session ID** | For `pcode --continue` and other commands |

`⌘W` closes the selected session too.

## Find a session

Press `⇧⌘O`, choose **File > Find Session…**, or click the magnifier in the
sidebar toolbar. The sidebar turns into a search panel.

![Sidebar search mode filtering across All Projects with matching session titles and conversation snippets](../assets/screenshots/app/session-search-light.png#only-light){ .shot-compact }
![Sidebar search mode filtering across All Projects with matching session titles and conversation snippets](../assets/screenshots/app/session-search-dark.png#only-dark){ .shot-compact }

*Sidebar search matches both session titles and full-text snippets inside saved conversations across this project or all projects.*

- With nothing typed it lists **Recent** sessions.
- As you type, **Sessions** shows those whose title, folder or ID contains
  every word.
- From two characters on, **In conversations** adds sessions whose transcript
  matches, each with its best matching lines. Click a line to open the session
  at that turn.

![Find Session search panel beside the transcript matching saved sessions across acme-api](../assets/screenshots/app/find-session-light.png#only-light)
![Find Session search panel beside the transcript matching saved sessions across acme-api](../assets/screenshots/app/find-session-dark.png#only-dark)

*Find Session (⇧⌘O) searches titles and full conversation text right beside your active pane.*

Switch between **This Project** and **All Projects** at the top. The magnifier
on a project header starts the search scoped to that project.

`↑` and `↓` (or `Ctrl+P` and `Ctrl+N`) move through results, `Return` opens the
selected one, and `Esc` clears the query, then closes the search.

## Fork a session

Forking starts a new session with a copy of the conversation, so you can try a
different direction or split work in two while the original stays as it was.

1. Choose **File > Fork Session…** (`⇧⌘B`), or **Fork Session…** in a row's
   menu.
2. Under **Fork from**, keep **Latest** or pick an earlier turn. Type to filter
   turns by prompt, response or number. **All branches** appears when the
   conversation has branches other than the current one.
3. Press `Return` or click **Fork** (it reads **Fork from #N** for an earlier
   turn).

The sheet tells you where the fork will work. In a git repository it starts in
a new worktree branched from the current commit, and uncommitted changes stay
behind. In a folder that is not a git checkout, or has no commits, the fork
shares the directory.

The fork opens as the selected session. In the sidebar it is nested under its
source. A source with forks gets a small count you can click to collapse or
expand them, and when grouped by status, idle forks of a busy family fold
behind **Show N idle forks**.

For running several agents side by side, see
[working with many agents](agents.md). The command-line equivalents are in
[forking a session on purpose](../sessions.md#forking-a-session-on-purpose).

## Pin a session

**Pin Session** (or the pin button on a hovered row) marks a session to keep.
Pinned sessions show a pin, sit at the top of their project without moving as
they run, and stay listed however old they are. A project with a pinned session cannot be removed from
the sidebar.

## Archive, restore and delete

Archiving hides a session without deleting anything, so it is the normal way
to clear out finished work. Click the archive button on a hovered row or choose
**Archive Session**. It happens at once, since it is reversible. Only a session
with a turn running asks first, because archiving closes it.

Once anything is archived, an **Archived** line with a count appears at the
bottom of the sidebar. Click it for the **Archived Sessions** list, newest
first, with a filter field. Each entry has:

- **Restore**, which puts the session back in the sidebar.
- **Delete Permanently…**, which removes its transcript and history after a
  confirmation. This cannot be undone, and it is the only place the app
  deletes a session.

Board tasks tied to an archived session are hidden and restored with it. See
[archiving sessions](../sessions.md#archiving-sessions) for the commands.

## Sessions in the background

Each session runs in its own background process, not in the window. That is
what lets a turn carry on while you look at another session, and it shapes
what closing, sleeping and quitting do.

- **Switching away** changes nothing. The turn keeps running and the row keeps
  its spinner.
- **Sleep.** A session that has been idle and out of view for five minutes is
  put to sleep to free memory. It stays listed as open and starts again when
  you select it or type in its Peek card. A session with a turn running, work
  still going, or a shell open under it is never put to sleep.
- **Close Session** stops the session's process. The conversation is saved and
  the row stays in the list.
- **Quitting Pcode** does not close your sessions. The ones that were open are
  listed again at next launch, and each starts when you first select it. How
  long a background session keeps running on its own is covered in
  [idle hosts stop](../sessions.md#idle-hosts-stop).

A session's worktree follows the session. When a session is put to sleep, an
untouched worktree is removed and recreated on waking, and one with work in it
is kept and never merged for you. The full rules are in
[one git worktree per session](../workspace.md#one-git-worktree-per-session).

## Scheduled prompts

A project with scheduled prompts shows a **Scheduled** group under its
sessions, with each schedule's next run and how the last one went.

- To add one, click `+` on the **Scheduled** line or choose **New Schedule…**
  from the project menu. Each run starts a new session in the project.
- To send a prompt to one existing session instead, choose **Schedule a
  Prompt…** from that session's menu.
- Click a schedule to edit it. Its right-click menu has **Run Now**, **Edit…**,
  **Pause** or **Resume**, **Open Last Run** and **Delete**.

Runs are ordinary sessions: they appear in the sidebar with a clock on the
row, and are unread until you look at them. Schedules only fire while Pcode.app
is open. Rules, limits and the command line are in
[scheduled prompts](../schedules.md).
