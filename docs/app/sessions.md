# Projects and sessions

The Sessions sidebar groups work from the projects in your current Space by what needs you next. Each session runs in its own background process, so turns keep going while you switch repos or quit the app.

![To Do sidebar with a pinned session and six completed sessions in Done](../assets/screenshots/app/sidebar-overview-light.png#only-light){ .shot-compact }
![To Do sidebar with a pinned session and six completed sessions in Done](../assets/screenshots/app/sidebar-overview-dark.png#only-dark){ .shot-compact }

*In To Do view, expand Done at the bottom of the sidebar to revisit finished sessions across projects.*

Right-click a session and choose **Work Types…** to [start tracking an outcome](../work-types.md), edit a Markdown brief or turn the conversation into a reusable type. Choose **Tracked work** in that sheet for the session's progress and finished items, even if a type hides them from the Board and Inbox.

## Spaces and windows

Use the **top** of the sidebar to choose a surface (Sessions, Board, or Terminal); drag a surface's icon sideways to reorder them (surface swiping follows your order). Use the **bottom** to choose a Space (for example, Work or Personal). Switching Spaces changes which projects, sessions, boards, and project terminals you see. Each Space remembers its selection, split layout, and collapsed folders.

Click a Space icon, choose a name from the footer menu, or swipe sideways with two fingers on the sidebar (when you have only one Space, swiping the sidebar switches surfaces instead). Press `⌃⌥Tab` (Control-Option-Tab) to return to the previous Space. The menu shows unread counts. The Inbox covers all Spaces: an alert won't switch you away, but opening it takes you to the work.

With the sidebar hidden, use **Window > Spaces** to create, edit, or switch Spaces, or choose **Open Space in New Window** from the same menu.

### Choose projects

Click **+** in the footer to create a Space, or click its name and choose **Edit Space and Projects…**. **All Projects** includes future projects too. Use **Clear Selection** to start empty, then check individual projects or automatically include projects by profile or under a directory. Uncheck a match to exclude it. A project's worktrees stay together.

The project picker lists projects in this Space. To add another folder, type its path, drop it on the picker, or click **Browse…**. Opening or pinning the folder adds it to the current Space without removing it from any others.

Right-click a project to **Add to Space** (keep it in both), **Move to Space** (remove it from this one), or **Remove from This Space**. These choices don't move files, change sign-ins, grant access, unpin sessions, or stop running turns. **Delete Space…** leaves projects and sessions intact and moves tabs, pins, favourites, and archived tabs to a neighbouring Space.

### Put Work and Personal in separate windows

1. Rename your current Space **Work** and select your work projects.
2. Click **+**, name the new Space **Personal**, clear the selection, pick your personal projects, and click **Create**.
3. In the **Personal** footer menu, choose **Open in New Window > Work**. You can now keep a session running in Work on one display and browse Personal on another.

Choosing an already open Space brings its window forward. Even if a project belongs to both Spaces, opening a live session, shell, or page already displayed elsewhere focuses it instead of creating a second live view. Closing a window doesn't close its sessions. On relaunch, Pcode restores the Spaces and positions of windows left open.

## Put sessions side by side

Follow two or three agents at once on a wide screen. `⌘`-click a session in the sidebar, choose **Open Alongside** from its right-click menu, or press the split button on its [Peek card](#peek-and-quick-reply-without-switching-sessions). It opens to the right and your cursor stays where it was.

The buttons on a Peek card show what will happen before you click. The filled column is where the session lands. A green `+` means it gets a column of its own; orange arrows mean it takes another session's place, because the split already has three or the window has no room for more. Hover a button to see which session that is; its conversation gets a thin orange outline. A replaced session stays open in the sidebar.

To find a session that's already on screen, hover it in the sidebar and a thin outline appears around its conversation. With only one session on screen there is nothing to find, so nothing is outlined.

Each session's name and status sit in the title bar, right above it. When space gets tight, the names of the panel's tabs (**Files**, **Activity**, **Browser**) become icons. In columns too narrow even for that, the names move to a row of their own. Click a session to focus it. The highlighted name shows which one your typing, model and effort shortcuts, and inspector apply to. Choosing another session in the sidebar replaces only the focused one.

The **ⓘ** button beside them (`⌃⌘I`) opens a card with what the focused session runs with: its model and effort, access, how thinking is shown, MCP servers, skills, and the instruction files in its prompt. Change any of the settings from there, or click a file to open it. The pin beside **Access**, **Thinking** and **MCP** gives that row a button of its own in the title bar, for every session, so it is one click away: Thinking switches right there between showing every thought and what you had before, and the other two open their cards. Thinking starts out pinned. To unpin one, click its pin again or right-click its button. Where the title bar is too narrow for them, the pinned buttons wait in the card.

Unless a pinned button already says so, **ⓘ** turns green while the session is sandboxed, orange when an MCP server needs you to sign in, and red when one failed.

| To | Do this |
| --- | --- |
| Focus the session to the left or right | `⌃⌘[` / `⌃⌘]` |
| Move a session | Drag its name onto another, or press `⌃⌥⌘[` / `⌃⌥⌘]` |
| Rotate every session one place right | `⌃⌥⌘R` |
| Maximize one session, then restore the split | `⌃⌥⌘\`, the diagonal arrows above it, or double-click its name |
| Take a session out of the split | `⌘W`, or the `×` above it. It keeps running. |

Sessions in a split are always the same width. Three show when each has room for a comfortable line of text at your text size. In a narrower window one waits, marked `+1`, and returns when you widen the window. The focused session and the one you just opened always show. If a column is too narrow for its session's inspector, the inspector closes and comes back when the session leaves the split. The split itself comes back when you reopen Pcode.

### Watch every running session

Click the grid button above the sidebar's running sessions to see up to six running sessions at once. They sit side by side while there's room, then in two rows. Each tile follows its session live. Click one to give it the message editor.

| To | Do this |
| --- | --- |
| Open a session from the grid | Double-click its name, or click the arrows beside it |
| Focus the next or previous tile | `⌃⌘]` / `⌃⌘[` |
| Take a tile out | `⌘W`, or the `×` beside its name. The session keeps running. |
| Go back to the sessions you had open | `Esc`, or the grid button again |

A session that finishes keeps its tile, marked with a check, so you don't miss its answer. A session that starts later gets a free place, or that of a finished one you've read. `+2` on the last tile means two more don't have room. Sessions running as `pcode` in a plain terminal don't get a tile. Choosing a session that isn't in the grid closes it.

#### Message all of them

Click the megaphone above the sidebar's running sessions, type, and press `Return` to tell every running session something at once: "staging is frozen until 5pm", "the disk is full, clean up after yourselves". In the grid you can also type in the focused tile and press `⌘Return`.

It goes to every session at work, in every project and Space, including those without a tile. Each one reads it at its next step and carries on. Finished sessions don't get it, since a message would start them again. If some couldn't be reached, such as `pcode` running in a plain terminal, Pcode says how many.

### Continue all failed sessions

When your internet drops, every running session can fail at once. As soon as two or more have failed, a notice appears above the session list in the sidebar: click **Continue All** and each one picks up from its last checkpoint, as if you had sent `/continue` in it. That covers every project and Space, including sessions that aren't open.

Sessions that you dismissed or marked done, or that you haven't used for a few days, are left alone. So are open sessions that need you to sign in again. If some couldn't be reached, such as `pcode` open in a plain terminal, the message says how many. Click `×` to put the button away; it returns when more sessions fail.

## Compare models on the same question

Ask two or three models the same thing and read each answer yourself, instead of trusting one of them to sum up the rest. It suits questions where a second opinion matters: a design choice, a stubborn bug, a review.

In a new session, click **+** right after the model's name, pick another model, and send your message. The button then shows how many you added, such as **+1**. Each model gets its own session, side by side. They answer independently, so no model is swayed by another's answer. To take a model out before you send, click the button again and pick that model.

Each column has its own editor, so you can follow up with one model as usual. The bar above the columns acts on all of them:

| Button | What it does |
| --- | --- |
| **Ask All** | Sends the message you've typed in the focused column to every model, once. |
| **Discuss** | Runs one round: each model reads the others' latest answers, checks their claims, and says what it would change. Click again for another round. |
| **Build on This** | Copies the focused session into its own worktree, where the model can start on the work. The comparison stays as it was. |
| **Show Side by Side** | Brings back the comparison's other sessions when they aren't all on screen. |

**Compared sessions are read-only.** They share your checkout, so none of them can change its files, even with the sandbox off. They can read, search and run commands, and write only to temp and cache directories. They can't use MCP servers or start or message other sessions, and `/new` is off: open a new session instead. Commands can still reach the network. For changes, use **Build on This**.

Antigravity, Grok and model teams can't be compared: Antigravity and Grok bring their own file tools, which Pcode can't hold to read-only. Each model's usage counts separately, and a discussion round sends every answer to every other model.

For a quick second opinion in the middle of a conversation, use a [side thread](../side-questions.md) instead. It already knows the conversation so far.

## Work side by side

Sessions is the whole app until you add more. Click the puzzle piece (**Add Extension**) in the title bar above the sidebar (or open **Settings > Extensions**, also under **•••** in the sidebar) and turn on the pages you want:

- **[Board](board.md):** a Kanban board for each project, with a Backlog section in the sidebar.
- **Terminal:** shell tabs with their own page.

Each one gets a tab next to **Sessions**. Drag tabs to reorder them, or right-click one to remove it. Removing an extension keeps its data. Terminal still opens from its shortcut when it isn't added: its tab stays while the page is open, and **Keep in Sidebar** in its right-click menu adds it for good.

Switch pages by clicking a tab or with `⌃⌘1` (Sessions), `⌃⌘3` (Board, once you add it) and `⌃⌘4` (Terminal, once added). Narrow sidebars show just the icons. When the sidebar is hidden, the same icons appear beside the window controls. To put another surface alongside the current one, right-click its icon and choose **Open in Split**, Option-click it, or drag it to the left or right edge. Click a pane to focus it. Choosing a surface that’s already visible focuses it; choosing a third replaces the focused pane.

**Use the same terminal below, beside, or instead of Sessions.** Press `⌘J` for the bottom drawer under Sessions. With the Terminal extension added, press `⌃⌥⌘4` to move the live terminal beside Sessions, or `⌃⌘4` to give it the whole workspace. Use the maximize button in its corner if you're already split. With Terminal focused, press `⌘J` or click the dock button to move it back below Sessions. Moving the terminal preserves running commands and scrollback.

**Open more terminal tabs with the `+` in the header.** Terminals belong to the Space, not to an individual session, so switching sessions keeps your active terminal right where you left it and closing a session leaves its terminals running. A new tab starts in the current tab's directory (or the active session's directory for the first tab); when your selected session is in a different worktree or folder, click its directory chip in the terminal header to open a new tab straight into it. Open terminal tabs are also searchable in `⌘K`. Closing the last tab hides the terminal.

Closing the Terminal pane leaves the shells running; use `⌘W` while focused inside a terminal (or click a tab's `×`) to close a tab.

To jump to a surface from any app, set a [global shortcut](shortcuts.md#global-shortcuts) for it, or open `pcode://space/sessions`, `pcode://space/board`, or `pcode://space/terminal` (the Board has to be added first; Terminal opens either way). Pcode comes to the front on that surface, launching first if it isn't running. Bind `open pcode://space/board` to a global hotkey in Hammerspoon, Raycast, or Shortcuts. For example, in Hammerspoon:

```lua
hs.hotkey.bind({"cmd", "alt", "ctrl"}, "b", function()
  hs.execute("open pcode://space/board")
end)
```

Hover in the gap between panes to reveal the resize handle. Drag to resize or double-click for equal widths.

Every pane has the same two buttons in its top right corner. The diagonal arrows maximize it, and restore the split when you click them again. The `×` closes the pane and nothing else: sessions and shells keep running. `⌘W` closes the focused pane the same way (in Terminal, it closes the current tab first). It ends a session only when that session is alone in the window.

The top of a pane is its handle. Drag it to the other side, double-click it to maximize, or right-click it for the rest. The right-click menu also swaps or evens out the two sides. To put Board or Terminal beside your sessions, right-click its tab and choose **Open in Split**.

Press `⌃⌘\` to keep just the focused surface and again to reopen the pair. The split shortcuts are `⌃⌥⌘1`, `⌃⌥⌘3` and `⌃⌥⌘4`.

Conductor and `/btw` side threads resize too: drag the card's left edge to give it half the pane or more.

With Keyboard Navigation enabled in macOS, Tab to the workspace divider. Use the left and right arrows to move it, or press Return to give both panes equal width. The sidebar, inspector, Conductor and side thread dividers also support arrow keys. VoiceOver users can adjust the size of the named pane or choose the divider’s reset action.

## Sidebar views

Open the **⋯** menu above the session list to switch views or add a project. Pcode remembers your choice.

**Status** sorts the Space's sessions by what they need from you, with nothing to check off. Thin lines separate the groups, and each row's icon says which one it is in. The line above **Pinned**, **Unread** and **Running** ends in how many sessions are in the group. Click it to fold that group away. A row with the group's name and count takes its place. If the session you have open is in there, its row stays in view. Empty groups disappear.

1. **Pinned** sessions always stay at the top, marked with a pin (in your accent color when there is an unread reply). Those that need you come first, then unread, running and the rest. If you fold the group, sessions that need you stay in view.
2. **Needs you** puts questions, approval requests and blockers first, longest wait first, followed by failed or interrupted turns. You can clear or restore a failure from its row menu.
3. **Unread** replies carry a dot in your accent color, newest first, so a reply that just arrived is at the top. New drafts come above them.
4. **Running** sits near the bottom, directly above **Read**, so runs starting and ending don't move the rows above. It shows active turns, longest-running first. A session whose turn ended while a command it started still runs stays here too, with an hourglass instead of the spinner. The spinner's center dot is solid while updates arrive and hollow once the turn has shown nothing new for a while (one to two minutes, depending on what it is doing). That is not an error: a long think or a silent build looks the same. When there isn't room for every row, such as with **Read** open, [the rest wait beside the sidebar](#running-sessions-that-dont-fit).
5. **Read** is folded away at the bottom of the sidebar. While it is folded, it still shows one session, so you can go back without opening it: the last one you read, or the one you have open if that is in **Read**. Open it to see the 12 most recent sessions you have read, and choose **Show more** for older work. It has a link to your archived sessions too. Its up and down arrows [open it a level at a time](#how-far-read-opens).

Under each title are the project and a short name for the model, such as **Opus 5.6** or **Astra 6.3**. Point at the row for the full one. **To Do**, **Recent** and **Unread Only** show it too; **Projects** keeps to one line per session.

Click the envelope at the end of an unread row to **Mark as Read** without opening it, which moves it straight to **Read**. When you open a reply, its dot clears after a moment. The row then drops out of the list and lands under **Read** while you still have it open, taking the place of the session there before it, and the count pulses. When you come back later, that's where it is. If the session you have open finishes a turn while you watch, it goes straight to **Read** too. One that was waiting on you (a question, failure or review) keeps its place until you switch sessions. A new reply brings it back.

A green check means Pcode verified delivery of the session’s changes under your [completion rules](board.md), for example after a pull request merged. Click it to inspect the change. In **Status**, the green envelope above **Unread** lets you **Mark Completed as Read** for the filtered projects. It skips sessions with drafts, active commands or outstanding work. A finished reply alone doesn’t qualify.

Use the filter button (three shrinking lines) to show only the projects you tick. It turns into the project's initials, or a count for several. The filter applies to every view, including **Unread Only**, and to stepping between sessions. Choose **All Projects** in the same menu to clear it. Adding a project or starting a session in one adds it to the filter. Each Space keeps its own filter until you quit Pcode.

**To Do**, the default, treats sessions as a list to work through: each stays until you mark it done, however long it waits on a review or a decision. It's the same list as in [the iPhone and iPad app](settings.md#working-through-sessions-on-iphone-and-ipad). Pinned sessions come first, under a line you can click to fold them away, each marked with a pin (in your accent color when it has an unread reply), then everything left to do. Pinned sessions that need you are on top, then unread, running and the rest, and those that need you stay in view if you fold the group. Other running sessions sit below a line near the bottom, directly above **Done**, and finished sessions tuck into **Done**. Click the line to fold the running sessions away. When they don't all fit, [the rest wait beside the sidebar](#running-sessions-that-dont-fit).

- Below the pins, the list starts with anything waiting for you, followed by drafts and your most recent sessions. Reading a reply doesn't move its row, except among your pinned sessions.
- When you switch to this view from another, Pcode offers the same list so you can start fresh. You can still open those sessions from **Done**. **Keep Them** leaves everything as it is.
- Click the checkmark at the end of a row to **Mark Done**. The session leaves the list. Click **Done** at the bottom of the sidebar to see finished sessions, with a link to your archived ones below them. It opens up to half the sidebar by default, and you can drag its top divider to resize it or double-click to reset. Marking a session done also marks it read, dismisses its question and hides its work warning. Nothing is closed or deleted, and search still finds it. Archive is in the row's menu.
- The same checkmark is under the open session's latest answer, before **Copy**, so you can finish a session where you stop reading. It turns green once the session is done; click it again to move the session back.
- Click the checklist at the end of the line above the list to **Mark All Done**. It ticks every session with nothing waiting on you, however old. Those that might still need you are listed separately and left unticked, with the reason: changes that aren't committed or merged, an open pull request, a last message that ends with a question, a reply you haven't read, or an unsent message. Change any of the ticks before you confirm. Pcode knows about uncommitted and unmerged changes for sessions that work in their own worktree. For one that edits your main checkout directly, check the changes yourself. Sessions that are pinned, running or waiting on you aren't in the list and stay where they are. It's in the **⋯** menu too.
- Sending another message, or any new turn, brings a session back. To return one yourself, open **Done** and click its checkmark (**Move to To Do**).
- Nothing moves to Done by itself unless you ask for it. **Settings > General > Move to Done after** does it after 1 to 14 days without activity. Sessions that might still need you always stay, as do pinned, running and waiting ones, and reading an old reply starts the days again.
- Two more ways are in the same settings, also off by default. **Mark done when delivered** moves a session once Pcode verifies that its change was delivered (for example, its pull request merged), whether or not you have read the reply. It applies to changes delivered after you turn it on. **Mark done after reading** moves it when you read its unread reply and then switch to another session, unless it is pinned, holds a draft or needs you.
- Otherwise reading never moves a session: an unread one can be in Done, where it keeps its dot, and **Done** shows one while it holds any. The session you have open moves like any other, so its row always sits where its state belongs.

**Projects** keeps folders in the order you arrange them. Opening a conversation doesn't move its project. Drag a header to reorder it, or collapse it to see activity counts. **Hide Inactive Projects** temporarily hides quiet history without live sessions, pins, unread replies or requests for attention.

Choose **Sort Within Projects** in the sidebar options or the View menu. Forks stay with their parent.

- **Stable** (default unless you've already chosen a sort) puts pinned conversations first, then newer conversations above older ones by creation date. Starting a turn, finishing it or reading the reply doesn't reorder them.
- **Status** keeps pins near the top and brings work needing attention above running and idle sessions.
- **Recent** orders conversations by activity rather than when you opened them, with drafts and pins first.

**Recent** shows one chronological list across projects, newest first, with drafts at the top. Use it to find a conversation without remembering which project it belonged to.

A session becomes **unread** whenever a turn finishes while you are not looking at it (including while the app is in the background or closed), incrementing its project count and the Dock badge. Use **Unread Only** in the filter menu for a single newest-first list across the current Space, or step through unread sessions with `⌃⌘U` and `⌃⇧⌘U` (`⌥⌘U` toggles read state; see [keyboard shortcuts](shortcuts.md)). When nothing is unread, the sidebar briefly shows **Nothing unread** and VoiceOver announces it.

### How far Read opens

Each click on **Read**'s up arrow gives it more of the sidebar:

1. **Beside everything else.** Unread and Running stay in full view, and Read gets the rest.
2. **Over Running.** Running shrinks to a single line, and Unread stays in full view.
3. **Over Unread too.** Read goes as far up as it can.

A click skips a level with no room for at least four read sessions. The down arrow goes back the same way, then folds Read. Clicking the word **Read** opens the first level, or folds it from any level.

Read keeps to its level by itself: when you read a session and it leaves Unread, or a run ends, Read grows into the space, and it gives the space back when they need it, down to four sessions. Drag its top divider to set a height of your own instead. Double-click the divider, or use an arrow, to go back to the levels.

### Running sessions that don't fit

Opening **Read** or **Done** leaves less room for the running sessions. You see as many whole rows as fit, always including the session you have open, then a line such as **3 more**. In a short window they become a single line with their count, and the name of the open session if it's one of them. Make room, and the rows come back by themselves.

Rest the pointer on that line to see the sessions that didn't fit in a card beside the sidebar. It closes when you move away. Click the line to keep it open: then the arrow keys and `Return` choose a session, pointing at one opens [Peek](#peek-and-quick-reply-without-switching-sessions), and `Esc` closes the card.

## Peek and quick-reply without switching sessions

Hover over any sidebar row (or hold `⌥` while pointing to open immediately) to open a **Peek** card beside the sidebar. From the keyboard, choose **Peek** from a row's menu, or press `⌥Return` on a result in session search. For a finished session it shows just the [result](transcript.md#the-answer-and-what-changed): the question, the final answer and the session's work. The header shows the pull request, and the changes when the session is open. A status line at the top says whether the last turn finished and anything waiting on you. If your latest request failed, Peek names it above the last answer that did finish. When a background job or reviewer reports after the answer, you see that update and the full answer below it, and replies to messages you sent mid-turn are listed under **earlier replies**. Your earlier questions are listed above the final one, so a follow-up like "do #1" still makes sense; click one to read its answer. Choose **Show transcript** at the bottom to read the full conversation. A session that is still running shows its live transcript instead. Either way the card embeds that session's own composer at the bottom.

![Floating Peek card over the main session showing a session's latest answer and quick-message composer](../assets/screenshots/app/peek-card-light.png#only-light)
![Floating Peek card over the main session showing a session's latest answer and quick-message composer](../assets/screenshots/app/peek-card-dark.png#only-dark)

When there's room, Peek slides in next to the sidebar as a raised card, labeled **Peek**, while the row it belongs to is outlined. Your current conversation slides over to stay centered in the space beside it. Its text keeps the same line breaks, and Peek stays put as you move between rows. In narrower windows the conversation stays where it is and the card covers part of it, with the conversation dimmed behind it; click outside to close it. When there isn't room for both and the sidebar is hidden or another panel already floats over the conversation, Peek is centered over it instead, as shown above. Board tasks and session search results are always centered.

Peek also stays on the session you're reading when the sidebar reorders under your pointer, for example because another session finished. Move the pointer to another row and Peek follows it again.

In a narrow composer, the row above the editor shortens its labels to symbols, then moves the less urgent controls into its `…` menu. The model, the plan and **Stop** always stay in view.

Clicking into the Peek composer pins the card open so you can steer a running agent, change its model or effort, and send a reply without leaving your current session. With the sessions side by side, you can click back into your current session and keep Peek open. Press `Esc` to close it, or the split button to keep it as a [column beside your current session](#put-sessions-side-by-side). If you Peek an asleep or saved session, clicking the composer starts it in place so you can message it immediately.

## Session work in the Inbox

Click the bell to see what's waiting across projects. **Unread** means you haven't seen a result. **Needs you** means there's a decision to make, even after **Mark all read**.

- **Needs you** shows unresolved requests, work ready for **Review** and **Blocked** work. If a session also has a question or approval request, you'll see that first. If you've already dealt with a change, click **Mark Done** on its card. This doesn't merge or change anything, and you can reopen it from the Board. A new turn in the session checks it again.
- **Session work** lets you search by project, session, branch or PR number. Check here for **Waiting** (for example, pending CI), **Unverified** and verified **Done** results without a decision to make.
- **Activity** shows routine notifications since launch, including cards you've closed.

Session work lists **changes**, not sessions. One session can deliver several. Once a change is verified as delivered, it stays delivered: a follow-up question doesn't reopen it, and new edits in the same session start a new change. Earlier changes stay under **Delivered**, grouped below **Ready for review**, **Needs intervention** and **Waiting**. Search also matches the files a change touched.

Pcode records what sessions actually do as they work: file edits (including those in other worktrees of the same repository), commits, and isolated sub-agent results merged back in. It uses that record, rather than reconstructing everything from the transcript afterwards, to tell whether a change landed.

**Unverified** means Pcode couldn't confirm that all of a session's changes landed. For example, a session may have worked on two branches and merged only one. Pcode keeps the work visible without marking it done or asking you to merge it. A required human review, uncommitted changes or a failed check can still require your attention.

In a worktree Pcode created for a session, every commit made during the session's turns counts as its work, even if a script made it or it names a bot as the author. Commits made between turns, or in a checkout you share with other sessions, only count when Pcode saw the session run `git commit`. Squash and rebase merges count as landed.

Click a work item or a sidebar review badge to inspect the reason and available actions. Click a warning icon in the sidebar (a question, a blocked or unfinished session, or work that needs you) to dismiss it. It comes back after a new turn or a different problem, and you can still choose **Open Review…** from the row's menu. With manual completion or no verified commits, a card can stay in the Board’s Inbox without appearing in **Needs you**. Use the [Task Board](board.md#choose-when-work-moves-to-done) to set the project rule, or right-click a session and choose **Session Review** to override it.

Press `⌃⌘R` (**Review session work**) to inspect the current session's running edits or [review changes](board.md#review-and-merge-session-work) if it needs action. Otherwise it opens the next ready review or blocker, or the bell if there's none.

### In progress

Open the bell → **Session work** to see which open, running sessions are editing files. Search by file path, project or session title. Each card shows the file count and lines added and removed across the session’s edits. These are cumulative counts, not a net Git diff: changing the same line twice counts both edits. A streaming preview can appear before the file is written.

Click a card to read a snapshot. If the session changes a file while you're reading, **New edits** appears. Choose **Refresh** to see the latest edits without losing your selected file. To watch edits as they happen or see broader changes from shell commands and other sessions, use [Files](files.md#live-streaming-diffs) and switch between Session and Branch.

Running edits never require a decision. When the session finishes, the project's completion rules determine whether there's work to review. A verified PR can show its number, checks and GitHub review status under **Current work**. Use **Open Review** when available to inspect that revision before acting. The running snapshot itself never authorizes a merge.

### Past pull requests

Open **Session work** and search for a project or `#42` to find PRs from older sessions, including ones no longer in the sidebar. Click the PR number to open GitHub or **Open session** to return to the conversation. One session can have several PRs.

The first search through saved sessions can take a few seconds. Pcode looks for GitHub PR links returned by create or publish commands in completed sessions. It skips hidden projects, archived sessions and forks, and only shows links matching the project's GitHub.com `origin`. A PR mentioned in a reply or listed by a lookup alone won't appear.

**Saved link** means Pcode found the link locally without running commands in that project. In a trusted folder, Pcode uses the project's `gh` account to check whether the PR is open, a draft, merged or closed. Use the refresh button to check again. If GitHub is unavailable, the link still works. These entries never reopen a task, add to **Needs you** or authorize a merge.

## Answering questions

When an agent needs a decision from you, it asks with a card instead of ending on a question you have to spot. The card lists the answers it has in mind, what each one means and which it recommends, and always leaves room for your own.

The card appears in two places, and they share what you've filled in so far:

- **At the top of the screen, over any app.** A question from any session drops down as a small card in the top right corner, with the session that asked above the question, so it's hard to miss without covering what you're reading. Rest the mouse on it to see the answers, and move away to fold it again. Click it, or press `⌥⌘Return` from any app, to keep it open. Pick an answer and it is sent, without opening Pcode. It stays until you deal with it, and never takes the keyboard by itself, so typing in another app can't answer it.
- **In the conversation, where the agent asked.** The card scrolls with the text around it. Click the chevron to collapse it without answering. If you scroll past it, the arrow beside the message field points back to it and shows how many questions are left. Click it or press `⌥⌘Return` to jump back. Returning to the session also brings the open question into view. To drop it, right-click the arrow and choose **Dismiss Without Answering**.

For one question, a single pick sends your answer. For several, each pick opens the next question, and the ones you've answered shrink to a line with your answer first. Click one to change your choice. The last pick sends the group together. For a typed answer or multiple selections, press `Return`, **Next** or **Done** when you're finished.

To unblock part of the work, click **Send 1 answer now** (the count changes as you go). Those answers are marked **Sent**. The rest stay open, even if you close the session. Answering later sends only the new answers. A regular message in the composer closes the entire group instead. Once you're done, the card becomes a single line with your answer. Click it to see the original choices.

Want two of the answers when the question only takes one? Click **Choose several** below the answers. The answers turn into checkboxes so you can choose more than one before sending.

No preference? **Skip** tells the agent to use its own judgment and carry on. When there are several questions, you can skip just one of them.

If several sessions are waiting, the folded card says how many more there are. Open it and the others are listed at the bottom, each with its session: click one to switch to it, and switch back whenever you like without losing what you'd filled in. Answer or skip one and the next opens in its place; put one away and the card folds again. If you look at a question in its session and move to another session without answering, it goes back in the corner, without a sound.

Once a card is held open, you can answer from the keyboard: `1`–`9` pick an answer and the letter beside another session's question switches to it. `↑` `↓` move, `←` `→` step through a question with several parts, `Tab` goes to the text field, `M` switches between picking one answer and several, `S` skips, and `Return` picks the highlighted answer or finishes a typed one. `Esc` puts the floating card away, or folds the one in the session. Press `⌥⌘Return` again to put either away. That shortcut is only taken from other apps while a question is waiting, and you can change it in [Settings](shortcuts.md#global-shortcuts). Putting a question away doesn't dismiss the question: it stays in the Inbox and the session, and **Remind Me** brings it back in 5, 15 or 60 minutes. The agent doesn't sit waiting in the meantime, so you can answer hours later or after a restart.

To have questions drop down in the middle of the screen, change **Position** in **Settings → Notifications**. To get ordinary cards and macOS alerts instead, turn off **Show questions over any app** in **Settings → Notifications**. With macOS previews set to **Hidden**, the floating card keeps the question covered until you click **Show Question** or open it with the shortcut.

## Notifications and one-click replies

Pcode.app tracks approvals, failures and completions. Agents can also raise five kinds of notifications:

| Kind | When it fires | Moves to Needs You |
| --- | --- | --- |
| **Question** | The agent needs a choice or clarification | Yes |
| **Your turn** | The agent is waiting for you in the [browser](browser.md) | Yes |
| **Blocked** | Something outside the agent's reach stopped it (missing credentials, permissions) | Yes |
| **Incomplete** | Only part of the request finished, a rule could not be met, or a scheduled run failed | Yes |
| **Notice** | Heads-up that requires no action | No |

Questions appear [over any app](#answering-questions). For everything else, Pcode by default shows cards while you're working in the app and sends macOS alerts when you switch apps, hide Pcode, or minimize its window. If you're already looking at the session, answer in the transcript instead. The bell keeps a history regardless of where the alert appeared.

If you leave an actionable card unanswered and unread, macOS reminds you once after **60 continuous seconds away**. Returning resets the countdown. Reading the request, closing its card, answering it, or snoozing it stops that reminder. Completions and informational updates never escalate.

In **Settings → Notifications**, turn in-app cards and macOS alerts on or off independently. Turn off **Only when Pcode is in the background** to get macOS alerts even while using Pcode. Leave in-app cards enabled too if you want both.

Informational alerts are off by default. You can filter alerts by kind, hide macOS previews, adjust the Dock badge, change the corner and duration of cards, or send a test alert to check macOS permissions. Filtering an alert doesn't clear the session's Inbox flag.

Hover to expand a notification stack, peek at a session, snooze a reminder for 5, 15 or 60 minutes, or mute routine updates from that session. Snoozes and mutes last only while the app is running.

Select a suggested answer or type a reply right on the card. macOS alerts for agent requests also offer **Reply**. For approvals, open the session to review the request. Closing a card only hides it; answering the agent or dismissing the inline banner clears the flag.

!!! tip "Keep the Mac awake for long runs"
    **Keep Awake** in Settings prevents idle macOS sleep either **While Working** (any turn running) or **Always**, optionally **Only while plugged in**. It starts on **While Working**, only while plugged in. The display can still dim and lock.

## Forking sessions into git worktrees

Press `⇧⌘B` (or pick **Fork Session…** from a row's menu) to branch a conversation into a separate parallel session while the original keeps going untouched. You can fork from **Latest** or filter and pick any earlier turn (including turns on other branches).

In a git repository with commits, the fork automatically starts in a new git worktree branched from the current commit, leaving uncommitted changes behind. In a non-git folder, the fork shares the directory.

A session with forks, or forked from another, has a **fork button** beside its name in the title bar, with the number of sessions in its family. Click it, or press `⌃⌘B`, to see them all as a tree with what each one is doing and how long ago it was last active (hover the age for the exact time): archived ones too, whatever the sidebar is showing. A dot on the button means another session in the family is running, or needs you if it is orange.

Rest the pointer on a session in the tree to [peek](#peek-and-quick-reply-without-switching-sessions) at it, or click it to go there. The tree stays open, so you can step through several forks and compare them; `↑`, `↓` and `Return` do the same from the keyboard. `⌘`-click opens one alongside. Start typing, click elsewhere or press `Esc` to close it.

In the sidebar:

- **Projects** draws forks as a tree, directly under the session they came from, and collapses idle ones to keep the list short.
- Every other view keeps its own order, by status or by time. A fork icon on a row opens the same tree, as does **Show Fork Family** in its right-click menu.

Rest the pointer on any session with forks and the tree appears beside its Peek card, in a window with room for both. Move over the tree to peek at the others.

A fork starts out with its parent's title, and gets one of its own from the first message you send it.

For coordinating multiple parallel agents, see [working with many agents](agents.md) and [forking a session on purpose](../sessions.md#forking-a-session-on-purpose).

## Background processes and restart survival

Every session runs in its own background host process rather than inside the window:

- Switching sessions never pauses or interrupts a running turn.
- Quitting Pcode.app does not kill running turns or close your open sessions. Open sessions return in the sidebar on next launch and reattach when selected (for host lifetime rules, see [idle hosts stop](../sessions.md#idle-hosts-stop)).
- An idle session that has been out of view for five minutes sleeps to free memory, then wakes transparently when you select it or type in its Peek card. Sessions with running turns, background jobs, or an open shell never sleep.
- Sessions started from a terminal (`pcode --host`) or a schedule appear in the sidebar as background sessions; selecting one attaches the window directly to it.

Worktrees follow the same lifecycle: an untouched worktree is cleaned up when a session sleeps and recreated on wake, while a worktree with changes is always preserved and never merged behind your back (see [one git worktree per session](../workspace.md#one-git-worktree-per-session)).

## Projects, drafts, and full-text search

Press `⇧⌘N` to open the project launcher, filter existing repos, or type a path (with `Tab` completion). To create a project, click **New Project…** or type a name or path that doesn't exist yet and choose **Create**. Pcode sets up git with an empty first commit, so sessions can use worktrees right away. A name on its own goes in your `default_projects_dir`, or beside most of your other projects if you haven't set one. Press `Return` to start a session there, `⌘Return` to pin/add the project to the sidebar without starting a session, or `⌘O` to open it in your external editor. You can also drop a folder from Finder onto the sidebar.

New projects appear at the end of the list. Drag project headers to reorder them, collapse a header while still seeing its unread count and running/waiting indicators, or right-click a header for **Project Settings…** (to assign a [profile](settings.md)), [Conductor](conductor.md), [Task Board](board.md), or schedules. The first time you open a repo that ships launch-time code, Pcode asks you to trust it before anything runs ([trusting a repository's own code](../configuration.md#trusting-a-repositorys-own-code)).

Press `⌘N` to open a draft in the current project. Click the project name above the draft or press `⇧⌘N` to choose another project. Before your first send, the prompt moves with you. If the destination already has a draft, it stays separate. After you send, the session title and activity replace the project picker. `⇧⌘N` still opens a draft in another project without moving the conversation or any unsent follow-up.

Empty drafts are discarded when you leave. In a new draft opened from a main Git checkout, click the branch next to the project to choose **New Worktree** or **Main Checkout** before sending. **Project Default** follows your `worktree` setting. If another session is working in that checkout, Pcode offers the new one its own worktree above the composer. A project with no commits shows **No commits yet** there, and a folder without git shows **No git**: sessions work directly in the folder, and the menu can set up git for you. If the folder already has files, commit them yourself to start using worktrees. Pin important sessions from the row menu to keep them at the top of the sidebar.

Press `⇧⌘O` to search **This Space** by default. Choose **Project** to narrow the search or **All Spaces** to find work elsewhere, including projects no longer in any Space. Opening a result outside this Space takes you to a Space containing the project. If none does, Pcode adds the project to your current Space.

Results match session titles, folders, IDs, and the text inside saved conversations. Each session lists its best matches with your words marked, an icon for who said it (you, a reply, or a tool call), and how long ago. Choose **Show more matches** to list the rest.

Move through the results with `↑`/`↓`, or point at one, to **Peek** at it beside the list. The Peek opens at the match itself: if it's inside a finished turn's folded work, that work unfolds, and your words are marked throughout the turn. `Return` or a click opens the session at the same place, and clicking in the transcript clears the marks. In a window too narrow to show both, press `⌥Return` to Peek. `Esc` closes the Peek, then clears the query, then closes the search.

When the window is wide enough, the session moves over to make room for search. In a narrower window search floats over the session's left edge and dims the rest; click the dimmed area or the sidebar's **✕** (**Close search**) to go back. Peek appears beside the results if there's room, or above them in a tight split. If the session is already on screen, Peek shows its saved transcript and clicking its composer takes you back to the live editor.

Opening a matching passage uncovers the answer without closing side-by-side tools. Search remembers your query, scope, and selected result separately for each Space, so `⇧⌘O` takes you back to the same match.

![Find Session search panel beside the transcript matching saved sessions across acme-api](../assets/screenshots/app/find-session-light.png#only-light)
![Find Session search panel beside the transcript matching saved sessions across acme-api](../assets/screenshots/app/find-session-dark.png#only-dark)

*Find Session (⇧⌘O) searches titles and full conversation text right beside your active pane.*

## Archiving and scheduled prompts

Archiving hides finished work without deleting anything and happens immediately (only a running session prompts first, since archiving stops it). Restore sessions or permanently delete their transcripts from the **Archived** list at the bottom of the sidebar (open **Read** first in the **Status** view, or **Done** in **To Do**). Task Board items tied to an archived session hide and restore with it (see [archiving sessions](../sessions.md#archiving-sessions)).

Projects with [scheduled prompts](../schedules.md) display a **Scheduled** group showing each schedule's next run and last outcome. Add project-wide schedules from the project menu, or schedule a prompt inside an existing session from its row menu. Scheduled runs appear as ordinary unread sessions; schedules fire while Pcode.app is open.
