# The transcript

!!! note "Using Pcode.app?"
    This page covers the terminal scrollback transcript. Pcode.app draws the
    conversation natively with Swift and AppKit; see
    [the Pcode.app transcript](app/transcript.md).

The conversation lives in your terminal's normal scrollback, so you can scroll, select, and search it with the terminal or tmux. Your prompts sit behind an accent `▌` rail, model replies use your terminal's normal text color, and pcode's own status notes start with a muted `·`.

## Command previews

Finished shell tool calls leave a compact summary line with status, duration, and abbreviated command (terminal control sequences stripped). Use `/tools` for full output, or set [`show_commands`](#command-output-in-scrollback) to `scrollback` to mirror output directly into scrollback.

## Edit diffs and streaming previews

Completed `edit_file` and `write_file` calls write a compact unified diff into scrollback by default. Each diff compares the contents the operation actually wrote rather than git's working tree, so earlier uncommitted edits stay separate.

With `live_edits` on (off by default; `/config set live_edits on`), pcode previews proposed edits while the model streams a file-tool call, labeled **not applied**; it disappears on execution or cancellation and is never saved.

```text
/show-edits off   Hide edit blocks and previews, and redraw retained scrollback
/show-edits on    Show them again, including previously hidden completed diffs
/show-edits       Toggle visibility (also Ctrl+Z)
```

Toggling saves the default (`show_edits`) and retroactively redraws retained scrollback without re-running tools or changing files. Completed diffs are saved with the session and restored on resume even if files change later.

Limits:

- Terminal control sequences are stripped, but nothing else is redacted (diffs show credentials if the model wrote them).
- Files over 256 Ki characters or 4,000 lines, and binary or unreadable files, show an unavailable notice instead of a patch.
- Saved diffs cap at 400 patch lines / 64 Ki characters; on screen each block caps at 60 wrapped rows.
- Edits made through shell commands or formatters are not captured here (use `/diffs` in git repos).

### Diffs with delta

When [delta](https://dandavison.github.io/delta/) is on `PATH` (installed automatically by Homebrew), edit blocks, live previews, `/tools`, and `/diffs` use it for syntax-highlighted, word-level diffs, falling back to Rich if missing or failing (`diff_renderer rich` forces Rich).

pcode ignores git's `[delta]` config and delta environment variables (`DELTA_FEATURES`, `BAT_THEME`) so diffs stay consistent. Customize delta through `delta_args`:

```text
/config set delta_args "--line-numbers --syntax-theme Dracula"
```

Flags in `delta_args` override pcode's defaults (`--side-by-side`, `--width=variable`, `--hunk-header-style`, etc.; note that `--features NAME` won't see git config sections, so pass the flags directly). `diff_layout` defaults to `unified`; `side-by-side` always splits, and `auto` switches to side-by-side at 180 columns or wider (changes apply on next launch).

By default (`diff_dedent on`), each hunk strips indentation shared by all its lines so deeply nested edits start at the left edge while keeping relative indentation and real line numbers. Set `diff_dedent off` to keep original indentation.

## Thinking: activity panel or scrollback

`/show-thinking` controls where provider-exposed reasoning appears. **Ctrl+T** opens a chooser (`o` off, `a` activity panel, `b` scrollback); bare `/show-thinking` cycles modes:

| Mode | Shows |
| --- | --- |
| `activity-panel` | The newest thought, faded and quoted (`❝`), on up to `thinking_max_lines` (default 10) rows inside the [activity panel](commands.md#activity-panel) |
| `scrollback` | Full exposed thinking streamed into scrollback in a dim style (no row limit) |
| `off` (default) | Nothing, and pcode asks the provider for nothing extra (on Gemini, an explicit `/effort` still returns summaries) |

In `activity-panel` mode, the latest thought stays visible across subsequent tool calls and clears once reply prose streams (after sitting briefly so it doesn't flash past). Sub-agent thinking stays in `/agents`, not the parent transcript.

Provider behavior:

- **Direct `anthropic:` models:** `activity-panel` requests short progress updates on newer models (Opus/Sonnet 5.5, Fable 5, Mythos 5.1/5.2); `scrollback` requests full summaries. Enabling visible thinking asks the provider for thinking on the next turn (adding latency and tokens); turning it `off` restores provider defaults without disabling reasoning.
- **`claude:`, `openai:`, `openai-responses:`, `openai-codex:`, `google:`, `google-cloud:`, `antigravity:`:** stream the summaries or thought text each provider exposes (`openai-codex:` always requests summaries; unverified OpenAI API orgs may need `off`).

```sh
pcode config set show_thinking activity-panel   # Default is off
```

Switching into or out of `scrollback` saves the default and retroactively redraws retained scrollback, revealing or hiding earlier thinking mid-turn without duplicating output.

**Privacy:** readable thinking is saved in session files even while hidden and restored on resume. Hiding it does not redact or delete terminal history, logs, or session files. Opaque/redacted provider thinking is never printed, though message history may retain it for continuation. `--no-save` disables session files, not terminal scrollback.

## Error logs in scrollback

Application errors and warnings print literally in red, capped at `error_scrollback_lines` (default 20 wrapped lines, keeping the tail).

Failed tool calls leave a single `✗` summary line by default. Enable `tool_error_scrollback` to print full failed-tool diagnostics (saved command diagnostics cap at 200 lines / 32,000 characters):

```sh
pcode config set tool_error_scrollback on
pcode config set error_scrollback_lines 40
```

For failed shell commands, captured output prints only when both `show_commands scrollback` and `tool_error_scrollback on` are set.

## Delegated work in scrollback

When a `delegate_task` worker finishes, its tool calls write indented beneath its delegation row (so parallel workers never interleave). Each child step is one summary line; `show_commands` and `tool_error_scrollback` apply only to the main agent, and full child output lives in `/tools`.

```text
✓ Delegate task  worker · Fix the flaky test → Completed  41.2s
    ✓ Read file  tests/test_api.py → lines 1–80 · 80 lines
    ✓ Run shell · 2.3s · pytest -q tests/test_api.py
```

## Grouping tool calls

With `group_tools` on (default), consecutive tool calls fold into one summary line once reply prose, a diff, mirrored command output, or the end of the turn arrives (`/tools` still shows every call):

```text
✓ 15 ✗ 1 tools · Edit file ✓ 10 · Run shell ✓ 5 ✗ 1
✓ Delegate task  worker · Fix the flaky test → Completed  41.2s
    ✓ 6 tools · Read file ✓ 4 · Run shell ✓ 2
✓ 2 ✗ 1 tools · Read file ✓ 2 · Search code ✗ 1
```

Single calls stay ungrouped, delegates keep their own row with child calls grouped beneath them, and background job exit notices are never folded in. `/group-tools` (or **Ctrl+]**) toggles, saves the default, and retroactively rebuilds scrollback.

## Command output in scrollback

Finished `shell` calls leave one summary line by default (background job exits include their job ID: `✓ Run shell · j12 · exit 0 · 4.1s · make test`). `show_commands` controls live and mirrored output:

| Mode | Shows |
| --- | --- |
| `off` (default) | Summary line only when finished |
| `activity-panel` | Live output preview in the [activity panel](commands.md#activity-panel) while running, then summary line |
| `scrollback` | Live output preview, then every finished shell command and its captured output mirrored into scrollback |

Failed command output is mirrored only when `tool_error_scrollback` is also on.

```sh
pcode config set show_commands scrollback
pcode config set show_commands activity-panel
pcode config set command_scrollback_lines 80  # Output rows per block; default 20
pcode config set command_preview_lines 10     # Live preview height; default 10 or screen fraction
pcode config set show_commands off
```

```text
✓ Run shell · j7 · 0.4s ───────────────────────────────────
  $ pytest -q
  ┄┄┄┄┄┄┄┄┄┄┄┄
  2 passed in 0.31s
────────────────────────────────────────────────────────────
```

- **Live preview:** opens once a foreground `shell` command has streamed for a second (so quick commands don't flash), showing the last `command_preview_lines` lines, with progress bars redrawn in place (programs that buffer stdout need flushing, such as `python -u`). Hides with the rest of the activity panel (Ctrl+O).
- **Mirrored blocks:** sanitized and trimmed to the last `command_scrollback_lines` wrapped rows (capture caps at 128 KiB). Verbose commands can push earlier conversation out of terminal history, so raise your terminal or tmux scrollback limit before enabling `scrollback`.
- **Retroactive toggle:** **Ctrl+G** cycles modes and saves the default; `/show-commands off|activity-panel|scrollback` picks one and immediately redraws retained scrollback to reveal or remove command blocks without re-running anything.

## Paced scrollback

Replies reach scrollback one finished Markdown block at a time. `paced_scrollback` controls how finished blocks land (changes apply on next launch):

- `rows` (the default in a terminal): rolls finished blocks into scrollback smoothly row by row.
- `typed`: types finished prose (paragraphs, lists, headings, quotes, thinking) onto a live row before committing it to scrollback, while code blocks, tables, rules, and tool output still roll in by row.
- `off`: writes every finished block immediately.

In Pcode.app, `typed` is the default and doesn't wait for the block to finish: paragraphs, lists and live thoughts type out as the model writes them, and scrolling keeps pace with the lines arriving. A thought that's just a title over tool calls still appears as a heading. Code blocks fill in line by line as they are written, in both `typed` and `rows`; charts, tables, and code inside a list or quote appear once they are complete. A drawing or a Mermaid diagram can take the model a while to write, so a "Drawing…" row holds its place.

On iPhone, an answer is written out in the order you read it, and the page follows in one steady motion. Scroll up to read at your own pace, then tap **Latest** to follow again. Turn on **Reduce Motion** in iOS Accessibility settings to show updates immediately instead.

### How far behind the model it can be (Pcode.app)

When a fast model gets ahead, the text and scrolling speed up, so what is ready to show is on screen within about a second. These are simulated typical and longest delays for a reader following the reply, compared with printing each token as it arrives:

| Model speed | For example (December 2026) | Streamed prose, `typed` | Code, `typed` or `rows` | Prose, `rows` |
| --- | --- | --- | --- | --- |
| 60 tokens/s | GPT-6.3 Astra, GPT-6.2 Sol | 0.3 s, up to 0.4 s | 0.5 s, up to 0.8 s | 1.9 s, up to 6.4 s |
| 110 tokens/s | Claude Fable 5.2, Gemini 4 Neon | 0.3 s, up to 0.6 s | 0.9 s, up to 1.0 s | 1.3 s, up to 3.6 s |
| 128 tokens/s | Claude Opus 5.6 | 0.5 s, up to 1.0 s | 0.9 s, up to 1.0 s | 1.2 s, up to 3.1 s |
| 170 tokens/s | Claude Sonnet 5.6 | 0.9 s, up to 1.0 s | 0.8 s, up to 1.0 s | 1.0 s, up to 2.4 s |
| 255 tokens/s | Claude Haiku 5.5, Gemini Helium | 1.0 s, up to 1.0 s | 0.8 s, up to 1.0 s | 0.9 s, up to 1.6 s |

Prose in `rows` waits for each paragraph to be finished, so its longest delay is the time the model takes to write the longest paragraph (about 375 tokens here), plus up to a second. Tables and charts wait the same way. If that bothers you, use `typed`.

Opening a popup, resizing, redrawing, or exiting flushes any remaining text immediately. Pacing affects only presentation, not what is written or retained.

## Links in answers (Pcode.app)

File paths, commit hashes and backlog task IDs in an answer get a faint underline when they are real, so you can tell what opens something:

- **A file** (`src/app.py:42`) opens at that line. Rest the pointer on it to see the code there, or what the session changed in the file when no line is given.
- **A commit** opens its diff in the inspector. Hovering shows its subject, author and files.
- **A pull request link** shows its title, state and checks on hover, in a project you have trusted.

A long table keeps its header in view while you scroll through it. Right-click a table to copy it as Markdown or CSV.

## Regenerating the terminal transcript

`/redraw` rebuilds the retained transcript at the current terminal width with active display settings. Toggling `/show-commands` (Ctrl+G), `/show-edits` (Ctrl+Z), `/show-thinking`, `/group-tools` (Ctrl+]), `/theme`, or `/syntax` triggers the same rebuild without re-running tools, altering history, or losing your draft.

By default (`regenerate_on_resize on`), pcode also rebuilds automatically once a terminal resize settles (or after a tall draft/menu shrinks back down) and when closing any full-screen popup. Set `pcode config set regenerate_on_resize off` to leave completed output for the terminal to reflow on resize (`/redraw` and popup restoration still work).

**Terminal-history warning:** a rebuild clears the terminal's screen and scrollback, including shell output from before pcode started, then redraws only the transcript retained by this pcode process. Terminals that ignore the clear-scrollback escape sequence may keep stale copies in history. Redirected output (files or pipes) is never cleared or redrawn.

Resume (`--continue` or `/resume`) loads the saved session and redraws; `/tree` branch switches replace displayed history. Because thinking, edits, and command output are retained even while hidden, display toggles work retroactively on resumed sessions too.

Retained transcript memory for redraw and resume is bounded by `transcript_max_chars` (default `2000000` characters, applied at next launch). Oldest entries drop first (with a notice on redraw); saved sessions and model context are unaffected.
