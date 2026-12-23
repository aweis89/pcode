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

- `tool_calls` counts the function calls pcode runs next, including the typed
  calls Pydantic AI narrows them to (`read_file`, `grep`, ...). Calls the
  provider ran itself (a `NativeToolCallPart`, or a tool inside
  `antigravity:`'s own loop) are not counted: they have finished by the time
  the response ends.
- `finish_reason` is Pydantic AI's normalized value and is `""` where the
  provider reports none. Use `tool_calls` to decide whether the model stopped.
- `requested` is the model asked for when the provider answered with another
  (`pcode.models.is_swapped`), else `""`. The controller turns it into the
  session's `served_model`, which the footer and the app's model pill show.
- `state` is `complete` unless the provider paused or cut the response short.

`Message` also carries `phase` when the provider labels its text. OpenAI's
Responses API marks each message `commentary` or `final_answer`. Text sent with
the `message_user` tool is `to_user`: it is meant for the user even though its
response always has `tool_calls` above 0. Everywhere else it is `""`.

## Reading it

Order within a response is `Message`, then `ResponseEnd`, then the
`ToolStarted`/`ToolSummary` of the calls it asked for: function-tool events
come from the next graph node. Only provider-run and bridged tool events can
sit before the boundary. So `tool_calls` carries the decision, not the order.

For a `Message` of the main run (skip side-question runs, which have no
boundaries):

- **Stopped:** the next `ResponseEnd` of the same `run_id` has `tool_calls` 0,
  and no tool event without a `parent_call_id` sits between the two. Ignore
  records with a `parent_call_id`: a background sub-agent's tool events are
  journaled under the parent run and can land in that gap.
- **Led into a tool call:** the next `ResponseEnd` has `tool_calls` above 0.
- **Unknown:** no `ResponseEnd` follows in the same run. The stream failed or
  was cancelled (`after_model_request` never ran, and a retry gets a new
  `run_id`), or it is the fallback `Message` built from the run's output
  after the last boundary. Don't count these either way.

A turn can hold several stops: the model ends a response while a background
sub-agent is still out, and pcode asks it again when the report arrives.

## What it does not do

- It is journal-only. It is not yielded to views or sent to attached clients,
  so a terminal or app running older code never meets an event kind it cannot
  decode, and a transcript observer's history skips it. Pcode.app instead
  projects mid-turn notes structurally from raw transcript rows; see
  [dev/quiet-transcript.md](quiet-transcript.md).
  Its results do read the boundaries, from the journal on disk
  (`PCodeConversationTree.consume`), to tell replies from notes.
- Sub-agents' responses are not recorded; their text is not in the parent
  transcript either.
- Sessions journaled before this have no boundaries. Don't infer them from
  `RunStatus` lines: that was tried and the two plausible readings disagree.
