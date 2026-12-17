import asyncio
import json
from pathlib import Path
from types import SimpleNamespace
from uuid import uuid4

import pytest
from pydantic_ai import ModelRetry
from pydantic_ai.messages import ModelRequest, RetryPromptPart, ToolReturnPart, UserPromptPart
from pydantic_ai.models.function import DeltaToolCall, FunctionModel
from retry_parts import is_retry

import pcode.isolated_delegation as iso
from pcode import worker_channel
from pcode.commands import CommandRegistry
from pcode.ext import ExtensionAPI
from pcode.extensions import manager
from pcode.preferences import config_dir, save_preferences
from pcode.worker_channel import WorkerHub, WorkerUpdate, labelled, parse_frontmatter, report_text


def _manager_extension(workspace):
    from pcode.ext import load_extensions

    (extension,) = [e for e in load_extensions(workspace).extensions if e.name == "manager"]
    return extension


def test_manager_loads_by_default_and_stays_off_when_turned_off(tmp_path):
    extension = _manager_extension(tmp_path)
    assert extension.loaded, extension.error
    assert [c.name for c in extension.commands] == ["/manager"]

    save_preferences(extensions_off="manager")
    extension = _manager_extension(tmp_path)
    assert not extension.loaded and extension.commands == []


def test_shared_workers_do_not_see_manager_tools_or_instructions(tmp_path):
    extension = _manager_extension(tmp_path)
    (capability,) = [c for c in extension.capabilities if type(c).__name__ == "_ManagerCapability"]
    # Only review_worker is registered; mode-switch entry/exit tools are retired.
    own = {tool.name for tool in capability.tools}
    assert own == {"review_worker"} == manager.MANAGER_TOOLS
    defs = [SimpleNamespace(name=name) for name in ("shell", "read_file", *sorted(own))]
    main = SimpleNamespace(agent=SimpleNamespace(name="pcode"))
    worker = SimpleNamespace(agent=SimpleNamespace(name="worker"))
    assert asyncio.run(capability.prepare_tools(main, defs)) == defs
    assert asyncio.run(capability.prepare_tools(worker, defs)) == defs[:2]

    instructions = manager._instructions(main)
    assert instructions == manager.INSTRUCTIONS
    assert "delegate_task" in instructions and "include_reports" in instructions
    assert "tightly coupled tasks directly" in instructions
    assert "multiplies token use" in instructions
    assert "enter_manager_mode" not in instructions
    assert "exit_manager_mode" not in instructions
    assert "review_worker" in instructions
    assert "diff" in instructions
    assert "lightweight research" in instructions
    assert manager._instructions(worker) == ""


class FakeAPI:
    def __init__(self, workspace):
        self.workspace = workspace
        self.id = "ext.manager"
        self.is_worker = False
        self.notes = []
        self.ui = SimpleNamespace(notify=lambda text, level="info": self.notes.append(text))
        self.commands = {}
        self.capabilities = []
        self.hooks = SimpleNamespace(
            on=SimpleNamespace(before_model_request=self._hook, before_tool_execute=self._guard)
        )

    def register_command(self, name, description, handler, **_):
        self.commands[name] = handler

    def add_capability(self, capability):
        self.capabilities.append(capability)

    @property
    def capability(self):
        return self.capabilities[0]

    @property
    def tools(self):
        return {tool.name: tool.function for cap in self.capabilities for tool in cap.tools}

    def _guard(self, fn):
        self.guard = fn
        return fn

    def _hook(self, fn):
        self.hook = fn
        return fn


@pytest.fixture(autouse=True)
def reset_isolation():
    yield
    iso.force_isolation = False


@pytest.fixture
def api(tmp_path):
    api = FakeAPI(tmp_path)
    manager.setup(api)
    return api


def context(hub=None, agent="pcode", messages=(), run_id=None):
    events = []

    async def emit(event):
        events.append(event)

    capabilities = {"subagents": SimpleNamespace(hub=hub)} if hub is not None else {}
    return SimpleNamespace(
        agent=SimpleNamespace(name=agent),
        capabilities=capabilities,
        messages=list(messages),
        emit=emit,
        events=events,
        run_id=run_id or uuid4().hex,
    )


def call(api, name, args, ctx=None, call_id=None):
    ctx = ctx or context()
    tool_call = SimpleNamespace(tool_call_id=call_id) if call_id is not None else None
    return asyncio.run(
        api.guard(ctx, call=tool_call, tool_def=SimpleNamespace(name=name), args=args)
    )


def after(api, name, args, result, ctx=None, call_id=None):
    ctx = ctx or context()
    tool_call = SimpleNamespace(tool_call_id=call_id) if call_id is not None else None
    return asyncio.run(
        api.capability.after_tool_execute(
            ctx,
            call=tool_call,
            tool_def=SimpleNamespace(name=name),
            args=args,
            result=result,
        )
    )


def remind(api, parts=None, agent="pcode", run_id=None):
    parts = parts or [UserPromptPart("hi")]
    request = ModelRequest(parts=list(parts))
    ctx = context(agent=agent, messages=[request], run_id=run_id)
    asyncio.run(api.hook(ctx, SimpleNamespace(messages=[request])))
    return [p.content for p in request.parts[len(parts) :]]


