# Work Types: Markdown instructions, durable responsibilities

[Design principle](constitution.md): let an agent interpret the job. Pcode remembers it and provides the tools to keep it moving. A skill describes how to do something. A work type describes the outcome to own, how to report progress and when to come back. Using a type is optional.

## User experience

Choose a work type for a prompt or start tracking an outcome mid-conversation. An investigation can finish with findings and a recommendation. A change can keep waiting on checks after the agent stops, wake once to handle the result and ask for a decision only if needed. No verifier, plugin, schema of transitions or code generation is required to add a kind of work. The agent may use skills or write helper scripts when they help.

A task or ad-hoc session can have several outcomes. A local change later published as a PR is still one outcome. Attachments are references, not extra obligations. A new question about a delivered result doesn't undo delivery. Keep these separate:

- Activity: who is running and what is happening now.
- Results: the session's answers, work summaries, next steps, artifacts and decisions. Preserve finished answers even when work changes externally. Completed is a way to read an outcome, not another work type.
- Board: where each task or ad-hoc session stands, with the actual type-specific phase visible. Don't duplicate a task for every artifact. Incomplete tracked work must not silently fall into Done.
- Inbox: outstanding decisions, not unread results. Group related work without losing separate requests. A type can opt out of Board or Inbox display without hiding the session's own failures, approvals or Git review holds.

## Build in this order

1. Discover `WORK.md` in named directories under `.agents/work-types` in the workspace and user home, with workspace precedence and five packaged examples (implementation, investigation, pull request, code review, deployment). Optional metadata is for discovery and presentation, not executable rules. Refresh on use, not just at startup.
2. Persist separately identified work items linked to the originating session under project state shared by worktrees, outside git. Python owns mutations; other surfaces consume the same snapshots. Keep model-chosen phase text independent of a small lifecycle (active, waiting, needs input, done), result, next step, decisions and attachments. Avoid inferring actions from transcript text.
3. Give the main agent native tools to start, inspect, update, attach, wait, request input and complete. Supply the chosen brief and current state across turns and resume. Keep explicit approval and review policies independent of the agent's report. No change to the default path for untyped sessions.
4. Project the same data onto the native session, Board and Inbox. Reuse the existing review and delivery path for observed facts; don't conflate agent completion with verified Git delivery. Preserve existing attention priority and link back to the right session and outcome.
5. Reuse scheduled prompts for durable, bounded check-ins. Support early event notification, stale-wait cancellation and at-most-once delivery to the right session. Do not treat prose as executable code or keep a model busy polling. No background daemon; document what needs the app open.
6. Offer `/add-work-type`, a lightweight editor and creation from a session. A user can describe the outcome, process, escalation and result in prose. Generate editable Markdown from a session, not a replay of its tool calls or a copy of private details. Keep direct file editing first-class.
7. Support maintenance with history, inspectable differences and rollback. Let the user choose whether the agent may suggest or apply changes. Keep writes scoped, refuse stale overwrites, and never auto-run scripts on discovery. Project changes remain ordinary reviewable files; no silent permission escalation.

## Acceptance scenarios

- Start an investigation with no Git changes. Complete it, restart, and ask a follow-up. Its result remains available without generating an Inbox decision.
- Add an RFC signoff type without changing Pcode. Ask for feedback, revise the document, and attach the updated result on the same item. A separate item can wait on CI in the same session. Both are discoverable, only the decision needs attention.
- While waiting, end the turn and relaunch. Resume once on a timer or matching event. Replacing or finishing the wait invalidates a late callback. An untrusted checkout cannot schedule itself by containing a file.
- Edit a local type, review an agent proposal, revert to a previous revision and reuse it. A project override must not overwrite a built-in or personal definition.
- Exercise the app with the Board closed as well as open. Keep manual approvals, questions and failures visible. Verify app test counts, terminal commands, packaged examples and published documentation.
