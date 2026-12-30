# Conversation tree navigation

`/tree` (or `⌥⌘T` in [Pcode.app](app/transcript.md)) lets you rewind to any
earlier turn and try a different direction without losing the branch you left.
Every path stays in the session tree so you can compare approaches or switch
back at any time (following the user/assistant selection model of
[pi-coding-agent's session tree](https://github.com/badlogic/pi-mono/blob/main/packages/coding-agent/docs/tree.md)).

![/tree after editing an earlier prompt: two branches from the same answer](assets/screenshots/tree.svg)

The left pane shows every branch in depth-first order with your current spot
marked `← active`; the right pane shows the full conversation along the
selected path. Press `Ctrl+/` for all keys.

- Press **Enter on a user prompt** to restore the context before that turn and
  load the original prompt back into the editor so you can edit and resend it
  as a new branch.
- Press **Enter on an assistant response** to restore the context right after
  that turn and continue from there.
- Press **Enter on Conversation start** to branch from an empty context inside
  the same session.
- Press **Tab** to focus the Conversation pane, or **Escape** / **Ctrl+C** to
  close without changing context or your draft.

In Pcode.app you can also edit from the transcript: click the pencil beside any
prompt you sent. It opens in the message box, and everything below it folds into
a chip, so you see what the edit continues from. Click the chip to look at those
turns again, or press **Escape** to cancel and put everything back. Nothing is
replaced until you send, and the earlier branch stays in the tree.

Indentation only increases where a conversation forks, and existing descendants
are never deleted when you branch from an ancestor:

```text
Conversation start
user: Explain the failing test
assistant: The parser rejects empty input
├─ user: Fix the parser
│  assistant: Updated the parser
│  user: Run the tests
│  assistant: Tests pass
└─ user: Instead, change the test
   assistant: Updated the test ← active
```

`/tree` makes no model requests and runs no tools; switching branches is
instant and never summarizes or discards the path you leave.

## Side threads as tree branches

Every [`/side` / `/btw`](side-questions.md#saved-with-the-session) thread is
saved directly in the tree as `btw:` rows forked from the turn where you asked
it. Each answered row is a real checkpoint you can continue from just like any
other turn, without moving the main conversation until you choose to switch or
[merge the thread](side-questions.md#keeping-a-thread).

## What changes when navigating

!!! warning "Switching branches does not undo files or commands"
    Rewinding only changes the model's conversation history, task plan, and
    transcript. File edits, shell commands, network requests, and MCP server
    state all remain as they are in your workspace. Use git to revert or stash
    files if needed.

- History, task plan, `/tools`, and what `/resume` replays all follow the
  selected branch rather than the most recently written one. The terminal
  transcript redraws for that branch, while usage and turn counters stay as
  session totals.
- Navigation lands on turn boundaries (your prompt plus everything the model
  did in response). Failed or interrupted turns resume from their last
  checkpoint without replaying finished or incomplete tool calls.
- While a turn is running or prompts are queued, `/tree` opens read-only so a
  finishing turn cannot overwrite your switch. Wait for it to finish or cancel
  with `Ctrl+C` to fork, or open a [`/side`](side-questions.md) thread in
  parallel.

## Persistence

Branches and your active position persist automatically across restarts, even
if you switch branches without sending a new prompt. `/resume` picks a saved
session; `/tree` moves within it. Sessions saved before branching existed open
as a single straight path.

With `--no-save`, the tree lives only in memory for the current run. `/new`
starts a separate session tree while keeping the previous one available in
`/resume`.