def finished_worker(hub, call_id, plan_step="", tokens=0, status="done", workspace_mode="shared"):
    handle = hub.claim(call_id, {"task": "do it", "plan_step": plan_step})
    handle.status = status
    handle.tokens = tokens
    handle.workspace_mode = workspace_mode
    return handle


BRIEF = {"agent_name": "worker", "task": "Add export", "done_when": "tests pass"}


def test_normal_use_has_no_mode_switch_and_no_memory_injection(api, tmp_path):
    # Even if manager memory files already exist on disk, normal use does not inject them.
    directory = tmp_path / ".pcode/manager"
    directory.mkdir(parents=True)
    (directory / "decisions.md").write_text("- Legacy choice.\n")
    (directory / "lessons.md").write_text("- Legacy lesson.\n")

    assert remind(api) == []
    assert not (directory / ".active").exists()
    assert not iso.force_isolation
    assert set(api.tools) == {"review_worker"}

    # Legacy manager_worker_model and manager_token_budget stay dormant unless /manager on.
    save_preferences(manager_worker_model="anthropic:claude-haiku-5", manager_token_budget="100")
    hub = WorkerHub()
    finished_worker(hub, "c1", tokens=500)
    ctx = context(hub)
    assert call(api, "delegate_task", BRIEF, ctx) == BRIEF


def test_review_worker_and_plan_gates_work_without_manager_opt_in(api):
    hub = WorkerHub()
    ctx = context(hub)
    running = hub.claim("c1", {"task": "export", "plan_step": "step-a"})
    review = api.tools["review_worker"]

    # Workers cannot call review_worker either via guard or directly.
    worker_ctx = context(hub, agent="worker")
    with pytest.raises(ModelRetry, match="Only the main agent"):
        call(api, "review_worker", {"worker_id": "w1", "verdict": "accepted"}, worker_ctx)
    with pytest.raises(ModelRetry, match="Only the main agent"):
        asyncio.run(review(worker_ctx, "w1", "accepted"))

    with pytest.raises(ModelRetry, match="still running"):
        asyncio.run(review(ctx, "w1", "accepted"))
    with pytest.raises(ModelRetry, match="Unknown worker"):
        asyncio.run(review(ctx, "w9", "accepted"))
    with pytest.raises(ModelRetry):
        asyncio.run(review(context(), "w1", "accepted"))

    # No /manager on: plan step gate is active normally.
    complete = {"task_id": "step-a", "status": "completed"}
    with pytest.raises(ModelRetry, match="review_worker"):
        call(api, "update_task_status", complete, ctx)
    unlinked = {"task_id": "step-b", "status": "completed"}
    assert call(api, "update_task_status", unlinked, ctx) == unlinked
    started = {"task_id": "step-a", "status": "in_progress"}
    assert call(api, "update_task_status", started, ctx) == started

    running.status = "done"
    rejected_msg = asyncio.run(review(ctx, "w1", "rejected", "misses the CSV case"))
    assert "rejected" in rejected_msg and "continue_worker" in rejected_msg
    assert running.review_note == "misses the CSV case"

    # Isolated rejections explain that worktrees cannot be resumed.
    running.workspace_mode = "isolated"
    iso_rejected = asyncio.run(review(ctx, "w1", "rejected", "fix branch"))
    assert "isolated worktrees cannot be resumed" in iso_rejected
    running.workspace_mode = "shared"

    batch = {"updates": [SimpleNamespace(task_id="step-a", status="completed")]}
    with pytest.raises(ModelRetry):
        call(api, "update_task_statuses", batch, ctx)
    plan = {"items": [SimpleNamespace(id="step-a", status="completed", content="x")]}
    with pytest.raises(ModelRetry):
        call(api, "write_plan", plan, ctx)

    assert "step-a can now be completed" in asyncio.run(review(ctx, "1", "accepted", "ran pytest"))
    [event] = [e for e in ctx.events if e.review == "accepted"]
    assert isinstance(event, WorkerUpdate) and event.worker_id == "w1"
    assert call(api, "update_task_status", complete, ctx) == complete
    assert call(api, "update_task_statuses", batch, ctx) == batch
    assert call(api, "write_plan", plan, ctx) == plan


