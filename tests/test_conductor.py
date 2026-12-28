"""Tests for SessionHost peek/ask_aside RPCs and the bundled conductor extension."""

from __future__ import annotations

import asyncio
import contextlib
import json
import os
import tempfile
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock, patch

import pytest
from pydantic_ai import Agent, ModelRetry, RunContext
from pydantic_ai.exceptions import ToolFailed
from pydantic_ai.messages import ToolCallPart
from pydantic_ai.models.function import FunctionModel
from pydantic_ai.models.test import TestModel
from pydantic_ai.tools import ToolDefinition
from pydantic_ai.usage import RunUsage

from pcode import remote_profile
from pcode.agent import create_agent
from pcode.aside_guard import AsideGuard
from pcode.ext import BUNDLED_DIR, Extension, ExtensionUI, load_extension
from pcode.host import SessionHost, _Client, _Owner
from pcode.host_protocol import HostEntry, remember_stopped, write_entry
from pcode.live import AgentRuntime
from pcode.remote import request_host
from pcode.rpc import RemoteError
from pcode.sessions import SavedSession
from pcode.steering import Steering


@contextlib.asynccontextmanager
async def _short_host_dir():
    """Unix sockets on macOS cap sun_path at 104 bytes; use a short temp dir."""
    with tempfile.TemporaryDirectory(prefix="pc-", dir="/tmp") as raw:
        directory = Path(raw)
        with patch.dict(os.environ, {"PCODE_HOST_DIR": str(directory)}):
            yield directory


@contextlib.asynccontextmanager
async def _running_host(
    workspace: Path,
    directory: Path,
    *,
    host_id: str = "h1",
    session_id: str = "sess-11111111",
    reply_text: str = "hello from host",
    aside_gate: asyncio.Event | None = None,
    aside_started: asyncio.Event | None = None,
    turn_gate: asyncio.Event | None = None,
    startup_pending: bool = False,
):
    """Spin up an in-process SessionHost over a real Unix socket with a deterministic model."""

    async def responder(messages, info):
        last = messages[-1].parts[-1].content if messages and messages[-1].parts else ""
        if isinstance(last, str) and "side question" in last.lower():
            if aside_started is not None:
                aside_started.set()
            if aside_gate is not None:
                await aside_gate.wait()
            yield f"aside answer: {reply_text}"
            return
        if turn_gate is not None:
            await turn_gate.wait()
        yield reply_text

    model = FunctionModel(stream_function=responder)
    agent = Agent(model)
    runtime = AgentRuntime(agent)

    entry = HostEntry(
        id=host_id,
        pid=os.getpid(),
        model="test:fake",
        workspace=str(workspace),
        session_id=session_id,
        state="idle",
        title="Test host",
        unseen=True,
    )
    host = SessionHost(entry, directory=directory)
    host.controller.session_model.start_on("test:fake")
    host.controller.workspace = workspace
    host.controller.runtime = runtime
    host.controller.startup_pending = startup_pending
    await host.serve()
    if not startup_pending:
        host.start()
    try:
        yield host, entry
    finally:
        await host.close()


def _load_conductor(tmp_path: Path, *, is_worker: bool = False, session_dir: Path | None = None):
    loaded = load_extension(
        Extension("conductor", BUNDLED_DIR / "conductor.py", "bundled"),
        tmp_path,
        ExtensionUI(),
        session_dir=session_dir or tmp_path / "sessions",
        is_worker=is_worker,
    )
    assert loaded.error is None
    tools = {}
    for cap in loaded.capabilities:
        for tool in getattr(cap, "tools", ()):
            tools[tool.name] = tool.function
    return loaded, tools


def _ctx(conversation_id: str = "parent-00000000", *, agent_name: str | None = None):
    agent = SimpleNamespace(name=agent_name) if agent_name else None
    return SimpleNamespace(conversation_id=conversation_id, agent=agent)


def _conductor_mod(loaded):
    """Return the loaded conductor extension module so patches don't leak globally."""
    import sys

    return sys.modules[loaded.capabilities[0].__class__.__module__]


def test_host_peek_is_read_only_preserves_idle_clock_and_reports_jobs(tmp_path):
    async def run():
        async with _short_host_dir() as directory:
            async with _running_host(tmp_path, directory, host_id="peek1") as (host, entry):
                from pydantic_ai_harness.planning import PlanItem

                await host.controller.runtime.plan_store.set_items(
                    [PlanItem(id="p1", content="Verify peek", status="in_progress")]
                )
                fake_job = SimpleNamespace(
                    id="j1", command="pytest", purpose="run tests", adopted=False, session=""
                )
                host.controller.runtime.jobs = SimpleNamespace(running=lambda: [fake_job])
                host.active_at = 123.0

                snap = await request_host(entry, "peek")
                assert snap["id"] == "peek1"
                assert snap["session_id"] == "sess-11111111"
                assert snap["attached"] == 0
                assert snap["unseen"] is True
                assert host.entry.unseen is True  # peek must not clear unseen
                assert len(host.clients) == 0  # peek must not register a client
                assert host.active_at == 123.0  # peek must not reset idle timer
                assert len(snap["plan"]) == 1
                assert snap["plan"][0]["id"] == "p1"
                assert snap["plan"][0]["status"] == "in_progress"
                assert snap["jobs"] == [
                    {"id": "j1", "command": "pytest", "purpose": "run tests", "adopted": False}
                ]
                assert snap["asides"]["total"] == 0
                assert snap["busy_with"] == "a background command is running"

    asyncio.run(run())


def test_host_ask_aside_does_not_wait_for_turn_and_counts_as_busy(tmp_path):
    async def run():
        async with _short_host_dir() as directory:
            turn_gate = asyncio.Event()
            aside_gate = asyncio.Event()
            aside_started = asyncio.Event()
            async with _running_host(
                tmp_path,
                directory,
                host_id="aside1",
                reply_text="42",
                turn_gate=turn_gate,
                aside_gate=aside_gate,
                aside_started=aside_started,
            ) as (host, entry):
                before_history = list(host.controller.runtime.history)

                # Start a gated turn so the host is actively busy.
                await request_host(entry, "send", "long turn")

                # Start ask_aside concurrently; it must begin without waiting for turn_gate.
                aside_task = asyncio.create_task(
                    request_host(entry, "ask_aside", "What is the answer?", "")
                )
                await asyncio.wait_for(aside_started.wait(), timeout=5.0)
                assert host._host_asides == 1

                # While ask_aside is in flight, peek reports it as running.
                snap = await request_host(entry, "peek")
                assert snap["asides"]["running"] == 1

                # Finish the aside while the main turn is still gated.
                aside_gate.set()
                result = await asyncio.wait_for(aside_task, timeout=5.0)
                assert result["host_id"] == "aside1"
                assert result["answer"] == "aside answer: 42"
                assert host._host_asides == 0
                assert host.controller.side_questions.asides.items == []
                assert host.entry.unseen is True

                # Release the main turn so teardown is clean.
                turn_gate.set()
                # Also verify ask_aside alone blocks stop_if_idle while in flight.
                while host.busy:
                    await asyncio.sleep(0.02)
                aside_gate.clear()
                aside_started.clear()
                aside_task2 = asyncio.create_task(
                    request_host(entry, "ask_aside", "Second question?", "")
                )
                await asyncio.wait_for(aside_started.wait(), timeout=5.0)
                assert host.busy_with() == "a side question is running"
                reason = await request_host(entry, "stop_if_idle", True)
                assert reason == "a side question is running"
                aside_gate.set()
                await asyncio.wait_for(aside_task2, timeout=5.0)
                assert host.controller.side_questions.asides.items == []
                # The aside never added itself to history (only the main turn did).
                assert len(host.controller.runtime.history) > len(before_history)

    asyncio.run(run())


