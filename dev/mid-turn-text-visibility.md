# A mid-turn question answered only in thinking

## What happened

During a long turn the user steered in a question ("give me a breakdown of
callie-qa"). The agent replied in visible text, "I'll answer the callie-qa
question first, then get back to the code change", and ran two queries. It then
worked out the whole breakdown **in a thinking block**, which ended with "I'll
put the full breakdown in the final message". It never wrote it as text, went
back to the original task, and the final message left it out. The user saw a
promise and nothing else.

Rendering was not at fault. The journal (`transcript.jsonl`) and the stored
model messages hold no text block with the answer; it exists only as thinking.

A side question asked about it ("why did it never answer?") made things worse.
The side agent sees the main run's full history, thinking included. It quoted
the thinking as "a text block between tool calls" the user had been shown, and
wrote the first version of this note on that false premise.

## What changed

- **Steering reminder** (`pcode.steering.STEERING_REMINDER`): every delivery of
  steering is followed by a short note saying a question in it gets a visible
  answer now, because thinking may not be shown (in terminal sessions or when
  toggled off) and a deferred answer tends to get lost. It rides only requests
  that carry steering, after the history, so it costs nothing otherwise and
  leaves the cached prefix alone. The journal keeps only the user's own text.
- **Side-question framing** (`pcode.aside.ASIDE_FRAMING`): says the user may
  not see thinking, so don't assume they did. (Pcode.app now shows thinking by
  default in Activity, but users can still toggle it off and Results hides it.)

## Side questions that "failed with a model API error"

The same session had two side questions fail with `Run failed
(UsageLimitExceeded). Check the model string, provider credentials, and
connectivity.` Neither was a provider error. Both asked for investigation
("find the root cause", "write a markdown file") and ran into pcode's own
12-request cap for side questions (`ASIDE_REQUEST_LIMIT`), which throws away
everything the run found.

- `error_message` now names a usage limit as one, not a provider failure.
- The side-question request cap is gone; the 300-second deadline is the only
  bound. That matches the worker, whose cap was dropped for the same reason
  (commit 18c1579): the run is visible and cancellable, and a cap discarded the
  answer of a run that was still making progress. An early version of this fix
  warned the agent two requests before the cap instead; removing the cap made
  that unnecessary.

## The reminder was not enough: `message_user` (December 2026)

Over 1,130 mid-turn messages in saved sessions, about two thirds of those sent to
Claude models (Opus 5.5 and 5.6, Fable 5.2) were followed by tool calls with no
visible text; GPT-6.3 did this 5% of the time. Most of the Claude responses held a
second thinking block right before the first call, a short summary written to the
user.

That is documented: on these models a note longer than a sentence or two before
a tool call comes back as a `thinking` block with only a summary of it, and with
`display: "summarized"` nothing tells it from reasoning
([progress updates](https://platform.claude.com/docs/en/build-with-claude/thinking/progress-updates/reference)).
"Answer in visible text, then resume" asked for exactly the text that gets hidden.

Tool arguments come back whole, so the main agent has a `message_user` tool
(`pcode.user_messages`) and the reminder names it:

- **It is text, not a tool row.** `UserMessageStream` turns the streaming call into
  `TextDelta` and `Message` events with `phase: "to_user"`, so the terminal, the
  journal and resume treat it like any reply. It lands before the rows of the calls
  beside it, which only start once the response ends.
- **Pcode.app never folds it.** Its rows carry `PCodeNarration.toUserMarker` in their
  message ID, live and on replay. Peek lists it with the earlier replies, and the
  final answer leads.
- **It is not limited to answers.** The model may send anything worth knowing now.
  The final reply is a recap for someone coming back later, and may repeat it.
- **Side questions and workers don't use it.** A side answer is itself the message
  (`AsideGuard` refuses the call, so the tool list and cache stay the same), and a
  worker reports to its parent.

Tried and rejected: a length limit in the reminder (works, but rests on a threshold
the provider can move), a text-only answer that pcode resumes from (it can't tell an
answer from a finished turn), waits that refuse until the user is answered (the
answer was hidden all the same), and showing the last thinking block (it can be
reasoning).

## Not done

The model still chooses to call the tool; nothing checks that a question was
answered. `antigravity:` runs its own loop and gets neither the tool nor the
reminder.