def test_multiple_workers_on_one_step_all_require_acceptance(api):
    hub = WorkerHub()
    ctx = context(hub)
    review = api.tools["review_worker"]
    complete = {"task_id": "step-a", "status": "completed"}

    # Launch two parallel workers on the same plan step.
    w1 = hub.claim("c1", {"task": "backend", "plan_step": "step-a"})
    call(api, "delegate_task", {"task": "backend", "plan_step": "step-a"}, ctx, call_id="c1")
    w2 = hub.claim("c2", {"task": "frontend", "plan_step": "step-a"})
    call(api, "delegate_task", {"task": "frontend", "plan_step": "step-a"}, ctx, call_id="c2")

    # Both running -> error names both.
    with pytest.raises(ModelRetry) as exc:
        call(api, "update_task_status", complete, ctx)
    assert "w1" in str(exc.value) and "w2" in str(exc.value)

    # w2 finishes and is accepted while w1 is still running: step is NOT ready yet.
    w2.status = "done"
    msg = asyncio.run(review(ctx, "w2", "accepted", "checked UI"))
    assert "still waiting on w1 (running)" in msg
    assert "can now be completed" not in msg
    with pytest.raises(ModelRetry, match="w1"):
        call(api, "update_task_status", complete, ctx)

    # w1 finishes unreviewed: w2's acceptance must NOT unblock w1.
    w1.status = "done"
    with pytest.raises(ModelRetry, match="w1.*review pending"):
        call(api, "update_task_status", complete, ctx)

    # w1 is rejected: already-accepted parallel sibling w2 must NOT clear w1's rejection.
    asyncio.run(review(ctx, "w1", "rejected", "missing edge case"))
    with pytest.raises(ModelRetry, match="w1.*review rejected"):
        call(api, "update_task_status", complete, ctx)

    # Delegating w3 AFTER w1's rejection and accepting w3 supersedes w1 and unblocks.
    w3 = hub.claim("c3", {"task": "fix backend", "plan_step": "step-a"})
    call(api, "delegate_task", {"task": "fix backend", "plan_step": "step-a"}, ctx, call_id="c3")
    w3.status = "done"
    msg = asyncio.run(review(ctx, "w3", "accepted", "verified diff and pytest"))
    assert "step-a can now be completed" in msg
    assert call(api, "update_task_status", complete, ctx) == complete


def test_parallel_rejection_before_sibling_acceptance_still_blocks(api):
    hub = WorkerHub()
    ctx = context(hub)
    review = api.tools["review_worker"]
    complete = {"task_id": "step-a", "status": "completed"}

    w1 = hub.claim("c1", {"task": "part 1", "plan_step": "step-a"})
    call(api, "delegate_task", {"task": "part 1", "plan_step": "step-a"}, ctx, call_id="c1")
    w2 = hub.claim("c2", {"task": "part 2", "plan_step": "step-a"})
    call(api, "delegate_task", {"task": "part 2", "plan_step": "step-a"}, ctx, call_id="c2")

    # w1 finishes first and is rejected while w2 is still running.
    w1.status = "done"
    asyncio.run(review(ctx, "w1", "rejected", "broken"))

    # w2 (parallel sibling) finishes and is accepted: w1 is still unresolved.
    w2.status = "done"
    msg = asyncio.run(review(ctx, "w2", "accepted", "looks good"))
    assert "still waiting on w1" in msg
    with pytest.raises(ModelRetry, match="w1"):
        call(api, "update_task_status", complete, ctx)

    # Continuing w1 fixes and unblocks it once accepted.
    w1.messages = ["history"]
    hub.claim("c3", {"task": "fix part 1", "continue_worker": "w1", "plan_step": "step-a"})
    call(
        api,
        "delegate_task",
        {"task": "fix part 1", "continue_worker": "w1", "plan_step": "step-a"},
        ctx,
        call_id="c3",
    )
    w1.status = "done"
    msg = asyncio.run(review(ctx, "w1", "accepted", "fixed"))
    assert "step-a can now be completed" in msg
    assert call(api, "update_task_status", complete, ctx) == complete


def test_failed_parallel_sibling_blocks_while_sequential_retry_supersedes(api):
    hub = WorkerHub()
    ctx = context(hub)
    review = api.tools["review_worker"]
    complete = {"task_id": "step-a", "status": "completed"}

    # Parallel siblings: w1 fails, w2 succeeds and is accepted -> w1 still blocks.
    w1 = hub.claim("c1", {"task": "part 1", "plan_step": "step-a"})
    call(api, "delegate_task", {"task": "part 1", "plan_step": "step-a"}, ctx, call_id="c1")
    w2 = hub.claim("c2", {"task": "part 2", "plan_step": "step-a"})
    call(api, "delegate_task", {"task": "part 2", "plan_step": "step-a"}, ctx, call_id="c2")

    w1.status = "failed"
    w2.status = "done"
    asyncio.run(review(ctx, "w2", "accepted", "ok"))
    with pytest.raises(ModelRetry, match="w1"):
        call(api, "update_task_status", complete, ctx)

    # Sequential retry w3 started after w1 failed supersedes w1 once accepted.
    w3 = hub.claim("c3", {"task": "retry part 1", "plan_step": "step-a"})
    call(api, "delegate_task", {"task": "retry part 1", "plan_step": "step-a"}, ctx, call_id="c3")
    w3.status = "done"
    assert "step-a can now be completed" in asyncio.run(review(ctx, "w3", "accepted", "fixed"))
    assert call(api, "update_task_status", complete, ctx) == complete


def test_the_gate_follows_sequential_retry_and_continued_worker(api):
    hub = WorkerHub()
    ctx = context(hub)
    complete = {"task_id": "step-a", "status": "completed"}
    first = finished_worker(hub, "c1", plan_step="step-a")
    first.review = "rejected"
    second = finished_worker(hub, "c2", plan_step="step-a")
    second.review = "accepted"
    # An accepted later attempt clears the earlier rejection.
    assert call(api, "update_task_status", complete, ctx) == complete
    # Continuing the rejected one for rework makes it running, then pending review.
    first.messages = ["history"]
    hub.claim("c3", {"task": "rework", "continue_worker": "w1", "plan_step": "step-a"})
    with pytest.raises(ModelRetry, match="w1"):
        call(api, "update_task_status", complete, ctx)
    first.status = "done"
    with pytest.raises(ModelRetry, match="review pending"):
        call(api, "update_task_status", complete, ctx)