def test_host_ask_aside_waits_for_startup_and_supports_model_override(tmp_path):
    async def run():
        async with _short_host_dir() as directory:
            async with _running_host(
                tmp_path, directory, host_id="boot1", reply_text="ready", startup_pending=True
            ) as (host, entry):
                override_model = FunctionModel(
                    stream_function=lambda m, i: _single_chunk("override answer")
                )

                async def fake_target_options(target):
                    assert target.model == "custom:fast"
                    assert target.effort == "low"
                    return {"model": SimpleNamespace(model=override_model, settings=None)}

                host.controller.effort.check = lambda target: None
                host.controller.session_model.target_options = fake_target_options

                task = asyncio.create_task(
                    request_host(entry, "ask_aside", "Booted yet?", "custom:fast+low")
                )
                await asyncio.sleep(0.05)
                assert not task.done()

                host.controller.startup_pending = False
                host.start()

                result = await asyncio.wait_for(task, timeout=5.0)
                assert result["answer"] == "override answer"
                assert result["model"] == "custom:fast+low"

    asyncio.run(run())


async def _single_chunk(text: str):
    yield text


def test_conductor_worker_scoping_and_aside_guard(tmp_path):
    loaded, parent_tools = _load_conductor(tmp_path, is_worker=False)
    assert set(parent_tools) == {
        "list_hosts",
        "inspect_host",
        "ask_host",
        "send_to_host",
        "wait_for_hosts",
        "stop_host",
        "start_session",
        "project_resources",
        "request_conductor",
        "my_requests",
        "cancel_request",
    }

    # Isolated worker (is_worker=True) gets only read-only tools.
    _, worker_tools = _load_conductor(tmp_path, is_worker=True)
    assert set(worker_tools) == {"list_hosts", "inspect_host"}

    # Shared worker built by create_agent inherits parent capabilities, so
    # _ConductorCapability.prepare_tools must strip parent-only tools.
    agent = create_agent("test", tmp_path, extensions=loaded.capabilities)
    cap = loaded.capabilities[0]
    all_defs = [ToolDefinition(name=name) for name in parent_tools]
    parent_ctx = RunContext(deps=None, model=TestModel(), usage=RunUsage(), agent=agent)
    assert {td.name for td in asyncio.run(cap.prepare_tools(parent_ctx, all_defs))} == set(
        parent_tools
    )

    worker_agent = Agent(TestModel(), name="worker")
    worker_ctx = RunContext(deps=None, model=TestModel(), usage=RunUsage(), agent=worker_agent)
    assert {td.name for td in asyncio.run(cap.prepare_tools(worker_ctx, all_defs))} == {
        "list_hosts",
        "inspect_host",
    }

    # Defense-in-depth: direct call from a worker context is refused too.
    async def check_guards():
        for name, args in (
            ("ask_host", ("h1", "hi")),
            ("send_to_host", ("h1", "hi")),
            ("wait_for_hosts", (["h1"],)),
            ("stop_host", ("h1",)),
            ("start_session", (str(tmp_path),)),
            ("project_resources", ()),
            ("request_conductor", ("install",)),
            ("my_requests", ()),
            ("cancel_request", ("r1",)),
        ):
            with pytest.raises(ToolFailed, match="not workers"):
                await parent_tools[name](worker_ctx, *args)

        # User-initiated /btw allows all conductor tools (other hosts and start_session).
        interactive_guard = AsideGuard()
        for allowed in (
            "list_hosts",
            "inspect_host",
            "ask_host",
            "send_to_host",
            "wait_for_hosts",
            "stop_host",
            "start_session",
        ):
            handler = AsyncMock(return_value="ok")
            args = {"target": "other-host", "prompt": "hi"} if allowed == "send_to_host" else {}
            assert (
                await interactive_guard.wrap_tool_execute(
                    parent_ctx,
                    call=ToolCallPart(tool_name=allowed, args=args),
                    tool_def=ToolDefinition(name=allowed),
                    args=args,
                    handler=handler,
                )
                == "ok"
            )

        # Headless /btw (ask_host / background) refuses mutating/recursive conductor tools,
        # allowing only read-only ones.
        headless_guard = AsideGuard(headless=True)
        for blocked in ("ask_host", "send_to_host", "wait_for_hosts", "stop_host", "start_session"):
            args = {"target": "self", "prompt": "hi"} if blocked == "send_to_host" else {}
            with pytest.raises(ToolFailed, match="headless side question"):
                await headless_guard.wrap_tool_execute(
                    parent_ctx,
                    call=ToolCallPart(tool_name=blocked, args=args),
                    tool_def=ToolDefinition(name=blocked),
                    args=args,
                    handler=AsyncMock(return_value="ok"),
                )
        for allowed in ("list_hosts", "inspect_host"):
            handler = AsyncMock(return_value="ok")
            assert (
                await headless_guard.wrap_tool_execute(
                    parent_ctx,
                    call=ToolCallPart(tool_name=allowed, args={}),
                    tool_def=ToolDefinition(name=allowed),
                    args={},
                    handler=handler,
                )
                == "ok"
            )

    asyncio.run(check_guards())

    # Remote profile disables conductor completely.
    profile = remote_profile.RemoteProfile()
    remote_profile.activate(profile)
    try:
        r_loaded, remote_tools = _load_conductor(tmp_path, is_worker=False)
        assert r_loaded.capabilities == []
        assert remote_tools == {}
    finally:
        remote_profile.activate(None)


def test_list_hosts_selectors_exact_match_and_ambiguity(tmp_path):
    async def run():
        async with _short_host_dir() as directory:
            h1 = HostEntry(
                id="h1",
                pid=os.getpid(),
                model="test:fake",
                workspace="/work/async-coder-1",
                session_id="self-session",
                state="working",
                title="Self work",
            )
            h10 = HostEntry(
                id="h10",
                pid=os.getpid(),
                model="test:fake",
                workspace="/work/async-coder-2",
                session_id="other-session",
                state="idle",
                title="Other work",
            )
            stopped1 = HostEntry(
                id="s1",
                pid=os.getpid(),
                model="test:fake",
                workspace="/work/other-repo",
                session_id="stopped-aaaa",
                state="idle",
            )
            stopped2 = HostEntry(
                id="s2",
                pid=os.getpid(),
                model="test:fake",
                workspace="/work/other-repo",
                session_id="stopped-bbbb",
                state="idle",
            )
            write_entry(h1, directory)
            write_entry(h10, directory)
            remember_stopped(stopped1, directory)
            remember_stopped(stopped2, directory)

            loaded, tools = _load_conductor(tmp_path)
            mod = _conductor_mod(loaded)

            # Real RunContext self-detection via conversation_id (with pid patched only in module).
            real_ctx = RunContext(
                deps=None,
                model=TestModel(),
                usage=RunUsage(),
                conversation_id="self-session",
            )
            with patch.object(mod, "_current_pid", return_value=-1):
                res = await tools["list_hosts"](real_ctx, workspace="async-coder")
                assert res["count"] == 2
                by_id = {h["host_id"]: h for h in res["hosts"]}
                assert by_id["h1"]["is_self"] is True
                assert by_id["h10"]["is_self"] is False

                # Exact match beats prefix ambiguity ("h1" vs "h10").
                assert mod._find_running("h1", directory).id == "h1"
                with pytest.raises(ModelRetry, match="multiple running hosts"):
                    mod._find_running("h", directory)

                # Stopped ambiguity is also caught by inspect_host.
                with pytest.raises(ModelRetry, match="multiple stopped sessions"):
                    await tools["inspect_host"](_ctx("unrelated"), "stopped-")

                # Unique stopped match returns helpful summary.
                stopped_info = await tools["inspect_host"](_ctx("unrelated"), "stopped-aaaa")
                assert stopped_info["state"] == "stopped"
                assert "read_session" in stopped_info["note"]

    asyncio.run(run())


