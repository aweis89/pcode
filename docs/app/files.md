# Files and changes

The inspector's **Files** tab (`⌥⌘1`) shows what the session is changing right beside the conversation, streaming edits in live while the agent works. From the same panel you can review git branch diffs, browse the project tree, edit files with language-server support, and drop line references back into [the composer](composer.md).

![Inspector Files tab in Session Diff mode showing syntax-highlighted unified diffs for acme/orders.py and tests/test_orders.py](../assets/screenshots/app/hero-light.png#only-light)
![Inspector Files tab in Session Diff mode showing syntax-highlighted unified diffs for acme/orders.py and tests/test_orders.py](../assets/screenshots/app/hero-dark.png#only-dark)

*The Files tab in Session Diff mode tracks every edit the agent makes with line counts and syntax-highlighted unified diffs.*

## Watching edits live

The Files tab updates mid-turn so you can follow changes as the agent writes them instead of waiting for a turn to finish. How live the view is depends on whether you are looking at session edits, git branch diffs, or an open source file.

### Session diffs (mid-turn streaming)

In the default **Session** scope, edits appear as soon as the model starts generating a file-edit or file-write tool call, before the tool even writes to disk:

1. As the model streams its tool arguments, pcode parses them line by line (updating up to roughly 20 times per second) and renders a live preview directly in the Files tab.
2. While an edit is streaming, a pulsing green dot appears in the file's diff header, alongside a pulsing dot in the file list and on the **Files** tab header.
3. Once the tool finishes running, the real unified diff replaces the preview in place with exact line numbers, context lines, word-level highlights, and `+N −M` counts.

For providers that report completed tool calls without streaming previews, the diff appears as soon as each edit finishes.

Session diffs track changes made by the agent's file-editing tools (`edit_file`, `write_file`, and equivalents). Changes made by shell commands (such as a formatter or `git apply`) do not appear under **Session**; switch to **Branch** to see everything in git.

Under **Session**, open the `…` options menu and choose between two views under **Session Edits**:

- **Edits as They Happen** (default) shows an append-only stream of every edit in chronological order, oldest to newest, with the newest edit at the bottom. The toolbar displays the edit count (`4 edits`) and total `+N −M`.
- **Combined per File** groups all of the session's edits for each file together, ordered most recently modified first. The toolbar displays **All changes** and total `+N −M`.

### Following or reading at your own pace

The pin button in the viewer toolbar (**Follow incoming edits**, on by default) controls whether incoming edits move your viewport:

- In **Edits as They Happen**, Follow pins the scroll position to the bottom as lines stream in. Scrolling up pauses Follow automatically so you can read earlier edits without being pulled back down.
- In **Combined per File** or **Branch**, Follow jumps to and uncollapses whichever file changed most recently.
- While Follow is paused, files that receive new edits stay where they are and show a steady accent dot in both the file list and their sticky diff header until you click them or turn Follow back on.

### Before the first edit

A fresh session starts with the file list on **All** (the workspace tree) and shows a session start view in place of an empty diff. Depending on what the session has done so far, it lists:

- **Plan**, the agent's checklist with its progress, as soon as it has one (the same plan as the composer's meter and the [Activity](activity.md) tab).
- **Read by the agent** (up to 12 files, newest first) once the agent starts reading code; click any row to open that file in **Source**.
- **Start on a backlog task** (up to 5 unstarted, unblocked tasks on a blank session, with a link to [the Task Board](board.md) if there are more; experimental, enabled in **Settings** › **General**).
- **Already changed** if the git repo already has uncommitted or branch changes, with a **Show** action that switches straight to **Branch**.
- **This session**, summarizing the model and effort, sandbox state, every loaded skill, enabled MCP servers, and clickable instruction files (`AGENTS.md`, `CLAUDE.md`, and similar).

As soon as the session's first edit lands, the list switches to **Session** automatically unless you already picked a list segment or opened a file to read.

## Opening and sizing the Files tab

Every session has its own inspector pointed at that session's working directory (its git worktree when worktrees are enabled; see [one git worktree per session](../workspace.md#one-git-worktree-per-session)). Switching sessions in the sidebar swaps to that session's diffs, open files, and tree.

You can open the Files tab in several ways:

- Press `⌥⌘1` to jump directly to **Files** (the other inspector tabs are **Activity** `⌥⌘2` and **Browser** `⌥⌘4`; `⌥⌘3` opens the conversation tree popup).
- Press `⌘I` or click the right-sidebar button in the title bar to toggle the inspector. Pcode remembers your last open or closed choice as the default for new sessions, separately for wide windows (1600 pt or wider, open by default) and compact windows (closed by default).
- Click the `+N −M` chip in the title bar (shown once the session has edits) to open **Session** diffs immediately.
- Type `/diffs` (or `/tools edits`) in the composer.
- Press `⌘P` anywhere in the session to open **Files** with Quick Open focused.

The **Files** tab header shows the number of changed files in the active scope, plus a pulsing dot while an edit is streaming or any open file has unsaved edits.

On windows where the session area is at least 860 pt wide, the inspector docks beside the conversation at 42% width by default. Drag its left edge to resize it (between 25% and 72%, with a 320 pt minimum), or double-click the edge to expand to full width and restore. You can also press `⇧⌘F` or click the expand button in the inspector header.

On narrower windows, the inspector slides over the session as a drawer (up to 85% width) over a dimmed backdrop. Click outside the drawer or press `Esc` to close it. Pressing `Esc` closes one layer at a time: Quick Open, then the collapsed file-list dropdown, then full-width expansion, and finally the overlay drawer (or clears a selected diff line range first when focus is inside a diff). Opening a [side thread](../side-questions.md) (`/btw`) or docked [Conductor](conductor.md) temporarily hides the inspector and brings it back when dismissed.

## Reviewing diffs

Use the segmented control at the top of the file list (`Session | Branch | All`) to choose which changes you want to review, and the `Diff | Source` control in the viewer toolbar to switch between diffs and the full file.

### Session, Branch and Single Edit scopes

| Scope | What it shows | When it refreshes |
| --- | --- | --- |
| **Session** | Edits made by the agent's file tools in this session | Streams live mid-turn during edit tool calls and settles when each call completes |
| **Branch** | `git diff` from the merge base with the detected base branch to the working tree (branch commits, staged and unstaged edits, and up to 100 untracked non-binary files under 256 KB each) | On switching to **Branch**, after every finished tool call and at turn end (300 ms debounce while open on **Branch**), when returning to Pcode.app, or via `↻` / **Refresh** |
| **Single Edit** | One specific edit opened from a transcript diff row | Shows that call's diff; click the blue `< filename` pill in the toolbar or `×` in the **Single edit** bar to return to **Session** |

In **Branch** scope, the bar above the file list shows the detected base branch (`vs main`, checking `main`, `master`, `origin/HEAD`, `origin/main`, `origin/master`, and the upstream branch), an **Uncommitted only** toggle, and a `↻` refresh button:

- Turning on **Uncommitted only** narrows the view to the working tree against `HEAD`. Because both diffs are fetched together, toggling is immediate.
- When viewing the full branch, files that also have uncommitted changes show a small orange dot in the file list.
- In a repository with no commits yet or no detectable base branch, **Uncommitted only** stays enabled automatically. Outside a git repository, the view shows **Not a git repository**.

### Layout, wrapping and hidden context

All diffs in the current scope render in one continuous scroll with sticky file headers. Each file header displays a collapse chevron, change badge (`A` added, `M` modified, `D` deleted, `R` renamed), filename and parent directory, live or unseen dot, `+N −M` counts, and three action buttons:

- **Open as source** (pencil icon) opens the file in **Source** mode at the selected line or first changed line.
- **Open in External Editor** (`⌘O`) opens the file at that line in your external editor.
- **Copy path** copies the file's display path to the clipboard.

Click anywhere else on a file header to collapse or expand that file, or use **Expand All** and **Collapse All** in the `…` menu.

Hunks are syntax-highlighted and pair adjacent deleted and added lines for word-level intraline highlights. Open the `…` menu for layout controls:

- **Side by Side** switches from the default unified diff to two columns. It is available when the viewer is at least 640 pt wide or when the inspector is expanded (`⇧⌘F`).
- **Wrap Lines** soft-wraps long lines instead of scrolling horizontally (off by default, remembered across sessions).

Between hunks (and above the first hunk when it starts past line 1), clickable bars show how many lines are hidden (for example, `Show 20 more lines (64 hidden)` or `Show 8 hidden lines`). Click a bar to load up to 20 lines of surrounding context directly from disk. Files without text hunks display a notice instead (`Binary file changed`, `File renamed with no content changes`, `Empty file created`, `File deleted`, or `Diff output was truncated`).

### Referencing lines in the composer

You can point the agent at specific lines straight from a diff without retyping file paths:

1. Click any diff line to select it, or `Shift`-click a second line in the same file to select a range.
2. A floating bar appears at the bottom right showing the reference (such as `@src/acme_api/discounts.py:L42-L58`).
3. Click **Reference (`⌘L`)** or press `⌘L` to insert the reference into the composer and focus it (restoring full-width or closing an overlay drawer automatically).

The same floating bar also has an **Open selected line in Editor (`⌘O`)** button and a clear (`×` / `Esc`) button. Clicking a single selected line a second time also clears it. While focus is inside the diff viewer, press `[` and `]` to jump to the previous or next changed file.

### Compared with `/diffs` in the terminal

In Pcode.app, typing `/diffs` opens the inspector's **Files** tab in Diff mode rather than launching the terminal diff browser. The terminal's [`/diffs`](../commands.md#diff-browser) browser (available in CLI `pcode`, including when attached to the same background session from a terminal) adds persistent `Since review` checkpoints (`Ctrl+A` to mark reviewed) and inline review notes (`Ctrl+N`); see [Review the changes: `/diffs`](../guide/scrollback.md#review-the-changes-diffs). In Pcode.app, use `⌘L` from any selected diff or source lines to send feedback directly through the composer.

## Browsing the workspace and Quick Open

When the Files tab is at least 440 pt wide, the file list sits as a column beside the viewer (about a third of the tab width, between 168 and 264 pt). Click the sidebar button on the left of the viewer toolbar to hide or show it. Narrower than 440 pt, the list folds into a dropdown button on the left of the toolbar displaying the active filename or changed-file count; click it to open the list as a popover, and click outside or press `Esc` to dismiss it.

### Changed list vs. workspace tree (`All`)

- **Session** and **Branch** list changed files most recently modified first. Each row shows its `A`/`M`/`D`/`R` badge, filename (with the parent directory shown only when two files share a name; deleted files are struck through), live/unseen or uncommitted dot, and `+N −M` counts. Clicking a row scrolls the diff to that file (or opens it in **Source**; deleted files stay in **Diff**).
- **All** shows a **Recently Read** section (up to 5 files the agent read most recently, marked with an eye icon) followed by the session directory tree up to 12 levels deep, folders sorted before files. Changed files carry their `A`/`M`/`D`/`R` badge and tinted icon, and any collapsed folder containing a changed file shows an orange dot. Opening a file automatically expands its parent folders and scrolls to it.

The workspace tree hides `.DS_Store` and build or dependency directories (`.git`, `.hg`, `.svn`, `.venv`, `venv`, `node_modules`, `.build`, `DerivedData`, `__pycache__`, `.pytest_cache`, `.mypy_cache`, `.ruff_cache`, `.next`, `.nuxt`, `dist`, `target`, and `.worktrees`). Other dotfiles such as `.envrc` and `.gitignore` stay visible.

### Quick Open (`⌘P`)

Press `⌘P` (or choose **Open File…** from the `…` menu or the Source empty state) to open the fuzzy file finder over the Files tab:

1. With an empty search box, Quick Open lists currently open tabs and recently read files first, followed by the rest of the workspace.
2. Type any part of a filename or path. Basename matches rank ahead of path matches.
3. Use `↑` and `↓` to pick a file, `Return` to open it in **Source**, and `Esc` to dismiss.

Inside a git repository, Quick Open indexes tracked and non-ignored untracked files via `git ls-files` (respecting `.gitignore`, up to 20,000 files). Outside git, it walks the directory skipping the same noisy folders as the tree.

## Reading and editing source

Click any file in the **All** tree, pick one from Quick Open, or switch the viewer toolbar from **Diff** to **Source** to read and edit files in place. When viewing **All**, the **Diff** toggle stays enabled whenever the open file has changes in the current scope.

![Inspector Files tab in Source mode showing acme/orders.py in the syntax-highlighted editor with open-file tabs](../assets/screenshots/app/inspector-files-editor-light.png#only-light)
![Inspector Files tab in Source mode showing acme/orders.py in the syntax-highlighted editor with open-file tabs](../assets/screenshots/app/inspector-files-editor-dark.png#only-dark)

*Switching to Source opens the file directly in Pcode.app's native editor with tabs, syntax highlighting, and a Trust Folder prompt before starting language servers.*

### Open tabs, editing and saving

Up to 24 files stay open in a horizontal tab strip above the editor (opening a 25th evicts the oldest clean tab). Click a tab to switch, or click `×` on hover (or **Close File** in `…`) to close it.

The editor highlights syntax by file extension with Tree-sitter, displays line numbers and a code-folding ribbon, flashes matching brackets, uses 4-space tabs, and adds a minimap when expanded to full width (`⇧⌘F`). Toggle **Wrap Lines** in `…` to soft-wrap long lines.

Editing a file places an orange dot on its tab and reveals a blue **Save** button in the toolbar. Press `⌘S` (or click **Save** / choose **Save** in `…`) to write the file atomically as UTF-8. A brief `Saved <filename>` confirmation appears in the toolbar.

While focus is inside the source editor, press `⌘L` (or choose **Reference in Prompt** in `…`) to insert `@path:Lstart-Lend` for the active cursor or selection (or `@path` with no selection) into the composer. Turn on **Follow Files the Agent Reads** in `…` (off by default) to have the editor open files and jump to the read line range automatically as the agent reads them; it never switches away from a buffer with unsaved edits.

### Markdown Reader view

Markdown files (`.md`, `.markdown`, `.mdown`, `.mkd`, `.mdx`) open in a formatted **Reader** view by default, showing styled headings, lists, tables, and syntax-highlighted code blocks with a **Copy** button. Relative and workspace file paths inside Markdown are clickable and open in the Files tab. Right-click prose for **Copy**, **Open Link**, **Copy Link**, and **Select All**.

Click **Edit** in the toolbar (or toggle **Markdown Reader View** in `…`) to switch to raw Markdown editing, and **Reader** to switch back.

### When the agent edits an open file

Pcode watches the active file on disk (150 ms debounce) and rechecks open buffers whenever an edit or tool call finishes, when you switch tabs, or when you choose **Refresh**:

- If the open file has no unsaved edits, changes from the agent or an external editor reload automatically.
- If you have unsaved edits when the file changes on disk, an orange banner appears (`Changed on disk while you have unsaved edits.`) with **Reload** to discard your local edits and load disk, or **Keep Mine** to dismiss the warning and stay on your version.
- If the file is removed or moved while open, the banner reads `File was removed or moved on disk.` with **Save Copy** and **Close**.

### Binary and large files

Files larger than 5 MB (`File is too large for inline editing`) and binary files (`Binary file`, detected by NUL bytes in the first 8 KB) are not loaded into the text editor. Instead, the viewer shows the filename, file size, and an **Open in External Editor** button (which opens non-text files such as images or PDFs in their default macOS app).

## Language servers

The Source editor runs your installed language servers (LSP) on demand per language and project root, with built-in support for Python, TypeScript/JavaScript, Go, Rust, Swift, and C/C++/Objective-C:

- `⌘`-click any symbol to jump to its definition in the same file, elsewhere in the repo, or in an external package or SDK (picking from a list when multiple matches exist).
- Symbol completions appear as you type and after server trigger characters such as `.`.
- While a server is running for the active file, its name and a green dot appear at the right end of the open-file tab strip.
- If a server is missing or keeps crashing, a quiet hint strip appears above the editor with the install command, **Re-check** (or **Retry**), a **Settings** link (**Pcode Settings** › **Language Servers**), and a dismiss (`×`) button.
- In untrusted folders, language servers pause with a banner (`Code intelligence paused in untrusted folder`) and a **Trust Folder** button.

See [language servers in Pcode.app](../language-servers.md) for install commands, root detection, environment capture, and [settings, profiles and usage](settings.md) for configuring overrides.

## Opening files from elsewhere and external editors

You can jump into the Files tab from across the app:

- Click any file path or `@path:L10-L25` reference (supporting `:line`, `:line:col`, `:start-end`, and `#Lstart-Lend`) in [the transcript](transcript.md) to open that text file in **Source** at that line range. Non-text files open in macOS's default app.
- Hover an edit row in the transcript and click **Open diff in Inspector** (narrows to **Single Edit**) or **Open file in Inspector** (opens in **Source**). Hover a file-read, file-write, or file-edit tool row and click its inspect button to jump straight to that file and line range.
- Click file links in a `/btw` side thread, in sub-agent activity and reports in [Activity](activity.md), in Markdown Reader, or in the session's bottom shell to open text files in the Files tab as well.

### Choosing an external editor

Press `⌘O` (in Diff or Source), click the external-editor icon on a diff header or selection bar, or pick **Open in External Editor** in `…` to open the active file at the current line outside Pcode.app.

Pcode resolves your external editor in this order:

1. The `PCodeExternalEditor` user default, if set.
2. `$VISUAL`.
3. `$EDITOR`.

Pcode checks `$PATH` plus standard macOS CLI locations (Homebrew, `/usr/local/bin`, `~/.local/bin`, and the CLI helpers inside VS Code, Cursor, Zed, and Sublime Text) and passes the right line-jump flag automatically: `--goto path:line` for VS Code, Cursor, Windsurf, and VSCodium; `path:line` for Zed, Sublime Text, and TextMate; `--line line path` for JetBrains IDEs and Fleet; and `+line path` for BBEdit.

Terminal-only editors (`nvim`, `vim`, `nano`, `emacs`, `hx`, and similar) are not launched headless without a TTY. When `$EDITOR` is a terminal editor (or unset), `⌘O` falls back to macOS's default app for that file, except for Markdown files, which stay in Pcode's built-in editor (`⌘O` leaves Reader view for raw editing) instead of handing `.md` off to a notes app.

## Keyboard shortcuts

| Shortcut | Context | Action |
| --- | --- | --- |
| `⌘I` | Window-wide | Toggle the inspector (saved as default for new sessions in this window size) |
| `⌥⌘1` | Window-wide | Open the inspector to **Files** |
| `⇧⌘F` | Window-wide | Expand the inspector to full width and restore |
| `⌘P` | Window-wide | Open **Files** with Quick Open focused |
| `Esc` | Window-wide | Close Quick Open, file-list dropdown, full-width mode, or overlay drawer (or clear diff selection first) |
| `[` / `]` | Diff viewer focused | Jump to previous / next changed file |
| `⌘L` | Diff viewer (lines selected) | Insert `@path:Lstart-Lend` reference into the composer |
| `⌘O` | Diff viewer focused | Open selected line or focused file in external editor |
| `⌘S` | Source editor focused | Save the active file |
| `⌘L` | Source editor focused | Insert `@path` or `@path:Lstart-Lend` reference into the composer (outside Files, `⌘L` opens the model picker) |
| `⌘O` | Source editor focused | Open active file at cursor line in external editor (or switch Markdown from Reader to Edit when no GUI editor is set) |
| `⌘`-click | Source editor | Jump to definition via the active language server |
| `↑` / `↓`, `Return`, `Esc` | Quick Open | Move selection, open file in **Source**, dismiss |

See [keyboard shortcuts](shortcuts.md) for the full list across Pcode.app.