def test_saved_unreviewed_worker_still_gates_after_restart(api, tmp_path):
    session = tmp_path / "session-1"
    session.mkdir()
    hub = WorkerHub()
    hub.attach(session)
    w1 = finished_worker(hub, "c1", plan_step="step-a")
    hub.save(w1)

    reloaded_hub = WorkerHub()
    reloaded_hub.attach(session)
    ctx = context(reloaded_hub)
    complete = {"task_id": "step-a", "status": "completed"}
    with pytest.raises(ModelRetry, match="w1.*review pending"):
        call(api, "update_task_status", complete, ctx)

    asyncio.run(api.tools["review_worker"](ctx, "w1", "accepted", "checked after restart"))
    assert call(api, "update_task_status", complete, ctx) == complete


def test_saved_parallel_rejection_still_blocks_after_reload_until_retry_accepted(api, tmp_path):
    session = tmp_path / "session-parallel-reject"
    session.mkdir()
    hub = WorkerHub()
    hub.attach(session)
    ctx = context(hub)
    complete = {"task_id": "step-a", "status": "completed"}

    # Parallel siblings on the same step: w1 rejected, higher-numbered w2 accepted.
    w1 = hub.claim("c1", {"task": "part 1", "plan_step": "step-a"})
    w2 = hub.claim("c2", {"task": "part 2", "plan_step": "step-a"})
    w1.status = "done"
    w1.messages = []
    hub.save(w1)
    asyncio.run(api.tools["review_worker"](ctx, "w1", "rejected", "broken"))
    w2.status = "done"
    hub.save(w2)
    asyncio.run(api.tools["review_worker"](ctx, "w2", "accepted", "looks good"))

    # Fresh manager setup + fresh WorkerHub (simulating /reload and /resume):
    # w2 must never supersede w1 by sibling order.
    reloaded_api = FakeAPI(tmp_path)
    manager.setup(reloaded_api)
    reloaded_hub = WorkerHub()
    reloaded_hub.attach(session)
    reloaded_ctx = context(reloaded_hub)
    with pytest.raises(ModelRetry, match="w1.*review rejected"):
        call(reloaded_api, "update_task_status", complete, reloaded_ctx)

    # Legacy saved worker JSON without a `supersedes` field must also never infer order.
    w2_path = session / "workers" / "w2.json"
    raw_w2 = json.loads(w2_path.read_text())
    raw_w2.pop("supersedes", None)
    w2_path.write_text(json.dumps(raw_w2))
    with pytest.raises(ModelRetry, match="w1.*review rejected"):
        call(reloaded_api, "update_task_status", complete, reloaded_ctx)

    # Sequential retry w3 claimed after reload sees saved rejected w1 and persists supersedes.
    w3 = reloaded_hub.claim("c3", {"task": "retry part 1", "plan_step": "step-a"})
    assert w3.supersedes == [("w1", "c1")]
    w3.status = "done"
    reloaded_hub.save(w3)
    msg = asyncio.run(reloaded_api.tools["review_worker"](reloaded_ctx, "w3", "accepted", "fixed"))
    assert "step-a can now be completed" in msg
    assert call(reloaded_api, "update_task_status", complete, reloaded_ctx) == complete

    # Another full save/reload keeps w1 superseded via persisted w3.supersedes.
    third_api = FakeAPI(tmp_path)
    manager.setup(third_api)
    third_hub = WorkerHub()
    third_hub.attach(session)
    third_ctx = context(third_hub)
    assert call(third_api, "update_task_status", complete, third_ctx) == complete

    # Continuing w1 on a new call and rejecting it again is NOT superseded by old w3.
    loaded_w1 = third_hub.require("w1")
    loaded_w1.messages = [ModelRequest(parts=[UserPromptPart("prev")])]
    third_hub.claim("c4", {"task": "rework", "continue_worker": "w1", "plan_step": "step-a"})
    loaded_w1.status = "done"
    third_hub.save(loaded_w1)
    asyncio.run(third_api.tools["review_worker"](third_ctx, "w1", "rejected", "regressed"))

    fourth_api = FakeAPI(tmp_path)
    manager.setup(fourth_api)
    fourth_hub = WorkerHub()
    fourth_hub.attach(session)
    with pytest.raises(ModelRetry, match="w1.*review rejected"):
        call(fourth_api, "update_task_status", complete, context(fourth_hub))