def test_conductor_inspect_ask_send_wait_and_stop(tmp_path, monkeypatch):
    events = tmp_path / "notifications"
    monkeypatch.setenv("PCODE_NOTIFICATION_DIR", str(events))

    async def run():
        async with _short_host_dir() as directory:
            gate = asyncio.Event()
            async with _running_host(
                tmp_path,
                directory,
                host_id="h-run",
                session_id="sess-aaaa1111",
                reply_text="all done",
                turn_gate=gate,
            ) as (host, entry):
                loaded, tools = _load_conductor(tmp_path)
                mod = _conductor_mod(loaded)
                with patch.object(mod, "_current_pid", return_value=-1):
                    ctx = _ctx("parent-99999999")

                    # inspect_host
                    snap = await tools["inspect_host"](ctx, "h-run")
                    assert snap["id"] == "h-run"
                    assert snap["is_self"] is False

                    # ask_host
                    ans = await tools["ask_host"](ctx, "h-run", "Status?")
                    assert ans["answer"] == "aside answer: all done"
                    assert ans["resumed"] is False

                    # send_to_host (wait=False) + wait_for_hosts
                    queued = await tools["send_to_host"](ctx, "h-run", "Do the thing", wait=False)
                    assert queued["status"] == "sent"
                    assert queued["attached"] == 0

                    # Unknown selector in wait_for_hosts raises ModelRetry (not fake "stopped").
                    with pytest.raises(ModelRetry, match="No running or recently stopped"):
                        await tools["wait_for_hosts"](ctx, ["typo-id"], mode="any", timeout=1.0)

                    # Wait briefly while gated -> times out cleanly, and stop_host sees busy.
                    timed = await tools["wait_for_hosts"](ctx, ["h-run"], timeout=1.0)
                    assert timed["timed_out"] is True
                    assert len(timed["still_running"]) == 1

                    busy = await tools["stop_host"](ctx, "h-run", force=False)
                    assert busy["status"] == "busy"

                    # Release the turn and wait -> completes.
                    gate.set()
                    done = await tools["wait_for_hosts"](ctx, ["h-run"], mode="any", timeout=10.0)
                    assert done["timed_out"] is False
                    assert len(done["completed"]) == 1
                    assert done["completed"][0]["host_id"] == "h-run"

                    # send_to_host (wait=True) returns reply directly.
                    waited = await tools["send_to_host"](ctx, "h-run", "Second turn", wait=True)
                    assert waited["status"] == "completed"
                    assert waited["reply"] == "all done"

                    # Self-targeting refused across active tools.
                    with pytest.raises(ModelRetry, match="current session"):
                        await tools["ask_host"](_ctx("sess-aaaa1111"), "h-run", "hi")
                    with pytest.raises(ModelRetry, match="current session"):
                        await tools["send_to_host"](_ctx("sess-aaaa1111"), "h-run", "hi")
                    with pytest.raises(ModelRetry, match="current session"):
                        await tools["wait_for_hosts"](_ctx("sess-aaaa1111"), ["h-run"])
                    with pytest.raises(ModelRetry, match="current session"):
                        await tools["stop_host"](_ctx("sess-aaaa1111"), "h-run")

                    # Successful exchange only, one cue per accepted call, no prompt or reply.
                    payloads = [json.loads(p.read_text()) for p in events.glob("*.traffic.json")]
                    assert sorted(p["operation"] for p in payloads) == [
                        "ask_host",
                        "send_to_host",
                        "send_to_host",
                    ]
                    for payload in payloads:
                        assert set(payload) == {"source", "target", "operation", "timestamp"}
                        assert payload["source"] == "parent-99999999"
                        assert payload["target"] == "sess-aaaa1111"
                        assert isinstance(payload["timestamp"], float)

                    # Leading "!" is allowed as a normal queued prompt (never shell mode).
                    bang = await tools["send_to_host"](ctx, "h-run", "!important note", wait=True)
                    assert bang["status"] == "completed"

                    # stop_host refuses atomically on the host when a terminal is attached.
                    with patch.object(host, "terminals", return_value=[object()]):
                        refused = await tools["stop_host"](ctx, "h-run", force=False)
                        assert refused["status"] == "refused"
                        assert "terminal" in refused["reason"]

                    # stop_host(force=False) on idle host preserves the worktree.
                    with patch("pcode.remote.wait_for_exit", new=AsyncMock(return_value=True)):
                        stopped_idle = await tools["stop_host"](ctx, "h-run", force=False)
                        assert stopped_idle["status"] == "stopped"
                        assert host.stopped.is_set()
                        assert host.keep_worktree is True

                    # stop_host(force=True) passes keep_worktree=True.
                    with patch(
                        "pcode.remote.stop_entry", new=AsyncMock(return_value=True)
                    ) as mock_stop:
                        stopped = await tools["stop_host"](ctx, "h-run", force=True)
                        assert stopped["status"] == "stopped"
                        mock_stop.assert_awaited_once_with(entry, keep_worktree=True)

                    # Stopped session returns already_stopped; unknown typo raises ModelRetry.
                    remember_stopped(
                        HostEntry(
                            id="s-done",
                            pid=os.getpid(),
                            model="test:fake",
                            workspace=str(tmp_path),
                            session_id="sess-stopped1",
                            state="idle",
                        ),
                        directory,
                    )
                    already = await tools["stop_host"](ctx, "sess-stopped1")
                    assert already["status"] == "already_stopped"
                    assert already["session_id"] == "sess-stopped1"
                    with pytest.raises(ModelRetry, match="No running or recently stopped"):
                        await tools["stop_host"](ctx, "no-such-host")

    asyncio.run(run())


