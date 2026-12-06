# Response boundaries in the journal

`Message` is journaled the moment a text part ends. At that point nobody knows
whether the model is about to call a tool or has stopped, and on
`antigravity:` the answer only settles after the adapter's quiet debounce. So
the journal could not say which text the model wrote on its way into a tool
call and which text it stopped on. Folding mid-turn prose out of the transcript
depends on that difference.

## The record

`ResponseEnd` is appended once per model response of the conversation's own
run, from the `after_model_request` hook (`pcode.response_boundary`):

```json
{"kind": "ResponseEnd", "run_id": "…", "finish_reason": "stop",
 "tool_calls": 0, "state": "complete", "provider": "anthropic", "model": "…"}
```

- `tool_calls` counts the function calls pcode runs next. Calls a provider ran
  inside its own loop (`claude:`, `antigravity:`) are not counted: they have
  finished by the time the response ends, so on those providers every
  `ResponseEnd` is a point where control came back to pcode.
- `finish_reason` is Pydantic AI's normalized value and is `""` where the
  provider reports none. Use `tool_calls` to decide whether the model stopped.
- `state` is `complete` unless the provider paused or cut the response short.

`Message` also carries `phase` when the provider labels its text. OpenAI's
Responses API marks each message `commentary` or `final_answer`; everywhere
else it is `""`.

## Reading it

The model stopped after a `Message` when the next `ResponseEnd` of the same
`run_id` has `tool_calls` 0 and no `ToolStarted` or `ToolSummary` sits between
the two. Anything else is text that led into a tool call.

A turn can hold several stops: the model ends a response while a background
sub-agent is still out, and pcode asks it again when the report arrives.

## What it does not do

- It is journal-only. It is not yielded to views or sent to attached clients,
  so a terminal or app running older code never meets an event kind it cannot
  decode, and a transcript observer's history skips it.
- Sub-agents' responses are not recorded; their text is not in the parent
  transcript either.
- Sessions journaled before this have no boundaries. Don't infer them from
  `RunStatus` lines: that was tried and the two plausible readings disagree.