@pytest.mark.parametrize("failure_status", ["failed", "stopped"])
def test_saved_failed_and_stopped_retries_stay_superseded_after_reload(
    api, tmp_path, failure_status
):
    session = tmp_path / f"session-{failure_status}"
    session.mkdir()
    hub = WorkerHub()
    hub.attach(session)
    ctx = context(hub)
    complete = {"task_id": "step-a", "status": "completed"}

    # Parallel siblings: w1 fails/stops while w2 is accepted -> w1 blocks even after reload.
    w1 = hub.claim("c1", {"task": "part 1", "plan_step": "step-a"})
    w2 = hub.claim("c2", {"task": "part 2", "plan_step": "step-a"})
    w1.status = failure_status
    hub.save(w1)
    w2.status = "done"
    hub.save(w2)
    asyncio.run(api.tools["review_worker"](ctx, "w2", "accepted", "ok"))

    reloaded_api = FakeAPI(tmp_path)
    manager.setup(reloaded_api)
    reloaded_hub = WorkerHub()
    reloaded_hub.attach(session)
    reloaded_ctx = context(reloaded_hub)
    with pytest.raises(ModelRetry, match=rf"w1.*{failure_status}"):
        call(reloaded_api, "update_task_status", complete, reloaded_ctx)

    # Sequential retry w3 started after w1 failed/stopped supersedes w1 and persists to disk.
    w3 = reloaded_hub.claim("c3", {"task": "retry part 1", "plan_step": "step-a"})
    assert w3.supersedes == [("w1", "c1")]
    w3.status = "done"
    reloaded_hub.save(w3)
    assert "step-a can now be completed" in asyncio.run(
        reloaded_api.tools["review_worker"](reloaded_ctx, "w3", "accepted", "fixed")
    )
    assert call(reloaded_api, "update_task_status", complete, reloaded_ctx) == complete

    # /reload (fresh extension, same hub) still recognizes persisted supersession.
    extension_reloaded = FakeAPI(tmp_path)
    manager.setup(extension_reloaded)
    assert call(extension_reloaded, "update_task_status", complete, reloaded_ctx) == complete

    # /resume (fresh hub from disk + fresh extension) does not re-block on w1.
    resumed_api = FakeAPI(tmp_path)
    manager.setup(resumed_api)
    resumed_hub = WorkerHub()
    resumed_hub.attach(session)
    assert call(resumed_api, "update_task_status", complete, context(resumed_hub)) == complete


def test_worker_reports_convey_review_expectation(api):
    hub = WorkerHub()
    ctx = context(hub)

    # Shared worker with a linked plan step: frontmatter carries review expectation; body intact.
    w1 = finished_worker(hub, "c1", plan_step="step-1", workspace_mode="shared")
    raw_shared = labelled(w1, "## Summary\n\nAdded parser.")
    annotated = after(api, "delegate_task", BRIEF, raw_shared, ctx, call_id="c1")
    fields, body = parse_frontmatter(annotated)
    assert body == "## Summary\n\nAdded parser."
    assert report_text(annotated) == body
    assert "review_worker('w1'" in fields["review"]
    assert "diff" in fields["review"] and "focused checks" in fields["review"]
    assert "lightweight research" in fields["review"]
    assert "plan step step-1" in fields["review"]
    # Idempotent if run again.
    assert after(api, "delegate_task", BRIEF, annotated, ctx, call_id="c1") == annotated

    # Isolated worker with commits: conveys branch code verification before integrating.
    w2 = finished_worker(hub, "c2", workspace_mode="isolated")
    raw_iso = labelled(
        w2,
        {
            "workspace_mode": "isolated",
            "status": "completed",
            "task_id": "t2",
            "branch": "task-t2",
            "base_commit": "aaa111",
            "head_commit": "bbb222",
            "dirty": False,
            "summary": "Committed fix.",
        },
    )
    annotated_iso = after(api, "delegate_task", BRIEF, raw_iso, ctx, call_id="c2")
    iso_fields, iso_body = parse_frontmatter(annotated_iso)
    assert iso_body == "Committed fix."
    assert "before integrating" in iso_fields["review"]
    assert "review_worker('w2'" in iso_fields["review"]

    # Isolated worker with no branch changes: lightweight research proportional wording.
    w3 = finished_worker(hub, "c3", workspace_mode="isolated")
    raw_research = labelled(
        w3,
        {
            "workspace_mode": "isolated",
            "status": "completed",
            "task_id": "t3",
            "branch": "task-t3",
            "base_commit": "aaa111",
            "head_commit": "aaa111",
            "dirty": False,
            "summary": "Surveyed callers.",
        },
    )
    annotated_res = after(api, "delegate_task", BRIEF, raw_research, ctx, call_id="c3")
    res_fields, res_body = parse_frontmatter(annotated_res)
    assert res_body == "Surveyed callers."
    assert "no branch changes detected" in res_fields["review"]
    assert "lightweight research" in res_fields["review"]

    # Plain non-frontmatter string gets a [review] footer, idempotently.
    plain = after(api, "delegate_task", BRIEF, "Done.", ctx, call_id="c1")
    assert plain.startswith("Done.\n\n[review] ")
    assert after(api, "delegate_task", BRIEF, plain, ctx, call_id="c1") == plain

    # Failed worker with a plan step mentions retry/reject; unlinked failed worker is untouched.
    w4 = finished_worker(hub, "c4", plan_step="step-4", status="failed")
    failed_linked = after(api, "delegate_task", BRIEF, labelled(w4, "crashed"), ctx, call_id="c4")
    f4, _ = parse_frontmatter(failed_linked)
    assert "failed" in f4["review"] and "step-4" in f4["review"]

    w5 = finished_worker(hub, "c5", status="failed")
    raw_failed = labelled(w5, "crashed")
    assert after(api, "delegate_task", BRIEF, raw_failed, ctx, call_id="c5") == raw_failed

    # Side/worker contexts and already-reviewed workers are untouched.
    assert (
        after(api, "delegate_task", BRIEF, raw_shared, context(hub, agent="worker"), call_id="c1")
        == raw_shared
    )
    w1.review = "accepted"
    assert after(api, "delegate_task", BRIEF, raw_shared, ctx, call_id="c1") == raw_shared