def test_send_to_host_steers_running_turn_and_waits_for_it(tmp_path):
    async def run():
        async with _short_host_dir() as directory:
            gate = asyncio.Event()
            async with _running_host(
                tmp_path, directory, host_id="h-steer", reply_text="ok", turn_gate=gate
            ) as (host, entry):
                loaded, tools = _load_conductor(tmp_path)
                mod = _conductor_mod(loaded)
                with patch.object(mod, "_current_pid", return_value=-1):
                    ctx = _ctx("parent-99999999")
                    send = tools["send_to_host"]
                    controller = host.controller

                    with pytest.raises(RemoteError, match="mode must be"):
                        await request_host(entry, "send", "nudge", "interrupt")

                    sent = await send(ctx, "h-steer", "long turn")
                    assert sent["status"] == "sent"
                    while not controller.turns.running:
                        await asyncio.sleep(0.02)

                    submitted = []
                    turns = []
                    real_submit, real_turn_ended = controller.submit, controller.turn_ended

                    def record_submit(text, mode, **kwargs):
                        submitted.append((mode, controller.turns.running))
                        real_submit(text, mode, **kwargs)

                    def record_turn_ended(success):
                        turns.append(success)
                        real_turn_ended(success)

                    controller.submit = record_submit
                    controller.turn_ended = record_turn_ended

                    # Sent mid-turn, it joins that turn rather than queueing behind it,
                    # and wait=True follows the turn it joined to its reply.
                    waited = asyncio.create_task(
                        send(ctx, "h-steer", "focus on tests", wait=True, timeout=10)
                    )
                    while not submitted:
                        await asyncio.sleep(0.02)
                    assert submitted == [("steering", True)]
                    gate.set()
                    result = await asyncio.wait_for(waited, timeout=10.0)
                    assert result["status"] == "completed"
                    assert result["reply"] == "ok"
                    # Only the gated turn ended: the steering message ran no turn of its own.
                    assert turns == [True]
                    controller.submit, controller.turn_ended = real_submit, real_turn_ended
                    texts = [
                        part.content
                        for message in controller.runtime.history
                        for part in message.parts
                        if isinstance(getattr(part, "content", None), str)
                    ]
                    assert any("focus on tests" in text for text in texts)

                    # A host older than the mode argument still takes the prompt, queued.
                    def old_send(client, text):
                        client.become_headless()
                        controller.submit(text, "queue", owner=_Owner(client))

                    with patch.object(_Client, "send", old_send):
                        queued = await send(ctx, "h-steer", "old host, no wait")
                        assert queued["status"] == "queued"
                        old = await send(ctx, "h-steer", "old host", wait=True, timeout=10)
                        assert old["status"] == "completed"

    asyncio.run(run())


def test_conductor_concurrent_auto_resume_spawns_once(tmp_path):
    async def run():
        async with _short_host_dir() as directory:
            session_dir = tmp_path / "sessions"
            ws = tmp_path / "ws"
            ws.mkdir()
            saved = SavedSession.create("test:fake", ws, session_dir)
            sid = saved.info.id
            saved.close()

            loaded, tools = _load_conductor(tmp_path, session_dir=session_dir)
            mod = _conductor_mod(loaded)
            spawn_calls = 0

            def fake_spawn_host(**kwargs):
                nonlocal spawn_calls
                spawn_calls += 1
                identity = "resumed-1"
                entry = HostEntry(
                    id=identity,
                    pid=os.getpid(),
                    model=kwargs["model"],
                    workspace=str(ws),
                    session_id=sid,
                    state="idle",
                )
                write_entry(entry, directory)
                (directory / f"{identity}.sock").touch()
                proc = SimpleNamespace(poll=lambda: None, wait=lambda: 0, returncode=0)
                return identity, proc, directory / f"{identity}.log"

            async def fake_request(entry, method, *args, **kwargs):
                if method == "ask_aside":
                    return {"host_id": entry.id, "session_id": sid, "answer": "ok"}
                return None

            with (
                patch.object(mod, "_current_pid", return_value=-1),
                patch("pcode.remote.spawn_host", side_effect=fake_spawn_host),
                patch("pcode.remote.request_host", side_effect=fake_request),
            ):
                ctx = _ctx("parent-00000000")
                ans, queued = await asyncio.gather(
                    tools["ask_host"](ctx, sid, "Status?"),
                    tools["send_to_host"](ctx, sid, "Continue", wait=False),
                )
                assert spawn_calls == 1
                # Exactly one of the two callers triggered the resume; the other reused it.
                assert sorted([ans["resumed"], queued["resumed"]]) == [False, True]

    asyncio.run(run())


def test_conductor_refuses_open_non_hosted_session_and_missing_workspace(tmp_path):
    async def run():
        async with _short_host_dir():
            session_dir = tmp_path / "sessions"

            # Open in an interactive terminal without a host -> refused cleanly with ToolFailed.
            open_ws = tmp_path / "open-ws"
            open_ws.mkdir()
            open_saved = SavedSession.create("test:fake", open_ws, session_dir)
            try:
                _, tools = _load_conductor(tmp_path, session_dir=session_dir)
                with pytest.raises(ToolFailed, match="interactive terminal"):
                    await tools["ask_host"](_ctx("parent-00000000"), open_saved.info.id, "Hi?")
            finally:
                open_saved.close()

            # Deleted workspace -> points to read_session with ToolFailed.
            gone_ws = tmp_path / "deleted-worktree"
            gone_ws.mkdir()
            gone_saved = SavedSession.create("test:fake", gone_ws, session_dir)
            gone_sid = gone_saved.info.id
            gone_saved.close()
            gone_ws.rmdir()

            _, tools = _load_conductor(tmp_path, session_dir=session_dir)
            with pytest.raises(ToolFailed, match="read_session"):
                await tools["ask_host"](_ctx("parent-00000000"), gone_sid, "Where were you?")

    asyncio.run(run())


def test_conductor_older_host_permission_error_is_friendly(tmp_path):
    async def run():
        async with _short_host_dir() as directory:
            entry = HostEntry(
                id="h-old",
                pid=os.getpid(),
                model="test:fake",
                workspace=str(tmp_path),
                session_id="sess-old11111",
                state="idle",
            )
            write_entry(entry, directory)
            loaded, tools = _load_conductor(tmp_path)
            mod = _conductor_mod(loaded)
            with (
                patch.object(mod, "_current_pid", return_value=-1),
                patch(
                    "pcode.remote.request_host",
                    new=AsyncMock(side_effect=RemoteError("PermissionError", "not allowed")),
                ),
            ):
                with pytest.raises(ToolFailed, match="older pcode"):
                    await tools["inspect_host"](_ctx(), "h-old")

    asyncio.run(run())


def test_conductor_auto_resumes_real_historical_session(tmp_path):
    """End-to-end: send_to_host resumes a saved historical session in its workspace."""

    async def run():
        async with _short_host_dir():
            session_dir = tmp_path / "sessions"
            ws = tmp_path / "ws"
            ws.mkdir()
            saved = SavedSession.create("test", ws, session_dir)
            sid = saved.info.id
            saved.close()

            _, tools = _load_conductor(tmp_path, session_dir=session_dir)
            ctx = _ctx("parent-00000000")
            queued = None
            try:
                queued = await tools["send_to_host"](ctx, sid, "Hello?", wait=False)
                assert queued["resumed"] is True
                assert queued["status"] == "sent"
                assert queued["session_id"] == sid
                assert Path(queued["workspace"]).resolve() == ws.resolve()
                assert "env_note" in queued
                snap = await tools["inspect_host"](ctx, queued["host_id"])
                assert snap["session_id"] == sid
            finally:
                if queued is not None:
                    await tools["stop_host"](ctx, queued["host_id"], force=True)

    asyncio.run(run())


