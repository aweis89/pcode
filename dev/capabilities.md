# How pcode bends Pydantic AI

pcode is a stock Pydantic AI `Agent`. There is no forked agent loop, no
monkeypatching of the graph, and no custom runner. The whole agent is built in
`src/pcode/agent.py:create_agent`:

```python
Agent(model, capabilities=[create_coder(workspace, subagents, extensions), *extensions])
```

`create_coder` does not use Harness's `Coder`. `coding_capabilities` builds the
same pieces directly, in Coder's order, with pcode subclasses where pcode needs
different behavior (file tools that report diffs, a shell whose commands become
named jobs, repo context that snapshots per run). `create_coder` then appends
pcode's own capabilities. Things that
belong to one turn rather than to the agent (steering, job notices, the retry
checkpoint, token accounting, context tracking, auto-compaction) are added per
run in `src/pcode/live.py:AgentRuntime._run_capabilities`, so each binds to the
turn it was created for.

On the way out, `src/pcode/stream_events.py:EventTranslator` turns the typed
events from `agent.run_stream_events` (including the custom `CapabilityEvent`s
some capabilities below emit) into the plain dataclasses the terminal renders.
Extensions plug into the same seam: `src/pcode/ext.py` gives each one
`pcode.add_capability(...)`, and whatever it registers lands in the
`*extensions` half of the list above.

## Capabilities

Every class in `src/pcode` that derives from
`pydantic_ai.capabilities.AbstractCapability`. "Static" means it is in the list
`create_coder` returns; "shared" means it is also in
`WorkspaceSubAgents.shared_capabilities`, so delegated runs get it too.
`tests/test_capability_map.py` fails when this table and the code drift apart.