def test_command_turns_legacy_manager_mode_on_and_off(api, tmp_path):
    assert remind(api) == []
    assert api.commands["/manager"]("on Build the export feature") == "Build the export feature"
    assert (tmp_path / ".pcode/manager/.active").exists()
    assert (tmp_path / ".pcode/manager/.gitignore").read_text() == "*\n"
    assert "Manager mode on" in api.notes[-1]
    assert iso.force_isolation

    assert api.commands["/manager"]("status") is None
    assert "Manager mode on: turned on by the user" in api.notes[-1]
    assert "Worker review & plan gates: active automatically." in api.notes[-1]
    assert "Workers: none yet." in api.notes[-1]
    assert "worktree preference is off" in api.notes[-1]

    assert api.commands["/manager"]("off") is None
    assert not (tmp_path / ".pcode/manager/.active").exists()
    assert not iso.force_isolation
    assert remind(api) == []
    assert api.commands["/manager"]("off") is None
    assert "already off" in api.notes[-1]
    # Bare text is the request, as with /plan.
    assert api.commands["/manager"]("Refactor the parser") == "Refactor the parser"
    assert api.commands["/manager"]("") is None


def test_command_registers_with_free_text(tmp_path):
    notes = []
    ui = SimpleNamespace(notify=lambda text, level="info": notes.append(text))
    real = ExtensionAPI("manager", tmp_path, ui=ui, session_dir=tmp_path / "sessions")
    manager.setup(real)
    registry = CommandRegistry()
    for command in real.commands:
        registry.register(command)
    assert registry.dispatch("/manager status")
    assert notes[-1].startswith("Manager mode is off.")
    assert registry.dispatch("/manager on")
    assert "Manager mode on" in notes[-1]


def test_marker_survives_reload_and_is_independent_of_plan_mode(api, tmp_path):
    api.commands["/manager"]("on")
    iso.force_isolation = False  # as if this module had been re-imported
    (tmp_path / ".pcode/plans").mkdir(parents=True)
    (tmp_path / ".pcode/plans/.active").write_text("x\n")
    reloaded = FakeAPI(tmp_path)
    manager.setup(reloaded)
    assert iso.force_isolation
    assert remind(reloaded)
    (tmp_path / ".pcode/plans/.active").unlink()
    assert remind(reloaded)


def test_edits_and_bare_briefs_are_left_to_the_models_judgement(api):
    api.commands["/manager"]("on")
    for name, args in (
        ("edit_file", {"path": "src/app.py"}),
        ("write_file", {"path": "README.md", "content": "x"}),
        ("delegate_task", {"agent_name": "worker", "task": "Add export"}),
    ):
        assert call(api, name, args) == args


def test_worker_model_is_injected_when_none_was_given(api):
    api.commands["/manager"]("on")
    assert "model" not in call(api, "delegate_task", BRIEF)
    save_preferences(manager_worker_model="anthropic:claude-haiku-5")
    assert call(api, "delegate_task", BRIEF)["model"] == "anthropic:claude-haiku-5"
    chosen = {**BRIEF, "model": "openai:gpt-6"}
    assert call(api, "delegate_task", chosen)["model"] == "openai:gpt-6"
    reviewer = {**BRIEF, "agent_name": "reviewer"}
    assert "model" not in call(api, "delegate_task", reviewer)