def test_host_ask_aside_validates_effort_and_surfaces_startup_error(tmp_path):
    async def run():
        async with _short_host_dir() as directory:
            async with _running_host(tmp_path, directory, host_id="err1") as (host, entry):
                loaded, tools = _load_conductor(tmp_path)
                mod = _conductor_mod(loaded)
                with patch.object(mod, "_current_pid", return_value=-1):
                    # Invalid +effort is rejected by effort.check -> ModelRetry in ask_host.
                    with pytest.raises(ModelRetry, match="Effort control"):
                        await tools["ask_host"](
                            _ctx("parent-00000000"), "err1", "Status?", model="test:fake+high"
                        )

                    # Startup error surfaces as ToolFailed in ask_host.
                    host.controller.startup_error = RuntimeError("bad api key")
                    with pytest.raises(ToolFailed, match="Agent startup failed"):
                        await tools["ask_host"](_ctx("parent-00000000"), "err1", "Status?")

    asyncio.run(run())


def test_wait_for_hosts_startup_error_older_fallback_and_mid_wait_stop(tmp_path):
    async def run():
        async with _short_host_dir() as directory:
            async with _running_host(tmp_path, directory, host_id="w-err") as (host, entry):
                host.controller.startup_error = RuntimeError("mcp init failed")
                loaded, tools = _load_conductor(tmp_path)
                mod = _conductor_mod(loaded)
                with patch.object(mod, "_current_pid", return_value=-1):
                    res = await tools["wait_for_hosts"](_ctx(), ["w-err"], timeout=2.0)
                    assert res["timed_out"] is False
                    assert len(res["completed"]) == 1
                    assert res["completed"][0]["state"] == "error"
                    assert res["completed"][0]["outcome"] == "failed"
                    assert "RuntimeError" in res["completed"][0]["startup_error"]

            # Older-host fallback: peek raises PermissionError, on-disk entry is idle.
            old = HostEntry(
                id="w-old",
                pid=os.getpid(),
                model="test:fake",
                workspace=str(tmp_path),
                session_id="sess-old22222",
                state="idle",
                outcome="done",
                turns=3,
            )
            write_entry(old, directory)
            loaded, tools = _load_conductor(tmp_path)
            mod = _conductor_mod(loaded)
            with (
                patch.object(mod, "_current_pid", return_value=-1),
                patch(
                    "pcode.remote.request_host",
                    new=AsyncMock(side_effect=RemoteError("PermissionError", "not allowed")),
                ),
            ):
                res = await tools["wait_for_hosts"](_ctx(), ["w-old"], timeout=2.0)
                assert res["timed_out"] is False
                assert res["completed"][0]["host_id"] == "w-old"
                assert res["completed"][0]["turns"] == 3

            # Host disappears mid-wait -> reported as stopped cleanly.
            dying = HostEntry(
                id="w-die",
                pid=os.getpid(),
                model="test:fake",
                workspace=str(tmp_path),
                session_id="sess-die33333",
                state="working",
            )
            write_entry(dying, directory)
            calls = 0

            async def peek_then_vanish(e, method, *args, **kwargs):
                nonlocal calls
                calls += 1
                if calls == 1:
                    (directory / "w-die.json").unlink(missing_ok=True)
                    return {"id": e.id, "session_id": e.session_id, "state": "working"}
                return {}

            with (
                patch.object(mod, "_current_pid", return_value=-1),
                patch("pcode.remote.request_host", side_effect=peek_then_vanish),
            ):
                res = await tools["wait_for_hosts"](_ctx(), ["w-die"], timeout=5.0)
                assert res["timed_out"] is False
                assert res["completed"][0]["state"] == "stopped"
                assert res["completed"][0]["host_id"] == "w-die"

    asyncio.run(run())


def test_send_to_host_wait_timeout_returns_still_running(tmp_path):
    async def run():
        async with _short_host_dir() as directory:
            gate = asyncio.Event()
            async with _running_host(tmp_path, directory, host_id="slow1", turn_gate=gate) as (
                host,
                entry,
            ):
                loaded, tools = _load_conductor(tmp_path)
                mod = _conductor_mod(loaded)
                with patch.object(mod, "_current_pid", return_value=-1):
                    res = await tools["send_to_host"](
                        _ctx(), "slow1", "Take a while", wait=True, timeout=1.0
                    )
                    assert res["status"] == "still_running"
                    assert res["host_id"] == "slow1"
                gate.set()

    asyncio.run(run())


def test_a_message_from_the_user_ends_waits_on_other_sessions(tmp_path):
    """The wait gives way at once; the prompt is still sent and its turn keeps running."""
    pending = ["Also check the docs"]
    ctx = _ctx()
    ctx.tool_call_id = "call-1"
    ctx.capabilities = {"steering": Steering(lambda: [], lambda: bool(pending))}

    async def run():
        async with _short_host_dir() as directory:
            gate = asyncio.Event()
            async with _running_host(tmp_path, directory, host_id="slow2", turn_gate=gate) as (
                host,
                entry,
            ):
                loaded, tools = _load_conductor(tmp_path)
                mod = _conductor_mod(loaded)
                with patch.object(mod, "_current_pid", return_value=-1):
                    async with asyncio.timeout(20):
                        # Already waiting when the tool starts: the prompt goes out anyway.
                        sent = await tools["send_to_host"](
                            ctx, "slow2", "Take a while", wait=True, timeout=600
                        )
                        assert sent["status"] == "still_running"
                        assert "user sent a follow-up" in sent["note"]
                        assert host.controller.turns.running

                        # Arrives during the wait.
                        pending.clear()
                        waiting = asyncio.create_task(
                            tools["wait_for_hosts"](ctx, ["slow2"], timeout=600)
                        )
                        await asyncio.sleep(0.7)
                        assert not waiting.done()
                        pending.append("And the changelog")
                        ended = await waiting
                    assert ended["timed_out"] is False
                    assert "user sent a follow-up" in ended["note"]
                    assert [h["host_id"] for h in ended["still_running"]] == ["slow2"]
                    assert host.controller.turns.running

                    # Without a message, the same turn is waited for to its end.
                    pending.clear()
                    gate.set()
                    done = await tools["wait_for_hosts"](ctx, ["slow2"], timeout=10)
                    assert done["completed"] and "note" not in done

    asyncio.run(run())


