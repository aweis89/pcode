# Files and changes

Open **Files** in the title bar (`⌥⌘1`, `/diffs`, or **Files** under the `+N −M` status in the title bar) to watch diffs render live as the model writes them, drop exact `@path:Lstart-Lend` line references straight into [the composer](composer.md) with `⌘L`, or edit source files with language-server support. Every session's inspector points at its own working directory (its [git worktree](../workspace.md#one-git-worktree-per-session) when enabled), so switching sessions swaps diffs, open files, and the workspace tree together.

![Inspector Files tab in Session Diff mode showing syntax-highlighted unified diffs for acme/orders.py and tests/test_orders.py](../assets/screenshots/app/hero-light.png#only-light)
![Inspector Files tab in Session Diff mode showing syntax-highlighted unified diffs for acme/orders.py and tests/test_orders.py](../assets/screenshots/app/hero-dark.png#only-dark)

*The Files tab in Session Diff mode tracks every edit the agent makes with line counts and syntax-highlighted unified diffs.*

To inspect a running session without following every update, open [In progress](sessions.md#in-progress) in the Inbox. Its read-only snapshot uses the same Session edits as this tab.

## Live streaming diffs

In the default **Session** scope, diffs appear as soon as the model starts generating a file-edit or file-write tool call, before anything hits disk:

1. As the model streams tool arguments, pcode parses them line by line (roughly 20 times per second) and renders a live preview directly in the Files tab.
2. While an edit is streaming, pulsing green dots mark the diff header, the file list, and the **Files** tab header.
3. When the tool finishes, the real unified diff replaces the preview in place with exact line numbers, context lines, word-level intraline highlights, and `+N −M` counts.

Providers that report completed tool calls without streaming previews show each diff as soon as the edit finishes.

## Session or Branch

- **Session** is what this session changed. In its own worktree, that includes files changed by shell commands (formatters, codegen, `git apply`) and work that has since been merged, so the list matches the counts in the title bar. The same goes for worktrees the session makes itself with `git worktree add`, even after it removes them. In a shared checkout, only the file-editing tools' changes can be told apart from everyone else's; use **Branch** for the rest.
- **Branch** is what differs from the branch's base: its commits, plus uncommitted and new files. The bar above the list names that base (`vs master`). Once the work is merged, nothing is left here and Session still has it.

## Views and layout

Under `…`, switch **Session Edits** between **Combined per File** (grouped by file, most recently changed first; the default) and **Edits as They Happen** (chronological stream), or toggle **Side by Side** and **Wrap Lines**. Wrapping also has its own toolbar button, and `⌥Z` toggles it while focus is in the diff; the line at the top of the view stays put either way. **Expand to Full Width** (`⇧⌘F`) is in `…` too.

The file list sits on the right, so the code stays next to the conversation. When the inspector is too narrow to show the diff's code beside the file list, the list folds into the **N files** dropdown in the toolbar so the code gets the room.

The pin button (**Follow incoming edits**, on by default) keeps new edits in view until you go somewhere yourself. Opening a file's diff from the transcript or the list, stepping between files, clicking a line, or scrolling pauses it, and the file you are reading stays put while others change (in **Edits as They Happen**, scrolling pauses it only once you leave the end). Click the pin to follow again; files that change while Follow is paused show a steady accent dot until you visit them or re-enable Follow.

## Line references into the composer (`⌘L`)

Point the agent at exact lines without retyping file paths:

1. Click a diff line (or `Shift`-click a second line in the same file for a range).
2. Press `⌘L` (or click **Reference** on the floating bar) to insert `@path:Lstart-Lend` into the composer and focus it.

The reference shows as a short label, such as **orders.py:35–36**, and the code itself appears above the editor: the lines you picked beside a bar, with a couple of dimmed lines around them. Lines from a diff keep their `+` and `−`. Click the code to see it in its file, or its **×** to take the reference out. It sits beside any [images](composer.md#drafts-images-status-strip-and-editing-modes) and under any [quoted passages](transcript.md#reply-to-a-passage) in the same message, and the sent message keeps showing the code as it was, even after the agent changes it. The agent reads only the path and line numbers.

`⌘L` works the same way from a cursor or selection in **Source** mode (inserting `@path` when nothing is selected). While focus is inside the diff viewer, press `[` and `]` to step between changed files.

In Pcode.app, `/diffs` opens this tab instead of the terminal diff browser. The CLI [`/diffs`](../commands.md#diff-browser) browser (also available when attached to the same background session from a terminal) adds persistent `Since review` checkpoints (`Ctrl+A`) and inline review notes (`Ctrl+N`); see [Review the changes: `/diffs`](../guide/scrollback.md#review-the-changes-diffs).

## Session start view

Before the session's first edit lands, the Files tab shows a session start view instead of an empty diff:

- **Plan**, the agent's live checklist as soon as it has one (shared with the composer meter and [Activity](activity.md)). While it's on screen here or in Activity, the composer doesn't float a second copy, and the plan shortcut (`⇧⌘K`) points at this one instead.
- **Read by the agent**, up to 12 recently read files (newest first); click any row to open it in **Source**.
- **Start on a backlog task**, up to 5 unstarted, unblocked tasks from [the Task Board](board.md) on a blank session.
- **Existing working-tree changes**, when git already has uncommitted or branch changes this session didn't make, with a **Show** jump straight to **Branch**.
- **This session**, listing the active model and effort, sandbox state, every loaded skill, enabled MCP servers, and clickable instruction files (`AGENTS.md`, `CLAUDE.md`, and similar).

As soon as the first edit lands, the list switches to **Session** automatically unless you already picked another view or opened a file.

## Reviewing Session, Branch, and Single Edit scopes

| Scope | What it shows | When it refreshes |
| --- | --- | --- |
| **Session** | Edits made by the agent's file tools in this session | Streams live mid-turn during edit calls and settles when each call completes |
| **Branch** | `git diff` from the merge base to the working tree (branch commits, staged/unstaged edits, and up to 100 untracked non-binary files under 256 KB each) | On switching to **Branch**, after tool calls and at turn end, on app focus, or via **Refresh** |
| **Single Edit** | One specific edit opened from a transcript diff row | Shows that single call's diff; click the `< filename` pill to return to **Session** |

In **Branch** scope, pcode detects the base branch automatically (`main`, `master`, `origin/HEAD`, or upstream) and fetches both branch and working-tree diffs together so toggling **Uncommitted only** is instant. When viewing the full branch, files that also have uncommitted edits carry an orange dot. Click any hidden-context bar between hunks to load 20 more lines from disk.

## Source mode and following the agent

Switch the viewer to **Source**, open a file from the **All** tree or Quick Open (`⌘P`), or click any file path or `@path:L10-L25` reference in [the transcript](transcript.md), `/btw`, [Activity](activity.md), Markdown Reader, or the bottom shell to read and edit in place.

![Inspector Files tab in Source mode showing acme/orders.py in the syntax-highlighted editor with open-file tabs](../assets/screenshots/app/inspector-files-editor-light.png#only-light)
![Inspector Files tab in Source mode showing acme/orders.py in the syntax-highlighted editor with open-file tabs](../assets/screenshots/app/inspector-files-editor-dark.png#only-dark)

*Switching to Source opens the file directly in Pcode.app's native editor with tabs, syntax highlighting, and a Trust Folder prompt before starting language servers.*

Long lines scroll horizontally by default. Click the wrap arrow beside **Source** to wrap lines for this session, or choose **Wrap Lines** under `…` when the toolbar is narrow. This setting is separate from diff wrapping.

A few things built specifically around working alongside an agent:

- Turn on **Follow Files the Agent Reads** in `…` (off by default) to have the editor open files and jump to the exact line range as the agent reads them. It never switches away from a file you opened yourself, from a link or the list, or one with unsaved edits; close that file, or turn the setting off and on, to follow again.
- Clean open files reload automatically when the agent or an external tool modifies them on disk. If you have unsaved edits when disk changes, a banner offers **Reload** or **Keep Mine** (and **Save Copy** or **Close** if the file was moved or deleted).
- Markdown files open in a formatted **Reader** view with clickable workspace links and copyable code blocks; switch to raw editing with **Edit** in the toolbar.
- Quick Open (`⌘P`) indexes tracked and non-ignored files via `git ls-files` (up to 20,000 files), ranking open tabs and recently read files first. The **All** tree starts with a **Recently Read** list (up to 5 files), badges changed files and parent folders, and skips noisy build or dependency directories (`.venv`, `node_modules`, `DerivedData`, `target`, `.worktrees`, and similar) while keeping dotfiles like `.envrc` and `.gitignore`.
- Files larger than 5 MB and binary files stay out of the text editor and offer **Open in External Editor** (opening images, PDFs, and other non-text files in macOS's default app).

The Source editor runs your installed language servers on demand for `⌘`-click jump to definition and symbol completions. See [language servers in Pcode.app](../language-servers.md) for supported languages, per-project `mise`/`direnv` environment capture, and overrides.

## Opening files in an external editor (`⌘O`)

Press `⌘O` (in Diff or Source) to open the active file at the current line outside Pcode.app. Pcode resolves your editor in order: the `PCodeExternalEditor` user default, `$VISUAL`, then `$EDITOR`.

It checks `$PATH` plus standard macOS CLI locations (Homebrew, `/usr/local/bin`, `~/.local/bin`, and app bundles for VS Code, Cursor, Zed, and Sublime Text) and passes the right line-jump flag automatically (`--goto path:line` for VS Code/Cursor/Windsurf/VSCodium, `path:line` for Zed/Sublime/TextMate, `--line line path` for JetBrains IDEs/Fleet, and `+line path` for BBEdit).

Terminal-only editors (`nvim`, `vim`, `nano`, `emacs`, `hx`, and similar) are not launched headless without a TTY. When `$EDITOR` is a terminal editor or unset, `⌘O` falls back to macOS's default app, except for Markdown files, which switch to Pcode's raw editor instead of handing `.md` off to a notes app.

See [keyboard shortcuts](shortcuts.md) for the full list of inspector, diff, and editor shortcuts.