| Class | File | Base class | Hooks overridden | Where it's attached | Why |
| --- | --- | --- | --- | --- | --- |
| `WorkspaceGuard` | `workspace.py` | `AbstractCapability` | `before_run`, `wrap_tool_execute` | Static, first in the list | Stop cleanly when the session's worktree was deleted underneath it, instead of retrying doomed tool calls. |
| `WorkspaceFileSystem` | `workspace_filesystem.py` | Harness `FileSystem` | `get_instructions`, `_toolset_type` | Base of `DisplayFileSystem` only | Workspace-relative paths without making the workspace a hard boundary. |
| `DisplayFileSystem` | `filesystem.py` | `WorkspaceFileSystem` | `_toolset_type` (uses `DisplayFileSystemToolset`) | Static, from `coding_capabilities` | Emit a `FileChangeEvent` with before/after content so the UI can show diffs. Its toolset also lets `read_file` return an image, a stopgap for Harness's own (pydantic-ai#9596, unreleased as of 0.57); delete it when the pin moves past that. |
| `AutomaticRepoContext` | `repo_context.py` | Harness `RepoContext` | `for_run`, `before_run`, `get_instructions` | Static, from `coding_capabilities` | Keep `AGENTS.md` loading but give each run its own repo inventory snapshot. |
| `CodingToolOutputLimits` | `tool_output_limits.py` | Harness `ToolOutputLimits` | `get_instructions`, `after_tool_execute` | Static, from `coding_capabilities`; shared | Spill big tool output to a file, but never spill the job envelope the model needs to reach a running command, nor a file (an image) that serialized is only base64. |
| `JobShell` | `shell_tools.py` | Harness `Shell` | `_make_toolset` (uses `JobShellToolset`) | Static, from `coding_capabilities` | Shell commands become named background jobs the model can wait on, read, and stop. |
| `ReportExhaustedRetries` | `agent.py` | `AbstractCapability` | `on_tool_execute_error` | Static, from `coding_capabilities` | Hand a tool's last `ModelRetry` error back to the model as a failed result once its retry budget is spent, instead of ending the turn. Adapted from Harness's private `_ReportExhaustedRetries` in `Coder`. |
| `ClaudeWorkspace` | `claude_sdk/workspace.py` | `AbstractCapability` | `before_model_request` | Static; shared as a fallback | Run `claude:` models' CLI in the agent's workspace, not pcode's process directory. |
| `IdentifiedPlanning` | `planning.py` | Harness `Planning` | `before_model_request`, `wrap_model_request`, `get_instructions`, `after_tool_execute` | Static | Replace Harness's planning guidance and `write_plan` description with text that names the user as the plan's reader and sets a trigger below "multi-step work"; show stable plan step ids so the model stops confusing them with row numbers; publish `PlanSnapshot` events. |
| `BackgroundDelegation` | `background_delegation.py` | Harness `BackgroundTools` | `wrap_tool_execute`, `wrap_node_run`, `wrap_run_event_stream`, `after_node_run`, `wrap_run` | Static, parent only | When the user steers mid-delegation, return the `delegate_task` call so the message reaches the model now; the child keeps running and its result is enqueued. Holds the run open, still streaming child events, until every detached child reports. |
| `DelegationReporting` | `delegation.py` | `AbstractCapability` | `wrap_tool_execute` | Static, parent only | Bind the parent's `delegate_task` call to its child's event stream so worker activity lands under the right tool call. |
| `ModelOutputLimits` | `output_limits.py` | `AbstractCapability` | `before_model_request` | Static; shared | Default `max_tokens` to the serving model's advertised maximum, per request. |
| `FirstEventTimeout` | `stream_timeout.py` | `AbstractCapability` | `before_model_request` | Static; shared | Set `first_event_timeout` (preference, default 300s) on each request so one that streams nothing is abandoned and retried instead of waiting out the provider's read timeout (20 minutes on Google). Skips `claude:`/`antigravity:`. |
| `StreamCoalescing` | `stream_coalesce.py` | `AbstractCapability` | `get_wrapper_model` | Static; shared | While the session host says nobody watches the session (Pcode.app's `viewing`, or no terminal), join adjacent text and thinking deltas of one part and pass them on at most every 0.5 s. Watched sessions and runs outside a host are untouched. |
| `LoadBridgedCapabilities` | `antigravity_tools.py` | `AbstractCapability` | `before_run`, `before_model_request` | Static; shared | For an `antigravity:` model only: load the deferred capabilities bridged to agy (extensions such as tasks and schedules), whose tools Pydantic AI 2.82+ only builds once loaded, so agy can call them without `load_capability`. The load lives in history, so after a `/model` switch away from Antigravity those extensions stay loaded for the API model too. |
| `LoadedCapabilityDetails` | `capability_notice.py` | `AbstractCapability` | `after_tool_execute` | Static; shared | Attach a loaded capability's description, tools and instructions to its `load_capability` result as metadata (never sent to the model), so the call's row shows what was added instead of "loaded". |
| `ImageGate` | `images.py` | `AbstractCapability` | `before_model_request`, `get_wrapper_model` | Static; shared | Send each request only the images its model can see, and only the newest that fit a size budget. The rest become notes naming the image and why it is gone; history keeps every picture, so a `/model` switch neither fails nor loses one. Its model wrapper resends a request the provider rejected over an image without it (`ImagesRefusedEvent`). |
| `StringifiedArgs` | `tool_args.py` | `AbstractCapability` | `before_tool_validate` | Static; shared | Decode a top-level list or object argument the model sent as a JSON string (Claude does this to `write_plan`'s `items`), but only when the schema rejects strings and the decoded value fits. History keeps the model's own arguments. |
| `PcodeDocs` | `pcode_docs.py` | `AbstractCapability` | `get_instructions`, `get_toolset` | Static (`defer_loading=True`) | Deferred self-documentation capability exposing `search_pcode_docs` and `read_pcode_docs` on demand with zero baseline tool-schema bloat. |
| `MCPServers` | `mcp_notice.py` | `AbstractCapability` | `get_instructions`, `before_model_request` | Static | Tell the model which MCP servers are enabled, and again when that changes mid-session. |
| `CacheBustReporting` | `cache_warnings.py` | Harness `WarnOnCacheBusts` | `after_model_request` | Static when the `cache_notices` preference is on; shared | Surface prompt-cache misses as a `CacheBustEvent` for the UI. |
| `WorkspaceSubAgents` | `isolated_delegation.py` | Harness `SubAgents` | `get_toolset`, `get_instructions`, `before_model_request` | Static, built by `_delegation` | `delegate_task` with optional isolated git worktrees, plus the `task_worktree` tool. Owns the `WorkerHub` (worker ids, reports, histories) and the parent's `manage_worker` tool (answer, message, stop, list); delivers workers' questions on the next request. |
| `ChildChannel` | `worker_channel.py` | `AbstractCapability` | `get_instructions`, `get_toolset`, `before_model_request` | Shared only (every delegate) | `ask_parent`, delivery of `manage_worker` messages before the child's next request, and the fixed report format. Per-child state comes from `current_worker()`, never the instance. See dev/manager-mode.md. |
| `_ManagerCapability` | `extensions/manager.py` | `Capability` | `prepare_tools`, `after_tool_execute` | Main agent (shared workers inherit it) | Adds review expectations to worker reports. Workers do not get `review_worker` or the main agent’s review instructions. See dev/manager-mode.md. |
| `TurnLimits` | `agent.py` | `AbstractCapability` | `before_model_request`, `before_tool_execute` | Static and shared, only under a remote profile (`remote_profile.py`) | Charge each request and tool call, sub-agents' included, to the turn's budget; past it, raise `TurnLimitReached` so the turn ends saying why. |
| `SecretRedaction` | `secret_redaction.py` | `AbstractCapability` | `get_ordering`, `wrap_tool_execute`, `after_tool_execute`, `before_model_request` | Static; shared | Replace the values of secrets the user shared (`session_secrets.py`) in tool results, tool errors, messages and instructions. Innermost, so step persistence and output spilling only ever see the clean text. |
| `SandboxFileGuard` | `agent.py` | `AbstractCapability` | `before_tool_execute` | Shared only (every delegate) | Enforce the active sandbox write/read policy on extension-contributed sub-agents, which do not inherit the `sandbox` extension's capability. |
| `ProviderCacheSettings` | `cache_settings.py` | `AbstractCapability` | `before_model_request` | Shared only | Sub-agents run with `model_settings=None`, so request prompt caching per request instead. |
| `Steering` | `steering.py` | `AbstractCapability` | `before_model_request` | Per-run; also side questions | Inject messages the user typed mid-turn between model requests, never mid-tool. |
| `AbandonedDelegations` | `background_delegation.py` | `AbstractCapability` | `before_model_request` | Per-run; main turns only | Tell the model that a detached delegation died with an interrupted or failed run, so it stops waiting for a result it was promised. |
| `FollowAgent` | `live.py` | `AbstractCapability` | `get_model` (per-step selector) | Per-run; not on `$MODEL`/`+EFFORT` turns | Send each request to the runtime's current agent's model, so `/model` mid-turn lands at the next request. `AgentRuntime._following` layers that agent's settings the same way. |
| `NestedPolicyGuard` | `teams.py` | `AbstractCapability` | `before_tool_execute`, `wrap_tool_execute` | Shared with delegated workers | Enforce delegation limits and model restrictions for nested runs without forwarding the main agent's coordination instructions. |
| `TeamCapability` | `teams.py` | `AbstractCapability` | `before_model_request`, `before_tool_execute`, `wrap_tool_execute` | Per-run; main turns only | Apply sub-agent policy and model selection, including legacy team defaults, and append one lead reminder per user turn. |
| `JobNotices` | `job_notices.py` | `AbstractCapability` | `before_model_request` | Per-run; isolated workers append their own | Tell the model a background job finished at its next request, so it never polls. |
| `AppControlNotes` | `app_control_notes.py` | `AbstractCapability` | `before_model_request` | Per-run; main turns only | Tell the model at its next request that the user has used, taken or handed back its GUI Sandbox apps. |
| `RequestCheckpoint` | `retries.py` | `AbstractCapability` | `wrap_model_request` | Per-run (one per turn context) | Record the exact request boundary so a failed turn can retry without replaying finished tool work. |
| `TokenAccounting` | `token_accounting.py` | `AbstractCapability` | `after_model_request` | Per-run; shared with sub-agents each turn (`_persist_child_runs`); also side questions | Count each response's usage exactly once, where it happened. |
| `ResponseBoundary` | `response_boundary.py` | `AbstractCapability` | `after_model_request` | Per-run, conversation's own run only (not sub-agents or side questions) | Journal a `ResponseEnd` after each response so readers can tell text the model stopped on from text that led into a tool call. |
| `ContextTracking` | `compaction.py` | `AbstractCapability` | `get_ordering`, `before_model_request`, `after_model_request` | Per-run | Publish what each request carries for the footer, `/status`, and `/compact`. |
| `AutoCompaction` | `compaction.py` | `AbstractCapability` | `get_ordering`, `after_tool_execute`, `before_model_request`, `compact_history` | Per-run, when autocompact is on and the turn uses the conversation's model | Compact history before a request that would overflow the window, including mid-turn, or when the model calls `compact_context` (`compact_tool`, on the agent so side questions declare the same tools). First from the warm prompt cache with Harness's `InContextCompaction` (`compact_in_context`, `autocompact_in_context`), else with the separate summary. |
| `WorkerCompaction` | `compaction.py` | `AutoCompaction` | `for_run`, `before_model_request`, `compact_history` | Shared with sub-agents each turn (`_persist_child_runs`) | Compact a delegated worker's own run at the conversation's limits; a worker that can't compact carries on. |
| `ClampedSummary` | `compaction.py` | `AbstractCapability` | `compact_history` | Inside `summarize`'s `FallbackCompaction` chain only, never on an agent | Clamp oversized response parts, then summarize; replaces a `TieredCompaction` tier that Harness 0.82 stopped running `ClampOversizedMessages` in. |
| `AsideGuard` | `aside_guard.py` | `AbstractCapability` | `wrap_tool_execute` | Per-run, side questions only | A side question shares the conversation's capabilities: refuse conversation-internal mutations (plan, workers, advisor, notify), intercept `send_to_host(target="self")` to deliver summaries, and block cross-session conductor/workspace mutations on headless or summarize runs. |
| `Browser` | `extensions/browser.py` | `Capability` | `before_tool_execute` | Extension (defined inside `_capability`) | Launch Chrome lazily on the first browser tool call, for the parent and the browser sub-agent alike. |
| `SharedMemory` | `extensions/memory.py` | Harness `Memory` | `get_toolset`, `_render_snapshot` (private) | Extension (`memory`); shared workers inherit it | Send the index of entries in `memory.py` as Harness's memory snapshot, before the prompt and only when it changed, and swap its notebook tools for ones that file approval requests. |
| `_ConductorCapability` | `extensions/conductor.py` | `Capability` | `prepare_tools` | Extension (`conductor`, parent sessions) | Expose session coordination tools (`list_hosts`, `inspect_host`, `ask_host`, `send_to_host`, `wait_for_hosts`, `stop_host`, `start_session`) to parent turns and interactive `/btw`, stripping parent-only tools when shared with delegated workers. |
| `_ConductorOperationDelegation` | `operation_agent.py` | `AbstractCapability` | `prepare_tools`, `before_tool_validate`, `wrap_tool_execute`, `on_tool_validate_error`, `wrap_run` | Local Conductor parent | Pin the batch, checkout and command for a single operation worker run. |
| `_OperationToolCapability` | `operation_agent.py` | `AbstractCapability` | `get_toolset`, `get_instructions`, `prepare_tools`, `before_tool_execute` | Conductor operation sub-agent | Expose only the no-argument `run_operation` tool backed by the single-use grant. |
| `WorkspaceControlCapability` | `conductor_tools.py` | `Capability` | `prepare_tools`, `before_model_request` | Conductor mode (`load_conductor_extensions`) | Expose Pcode.app workspace inspection/mutation RPCs to the global Conductor agent (hiding mutations in read-only workers) and inject per-turn `<conductor-context>` without mutating static instructions. |
| `_ACPBridged` | `ext.py` | `WrapperCapability` | — | Extension (`bridge_to_acp = True`, defined inside `_wrap_acp_bridge`) | Mark an extension capability for Antigravity's ACP MCP bridge so opt-in survives `for_run`, `CombinedCapability`, and frozen/slotted capabilities. |

Harness capabilities pcode uses unchanged (`LocalWorkspace`, `StepPersistence`,
`RepairToolArguments`, `PrepareTools` for strict mode) are not listed. Two
bundled extensions, `web_research.py` and `session_history.py`, register plain
`WebSearch`/`WebFetch`/`Capability` instances rather than subclasses.

## Models, providers and toolsets

| Class | File | Base class | Why |
| --- | --- | --- | --- |
| `ClaudeModel` | `claude_sdk/model.py` | `AnthropicModel` | `claude:` models: requests go through a long-lived Claude Code CLI process instead of HTTP, reusing Pydantic AI's Anthropic message mapping. |
| `ClaudeProvider` | `claude_sdk/model.py` | `AnthropicProvider` | Names responses `claude`; its client is never called. |
| `ChatGPTProvider` | `llm_proxy.py` | `OpenAIProvider` | ChatGPT plan authentication and optional proxy on a dedicated HTTP client. |
| `ChatGPTModel` | `llm_proxy.py` | `OpenAIResponsesModel` | Sends local tools as developer `additional_tools` items on the public Responses API. |
| `DisplayFileSystemToolset` | `filesystem.py` | Harness `FileSystemToolset` | Snapshots a file under Harness's write lock to build before/after diffs. |
| `JobShellToolset` | `shell_tools.py` | Harness `ShellToolset` | Replaces the persistent shell tool with `shell`, `wait_for_job`, `job_output`, `stop_job`, `list_jobs`. |
| `WorkspaceSubAgentToolset` | `isolated_delegation.py` | Harness `SubAgentToolset` | `delegate_task` in a throwaway worktree, plus `task_worktree` (list, integrate, discard) and `manage_worker`. |
| `WorkerRuntimeTools` | `agent.py` | `CombinedToolset` | Gives each worker run the delegating turn's runtime toolsets (live MCP), resolved once per run via `for_run`. |

## Smallest examples worth reading first

Each of these is one hook doing one job, and short enough to read in a minute:

- `src/pcode/steering.py` (16 lines): `before_model_request` appends queued user messages to the request about to go out.
- `src/pcode/retries.py` (25 lines): `wrap_model_request` snapshots the request so a failed turn retries from the right boundary.
- `src/pcode/output_limits.py` (41 lines): `before_model_request` fills in a model-specific default setting without overriding explicit ones.
- `src/pcode/workspace.py` (57 lines): `before_run` and `wrap_tool_execute` turn a deleted directory into one clear, final error.
- `src/pcode/planning.py` (71 lines): subclassing a Harness capability to change its instructions and emit a custom event.
- `src/pcode/extensions/web_research.py` (89 lines): an extension adding stock `WebSearch`/`WebFetch` capabilities, with native or local backends.