def test_resume_timeout_terminates_child_and_fork_mismatch_stops_host(tmp_path):
    async def run():
        async with _short_host_dir() as directory:
            session_dir = tmp_path / "sessions"
            ws = tmp_path / "ws"
            ws.mkdir()
            saved = SavedSession.create("test:fake", ws, session_dir)
            sid = saved.info.id
            saved.close()

            loaded, _ = _load_conductor(tmp_path, session_dir=session_dir)
            mod = _conductor_mod(loaded)

            # 1) Timeout kills spawned child process and raises ToolFailed.
            terminated = False

            def mark_term():
                nonlocal terminated
                terminated = True

            def spawn_hanging(**kwargs):
                proc = SimpleNamespace(
                    poll=lambda: None,
                    wait=lambda: 0,
                    terminate=mark_term,
                    returncode=0,
                )
                return "hang-1", proc, directory / "hang-1.log"

            with (
                patch.object(mod, "_current_pid", return_value=-1),
                patch("pcode.remote.spawn_host", side_effect=spawn_hanging),
            ):
                with pytest.raises(ToolFailed, match="terminated"):
                    await mod._resume_session_host(
                        sid,
                        session_dir=session_dir,
                        my_session="parent-0",
                        directory=directory,
                        timeout=0.05,
                    )
                assert terminated is True

            # 2) Forked session_id mismatch stops the host and raises ToolFailed.
            def spawn_forked(**kwargs):
                identity = "forked-1"
                entry = HostEntry(
                    id=identity,
                    pid=os.getpid(),
                    model=kwargs["model"],
                    workspace=str(ws),
                    session_id="some-other-forked-session",
                    state="idle",
                )
                write_entry(entry, directory)
                (directory / f"{identity}.sock").touch()
                proc = SimpleNamespace(poll=lambda: None, wait=lambda: 0, returncode=0)
                return identity, proc, directory / f"{identity}.log"

            stop_mock = AsyncMock(return_value=True)
            with (
                patch.object(mod, "_current_pid", return_value=-1),
                patch("pcode.remote.spawn_host", side_effect=spawn_forked),
                patch("pcode.remote.stop_entry", new=stop_mock),
            ):
                with pytest.raises(ToolFailed, match="forked session"):
                    await mod._resume_session_host(
                        sid,
                        session_dir=session_dir,
                        my_session="parent-0",
                        directory=directory,
                        timeout=2.0,
                    )
                stop_mock.assert_awaited_once()

    asyncio.run(run())


def test_normal_project_session_start_session_defaults_to_current_project(tmp_path, monkeypatch):
    from pcode.preferences import save_preferences

    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path / "cfg"))
    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path / "state"))
    monkeypatch.setenv("PCODE_TASK_DIR", str(tmp_path / "tasks"))
    save_preferences(model="anthropic:claude-sonnet-4-6")

    project = tmp_path / "my-widget"
    project.mkdir()
    sessions_dir = tmp_path / "sessions"
    _, tools = _load_conductor(project, session_dir=sessions_dir, is_worker=False)

    async def run():
        with tempfile.TemporaryDirectory(prefix="pc-", dir="/tmp") as raw_hosts:
            hosts_dir = Path(raw_hosts)
            monkeypatch.setenv("PCODE_HOST_DIR", str(hosts_dir))
            spawned: list[dict] = []
            active_hosts: list[SessionHost] = []
            loop = asyncio.get_running_loop()

            def fake_spawn(**kwargs):
                spawned.append(dict(kwargs))
                identity = f"ns00000{len(spawned)}"

                async def responder(messages, info):
                    yield "ok"

                agent = Agent(FunctionModel(stream_function=responder))
                entry = HostEntry(
                    id=identity,
                    pid=os.getpid(),
                    model=kwargs["model"],
                    workspace=str(kwargs["workspace"]),
                    state="idle",
                )
                host = SessionHost(entry, directory=hosts_dir)
                host.controller.session_model.start_on(kwargs["model"])
                host.controller.workspace = kwargs["workspace"]
                host.controller.session_dir = sessions_dir
                host.controller.runtime = AgentRuntime(agent)
                active_hosts.append(host)

                async def _boot():
                    await host.serve()
                    host.start()

                loop.create_task(_boot())
                proc = SimpleNamespace(pid=os.getpid(), poll=lambda: None, terminate=lambda: None)
                return identity, proc, hosts_dir / f"{identity}.log"

            monkeypatch.setattr("pcode.remote.spawn_host", fake_spawn)
            ctx = _ctx("sess-parent")
            try:
                # Omitting `project` starts in the current project; open_pane degrades cleanly.
                res_default = await tools["start_session"](ctx, open_pane=True)
                assert res_default["ok"] is True
                assert res_default["workspace"] == str(project.resolve())
                assert res_default["pane_opened"] is False
                assert "only available from Conductor" in res_default["pane_note"]

                # Bare current project name resolves even with no prior host entry.
                res_named = await tools["start_session"](ctx, project="my-widget")
                assert res_named["ok"] is True
                assert res_named["workspace"] == str(project.resolve())

                # Normal project sessions never create Conductor's state dir on disk.
                assert not (tmp_path / "state" / "pcode" / "conductor").exists()
            finally:
                for h in active_hosts:
                    await h.close()

    asyncio.run(run())


def test_normal_project_session_start_session_from_linked_worktree_uses_main_repo(
    tmp_path, monkeypatch
):
    import subprocess

    from pcode.preferences import save_preferences

    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path / "cfg"))
    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path / "state"))
    monkeypatch.setenv("PCODE_TASK_DIR", str(tmp_path / "tasks"))
    save_preferences(model="anthropic:claude-sonnet-4-6")

    repo = tmp_path / "main-repo"
    repo.mkdir()
    subprocess.run(["git", "init", "-q"], cwd=repo, check=True)
    subprocess.run(["git", "config", "user.email", "t@example.com"], cwd=repo, check=True)
    subprocess.run(["git", "config", "user.name", "Test"], cwd=repo, check=True)
    (repo / "README.md").write_text("hi\n")
    subprocess.run(["git", "add", "README.md"], cwd=repo, check=True)
    subprocess.run(["git", "commit", "-q", "-m", "init"], cwd=repo, check=True)
    wt = tmp_path / "linked-wt"
    subprocess.run(["git", "worktree", "add", "-q", "-b", "feat", str(wt)], cwd=repo, check=True)

    sessions_dir = tmp_path / "sessions"
    _, tools = _load_conductor(wt, session_dir=sessions_dir, is_worker=False)

    async def run():
        with tempfile.TemporaryDirectory(prefix="pc-", dir="/tmp") as raw_hosts:
            hosts_dir = Path(raw_hosts)
            monkeypatch.setenv("PCODE_HOST_DIR", str(hosts_dir))
            spawned: list[dict] = []
            active_hosts: list[SessionHost] = []
            loop = asyncio.get_running_loop()

            def fake_spawn(**kwargs):
                spawned.append(dict(kwargs))
                identity = f"wt00000{len(spawned)}"

                async def responder(messages, info):
                    yield "ok"

                agent = Agent(FunctionModel(stream_function=responder))
                entry = HostEntry(
                    id=identity,
                    pid=os.getpid(),
                    model=kwargs["model"],
                    workspace=str(kwargs["workspace"]),
                    state="idle",
                )
                host = SessionHost(entry, directory=hosts_dir)
                host.controller.session_model.start_on(kwargs["model"])
                host.controller.workspace = kwargs["workspace"]
                host.controller.session_dir = sessions_dir
                host.controller.runtime = AgentRuntime(agent)
                active_hosts.append(host)

                async def _boot():
                    await host.serve()
                    host.start()

                loop.create_task(_boot())
                proc = SimpleNamespace(pid=os.getpid(), poll=lambda: None, terminate=lambda: None)
                return identity, proc, hosts_dir / f"{identity}.log"

            monkeypatch.setattr("pcode.remote.spawn_host", fake_spawn)
            ctx = _ctx("sess-wt-parent")
            try:
                for proj_arg in ("", "."):
                    res = await tools["start_session"](ctx, project=proj_arg)
                    assert res["ok"] is True
                    assert Path(res["workspace"]).resolve() == repo.resolve()
                assert [Path(call["workspace"]).resolve() for call in spawned] == [
                    repo.resolve(),
                    repo.resolve(),
                ]
            finally:
                for h in active_hosts:
                    await h.close()

    asyncio.run(run())


