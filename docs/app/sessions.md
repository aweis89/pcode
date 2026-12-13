# Projects and sessions

Pcode.app tracks sessions across every repository in one sidebar, grouped by what needs you next. Each session runs in its own background process, so turns keep going while you switch repos or quit the app.

![Sidebar showing acme-api, acme-web, and acme-infra projects with Unread filter, running spinner, unread dots, pinned session, Backlog, and Archived footer](../assets/screenshots/app/sidebar-overview-light.png#only-light){ .shot-compact }
![Sidebar showing acme-api, acme-web, and acme-infra projects with Unread filter, running spinner, unread dots, pinned session, Backlog, and Archived footer](../assets/screenshots/app/sidebar-overview-dark.png#only-dark){ .shot-compact }

*The sidebar across three projects: Unread filter at the top, running and unread sessions above idle ones, a pinned session, Backlog count, and Archived footer.*

## Status-grouped sidebar: Inbox, Running, Idle

When you have several agents working across different repos, the sidebar sorts each project by status so anything needing attention rises to the top. Pinned sessions sit above all of it, oldest first, and stay put while their turns start and finish (their row marks still show when one is running or needs you):

1. **Inbox**: sessions flagged with a question or blocker, paused on an approval, failed or interrupted, or holding an unread reply. Waiting sessions come first (longest-waiting on top), followed by failed and unread ones.
2. **Running**: sessions with an active turn, longest-running first.
3. **Idle**: everything else, most recent first.

The sections have no labels: each row's mark (pin, spinner, waiting or unread dot) already says where it stands, and a pinned session can need you just like one in Inbox.

The session you have open stays put in Inbox while you read it so the list never jumps under your pointer. Sending a prompt clears any Inbox state; for failed turns, you can also clear or restore the error from the row menu. Forks stay grouped with their parent: if any fork needs you, the whole family moves into Inbox.

A session becomes **unread** whenever a turn finishes while you are not looking at it (including while the app is in the background or closed), incrementing its project count and the Dock badge. Use the **Unread** filter at the top of the sidebar for a single oldest-first triage queue across every repo, or step through unread sessions with `⌃⌘U` and `⌃⇧⌘U` (`⌥⌘U` toggles read state; see [keyboard shortcuts](shortcuts.md)).

The options button at the top of the sidebar picks how sessions are grouped. **Group By > Project** shows a folder per project, and **Status** shows Running, Unread, and Idle across every project. **None** shows one list, most recent first. When grouped by project, **Sort By** switches each folder between **Status** (the order above) and **Recent** (open sessions, then most recent), which **View > Sort Sessions by Status** also toggles.

## Peek and quick-reply without switching sessions

Hover over any sidebar row (or hold `⌥` while pointing to open immediately) to float a **Peek** card beside the sidebar. It opens on the session's latest answer, lets you scroll the full conversation, and embeds that session's own composer at the bottom.

![Floating Peek card over the main session showing a session's latest answer and quick-message composer](../assets/screenshots/app/peek-card-light.png#only-light)
![Floating Peek card over the main session showing a session's latest answer and quick-message composer](../assets/screenshots/app/peek-card-dark.png#only-dark)

*Peek floats a session's conversation and composer right over the active pane so you can check progress or reply without losing your place.*

Clicking into the Peek composer pins the card open so you can steer a running agent, change its model or effort, and send a reply without leaving your current session. Press `Esc` when done to drop back to where you were. If you Peek an asleep or saved session, clicking the composer starts it in place so you can message it immediately.

## Notifications and one-click replies

Pcode.app tracks approvals, failures and completions. Agents can also raise four kinds of notifications:

| Kind | When it fires | Moves to Inbox |
| --- | --- | --- |
| **Question** | The agent needs a choice or clarification | Yes |
| **Blocked** | Something outside the agent's reach stopped it (missing credentials, permissions) | Yes |
| **Incomplete** | Only part of the request finished, a rule could not be met, or a scheduled run failed | Yes |
| **Notice** | Heads-up that requires no action | No |

In **Settings → Notifications**, choose how alerts reach you:

- **Smart** (default): while you're in Pcode, cards appear in the app and requests that need you also go quietly to Notification Center. If you're already looking at the session, answer in the transcript instead. When you're away, macOS delivers alerts, with sound only for items that need attention.
- **Always mirror**: also send routine updates to Notification Center while you're in Pcode, without a second banner.
- **In-app only**: keep alerts inside Pcode.

Informational alerts are off by default. You can filter alerts by kind, hide macOS previews, adjust the Dock badge, change the corner and duration of cards, or send a test alert to check macOS permissions. Filtering an alert doesn't clear the session's Inbox flag.

Use the bell to review recent notifications since launch, including cards you closed. **Needs you** shows unresolved requests, even after **Mark all read**. **Activity** shows routine updates. Hover to expand a stack, peek at a session, snooze a reminder for 5, 15 or 60 minutes, or mute routine updates from that session. Snoozes and mutes last only while the app is running.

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

Projects with open or running sessions stay at the top; inactive projects fold behind an **Inactive** group (grouped by profile when configured). Drag project headers to reorder them, collapse a header while still seeing its unread count and running/waiting indicators, or right-click a header for **Project Settings…** (to assign a [profile](settings.md)), [Conductor](conductor.md), [Task Board](board.md), or schedules. The first time you open a repo that ships launch-time code, Pcode asks you to trust it before anything runs ([trusting a repository's own code](../configuration.md#trusting-a-repositorys-own-code)).

Press `⌘N` to open a draft in the current project. Click the project name above the draft or press `⇧⌘N` to choose another project. Before your first send, the prompt moves with you. If the destination already has a draft, it stays separate. After you send, the session title and activity replace the project picker. `⇧⌘N` still opens a draft in another project without moving the conversation or any unsent follow-up.

Empty drafts are discarded when you leave. In a new draft opened from a main Git checkout, click the branch next to the project to choose **New Worktree** or **Main Checkout** before sending. **Project Default** follows your `worktree` setting. Pin important sessions from the row menu to keep them at the top of Idle.

Press `⇧⌘O` to search across **This Project** or **All Projects**. Results match session titles, folders, IDs, and full-text snippets inside saved conversations; picking a snippet opens the session straight at that turn.

![Sidebar search mode filtering across All Projects with matching session titles and conversation snippets](../assets/screenshots/app/session-search-light.png#only-light){ .shot-compact }
![Sidebar search mode filtering across All Projects with matching session titles and conversation snippets](../assets/screenshots/app/session-search-dark.png#only-dark){ .shot-compact }

*Sidebar search matches both session titles and full-text snippets inside saved conversations across this project or all projects.*

![Find Session search panel beside the transcript matching saved sessions across acme-api](../assets/screenshots/app/find-session-light.png#only-light)
![Find Session search panel beside the transcript matching saved sessions across acme-api](../assets/screenshots/app/find-session-dark.png#only-dark)

*Find Session (⇧⌘O) searches titles and full conversation text right beside your active pane.*

## Archiving and scheduled prompts

Archiving hides finished work without deleting anything and happens immediately (only a running session prompts first, since archiving stops it). Restore sessions or permanently delete their transcripts from the **Archived** list at the bottom of the sidebar. Task Board items tied to an archived session hide and restore with it (see [archiving sessions](../sessions.md#archiving-sessions)).

Projects with [scheduled prompts](../schedules.md) display a **Scheduled** group showing each schedule's next run and last outcome. Add project-wide schedules from the project menu, or schedule a prompt inside an existing session from its row menu. Scheduled runs appear as ordinary unread sessions; schedules fire while Pcode.app is open.
