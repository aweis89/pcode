# Side threads (`/side`, `/btw`)

`/side MESSAGE` (or `/btw MESSAGE`, the same command) opens a side thread
beside the main conversation **while it is running**. It starts from a
snapshot of the current context without interrupting or steering the main turn,
and stays out of the main history unless you choose to bring it in.

A side thread runs on the full agent with tools, can fan one question out to up
to four models at once, can debate your main session's live turn, and can hand
off side work into brand-new sessions in this repo or another while main keeps
coding.

![A side thread running in parallel against the conversation's context](assets/screenshots/btw.svg)

```text
❯ refactor the parser and make the tests pass
  ◜ Running command · uv run pytest
❯ /side why did you pick a recursive descent parser?
```

## Hand off to new sessions, debate main, and use tools

A side thread runs on the **conversation's own agent**: the same model,
instructions, tools, enabled MCP servers, and settings as the turn beside it
(unless you [pick another model](#choosing-the-model)). Because the prefix
matches, a side thread on the conversation's model reuses its prompt cache and
costs little more than your prompt.

### Hand off work to a new session

Side threads cannot delegate sub-agents (`delegate_task` is refused because
workers, the plan, `advisor`, `ask_user`, and `notify_user` belong to the main turn).
Instead, a user-initiated side thread keeps all of pcode's cross-session tools
(`start_session`, `ask_host`, `send_to_host`, `wait_for_hosts`, `stop_host`).

That gives you a clean split between **delegation** (main spawns a sub-agent
and gets a report back) and **handoff** (a side thread spawns an independent
session with its own model, worktree, and sidebar row, and moves on):

```text
❯ /side spin up a new session in acme-web on openai-codex:gpt-5.6-sol to update the checkout form for this new field
```

Main keeps coding untouched, the new session appears in your sidebar or Inbox
like any other session, and nothing comes back into your current context unless
the side thread asks to wait or checks in later. Headless side questions
started by `ask_host` or `/rename` refuse cross-session controls so they cannot
recurse across hosts.

### Debate the main session live

A side thread keeps its opening snapshot so follow-ups hit its prompt cache.
When main moves on, ask the side thread to check in or go back and forth with
it directly:

- `inspect_host("self")` reads main's live state (busy/idle, plan, running
  jobs, queued prompts).
- `wait_for_hosts(["self"])` waits for the main turn to finish before the side
  thread reviews its work.
- `read_session("self")` reads newer saved turns from the journal (works in
  unhosted sessions too).
- `ask_host("self", question)` (on hosted sessions) asks a headless question
  against main's latest context without mutating main.
- `send_to_host(target="self", prompt=..., wait=False)` delivers a summary or
  handoff message to main once the side reply settles.
- `send_to_host(target="self", prompt=..., wait=True)` (on hosted sessions)
  sends a message to main immediately, waits for its reply, and hands it back
  to the side thread so the two can debate a design.

Live self-round-trips (`ask_host("self", ...)` and
`send_to_host(target="self", wait=True)`) require a hosted session and share a
cap of **6 round trips** per side turn so autonomous discussions stay bounded.

Messages delivered from a side thread appear in the main transcript with a
`From side thread` header so they stay distinct from your own prompts.

### Tools and boundaries

File reads, edits, shell commands, web search, and MCP tools all work inside a
side thread with the usual permission checks. Shell commands share the
session's job list, so while main is editing files, prefer read-only questions
or hand edits off to a new worktree session.

Side threads see the running turn up to the last completed step (in-flight tool
calls and streaming text are left out). Each side turn has a 300-second time
limit (steering it restarts the clock), is not retried, and writes tracebacks to the session's `errors.log` on
failure.

## Choosing the model

Put one or more `$PROVIDER:MODEL` words anywhere in a `/side` line to run on
another provider or fan one question out to **up to 4 models in parallel**:

```text
❯ /side $anthropic:claude-sonnet-5 is this migration safe?
❯ /side second opinions on the plan? $claude:claude-opus-5-5 $openai-codex:gpt-5.6-sol $antigravity:gemini-4-neon
```

- **No `$`:** uses the conversation's model and shares its prompt cache.
- **Another model:** uses the same tools and conversation snapshot with that
  model's own settings and saved `/effort`, starting without the main thread's
  cache.
- **Several models:** starts one independent side thread per model at once, so
  one failure never affects the others.

Type `$` anywhere in a `/side` line (or in a normal prompt to switch models for
just that turn) for model completion. Only full `provider:model` IDs pcode
recognizes count; `$HOME`, paths, or backticked IDs stay plain text.

Add a `+LEVEL` suffix (`low`, `medium`, `high`, `xhigh`, or `default`) to set
reasoning effort for one question, either on a model word or on its own for the
conversation's model:

```text
❯ /side +low what was the last file edited?
❯ /side $openai-codex:gpt-5.6-sol+high $antigravity:gemini-4-neon+high which locking design is safer?
```

## Following up

Follow-ups continue the selected side thread from its own history (preserving
its prompt cache, model, and effort even if the main conversation switches
models). Include a `$MODEL[+LEVEL]` or `+LEVEL` word in a follow-up to switch
the thread's model or effort from that message onward.

A follow-up sent while the thread is still answering steers that answer: the
model gets it at its next step, and the answer quotes your message where it
arrived. If the answer finishes first, your message is asked as the next
follow-up instead. In Pcode.app you can also queue one, which waits for the
answer to finish. A follow-up that names a model or effort always waits.
`/stop` ends the answer and drops anything still waiting for it.

The viewer shows up to 20 threads; the session keeps them all.

## Keeping a thread

When a side thread reaches a conclusion you want in the main conversation,
bring it back in two ways:

- **Summarize (`/summarize [focus]`, or `Ctrl+S` in the popup):** asks the side
  thread's model to distill the exchange (reusing its cache) and sends the
  result to main. If a turn is running, it steers it at the next model request;
  if idle, it starts a new turn straight away. You can also just ask in plain
  words inside the side thread ("send the gist of this to main, focusing on the
  refund edge case").
- **Merge (`/merge`, or `Ctrl+T` in the popup):** folds the side thread
  directly into the main conversation if the session is idle and has not moved
  on since the thread opened. Otherwise the thread stays saved as a branch you
  can switch to from [`/tree`](conversation-tree.md).

### Use it in a new session

In Pcode.app, choose **Reference in new session** from the drawer's `⋯` menu to
take a side thread somewhere fresh. It opens a new session in the same project
with a pointer to the thread in the composer. Type your request above it and
send: the new session's agent reads the thread from the saved session. The
original conversation and its side thread stay as they are. The item is dimmed
until the thread has a saved answer; a thread asked before the conversation's
first turn is never saved.

### Saved with the session

Every settled side thread is saved as a `btw:` branch in the
[conversation tree](conversation-tree.md) without touching the active turn.
After `/resume`, `/side` lists those threads again ready for follow-ups, `/tree`
shows them as branches you can switch to, and session search finds them. Side
tokens count toward `/status`.

## Threads in a drawer

In Pcode.app, side threads open in a native drawer beside the conversation with
its own composer, `@` file picker, model/effort pills, and **Summarize** /
**Merge** buttons (see [the composer](app/composer.md)). Press `Ctrl+Q` or bare
`/side` to toggle the drawer, and `Ctrl+\` to cycle between threads.

The drawer's composer edits like [the main one](app/composer.md): vi mode,
dictation, pasted images, and Up for earlier side questions all work there. An
unsent draft is still there when you reopen the drawer.

When pcode runs in one of Pcode.app's terminal splits, opening a drawer routes
the main editor to that side thread (Enter sends a follow-up rather than steering
main; `Ctrl+Enter` still interrupts main; `Esc` or `Ctrl+Q` returns to main).

## The popup

Outside a drawer (in a terminal, unhosted session, or with `popup_view popup`),
bare `/side` or `Ctrl+Q` opens the full-screen viewer.

| Command | Popup key | Does |
| --- | --- | --- |
| `/summarize [focus]` | `Ctrl+S` | Summarize the thread and send it to main |
| `/merge` | `Ctrl+T` | Merge into main (when idle and unmoved) |
| `/copy` | `Ctrl+Y` | Pick a question, answer, quote, or code block to copy |
| `/links` | `Ctrl+O` | Open a link from the thread |
| `/stop` | `Ctrl+K` | Stop running side threads |
| `/close` (drawer only) | `Esc` / `Ctrl+Q` | Close the drawer or popup |

In the popup, `Ctrl+R` focuses the follow-up editor, `Tab` moves between panes,
and `Ctrl+/` opens the full key help. To keep finished side answers from
auto-opening until you press `Ctrl+Q`, set `pcode config set btw_auto_open off`.
