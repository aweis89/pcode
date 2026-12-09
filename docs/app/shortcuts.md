# Keyboard shortcuts

Every built-in keyboard shortcut in Pcode.app is listed below, grouped by the part of the window where it applies. Several keys (`⌘L`, `⌘O`, `⌘W`, and `Esc`) depend on where keyboard focus sits, so they appear under each area where their behavior changes. For the terminal UI's prompt shortcuts and `/bind`, see [Keybindings](../keybindings.md).

## Window and navigation

These shortcuts work across the main Pcode.app window (and secondary windows such as Settings or About where noted). Font size keys scale the transcript, diff viewer, source editor, and built-in shell together regardless of focus.

| Keys | Action |
| --- | --- |
| `⌘,` | Open **Pcode Settings** (**Pcode > Settings…**) |
| `⇧⌘,` | Reload Ghostty configuration (**Pcode > Reload Configuration**) |
| `⌘H` | Hide Pcode (**Pcode > Hide Pcode**) |
| `⌥⌘H` | Hide other applications (**Pcode > Hide Others**) |
| `⌘Q` | Quit Pcode (**Pcode > Quit Pcode**) |
| `⌘M` | Minimize the current window (**Window > Minimize**) |
| `⌃⌘F` | Toggle full screen (**Window > Toggle Full Screen**) |
| `⌘W` | Close the focused picker, overlay, topmost popup, docked Global Browser, focused shell drawer, or current session; closes Settings, About, or a popped-out Conductor or Global Browser window (**File > Close**) |
| `⇧⌘W` | Close the window (**File > Close Window**) |
| `⌘+` or `⌘=` | Increase font size across all views (**View > Increase Font Size**) |
| `⌘-` | Decrease font size across all views (**View > Decrease Font Size**) |
| `⌘0` | Reset font size to default (**View > Reset Font Size**) |
| `⌥⌘S` | Toggle sidebar auto-hide |
| `⌘J` | Show or hide the built-in shell drawer under the current session |
| `⇧⌘U` | Open or close the **Plan Usage** popover |
| `⌘?` | Open Pcode Help in your browser (**Help > Pcode Help**) |
| `Esc` | Dismiss the topmost popup or overlay (quick-add task, project launcher, Peek, session search when focus is outside text input, or the Settings and About windows) |

## Projects and sessions

Use these shortcuts to start, find, fork, and preview sessions from anywhere in the window. See [projects and sessions](sessions.md) for how folders, Peek, and session history work.

| Keys | Action |
| --- | --- |
| `⌘T` | Start a new session in the current project (**File > New Session**), or open the project launcher if no session is selected |
| `⌘N` | Bring the workspace window forward and start a new session in the current project (**File > New Window**) |
| `⇧⌘N` | Open or add a project (project launcher overlay) |
| `⇧⌘O` | Search sessions by title and conversation content (**File > Find Session…**) |
| `⇧⌘B` | Fork the current session from any turn (**File > Fork Session…**) |
| `⌘O` | Open the current session's folder in your external editor (when focus is not in the Files editor or diff viewer) |
| `⌥`-hover | Open a Peek preview immediately on a sidebar row without waiting for the hover delay (`Esc` closes Peek) |

Pcode.app does not assign keyboard shortcuts for switching sessions by number (`⌘1`–`⌘9`), cycling adjacent sessions, pinning, or archiving. Pinning and archiving live in each session's context menu; use `⇧⌘O` to jump straight to any session or the unread shortcuts below to move through sessions waiting for you.

