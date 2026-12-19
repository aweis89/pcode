# Projects and sessions

Pcode.app tracks sessions across every repository in one sidebar, grouped by what needs you next. Each session runs in its own background process, so turns keep going while you switch repos or quit the app.

![Sidebar showing acme-api, acme-web, and acme-infra projects with Unread filter, running spinner, unread dots, pinned session, Backlog, and Archived footer](../assets/screenshots/app/sidebar-overview-light.png#only-light){ .shot-compact }
![Sidebar showing acme-api, acme-web, and acme-infra projects with Unread filter, running spinner, unread dots, pinned session, Backlog, and Archived footer](../assets/screenshots/app/sidebar-overview-dark.png#only-dark){ .shot-compact }

*The sidebar across three projects: running and unread sessions above idle ones, a pinned session, Backlog count, and Archived footer.*

Right-click a session and choose **Work Types…** to [start tracking an outcome](../work-types.md), edit a Markdown brief or turn the conversation into a reusable type. Check **Results** in the session for progress and finished items.

## Work side by side

Choose **Sessions**, **Browser**, **Board**, or **Terminal** at the top of the sidebar (`⌃⌘1` through `⌃⌘4`). Narrow sidebars show just the icons. When the sidebar is hidden, the same icons appear beside the window controls. Option-click another space to put it alongside the current one, or drag its button to the left or right edge. Click a pane to focus it. Choosing a space that’s already visible focuses it; choosing a third replaces the focused pane.

**Use the same shell below, beside, or instead of a session.** Press `⌘J` for the drawer below your session. Press `⌃⌥⌘4` to move the live shell beside it, or `⌃⌘4` from an unsplit session to give it the whole workspace. Use the maximize button if you're already split. With Terminal focused, press `⌘J` or click the dock button to move it back below its session. Moving the shell preserves running commands and scrollback.

**Open more terminal tabs with the `+` in the shell's header.** Each session keeps its own tabs, and they sit in the header itself so they take no extra room. A new tab starts in the current tab's directory. Closing the last tab hides the shell.

In a Sessions and Terminal split, selecting another session shows that session’s shell. Click the pin in Terminal to keep watching the same shell instead. Closing the space leaves the shell running; closing its owning session ends it.

To jump to a space from any app, set a [global shortcut](shortcuts.md#global-shortcuts) for it, or open `pcode://space/sessions`, `pcode://space/browser`, `pcode://space/board`, or `pcode://space/terminal`. Pcode comes to the front on that space, launching first if it isn't running. Bind `open pcode://space/board` to a global hotkey in Hammerspoon, Raycast, or Shortcuts. For example, in Hammerspoon:

```lua
hs.hotkey.bind({"cmd", "alt", "ctrl"}, "b", function()
  hs.execute("open pcode://space/board")
end)
```

Hover in the gap between panes to reveal the resize handle. Drag to resize or double-click for equal widths. Click a pane, then use the diagonal arrows in the window title bar to maximize it. Click the arrows again to restore the split. The layout menu next to the notification bell lets you swap sides or close either pane. Press `⌃⌘\` to keep just the focused space and again to reopen the pair. The split shortcuts are `⌃⌥⌘1` through `⌃⌥⌘4`. Clicking a web link in a session opens Browser beside it when links open in Pcode Browser (see [open links from a session](browser.md#open-links-from-a-session)).

With Keyboard Navigation enabled in macOS, Tab to the workspace divider. Use the left and right arrows to move it, or press Return to give both panes equal width. The sidebar, inspector, browser, Conductor and side thread dividers also support arrow keys. VoiceOver users can adjust the size of the named pane or choose the divider’s reset action.

## Sidebar views

Use the options button above the session list to switch views. Pcode remembers your choice.

**Status** (the default) shows all projects together. Click a heading to collapse or expand its section. Empty sections disappear.

1. **Needs You** puts questions, approval requests and blockers first, longest wait first, followed by failed or interrupted turns. A new request reopens the section. You can clear or restore a failure from its row menu.
2. **Running** shows active turns, longest-running first.
3. **Pinned** shows pinned sessions, newest first. Pinning an unread session moves it here immediately without marking it read. Pinned sessions that need attention or are running appear in their respective sections.
4. **Unread** queues unpinned replies oldest first. New replies join the end. When you open a reply, its unread dot clears as you read, but the selected row stays put until you switch sessions. Reading doesn't bump a conversation to the top of Idle.
5. **Idle** shows drafts, then the 12 most recent sessions. Choose **Show more** to see older work. The selected session stays visible even if it is older.

**Projects** keeps folders in the order you arrange them. Opening a conversation doesn't move its project. Drag a header to reorder it, or collapse it to see activity counts. **Hide Inactive Projects** temporarily hides quiet history without live sessions, pins, unread replies or requests for attention.

Choose **Sort Within Projects** in the sidebar options or the View menu. Forks stay with their parent.

- **Stable** (default unless you've already chosen a sort) puts pinned conversations first, then newer conversations above older ones by creation date. Starting a turn, finishing it or reading the reply doesn't reorder them.
- **Status** keeps pins near the top and brings work needing attention above running and idle sessions.
- **Recent** orders conversations by activity rather than when you opened them, with drafts and pins first.

**Recent** shows one chronological list across projects, newest first, with drafts at the top. Use it to find a conversation without remembering which project it belonged to.

A session becomes **unread** whenever a turn finishes while you are not looking at it (including while the app is in the background or closed), incrementing its project count and the Dock badge. Use **Sidebar View > Unread Only** for a single oldest-first triage queue across every repo, or step through unread sessions with `⌃⌘U` and `⌃⇧⌘U` (`⌥⌘U` toggles read state; see [keyboard shortcuts](shortcuts.md)). When nothing is unread, the sidebar briefly shows **Nothing unread** and VoiceOver announces it.

## Peek and quick-reply without switching sessions

Hover over any sidebar row (or hold `⌥` while pointing to open immediately) to float a **Peek** card beside the sidebar. From the keyboard, choose **Peek** from a row's menu, or press `⌥Return` on a result in session search. It opens on the session's latest answer, lets you scroll the full conversation, and embeds that session's own composer at the bottom.

![Floating Peek card over the main session showing a session's latest answer and quick-message composer](../assets/screenshots/app/peek-card-light.png#only-light)
![Floating Peek card over the main session showing a session's latest answer and quick-message composer](../assets/screenshots/app/peek-card-dark.png#only-dark)

*Peek floats a session's conversation and composer right over the active pane so you can check progress or reply without losing your place.*

Clicking into the Peek composer pins the card open so you can steer a running agent, change its model or effort, and send a reply without leaving your current session. Press `Esc` when done to drop back to where you were. If you Peek an asleep or saved session, clicking the composer starts it in place so you can message it immediately.

## Session work in the Inbox

Click the bell to see what's waiting across projects. **Unread** means you haven't seen a result. **Needs you** means there's a decision to make, even after **Mark all read**.

- **Needs you** shows unresolved requests, work ready for **Review** and **Blocked** work. If a session also has a question or approval request, you'll see that first.
- **Session work** lets you search by project, session, branch or PR number. Check here for **Waiting** (for example, pending CI), **Unverified** and verified **Done** results without a decision to make.
- **Activity** shows routine notifications since launch, including cards you've closed.

**Unverified** means Pcode couldn't confirm that all of a session's changes landed. For example, a session may have worked on two branches and merged only one. Pcode keeps the work visible without marking it done or asking you to merge it. A required human review, uncommitted changes or a failed check can still require your attention.

Click a work item or a sidebar work badge to inspect the reason and available actions. With manual completion or no verified commits, a card can stay in the Board’s Inbox without appearing in **Needs you**. Use the [Task Board](board.md#choose-when-work-moves-to-done) to set the project rule, or right-click a session and choose **Session Review** to override it.

Press `⌃⌘R` (**Review session work**) to inspect the current session's running edits or [review changes](board.md#review-and-merge-session-work) if it needs action. Otherwise it opens the next ready review or blocker, or the bell if there's none.

### In progress

Open the bell → **Session work** to see which open, running sessions are editing files. Search by file path, project or session title. Each card shows the file count and lines added and removed across the session’s edits. These are cumulative counts, not a net Git diff: changing the same line twice counts both edits. A streaming preview can appear before the file is written.

Click a card to read a snapshot. If the session changes a file while you're reading, **New edits** appears. Choose **Refresh** to see the latest edits without losing your selected file. To watch edits as they happen or see broader changes from shell commands and other sessions, use [Files](files.md#live-streaming-diffs) and switch between Session and Branch.

Running edits never require a decision. When the session finishes, the project's completion rules determine whether there's work to review. A verified PR can show its number, checks and GitHub review status under **Current work**. Use **Open Review** when available to inspect that revision before acting. The running snapshot itself never authorizes a merge.

### Past pull requests

Open **Session work** and search for a project or `#42` to find PRs from older sessions, including ones no longer in the sidebar. Click the PR number to open GitHub or **Open session** to return to the conversation. One session can have several PRs.

The first search through saved sessions can take a few seconds. Pcode looks for GitHub PR links returned by create or publish commands in completed sessions. It skips hidden projects, archived sessions and forks, and only shows links matching the project's GitHub.com `origin`. A PR mentioned in a reply or listed by a lookup alone won't appear.

**Saved link** means Pcode found the link locally without running commands in that project. In a trusted folder, Pcode uses the project's `gh` account to check whether the PR is open, a draft, merged or closed. Use the refresh button to check again. If GitHub is unavailable, the link still works. These entries never reopen a task, add to **Needs you** or authorize a merge.

## Notifications and one-click replies

Pcode.app tracks approvals, failures and completions. Agents can also raise four kinds of notifications:

| Kind | When it fires | Moves to Needs You |
| --- | --- | --- |
| **Question** | The agent needs a choice or clarification | Yes |
| **Blocked** | Something outside the agent's reach stopped it (missing credentials, permissions) | Yes |
| **Incomplete** | Only part of the request finished, a rule could not be met, or a scheduled run failed | Yes |
| **Notice** | Heads-up that requires no action | No |

By default, Pcode shows cards while you're working in the app and sends macOS alerts when you switch apps, hide Pcode, or minimize its window. If you're already looking at the session, answer in the transcript instead. The bell keeps a history regardless of where the alert appeared.

If you leave an actionable card unanswered and unread, macOS reminds you once after **60 continuous seconds away**. Returning resets the countdown. Reading the request, closing its card, answering it, or snoozing it stops that reminder. Completions and informational updates never escalate.

In **Settings → Notifications**, turn in-app cards and macOS alerts on or off independently. Turn off **Only when Pcode is in the background** to get macOS alerts even while using Pcode. Leave in-app cards enabled too if you want both.

Informational alerts are off by default. You can filter alerts by kind, hide macOS previews, adjust the Dock badge, change the corner and duration of cards, or send a test alert to check macOS permissions. Filtering an alert doesn't clear the session's Inbox flag.

Hover to expand a notification stack, peek at a session, snooze a reminder for 5, 15 or 60 minutes, or mute routine updates from that session. Snoozes and mutes last only while the app is running.

Select a suggested answer or type a reply right on the card. macOS alerts for agent requests also offer **Reply**. For approvals, open the session to review the request. Closing a card only hides it; answering the agent or dismissing the inline banner clears the flag.

!!! tip "Keep the Mac awake for long runs"
    **Keep Awake** in Settings prevents idle macOS sleep either **While Working** (any turn running) or **Always**, optionally **Only while plugged in**. The display can still dim and lock.

## Forking sessions into git worktrees

Press `⇧⌘B` (or pick **Fork Session…** from a row's menu) to branch a conversation into a separate parallel session while the original keeps going untouched. You can fork from **Latest** or filter and pick any earlier turn (including turns on other branches).

In a git repository with commits, the fork automatically starts in a new git worktree branched from the current commit, leaving uncommitted changes behind. In a non-git folder, the fork shares the directory.

Forks nest under their source session in the sidebar and collapse cleanly when idle. For coordinating multiple parallel agents, see [working with many agents](agents.md) and [forking a session on purpose](../sessions.md#forking-a-session-on-purpose).

## Background processes and restart survival

Every session runs in its own background host process rather than inside the window:

- Switching sessions never pauses or interrupts a running turn.
- Quitting Pcode.app does not kill running turns or close your open sessions. Open sessions return in the sidebar on next launch and reattach when selected (for host lifetime rules, see [idle hosts stop](../sessions.md#idle-hosts-stop)).
- An idle session that has been out of view for five minutes sleeps to free memory, then wakes transparently when you select it or type in its Peek card. Sessions with running turns, background jobs, or an open shell never sleep.
- Sessions started from a terminal (`pcode --host`) or a schedule appear in the sidebar as background sessions; selecting one attaches the window directly to it.

Worktrees follow the same lifecycle: an untouched worktree is cleaned up when a session sleeps and recreated on wake, while a worktree with changes is always preserved and never merged behind your back (see [one git worktree per session](../workspace.md#one-git-worktree-per-session)).

## Projects, drafts, and full-text search

Press `⇧⌘N` to open the project launcher, filter existing repos, or type a path (with `Tab` completion). Press `Return` to start a session there, `⌘Return` to pin/add the project to the sidebar without starting a session, or `⌘O` to open it in your external editor. You can also drop a folder from Finder onto the sidebar.

New projects appear at the end of the list. Drag project headers to reorder them, collapse a header while still seeing its unread count and running/waiting indicators, or right-click a header for **Project Settings…** (to assign a [profile](settings.md)), [Conductor](conductor.md), [Task Board](board.md), or schedules. The first time you open a repo that ships launch-time code, Pcode asks you to trust it before anything runs ([trusting a repository's own code](../configuration.md#trusting-a-repositorys-own-code)).

Press `⌘N` to open a draft in the current project. Click the project name above the draft or press `⇧⌘N` to choose another project. Before your first send, the prompt moves with you. If the destination already has a draft, it stays separate. After you send, the session title and activity replace the project picker. `⇧⌘N` still opens a draft in another project without moving the conversation or any unsent follow-up.

Empty drafts are discarded when you leave. In a new draft opened from a main Git checkout, click the branch next to the project to choose **New Worktree** or **Main Checkout** before sending. **Project Default** follows your `worktree` setting. Pin important sessions from the row menu to keep them at the top of Idle.

Press `⇧⌘O` to search across **This Project** or **All Projects**. Results match session titles, folders, IDs, and full-text snippets inside saved conversations; picking a snippet opens the session straight at that turn. Use `↑`/`↓` to choose a result, `Return` to open it, and `⌥Return` to Peek it without leaving the search (the Peek follows `↑`/`↓`, and `Esc` closes it). `Esc` clears the query, then closes the search.

When the window is wide enough, the session moves over to make room for search. In a narrower window search floats over the session's left edge and dims the rest; click the dimmed area or press **Done** to go back. Peek appears beside the results if there's room, or above them in a tight split. If the session is already on screen, Peek shows its saved transcript and clicking its composer takes you back to the live editor.

Opening a matching passage uncovers the answer without closing side-by-side tools. Search remembers your query and selected result, so `⇧⌘O` takes you back to the same match.

![Sidebar search mode filtering across All Projects with matching session titles and conversation snippets](../assets/screenshots/app/session-search-light.png#only-light){ .shot-compact }
![Sidebar search mode filtering across All Projects with matching session titles and conversation snippets](../assets/screenshots/app/session-search-dark.png#only-dark){ .shot-compact }

*Sidebar search matches both session titles and full-text snippets inside saved conversations across this project or all projects.*

![Find Session search panel beside the transcript matching saved sessions across acme-api](../assets/screenshots/app/find-session-light.png#only-light)
![Find Session search panel beside the transcript matching saved sessions across acme-api](../assets/screenshots/app/find-session-dark.png#only-dark)

*Find Session (⇧⌘O) searches titles and full conversation text right beside your active pane.*

## Archiving and scheduled prompts

Archiving hides finished work without deleting anything and happens immediately (only a running session prompts first, since archiving stops it). Restore sessions or permanently delete their transcripts from the **Archived** list at the bottom of the sidebar. Task Board items tied to an archived session hide and restore with it (see [archiving sessions](../sessions.md#archiving-sessions)).

Projects with [scheduled prompts](../schedules.md) display a **Scheduled** group showing each schedule's next run and last outcome. Add project-wide schedules from the project menu, or schedule a prompt inside an existing session from its row menu. Scheduled runs appear as ordinary unread sessions; schedules fire while Pcode.app is open.