def test_explicit_worker_policy_wins_over_manager_fallbacks(api, tmp_path, monkeypatch):
    api.commands["/manager"]("on")
    save_preferences(
        manager_worker_model="anthropic:claude-haiku-5",
        manager_token_budget="100000",
    )
    session_dir = tmp_path / "saved-session"
    session_dir.mkdir()
    hub = WorkerHub()
    hub.attach(session_dir)
    finished_worker(hub, "c1", tokens=150_000)
    ctx = context(hub)

    # Without agents.json, legacy manager budget fires.
    with pytest.raises(ModelRetry, match="manager token budget"):
        call(api, "delegate_task", BRIEF, ctx)

    # Global agents.json token_budget=0 (unlimited) wins; global model="auto" picks no
    # worker, so the legacy manager_worker_model still fills in.
    global_agents = config_dir() / "agents.json"
    global_agents.parent.mkdir(parents=True, exist_ok=True)
    global_agents.write_text(json.dumps({"model": "auto", "token_budget": 0}))
    out = call(api, "delegate_task", BRIEF, ctx)
    assert out["model"] == "anthropic:claude-haiku-5"

    # An explicit global "same" is a choice: workers run on the lead, not the manager model.
    global_agents.write_text(json.dumps({"model": "same", "token_budget": 0}))
    assert "model" not in call(api, "delegate_task", BRIEF, ctx)

    # A global worker spec suppresses the legacy manager_worker_model fallback.
    global_agents.write_text(json.dumps({"model": "openai:gpt-5.4", "token_budget": 500_000}))
    out = call(api, "delegate_task", BRIEF, ctx)
    assert "model" not in out
    api.commands["/manager"]("status")
    assert "Worker model: openai:gpt-5.4 (from /agents policy)" in api.notes[-1]
    assert "500,000 (from /agents policy)" in api.notes[-1]

    # So does a pairing for the session's lead model.
    global_agents.write_text(
        json.dumps(
            {"token_budget": 0, "workers": {"claude:claude-fable-5-2": "claude:claude-opus-5-5"}}
        )
    )
    paired_ctx = SimpleNamespace(**{**vars(ctx), "model": "claude:claude-fable-5-2"})
    assert "model" not in call(api, "delegate_task", BRIEF, paired_ctx)
    assert call(api, "delegate_task", BRIEF, ctx)["model"] == "anthropic:claude-haiku-5"

    # Session agents.json overrides global; null inherits global (or falls back when global unset).
    global_agents.unlink()
    session_agents = session_dir / "agents.json"
    session_agents.write_text(json.dumps({"model": "openai:gpt-5.4", "token_budget": 500_000}))
    assert "model" not in call(api, "delegate_task", BRIEF, ctx)

    # Session null with no global falls back to legacy manager_worker_model (respecting budget=0).
    session_agents.write_text(json.dumps({"model": None, "token_budget": 0}))
    assert call(api, "delegate_task", BRIEF, ctx)["model"] == "anthropic:claude-haiku-5"

    # allowed_models restricts manager_worker_model when disallowed, permits when allowed.
    session_agents.write_text(json.dumps({"allowed_models": ["openai:gpt-5.4"], "token_budget": 0}))
    assert "model" not in call(api, "delegate_task", BRIEF, ctx)
    session_agents.write_text(
        json.dumps({"allowed_models": ["anthropic:claude-haiku-5"], "token_budget": 0})
    )
    assert call(api, "delegate_task", BRIEF, ctx)["model"] == "anthropic:claude-haiku-5"

    # usage="off" prevents manager fallback injection.
    session_agents.write_text(json.dumps({"usage": "off", "token_budget": 0}))
    assert "model" not in call(api, "delegate_task", BRIEF, ctx)

    session_agents.unlink()
    with pytest.raises(ModelRetry, match="manager token budget"):
        call(api, "delegate_task", BRIEF, ctx)


def test_budget_refuses_new_delegations(api, monkeypatch):
    hub = WorkerHub()
    finished_worker(hub, "c1", tokens=150_000)
    ctx = context(hub)
    api.commands["/manager"]("on")
    assert call(api, "delegate_task", BRIEF, ctx) == BRIEF  # 0 is unlimited
    save_preferences(manager_token_budget="200000")
    assert call(api, "delegate_task", BRIEF, ctx) == BRIEF
    finished_worker(hub, "c2", tokens=60_000)
    with pytest.raises(ModelRetry, match="budget"):
        call(api, "delegate_task", BRIEF, ctx)
    api.commands["/manager"]("status")
    assert "Worker tokens: 210,000 of 200,000" in api.notes[-1]
    assert "w1 done" in api.notes[-1] and "w2 done" in api.notes[-1]
    # A worker the hub has trimmed from its history still counts.
    monkeypatch.setattr(worker_channel, "HISTORY", 1)
    hub._trim()
    assert hub.get("w1") is None
    with pytest.raises(ModelRetry, match="210,000 used"):
        call(api, "delegate_task", BRIEF, ctx)
    # Status sees the workers with the mode off too.
    api.commands["/manager"]("off")
    api.commands["/manager"]("status")
    assert "w2 done" in api.notes[-1]


def test_reminder_carries_opt_in_decisions_and_lessons_once_per_turn(api, tmp_path):
    api.commands["/manager"]("on")
    [note] = remind(api)
    assert note.startswith("<manager-mode>") and "review_worker" in note
    assert "Decisions so far" not in note and "isolated worktrees" not in note

    directory = tmp_path / ".pcode/manager"
    (directory / "decisions.md").write_text("- Exports use CSV, not XLSX.\n")
    (directory / "lessons.md").write_text("- " + "x" * (manager.FILE_LIMIT + 10))
    save_preferences(worktree="on")
    [note] = remind(api)
    assert "Exports use CSV, not XLSX." in note
    assert "[truncated; read lessons.md" in note
    assert "isolated worktrees" in note
    # Mid-turn, a retried request that already has it, and workers get nothing.
    assert remind(api, [ToolReturnPart("t", "ok", "id")]) == []
    assert remind(api, [UserPromptPart("hi"), UserPromptPart(note)]) == []
    assert remind(api, agent="worker") == []
    # Later requests in the same run (background results, questions) get nothing.
    assert remind(api, run_id="turn-1") and remind(api, run_id="turn-1") == []
    api.commands["/manager"]("status")
    assert "Worker isolation: on." in api.notes[-1]

    # Turning /manager off immediately stops opt-in memory reminders.
    api.commands["/manager"]("off")
    assert remind(api) == []


def test_workers_get_nothing(tmp_path):
    api = FakeAPI(tmp_path)
    api.is_worker = True
    iso.force_isolation = True
    manager.setup(api)
    assert not api.commands and not api.capabilities
    assert iso.force_isolation  # a worker's setup leaves the parent's flag alone