![Open a project launcher showing matching project rows and keyboard hints along the bottom](../assets/screenshots/app/open-a-project-light.png#only-light)
![Open a project launcher showing matching project rows and keyboard hints along the bottom](../assets/screenshots/app/open-a-project-dark.png#only-dark)

*The Open a project launcher (⇧⌘N) is fully keyboard-driven, with key hints along the bottom edge.*

### Project launcher (`⇧⌘N`)

These keys apply inside the project launcher overlay (and the inline launcher shown when no session is open):

| Keys | Action |
| --- | --- |
| `↑` / `↓` or `Ctrl+P` / `Ctrl+N` | Move selection up or down |
| `Return` | Start a new session in the selected project |
| `⌘Return` | Add and pin the selected project to the sidebar without starting a session |
| `⌘O` | Open the selected project in your external editor |
| `Tab` | Complete a typed filesystem path or drill into the selected project's subdirectories |
| `Esc` | Clear the search query; press again to close the overlay |

## Unread sessions

Move through sessions that have finished a turn or need your attention without reaching for the sidebar.

| Keys | Action |
| --- | --- |
| `⌃⌘U` | Jump to the next unread session (**Window > Next Unread**) |
| `⌃⇧⌘U` | Jump to the previous unread session (**Window > Previous Unread**) |
| `⌥⌘U` | Mark the current session as unread or read (**Window > Mark as Unread** / **Mark as Read**) |

## Composer and editing

These shortcuts apply when focus is in [the composer](composer.md). Model, effort, and plan shortcuts also work window-wide and target [Conductor](conductor.md) when Conductor is focused (or in overlay mode), or a live Peek session while Peek is open.

| Keys | Action |
| --- | --- |
| `Return` | Send the message (or accept a highlighted completion row first) |
| `Shift+Return`, `Option+Return`, `Ctrl+J` | Insert a newline |
| `Ctrl+Return` | Interrupt the running turn and send the draft; sends normally when idle |
| `Ctrl+C` | Discard the current draft (undoable with `⌘Z`; `↑` recalls an edited unsent draft). With an empty draft during a running turn, interrupt the turn |
| `Ctrl+S` | Cycle the send mode for the next message (`steering`, `queue`, `interrupt`) |
| `↑` / `↓` | On the first or last line with completion closed, recall previous or next prompt history |
| `Tab` | Open completion (or insert immediately when only one match exists); when completion is open, accept the selected or first row |
| `↑` / `↓` or `Ctrl+P` / `Ctrl+N` | Move up or down in the open completion menu |
| `Ctrl+L` | Accept the selected or first row while the completion menu is open |
| `Esc` | Close the open completion menu; when closed, close an open `/btw` side chat or dismiss a docked Conductor overlay |
| `⇧⌘A` | Open or close the `@` file picker popover to insert a file reference |
| `⌘L` | Open the model picker |
| `⌥⌘N` | Increase thinking effort |
| `⌥⌘P` | Decrease thinking effort |
| `⇧⌘K` | Show or hide the plan checklist beside the composer (when a plan exists) |
| `⌘V` | Paste text, or attach a clipboard image when the clipboard holds an image and no text |
| `⌘Z` / `⇧⌘Z` | Undo / redo edits in the composer |
| `Ctrl+Q` | Open or close the `/btw` side chat |
| `Ctrl+\` | Switch to the next `/btw` side thread |

### Terminal-style Ctrl keys in the composer

Only five prompt-level `Ctrl` shortcuts from the terminal UI carry over directly to Pcode.app's composer: `Ctrl+J` (newline), `Ctrl+C` (clear draft or interrupt), `Ctrl+S` (cycle send mode), `Ctrl+Q` (toggle side chat), and `Ctrl+\` (next side thread), along with `Ctrl+Return` (interrupt and send) and `Ctrl+P` / `Ctrl+N` / `Ctrl+L` inside the completion menu.

Standard macOS text-editing `Ctrl` keys (`Ctrl+A`, `Ctrl+E`, `Ctrl+K`, `Ctrl+D`, and so on) keep their native behavior. In particular, `Ctrl+D` deletes the character ahead of the caret rather than closing the session or canceling a turn.

Other terminal defaults such as `Ctrl+G` (command output), `Ctrl+T` (thinking visibility), `Ctrl+O` (activity panel), `Ctrl+L` (model picker), `Ctrl+Y` (copy), `Ctrl+V` (paste image), `Ctrl+Z`, and `Ctrl+]` are not active as `Ctrl` chords in the app composer. Use the app's `⌘` shortcuts instead (`⌘L` for model, `⌥⌘N` / `⌥⌘P` for effort, `⇧⌘K` for the plan checklist, `⌘V` for pasting images).

### Vi editing

Pcode.app's composer supports vi editing when you set `editing_mode vi` (along with `vi_escape_sequence`, `vi_wrapped_rows`, and the `vi_key_prefix` leader). Normal mode, visual mode, counts, motions, text objects, and leader bindings from `bindings.json` are documented in [Vi editing in Pcode.app](../keybindings.md#vi-editing-in-pcodeapp).

## Transcript and conversation tree

Search, copy, and navigate turns in [the transcript](transcript.md). Expanding or collapsing tool rows, tool groups, diffs, and dimmed mid-turn notes in the transcript is mouse-driven (thinking blocks toggle session-wide via the **Thinking** pill or `/show-thinking`).

| Keys | Action |
| --- | --- |
| `⌘F` | Open the Find bar in the transcript (**Edit > Find > Find...**) |
| `⌘G` | Jump to the next match while the Find bar is open (**Edit > Find > Find Next**) |
| `⇧⌘G` | Jump to the previous match while the Find bar is open (**Edit > Find > Find Previous**) |
| `⌘C` | Copy selected transcript text (also works while focus is in the composer, provided the composer has no selection of its own) |
| `⌘A` | Select all transcript text (when focus is in the transcript) |
| `Esc` | Clear the transcript selection and return focus to the composer (typing any plain character also returns focus to the composer and types there) |

### Conversation tree

| Keys | Action |
| --- | --- |
| `⌥⌘3` | Open the conversation tree popup (`/tree`) for the current session |
| `↑` / `↓` | Move through turns in the tree (works from the filter field too) |
| `Return` | Run the selected turn's primary action (edit and fork, continue from a branch, or jump to the turn) |
| `Esc` | Close the conversation tree popup |

## Side panel and inspector

The right-side inspector holds **Files**, **Activity**, and **Browser**. See [files and changes](files.md) and [activity and sub-agents](activity.md) for full details.

| Keys | Action |
| --- | --- |
| `⌘I` | Show or hide the inspector (or reveal it if hidden behind a `/btw` side chat) |
| `⇧⌘F` | Expand the inspector to full width, or restore the split (also closes a full-width Global Browser) |
| `⌥⌘1` | Open the inspector to the **Files** tab |
| `⌥⌘2` | Open the inspector to the **Activity** tab |
| `⌥⌘4` | Open the inspector to the **Browser** tab (opens Global Browser when no session is selected) |
| `⌘P` | Open **Files** with the Quick Open file finder focused |
| `Esc` | Close Quick Open, close the file-list dropdown, restore an expanded inspector, or close a narrow-window overlay inspector |

### Files editor and diff review

When keyboard focus is inside the **Files** tab, `⌘L` and `⌘O` act on the open file or diff instead of the global model picker and project folder.

| Keys | Action |
| --- | --- |
| `⌘S` | Save the active file in the source editor |
| `⌘L` | Insert `@path` or `@path:Lstart-Lend` into the composer (source editor focused, or diff viewer with lines selected) |
| `⌘O` | Open the active file at the cursor line, or the selected/focused diff line, in your external editor |
| `[` / `]` | Jump to the previous or next changed file (diff viewer focused) |
| `Shift`-click | Select a range of lines in the diff viewer |
| `Esc` | Clear the line selection in the diff viewer |
| `⌘`-click | Jump to definition in the source editor when a language server is running |

The **Activity** tab (`⌥⌘2`) has no tab-specific keyboard shortcuts beyond the inspector shortcuts above and `⇧⌘K` for the plan checklist.

## Browser

Shortcuts for both the per-session **Browser** tab and the **Global Browser** (see [the built-in browser](browser.md)). Page navigation (back, forward, reload, and new tab) uses the browser toolbar controls.

| Keys | Action |
| --- | --- |
| `⌥⌘4` | Open the session inspector's **Browser** tab |
| `⌥⌘G` | Show or hide the **Global Browser** (**View > Global Browser**; focuses or closes it when popped out in its own window) |
| `⌘W` | Close a docked Global Browser or a popped-out Global Browser window |
| `Esc` | Close a docked Global Browser when focus is outside web page content |

### Address bar

| Keys | Action |
| --- | --- |
| `↑` / `↓` | Move through URL suggestions (`↓` after `Esc` reopens suggestions) |
| `Return` | Open the selected suggestion or navigate to the entered address |
| `Esc` | Close the suggestions dropdown; press again to revert the address bar and leave the field |

## Conductor, Task Board, and schedules

### Conductor

See [Conductor](conductor.md) for how the global manager agent works.

| Keys | Action |
| --- | --- |
| `⌥⌘K` | Show or hide **Conductor** (**View > Conductor**; focuses or closes it when popped out in its own window) |
| `⌘L` | Open Conductor's model picker (when Conductor is focused or open as an overlay) |
| `⌥⌘N` / `⌥⌘P` | Increase / decrease Conductor's thinking effort |
| `⇧⌘K` | Show or hide Conductor's plan checklist |
| `Esc` | Dismiss a docked or overlay Conductor card when focus is in its composer |
| `⌘W` | Close Conductor when popped out in its own window |

### Task Board (experimental)

The [Task Board](board.md) and its shortcuts are hidden until you enable experimental features: turn on **Show unfinished features** in **Settings > General** (`⌘,`), or run `pcode config set experimental on`.

| Keys | Action |
| --- | --- |
| `⌥⌘B` | Show or hide the **Task Board** (**View > Task Board**) |
| `⇧⌘T` | Open the **New Task…** quick-add overlay (**File > New Task…**) |
| `⌘E` | Switch between Edit and Preview mode in a task detail sheet |
| `⌘S` | Save changes while editing a task |
| `⌘Return` | Start the task in a new worktree session (from a task's start prompt box) |
| `Esc` | Close Quick-Add Task, close a task detail sheet in Read mode, or cancel edits in Edit mode when there are no unsaved changes |

### Schedules

In the schedule editor sheet, press `⌘Return` to add or save the schedule and `Esc` to cancel.

## Side threads (`/btw`)

Shortcuts for the side chat drawer (see [Side questions](../side-questions.md)).

| Keys | Action |
| --- | --- |
| `Ctrl+Q` | Open or close the `/btw` side chat (from the main composer, the side chat input, or the side chat transcript) |
| `Ctrl+\` | Switch to the next `/btw` side thread |
| `Return` | Send the side question or follow-up (or accept a highlighted completion row first) |
| `Shift+Return`, `Option+Return`, `Ctrl+J` | Insert a newline in the side chat input |
| `Tab` | Open completion or accept the selected or first row (`↑` / `↓`, `Ctrl+P` / `Ctrl+N`, `Ctrl+L` navigate and accept; `Esc` closes completion) |
| `Esc` | Close an open completion menu, or close the `/btw` drawer and return focus to the main composer |
| `⌘W` | Close the `/btw` side chat while focus is inside it |

## Pickers, search, and sheets

These navigation keys work across searchable pickers (model picker, `@` file picker, `/copy` and other command pickers), **Find Session…** (`⇧⌘O`), **Fork Session…** (`⇧⌘B`), and **Quick Open** (`⌘P`).

| Keys | Action |
| --- | --- |
| `↑` / `↓` | Move selection up or down |
| `Ctrl+P` / `Ctrl+N` | Move selection up or down (pickers, project launcher, and Find Session) |
| `Page Up` / `Page Down` | Move up or down a full page (pickers) |
| `Ctrl+U` / `Ctrl+D` | Move up or down half a page (pickers) |
| `Return` | Accept or open the selected item |
| `Esc` | Clear the search filter first; press again to close the picker or sheet |
| `⌘W` | Cancel and close an open picker |
| `Forward Delete` | Run the picker's delete action while the search field is empty (where supported) |
| `⌘` + letter | Run a picker-specific action listed in its footer hints |
| `⇧⌘A` | Close the `@` file picker while it is open |

## Terminal panes (built-in shell)

When focus is inside the built-in shell drawer (`⌘J`) or a terminal surface, Ghostty handles terminal bindings. The defaults below are active out of the box, and you can override or unbind any of them in your Ghostty config (`Settings > General > Open Ghostty Config…`).

Pcode.app removes Ghostty's split, command-palette, and quick-terminal commands in workspace mode, and intercepts `⌘+` / `⌘=` / `⌘-` / `⌘0` at the window level so every pane scales together.

| Keys | Action |
| --- | --- |
| `⌘C` / `⌘V` | Copy selection / paste from clipboard |
| `⇧⌘V` | Paste from selection clipboard (**Edit > Paste Selection**) |
| `⌘A` | Select all terminal scrollback |
| `⌘K` | Clear terminal screen |
| `⌘F` | Search terminal scrollback (**Edit > Find > Find...**) |
| `⌘G` / `⇧⌘G` | Next / previous search match |
| `⌘E` | Use selection for find (**Edit > Find > Use Selection for Find**) |
| `Esc` | Close the terminal find bar |
| `⌘Home` / `⌘End` | Scroll to top / bottom of scrollback |
| `⌘Page Up` / `⌘Page Down` | Scroll up / down one page |
| `⌘↑` / `⌘↓` or `⇧⌘↑` / `⇧⌘↓` | Jump to previous / next shell prompt (with shell integration) |
| `⌘←` / `⌘→` | Move cursor to beginning / end of line |
| `⌥←` / `⌥→` | Move cursor backward / forward one word |
| `⌘Delete` | Delete to beginning of line |
| `⌥⌘I` | Toggle Terminal Inspector (**View > Terminal Inspector**) |
| `⌘Return` | Toggle full screen (while a terminal surface has focus) |
| `⌘W` | Close the focused shell drawer |

## Customizing shortcuts

Whether a shortcut can be rebound depends on which layer handles it.

| Layer | Customizable | How |
| --- | --- | --- |
| App shortcuts (`⌘I`, `⌥⌘1`–`4`, `⌥⌘K`, `⇧⌘O`, `⌘L`, composer keys) | No | Fixed in Pcode.app |
| Composer vi leader shortcuts | Yes | Run `/bind` and `/unbind` (saved in `~/.config/pcode/bindings.json`, read on each press). See [Vi editing in Pcode.app](../keybindings.md#vi-editing-in-pcodeapp) |
| Terminal panes and Ghostty-backed menu items (`⌘C`/`⌘V`, scrollback keys, `⌘,`, `⇧⌘,`, `⌘T`, `⌘N`, `⌘W`, `⌘Q`) | Yes | Open **Settings > General > Open Ghostty Config…** (`⌘,`), add `keybind = ...` lines, and press `⇧⌘,` (**Pcode > Reload Configuration**). See [settings, profiles and usage](settings.md) |