def test_ask_host_headless_aside_refuses_recursive_conductor_calls(tmp_path):
    from pydantic_ai.messages import ToolReturnPart
    from pydantic_ai.models.function import DeltaToolCall

    _, tools = _load_conductor(tmp_path, is_worker=False)

    async def run():
        seen_returns: list[str] = []

        async def model(messages, info):
            visible = {t.name for t in info.function_tools}
            if "ask_host" not in visible:
                yield {
                    0: DeltaToolCall(
                        name="load_capability",
                        json_args='{"id": "ext.conductor"}',
                    )
                }
                return
            last = messages[-1].parts
            returns = [
                p for p in last if isinstance(p, ToolReturnPart) and p.tool_name == "ask_host"
            ]
            if returns:
                seen_returns.extend(str(p.content) for p in returns)
                yield "done without recursion"
                return
            yield {
                0: DeltaToolCall(
                    name="ask_host",
                    json_args='{"target": "other-host", "question": "recurse?"}',
                )
            }

        loaded, _ = _load_conductor(tmp_path, is_worker=False)
        agent = Agent(FunctionModel(stream_function=model), capabilities=loaded.capabilities)
        with tempfile.TemporaryDirectory(prefix="pc-", dir="/tmp") as raw:
            directory = Path(raw)
            entry = HostEntry(
                id="h-headless",
                pid=os.getpid(),
                model="test",
                workspace=str(tmp_path),
                state="idle",
            )
            host = SessionHost(entry, directory=directory)
            host.controller.session_model.start_on("test")
            host.controller.runtime = AgentRuntime(agent)
            result = await host.ask_aside("Check the status")
            assert result["answer"] == "done without recursion"
            assert any("headless side question" in text for text in seen_returns)

    asyncio.run(run())


def test_interactive_side_thread_self_catchup_and_capped_two_way_round_trips(tmp_path, monkeypatch):
    from pydantic_ai.messages import UserPromptPart

    from pcode.aside_guard import AsideGuard

    loaded, tools = _load_conductor(tmp_path, is_worker=False)
    mod = _conductor_mod(loaded)

    async def run():
        with tempfile.TemporaryDirectory(prefix="pc-", dir="/tmp") as raw:
            directory = Path(raw)
            monkeypatch.setenv("PCODE_HOST_DIR", str(directory))

            main_turns = 0

            async def model(messages, info):
                nonlocal main_turns
                last_text = " ".join(
                    str(p.content) for p in messages[-1].parts if isinstance(p, UserPromptPart)
                )
                if "[Side question]" in last_text:
                    yield f"latest-state-after-{main_turns}"
                    return
                main_turns += 1
                yield f"main-reply-{main_turns}"

            agent = Agent(FunctionModel(stream_function=model))
            entry = HostEntry(
                id="selfhost",
                pid=os.getpid(),
                model="test",
                workspace=str(tmp_path),
                session_id="sess-self-12345678",
                state="idle",
            )
            host = SessionHost(entry, directory=directory)
            host.controller.session_model.start_on("test")
            host.controller.runtime = AgentRuntime(agent)
            await host.serve()
            host.start()

            try:
                guard = AsideGuard()
                side_ctx = SimpleNamespace(
                    conversation_id="sess-self-12345678.btw-11111111",
                    agent=SimpleNamespace(name="pcode"),
                    capabilities={"aside": guard},
                )
                main_ctx = _ctx("sess-self-12345678")

                # inspect_host('self') works from both main and side.
                snap = await tools["inspect_host"](side_ctx, "self")
                assert snap["id"] == "selfhost"
                assert snap["is_self"] is True

                # wait_for_hosts(['self']) is refused on main, allowed in interactive side thread.
                with pytest.raises(ModelRetry, match="Cannot wait on the current session"):
                    await tools["wait_for_hosts"](main_ctx, ["self"])
                waited = await tools["wait_for_hosts"](side_ctx, ["self"], timeout=5.0)
                assert waited["timed_out"] is False
                assert waited["completed"][0]["host_id"] == "selfhost"

                # stop_host('self') is always refused, even in a side thread.
                with pytest.raises(ModelRetry, match="Cannot stop the current session"):
                    await tools["stop_host"](side_ctx, "self")

                # ask_host('self') refused on main, allowed in interactive side thread (#1/6).
                with pytest.raises(ModelRetry, match="Cannot target the current session"):
                    await tools["ask_host"](main_ctx, "self", "what changed?")
                asked = await tools["ask_host"](side_ctx, "self", "what changed?")
                assert asked["is_self"] is True
                assert asked["self_round_trip"] == 1
                assert asked["max_self_round_trips"] == 6
                assert asked["answer"] == "latest-state-after-0"

                # send_to_host('self', wait=True) runs main turns and returns replies (#2..#6).
                for expected_round in range(2, 7):
                    res = await tools["send_to_host"](
                        side_ctx, "self", f"round {expected_round}", wait=True, timeout=10.0
                    )
                    assert res["is_self"] is True
                    assert res["self_round_trip"] == expected_round
                    assert res["max_self_round_trips"] == 6
                    assert res["reply"] == f"main-reply-{expected_round - 1}"

                # 7th self-round-trip fails cleanly with ToolFailed (cap = 6).
                with pytest.raises(ToolFailed, match="limit of 6 self-round-trips"):
                    await tools["send_to_host"](side_ctx, "self", "one too many", wait=True)
                with pytest.raises(ToolFailed, match="limit of 6 self-round-trips"):
                    await tools["ask_host"](side_ctx, "self", "also capped")
            finally:
                await host.close()

        # Unhosted session: helpful ModelRetry for inspect_host/ask_host/send_to_host(wait=True)
        # without consuming a self-round-trip slot.
        with tempfile.TemporaryDirectory(prefix="pc-", dir="/tmp") as empty_dir:
            monkeypatch.setenv("PCODE_HOST_DIR", empty_dir)
            guard2 = AsideGuard()
            unhosted_side_ctx = SimpleNamespace(
                conversation_id="sess-unhosted-12345678.btw-22222222",
                agent=SimpleNamespace(name="pcode"),
                capabilities={"aside": guard2},
            )
            with patch.object(mod, "_current_pid", return_value=-1):
                with pytest.raises(ModelRetry, match="no running host"):
                    await tools["inspect_host"](unhosted_side_ctx, "self")
                with pytest.raises(ModelRetry, match="no running host"):
                    await tools["send_to_host"](unhosted_side_ctx, "self", "ping", wait=True)
                assert guard2.self_round_trips == 0

    asyncio.run(run())