def test_tools_build_into_an_agent(tmp_path):
    from pydantic_ai import Agent
    from pydantic_ai.models.test import TestModel

    ui = SimpleNamespace(notify=lambda text, level="info": None)
    real = ExtensionAPI("manager", Path(tmp_path), ui=ui, session_dir=tmp_path / "sessions")
    manager.setup(real)
    agent = Agent(TestModel(call_tools=[]), capabilities=real.capabilities())
    assert agent.run_sync("hi").output


def test_end_to_end_automatic_review_lifecycle_without_manager_opt_in(tmp_path):
    from pcode.agent import create_agent
    from pcode.ext import load_extensions

    loaded = load_extensions(tmp_path)
    seen_reports: list[str] = []
    saw_gate_retry = False
    child_saw_review_tool = False
    parent_step = 0

    def tool_call(name, args, call_id):
        return {0: DeltaToolCall(name=name, json_args=json.dumps(args), tool_call_id=call_id)}

    async def model(messages, info):
        nonlocal saw_gate_retry, child_saw_review_tool, parent_step
        names = {t.name for t in info.function_tools}
        if "task_worktree" not in names:
            child_saw_review_tool = "review_worker" in names
            yield "## Summary\n\nImplemented feature."
            return
        assert "review_worker" in names
        assert "enter_manager_mode" not in names
        assert "exit_manager_mode" not in names
        returns = [
            p for m in messages for p in m.parts if isinstance(p, (ToolReturnPart, RetryPromptPart))
        ]
        if parent_step == 0:
            parent_step = 1
            yield tool_call(
                "write_plan",
                {"items": [{"id": "s1", "content": "Build feature", "status": "in_progress"}]},
                "p1",
            )
        elif parent_step == 1:
            parent_step = 2
            yield tool_call(
                "delegate_task",
                {"agent_name": "worker", "task": "Build feature", "plan_step": "s1"},
                "d1",
            )
        elif parent_step == 2:
            parent_step = 3
            seen_reports.append(str(returns[-1].content))
            # Try completing step s1 before reviewing w1 -> should be blocked.
            yield tool_call(
                "update_task_statuses",
                {"updates": [{"task_id": "s1", "status": "completed"}]},
                "u1",
            )
        elif parent_step == 3:
            parent_step = 4
            saw_gate_retry = is_retry(returns[-1]) and "review_worker" in str(returns[-1].content)
            yield tool_call(
                "review_worker",
                {"worker_id": "w1", "verdict": "accepted", "note": "inspected diff and ran tests"},
                "r1",
            )
        elif parent_step == 4:
            parent_step = 5
            assert "s1 can now be completed" in str(returns[-1].content)
            yield tool_call(
                "update_task_statuses",
                {"updates": [{"task_id": "s1", "status": "completed"}]},
                "u2",
            )
        else:
            assert not is_retry(returns[-1])
            yield "All done."

    agent = create_agent("test", tmp_path, extensions=loaded.capabilities)
    result = agent.run_sync("Build feature", model=FunctionModel(stream_function=model))
    assert result.output == "All done."
    assert not child_saw_review_tool
    assert saw_gate_retry
    assert len(seen_reports) == 1
    fields, body = parse_frontmatter(seen_reports[0])
    assert body == "## Summary\n\nImplemented feature."
    assert "review_worker('w1'" in fields["review"]
    assert "plan step s1" in fields["review"]
    assert not (tmp_path / ".pcode/manager").exists()


def test_background_worker_report_carries_review_expectation(tmp_path):
    from pcode.agent import create_agent
    from pcode.ext import load_extensions
    from pcode.live import AgentRuntime

    loaded = load_extensions(tmp_path)
    delivered: list[str] = []
    dispatched = False

    def tool_call(name, args, call_id):
        return {0: DeltaToolCall(name=name, json_args=json.dumps(args), tool_call_id=call_id)}

    async def model(messages, info):
        nonlocal dispatched
        names = {t.name for t in info.function_tools}
        if "task_worktree" not in names:
            yield "## Summary\n\nBackground research done."
            return
        text = "\n".join(
            item.content if hasattr(item, "content") else str(item)
            for m in messages
            for p in m.parts
            if hasattr(p, "content")
            for item in (p.content if isinstance(p.content, list) else [p.content])
        )
        if "Background research done." in text:
            delivered.append(text)
            yield "Finished."
        elif dispatched:
            yield "Waiting on background worker."
        else:
            dispatched = True
            yield tool_call(
                "delegate_task",
                {
                    "agent_name": "worker",
                    "task": "Survey codebase",
                    "plan_step": "bg-1",
                    "run_in_background": True,
                },
                "bg1",
            )

    agent = create_agent("test", tmp_path, extensions=loaded.capabilities)
    runtime = AgentRuntime(agent)

    async def run():
        with agent.override(model=FunctionModel(stream_function=model)):
            return [event async for event in runtime.stream("Survey")]

    asyncio.run(asyncio.wait_for(run(), 30))
    assert delivered
    assert "review_worker('w1'" in delivered[-1]
    assert "plan step bg-1" in delivered[-1]
    assert "lightweight research" in delivered[-1]
