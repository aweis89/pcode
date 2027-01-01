# Keyboard shortcuts

Pcode.app-specific shortcuts, grouped by area. Standard macOS keys (`⌘Q`, `⌘M`,
`⌘C`/`⌘V`, `⌘F`, `⌘+`/`⌘-`) and standard list/picker navigation work as usual.
For terminal prompt bindings and `/bind`, see [keybindings](../keybindings.md).

## Quick Keys

Tap `⌃` (press it and let go), then press a letter. That's the one thing to remember: a
panel shows what every key does where you are, and you can stop looking at it once you
know. It works while you're typing in the composer or a shell too, and the cursor stays
where it was.

| Keys | Action |
| --- | --- |
| `⌃` then `f` | [Click by letter](#click-by-letter): press any button, link or row you can see (`⇧F` in a shell and on the Board) |
| `⌃` then `[` / `]` | Previous / next prompt, then the end of the conversation |
| `⌃` then `z` | Fold or unfold the work of the turn you're reading |
| `⌃` then `,` / `.` | Previous / next sub-agent, and `0` for Main |
| `⌃` then `i` then `f` / `a` / `b` / `g` | Show or hide Files, Activity, the Browser or Apps |
| `⌃` then `b` | Open the fork that `/fork PROMPT` started in the **b**ackground, while its line is above the editor |
| `⌃` then `j` | [Jump to a session](#jump-to-a-session) you can see |
| `⌃` then `n` | New session in the project you're looking at, which the panel names |
| `⌃` then `p` | New session in another project |
| `⌃` then `c` | Show or hide Conductor |
| `⌃` then `h` / `l` | Focus the pane to the left / right |
| `⌃` then `1`–`9` | Move to another message editor: sessions side by side, [`/btw`](../side-questions.md), Conductor. With more than one on screen, each shows its number |
| `⌃` then `w` | Maximize, swap, resize and close panes, or switch windows |
| `⌃` then `g` | Go to the next question (`q`), the next or previous unread (`u`, `⇧U`), a session search (`s`), a Space or Settings |
| `⌃` then `/` | Search everything (the command palette) |
| `⌃` `⌃` | Back to the last session, and again to return |
| Hold `⌃` | [Talk](composer.md#dictation) into the composer until you let go |

The top of the panel is for the page you're on. In Sessions `m` picks the model, `v`
starts [voice dictation](composer.md#dictation), `r` reviews changes and `y` forks. In a
shell `a` opens a tab and `f` searches the output.

**With [extensions](sessions.md#work-side-by-side) added,** `s`, `t` and `k` go to
Sessions, Terminal and the Board (**k**anban), and `w` then the same letter opens one
alongside. On the Board `a` adds a task and `r` opens the selected card's start prompt or its
changes. Until you add one, its keys do nothing and
its shortcuts and settings are hidden, but the letters stay reserved for it.

A key you hold for a normal shortcut is never affected: `⌃C`, `⌃`-click and
`⌃→` all work as before, even if you let go of `⌃` a moment before pressing the letter. While the panel is open, `Esc` closes it, Delete goes back a step, and the
arrow keys and Return pick a row. Keys that resize a pane or step through prompts, sub-agents,
tabs and projects can be pressed again straight away without another tap.

`⌘;` and the `⌃` button in the title bar open the same panel. In **Settings > Keyboard
Shortcuts > Quick Keys** you can tap `⌘`, `⌥` or `⇧` instead, change any key, show the
panel sooner or later, and hide the hints.

The `⌃` button lights up as soon as you tap. While the panel is open, the buttons it can
press show their letters too: **New Conversation**, **Conductor**, the sidebar's list, the
model, attachments, the microphone, sub-agents, **Side**, the shell drawer, a background fork and, after `i`,
`g` or `w`, the side panel's tabs, Back and Forward, plan usage and the pane controls.

**Add your own.** Anything you bind with [`/bind`](../keybindings.md) appears under `x`: after
`/bind f /worktree finish`, `⌃` `x` `f` finishes the current session's worktree.

## Click by letter

Tap `⌃` and press `f`, and everything a click would act on in the window gets a letter.
Press the letter to click it. In a shell and on the Board, where `f` searches, it is `⇧F`.

- **In the conversation:** folded work, tool calls, diffs, links, file references,
  questions in answers and pictures.
  These come first, so they have the shortest labels.
- **Everywhere else:** buttons, menus, switches, tabs, fields and rows, in the title bar, the
  sidebar, the side panel, the editor and the Board.

With more than 26 things in sight, some take two letters. The up and down arrows scroll the
conversation and put letters on what comes up, and `Esc` cancels.

## Jump to a session

Tap `⌃` and press `j`, and every session in the sidebar gets a letter. Press the letter to
open it.

- **Alongside:** hold `⇧` with the letter to open the session next to the current one.
- **Further down:** the up and down arrows scroll the list, and the letters follow. "Show
  more" has a letter too.
- **Not in sight:** `/` searches your sessions or tabs.

If the sidebar is hidden, it slides open while you choose. `Esc` cancels.

### Work through the Board

With the Board focused, use the arrow keys (or `h` `j` `k` `l`) to move between cards,
`Return` to open one and `/` to filter. In the filter, `Return` takes you to the cards that
are left and `Esc` clears it.

## Global shortcuts

Settings › Keyboard Shortcuts › Global lets you give Sessions, and Board or
Terminal once added, each a shortcut that works from any app. Press it and Pcode comes to the
front on that surface. None of those are set by default. Each needs two of `⌘`, `⌥` and
`⌃`, so it can't take over a standard key like `⌘C`. A global shortcut beats the
same keys in every other app; Settings warns you if macOS refuses one because
another app already holds it. Reusing a surface's
own in-app shortcut (`⌃⌘1` for Sessions, say) is fine.

**Answer Question** (`⌥⌘Return`) is there too. It opens the
[question that is waiting](sessions.md#answering-questions) and folds it again, and other apps keep those keys whenever no question is waiting.

**Take Screenshot** (`⌥⇧⌘4`) sends what you're looking at to Pcode, whatever app you're in. Drag
over an area, or press `Space` and click a window. Pcode comes to the front with the
picture in the open session's message, ready for you to say what's wrong. `Esc` cancels and
leaves you where you were. With no session open, the picture goes into the next one
you open. The first time, macOS asks you to allow Screen Recording for Pcode.

## Navigation and gestures

Open the Task Board from a session, then open a different session from a card.
Go Back once to return to the board and again to return to the first session.
Forward retraces those steps until you pick a new destination.

Use the toolbar arrows, `⌘[` and `⌘]`, or the Back and Forward buttons on a
mouse. On a trackpad, swipe right with two fingers to go back or left to go
forward. Reverse the swipe before lifting your fingers to cancel. The built-in
browser handles its own history, and horizontally scrollable content gets
first use of the gesture.

| Gesture | Action |
| --- | --- |
| `⌘`-click a sidebar session | Open it [alongside the current session](sessions.md#put-sessions-side-by-side) |
| Drag a session's name in a split | Move it to another column |
| Swipe left or right over the sidebar | Switch [Spaces](sessions.md#spaces-and-windows) when you have multiple Spaces, or step to the next or previous surface (Sessions, Board and Terminal) in tab order when you have only one Space. Reverse before lifting to cancel. |
| Swipe sideways over the compact title-bar surface tabs | Step to the next or previous surface when the sidebar is hidden |
| Swipe left on an Inbox card | Reveal task actions |
| Pinch in the transcript | Adjust text size |
| Double-tap with two fingers on code or a diff | Expand it for reading |
| Force-click a file reference | Preview the file with Quick Look |

## Window, panels, and app-wide views

| Keys | Action |
| --- | --- |
| `⌘;` | Open [Quick Keys](#quick-keys) |
| `⌘K` | Open the **command palette**: find sessions, projects, and tasks in this Space, plus settings and actions. Start with `>` for actions, `@` sessions, or `#` tasks. `⌘Return` opens a session alongside the current one. |
| `⌥⌘S` | Toggle sidebar auto-hide |
| `⌘I` | Show or hide the inspector (or reveal it behind a side thread) |
| `⇧⌘F` | Expand the inspector to full width, or restore the split |
| `⌥⌘1` / `⌥⌘2` / `⌥⌘3` | Show or hide **Files**, **Activity** or, while the agent has some open, **Apps** |
| `⌥⌘[` / `⌥⌘]` | Previous / next sub-agent, including Main |
| `⌥⌘L` | Show or hide the session's [browser](browser.md) |
| `⌃⌥Tab` | Return to the previous Space (Control-Option-Tab) |
| `⌃⌘1`, `⌃⌘3`, `⌃⌘4` | Switch pages: Sessions, Board, or Terminal (once added) |
| `⌃⌥⌘1`, `⌃⌥⌘3`, `⌃⌥⌘4` | Split with Sessions, Board, or Terminal (once added) |
| `⌃⌘[` / `⌃⌘]` | Focus the pane to the left / right |
| `⌃⌥⌘[` / `⌃⌥⌘]` | Move the focused session left / right in a session split |
| `⌃⌥⌘R` | Rotate a session split: every session moves one place right |
| `⌃⌥⌘\` | Maximize the focused pane, or restore the split |
| `⌘J` | Toggle the shell drawer or move the focused Terminal back below its session |
| `⇧⌘U` | Open or close **Plan Usage** |
| `⌥⌘K` | Show or hide **Conductor** |
| `⌥⌘B` | Show or hide the **Task Board** (once [added](board.md)) |
| `⌃⌘R` | [Review session work](sessions.md#session-work-in-the-inbox) for the current session or the next one needing action. Opens the Inbox if none need action. |
| `⌘[` / `⌘]` in review | Previous / next review |
| `⌘R` in review | Refresh the reviewed changes and status |
| `⌃⌘↩` in review | Merge & Complete, or mark an already delivered change reviewed, when enabled |
| `⌘W` | Close the focused overlay, picker, terminal tab, side thread, or pane. In any split, only the pane closes and its session keeps running. A session alone in the window ends. |
| `⇧⌘,` | Reload Ghostty configuration |

## Projects, sessions, Peek, and Unread

| Keys | Action |
| --- | --- |
| `⌘N` | New session in the current project. Right after a screenshot, take the picture with you. |
| `⇧⌘N` | Open or add a project (`Return` starts a session; `⌘Return` pins the project to the sidebar; `⌘O` opens in your editor) |
| `⇧⌘O` | Search sessions by title and content in **This Space**, **All Spaces**, or a single project |
| `⇧⌘B` | Fork the current session from any turn |
| `⌃⌘B` | Show the current session's [fork family](sessions.md#forking-sessions-into-git-worktrees) |
| `⌃⌘I` | Show what the current session runs with: model, access, thinking, MCP servers, skills and instruction files |
| `⌘O` | Open the current session's folder in your external editor |
| `⌥`-hover | Open a **Peek** card on a sidebar row immediately (`Esc` closes it) |
| `↑` / `↓` in session search | Move through the results and **Peek** at each match beside the list |
| `⌥Return` in session search | **Peek** at the selected result, also in a window too narrow to show it beside the list (`Esc` closes it) |
| `Return` in session search | Open the selected session at the matching turn |
| `⌘Return` in session search | Open the result **alongside** your current session. A result from another Space or window opens there instead. |
| `⌃⌘U` / `⌃⇧⌘U` | Jump to the next / previous unread session |
| `⌥⌘U` | Toggle unread on the current session |

## Composer, side threads, and conversation tree

Model, effort, thinking, and plan shortcuts work window-wide and target Conductor or a
live Peek card when focused.

| Keys | Action |
| --- | --- |
| `⌘L` | Open the model picker |
| `⌥⌘N` / `⌥⌘P` | Increase / decrease reasoning effort |
| `⌃⌘T` | Show every thought, or go back to hiding or auto-collapsing them |
| `⇧⌘A` | Open the `@` file picker |
| `⌥⌘V` | Dictate: tap to start and stop, or hold to talk ([dictation](composer.md#dictation)) |
| `⌃` then `v` | Dictate: again to stop |
| `⇧⌘K` | Show or hide the plan checklist |
| `Ctrl+S` | Cycle send mode (`steering`, `queue`, `interrupt`) |
| `Ctrl+Return` | Interrupt the running turn and send immediately |
| `⌘Return` | In the [running sessions grid](sessions.md#message-all-of-them), send the draft to every running session |
| `Ctrl+C` | Discard draft (undoable with `⌘Z`), or interrupt an active turn when empty |
| `Ctrl+Q` | Open or close the `/side` drawer |
| `Ctrl+\` | Cycle to the next `/side` thread |
| `⌥⌘T` | Open the conversation tree (`/tree`) |

Only six terminal `Ctrl` chords carry over to the native composer (`Ctrl+J`,
`Ctrl+C`, `Ctrl+S`, `Ctrl+Q`, `Ctrl+\`, and `Ctrl+Return`). Standard macOS
`Ctrl` text keys (`Ctrl+A`, `Ctrl+E`, `Ctrl+K`, `Ctrl+D`) keep their native
behavior. For vi editing (`editing_mode vi`) and leader bindings, see
[vi editing in Pcode.app](../keybindings.md#vi-editing-in-pcodeapp).

## Files, diffs, and Task Board

When focus is inside **Files**, `⌘L` and `⌘O` act on the open file or diff.

| Keys | Action |
| --- | --- |
| `⌘P` | Quick Open a file in **Files** |
| `⌘L` | Insert `@path` or `@path:Lstart-Lend` into the composer from source or selected diff lines |
| `⌘O` | Open the active file or selected diff line in your external editor |
| `[` / `]` | Jump to the previous / next changed file in diffs |
| `⌘`-click | Jump to definition when a language server is running |
| `⇧⌘T` | Quick-add a new Backlog task |
| `⌘E` | Toggle Edit / Preview in a task sheet |
| `⌘Return` | Start a task in a new worktree session (from its start prompt box), or save a schedule sheet |

## Customizing shortcuts

| Layer | Customizable | How |
| --- | --- | --- |
| Quick Keys | Yes | **Settings > Keyboard Shortcuts > Quick Keys**, and `/bind` for your own under `x` |
| App shortcuts (`⌘K`, `⌘I`, `⌥⌘1`–`3`, `⌥⌘K`, `⇧⌘O`, `⌘L`, composer keys) | Yes | **Settings > Keyboard Shortcuts**: click a shortcut and press the new keys |
| Composer vi leader shortcuts | Yes | `/bind` and `/unbind` in `~/.config/pcode/bindings.json` ([keybindings](../keybindings.md#vi-editing-in-pcodeapp)) |
| Built-in shell (`⌘J`) and Ghostty-backed menus | Yes | **Settings > General > Open Ghostty Config…**, add `keybind = ...` lines, and press `⇧⌘,` |

A shortcut whose keys clash with another shortcut, a global shortcut or another
menu item says so under its name. Choose **Conflicts** at the top of
**Settings > Keyboard Shortcuts** to list only those.