@pytest.mark.parametrize("wait, late", [(False, False), (True, False), (True, True)])
def test_send_to_host_first_turn_announces_new_session(tmp_path, wait, late):
    async def run():
        async with _short_host_dir() as directory:
            entry = HostEntry(
                id="fresh", pid=os.getpid(), model="test:fake", workspace=str(tmp_path)
            )
            write_entry(entry, directory)
            loaded, tools = _load_conductor(tmp_path)
            mod = _conductor_mod(loaded)
            announced = asyncio.Event()

            def save_session():
                entry.session_id = "first-session"
                write_entry(entry, directory)

            async def accept(target, text, *, on_queued=None, **kwargs):
                assert not target.session_id
                if not late:
                    asyncio.get_running_loop().call_later(0.02, save_session)
                if on_queued is None:
                    return "sent"
                on_queued()
                if late:
                    # Register only after the initial lookup has given up.
                    await asyncio.sleep(0.7)
                    save_session()
                else:
                    # The cue must not wait for the turn to finish.
                    await asyncio.wait_for(announced.wait(), timeout=2)
                return SimpleNamespace(outcome="completed", reply="ok", notes=())

            with (
                patch.object(mod, "_current_pid", return_value=-1),
                patch.object(mod, "send_nowait", side_effect=accept),
                patch("pcode.gateway.send", side_effect=accept),
                patch.object(mod, "publish_traffic", side_effect=lambda *_: announced.set()) as cue,
            ):
                result = await tools["send_to_host"](_ctx(), "fresh", "hello", wait=wait)
                assert result["session_id"] == "first-session"
                cue.assert_called_once_with("parent-00000000", "first-session", "send_to_host")

    asyncio.run(run())


def test_send_to_host_propagates_conductor_source_and_falls_back(tmp_path):
    """Non-self send_to_host includes the sender session on both wait=False and wait=True."""
    from pcode.gateway import send_nowait

    async def run():
        async with _short_host_dir() as directory:
            entry = HostEntry(
                id="h-cond-src",
                pid=os.getpid(),
                model="test:fake",
                workspace=str(tmp_path),
                session_id="sess-condsrc1",
                state="idle",
            )
            write_entry(entry, directory)
            loaded, tools = _load_conductor(tmp_path)
            mod = _conductor_mod(loaded)
            calls: list[tuple] = []

            async def fake_request(target_entry, method, *args, **kwargs):
                calls.append((method, args))
                return None

            with (
                patch.object(mod, "_current_pid", return_value=-1),
                patch("pcode.remote.request_host", side_effect=fake_request),
            ):
                res = await tools["send_to_host"](
                    _ctx("parent-00000000"), "h-cond-src", "### Plan\n- Step 1", wait=False
                )
                assert res["status"] == "sent"
            assert calls == [
                ("send", ("### Plan\n- Step 1", "steering", "conductor:parent-00000000"))
            ]

            # wait=True passes source="conductor" to gateway.send.
            sent_sources: list[str] = []

            async def fake_gateway_send(
                target_entry, text, *, on_queued=None, mode="queue", source=""
            ):
                sent_sources.append(source)
                if on_queued:
                    on_queued()
                return SimpleNamespace(outcome="completed", reply="ok", notes=())

            with (
                patch.object(mod, "_current_pid", return_value=-1),
                patch("pcode.gateway.send", side_effect=fake_gateway_send),
            ):
                res = await tools["send_to_host"](
                    _ctx("parent-00000000.btw-deadbeef"), "h-cond-src", "Run check", wait=True
                )
                assert res["status"] == "completed"
            assert sent_sources == ["conductor:parent-00000000"]

            # send_nowait falls back cleanly on hosts older than the source argument.
            fallback_calls: list[tuple] = []

            async def older_host(target_entry, method, *args, **kwargs):
                fallback_calls.append(args)
                if len(args) == 3:
                    raise RemoteError("TypeError", "send() takes from 2 to 3 positional arguments")
                return None

            with patch("pcode.remote.request_host", side_effect=older_host):
                status = await send_nowait(entry, "hi", mode="steering", source="conductor")
            assert status == "sent"
            assert fallback_calls == [("hi", "steering", "conductor"), ("hi", "steering")]

            # send_nowait falls back all the way to 1-arg send on very old hosts.
            oldest_calls: list[tuple] = []

            async def oldest_host(target_entry, method, *args, **kwargs):
                oldest_calls.append(args)
                if len(args) > 1:
                    raise RemoteError("TypeError", "send() takes 2 positional arguments")
                return None

            with patch("pcode.remote.request_host", side_effect=oldest_host):
                status = await send_nowait(entry, "hi", mode="steering", source="conductor")
            assert status == "queued"
            assert oldest_calls == [("hi", "steering", "conductor"), ("hi", "steering"), ("hi",)]

            # start_session passes source="conductor" on both wait=False and wait=True.
            start_calls: list[tuple] = []
            start_wait_sources: list[str] = []

            def fake_spawn_host(**kwargs):
                identity = f"h-start-{len(start_calls)}"
                write_entry(
                    HostEntry(
                        id=identity,
                        pid=os.getpid(),
                        model=kwargs["model"],
                        workspace=str(kwargs["workspace"]),
                        session_id=f"sess-start-{len(start_calls)}",
                        state="idle",
                    ),
                    directory,
                )
                (directory / f"{identity}.sock").touch()
                proc = SimpleNamespace(poll=lambda: None, wait=lambda: 0, returncode=0, pid=99999)
                return identity, proc, directory / f"{identity}.log"

            async def fake_start_request(target_entry, method, *args, **kwargs):
                if method == "peek":
                    return {"session_id": target_entry.session_id}
                if method == "send":
                    start_calls.append(args)
                return None

            async def fake_start_gateway_send(
                target_entry, text, *, on_queued=None, mode="queue", source=""
            ):
                start_wait_sources.append(source)
                if on_queued:
                    on_queued()
                return SimpleNamespace(outcome="completed", reply="done", notes=())

            with (
                patch("pcode.remote.spawn_host", side_effect=fake_spawn_host),
                patch("pcode.remote.request_host", side_effect=fake_start_request),
                patch("pcode.gateway.send", side_effect=fake_start_gateway_send),
            ):
                r1 = await tools["start_session"](
                    _ctx("parent-00000000"),
                    project=str(tmp_path),
                    model="test:fake",
                    prompt="### Brief\nRun checks.",
                    wait=False,
                )
                assert r1["status"] == "sent"
                r2 = await tools["start_session"](
                    _ctx("parent-00000000"),
                    project=str(tmp_path),
                    model="test:fake",
                    prompt="### Brief\nRun and report.",
                    wait=True,
                )
                assert r2["status"] == "completed"

                # A message from the user ends the wait for the first turn.
                async def endless_send(entry, text, *, on_queued=None, **kwargs):
                    on_queued()
                    await asyncio.Event().wait()

                steered = _ctx("parent-00000000")
                steered.capabilities = {"steering": Steering(lambda: [], lambda: True)}
                with patch("pcode.gateway.send", side_effect=endless_send):
                    async with asyncio.timeout(20):
                        r3 = await tools["start_session"](
                            steered,
                            project=str(tmp_path),
                            model="test:fake",
                            prompt="Run and report.",
                            wait=True,
                            timeout=600,
                        )
                assert r3["status"] == "still_running"
                assert "user sent a follow-up" in r3["note"]
            assert start_calls == [
                ("### Brief\nRun checks.", "steering", "conductor:parent-00000000")
            ]
            assert start_wait_sources == ["conductor:parent-00000000"]

    asyncio.run(run())
