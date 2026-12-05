"""Tests for global Conductor mode, independent model/effort prefs, and workspace tools."""

from __future__ import annotations

import argparse
from pathlib import Path
from types import SimpleNamespace

import pytest
from pydantic_ai.messages import ModelRequest, ToolReturnPart, UserPromptPart
from pydantic_ai.models.test import TestModel
from pydantic_ai.tools import ToolDefinition

from pcode.agent import create_agent
from pcode.conductor_tools import (
    PARENT_ONLY_TOOLS,
    WorkspaceControlCapability,
    _format_conductor_context,
    load_conductor_extensions,
)
from pcode.controller import SessionController
from pcode.ext import ExtensionUI
from pcode.host_protocol import HostEntry, write_entry
from pcode.preferences import (
    load_preferences,
    save_model_effort,
    save_preferences,
)
from pcode.ui import Activity


class _DummyView:
    def __init__(self) -> None:
        self.notes: list[str] = []
        self.warnings: list[str] = []
        self.flashes: list[str] = []

    def note(self, text: str) -> None:
        self.notes.append(text)

    def warning(self, text: str) -> None:
        self.warnings.append(text)

    def flash(self, text: str) -> None:
        self.flashes.append(text)

    def __getattr__(self, name: str):
        return lambda *args, **kwargs: None


def _tool_names(agent) -> set[str]:
    names: set[str] = set()
    for toolset in agent.toolsets:
        _collect_toolset_names(toolset, names)
    return names


def _collect_toolset_names(toolset, out: set[str]) -> None:
    if hasattr(toolset, "tools") and isinstance(toolset.tools, dict):
        out.update(toolset.tools.keys())
    if hasattr(toolset, "toolsets"):
        for child in toolset.toolsets:
            _collect_toolset_names(child, out)
    if hasattr(toolset, "wrapped"):
        _collect_toolset_names(toolset.wrapped, out)


def test_conductor_agent_excludes_coding_tools_and_includes_control_tools(tmp_path: Path) -> None:
    ui = ExtensionUI(workspace_action=None)
    loaded = load_conductor_extensions(tmp_path, ui, session_dir=tmp_path)
    agent = create_agent(
        "test",
        tmp_path,
        loaded.capabilities,
        loaded.subagents,
        conductor_mode=True,
    )
    names = _tool_names(agent)

    # Coding, shell, filesystem, and MCP tools must NOT exist in Conductor mode.
    for forbidden in (
        "read_file",
        "edit_file",
        "write_file",
        "shell",
        "run_command",
        "search_files",
        "mcp_search",
        "mcp_call",
        "task_worktree",
    ):
        assert forbidden not in names

    # Conductor, history, workspace control, and read-only delegation MUST exist.
    for required in (
        "list_hosts",
        "inspect_host",
        "ask_host",
        "send_to_host",
        "wait_for_hosts",
        "stop_host",
        "search_sessions",
        "read_session",
        "list_workspace_sessions",
        "get_workspace_context",
        "list_tasks",
        "mark_sessions_read",
        "mark_sessions_done",
        "star_sessions",
        "close_workspace_panes",
        "open_session",
        "update_task",
        "delegate_task",
    ):
        assert required in names


@pytest.mark.anyio
async def test_workspace_control_hides_mutating_tools_in_workers() -> None:
    cap = WorkspaceControlCapability()
    all_defs = [ToolDefinition(name=n, description="") for n in (*PARENT_ONLY_TOOLS, "list_tasks")]

    parent_ctx = SimpleNamespace(agent=SimpleNamespace(name="pcode-conductor"))
    parent_result = await cap.prepare_tools(parent_ctx, all_defs)
    assert {td.name for td in parent_result} == {td.name for td in all_defs}

    worker_ctx = SimpleNamespace(agent=SimpleNamespace(name="worker"))
    worker_result = await cap.prepare_tools(worker_ctx, all_defs)
    assert {td.name for td in worker_result} == {"list_tasks"}


@pytest.mark.anyio
async def test_conductor_context_injected_once_per_user_turn() -> None:
    state = {
        "scope": "project",
        "project_name": "pcode",
        "project_path": "/tmp/pcode",
        "selected_session_id": "abc12345",
        "selected_session_title": "Fix bug",
        "unread_count": 3,
        "running_count": 1,
    }
    cap = WorkspaceControlCapability(context_provider=lambda: state)
    msg = ModelRequest(parts=[UserPromptPart(content="Summarize this project")])
    ctx = SimpleNamespace(
        run_id="run-1",
        agent=SimpleNamespace(name="pcode-conductor"),
        messages=[msg],
    )
    req = SimpleNamespace(messages=[msg])

    out1 = await cap.before_model_request(ctx, req)
    joined = "\n".join(str(p.content) for p in out1.messages[0].parts)
    assert "<conductor-context>" in joined
    assert "Active scope: project pcode (/tmp/pcode)" in joined
    assert "Selected session: abc12345 (Fix bug)" in joined
    assert "3 unread, 1 running" in joined

    # Second request in the same run (e.g. after a tool call) must NOT duplicate or re-inject.
    tool_msg = ModelRequest(
        parts=[ToolReturnPart(tool_name="list_tasks", content="{}", tool_call_id="1")]
    )
    ctx2 = SimpleNamespace(
        run_id="run-1",
        agent=SimpleNamespace(name="pcode-conductor"),
        messages=[msg, tool_msg],
    )
    tool_req = SimpleNamespace(messages=[msg, tool_msg])
    out2 = await cap.before_model_request(ctx2, tool_req)
    assert len(out2.messages) == 2
    assert sum(1 for p in msg.parts if "<conductor-context>" in str(p.content)) == 1


@pytest.mark.anyio
async def test_workspace_control_routes_actions_to_callback() -> None:
    calls: list[tuple[str, dict]] = []

    async def fake_action(action: str, params: dict | None = None) -> dict:
        calls.append((action, dict(params or {})))
        return {"ok": True, "action": action, "params": params or {}}

    cap = WorkspaceControlCapability(workspace_action=fake_action)
    toolset = cap.get_toolset()
    ctx = SimpleNamespace(agent=SimpleNamespace(name="pcode-conductor"))

    res1 = await toolset.tools["list_workspace_sessions"].function(
        ctx, project="pcode", unread_only=True
    )
    assert res1["ok"] is True
    assert calls[-1] == (
        "list_sessions",
        {"project": "pcode", "unread_only": True, "state": "all", "include_recent": True},
    )

    res2 = await toolset.tools["mark_sessions_read"].function(ctx, all=True, project="pcode")
    assert res2["ok"] is True
    assert calls[-1] == (
        "mark_read",
        {"session_ids": [], "all": True, "project": "pcode", "unread": False},
    )

    res3 = await toolset.tools["mark_sessions_done"].function(
        ctx, session_ids=["sess-1"], done=True, mark_read=True, close_pane=True
    )
    assert res3["ok"] is True
    assert calls[-1] == (
        "mark_done",
        {"session_ids": ["sess-1"], "done": True, "mark_read": True, "close_pane": True},
    )


def test_conductor_model_and_effort_preferences_stay_independent(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))
    save_preferences(model="anthropic:claude-sonnet-4-6", effort="low")
    save_model_effort("anthropic:claude-sonnet-4-6", "low")

    view = _DummyView()
    controller = SessionController(view, Activity())
    controller.conductor_mode = True
    controller.model = "antigravity:gemini-4-neon"
    controller.runtime = SimpleNamespace(
        agent=SimpleNamespace(model=TestModel(), model_settings={}),
    )

    # Saving model in Conductor writes conductor_model, never overwriting regular model.
    assert controller.persist_defaults(model="antigravity:gemini-4-neon") is True
    prefs = load_preferences()
    assert prefs["model"] == "anthropic:claude-sonnet-4-6"
    assert prefs["conductor_model"] == "antigravity:gemini-4-neon"

    # Saving effort in Conductor writes conductor_effort, never overwriting regular effort.
    monkeypatch.setattr(
        "pcode.controller.effort_setting",
        lambda model, resolved=None: "antigravity_effort",
    )
    monkeypatch.setattr(
        "pcode.preferences.effort_setting",
        lambda model, resolved=None: "antigravity_effort",
    )
    controller.effort("high")
    prefs_after = load_preferences()
    assert prefs_after["effort"] == "low"
    assert prefs_after["conductor_effort"] == "high"
    assert controller.effort_for("antigravity:gemini-4-neon") == "high"


@pytest.mark.anyio
async def test_list_hosts_excludes_conductor_host(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    import os

    monkeypatch.setenv("PCODE_HOST_DIR", str(tmp_path))
    write_entry(
        HostEntry(
            id="aaaa1111",
            pid=os.getpid(),
            model="test",
            workspace="/tmp/proj-a",
            session_id="sess-a",
            state="idle",
            conductor=False,
        ),
        tmp_path,
    )
    write_entry(
        HostEntry(
            id="bbbb2222",
            pid=os.getpid(),
            model="test",
            workspace="/tmp/conductor",
            session_id="sess-cond",
            state="idle",
            conductor=True,
        ),
        tmp_path,
    )

    ui = ExtensionUI()
    loaded = load_conductor_extensions(tmp_path, ui, session_dir=tmp_path)
    list_hosts_fn = None
    for cap in loaded.capabilities:
        ts = cap.get_toolset()
        if ts is not None and hasattr(ts, "tools") and "list_hosts" in ts.tools:
            list_hosts_fn = ts.tools["list_hosts"].function
            break
    assert list_hosts_fn is not None

    ctx = SimpleNamespace(conversation_id="other-session", agent=SimpleNamespace(name="pcode"))
    result = await list_hosts_fn(ctx)
    host_ids = [h["host_id"] for h in result["hosts"]]
    assert "aaaa1111" in host_ids
    assert "bbbb2222" not in host_ids


def test_app_spawn_conductor_uses_conductor_model_and_skips_worktree(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    import tempfile

    from pcode import app_spawn

    with tempfile.TemporaryDirectory(dir="/tmp", prefix="pcode-h-") as short_hosts:
        monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path / "cfg"))
        monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path / "state"))
        monkeypatch.setenv("PCODE_HOST_DIR", short_hosts)
        save_preferences(
            model="anthropic:claude-sonnet-4-6",
            conductor_model="antigravity:gemini-4-neon",
        )

        captured: dict = {}

        def fake_spawn_host(**kwargs):
            captured.update(kwargs)
            return ("abcd1234", SimpleNamespace(pid=4242), tmp_path / "abcd1234.log")

        monkeypatch.setattr("pcode.remote.spawn_host", fake_spawn_host)

        args = argparse.Namespace(
            spawn_only="ask",
            workspace=None,
            resume=None,
            fork=False,
            fork_turn=None,
            session_dir=None,
            no_save=False,
            worktree=None,
            no_worktree=False,
            sandbox=False,
            no_sandbox=False,
            model=None,
            task=None,
            conductor=True,
        )
        out = app_spawn.spawn_for_app(args)
        assert out["id"] == "abcd1234"
        assert captured["conductor"] is True
        assert captured["model"] == "antigravity:gemini-4-neon"
        assert captured["no_worktree"] is True
        assert captured["sandbox"] is False


def test_format_conductor_context_empty() -> None:
    assert _format_conductor_context(None) == ""
    assert _format_conductor_context({}) == ""


def test_app_spawn_conductor_applies_selected_profile(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    import tempfile

    from pcode import app_spawn

    with tempfile.TemporaryDirectory(dir="/tmp", prefix="pcode-h-") as short_hosts:
        monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path / "cfg"))
        monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path / "state"))
        monkeypatch.setenv("PCODE_HOST_DIR", short_hosts)
        save_preferences(conductor_profile="work-profile-id", model="antigravity:gemini-4-neon")

        applied_profiles: list[str | None] = []

        def fake_apply_profile_env(workspace=None, *, profile_id=None, **kwargs):
            applied_profiles.append(profile_id)

        monkeypatch.setattr("pcode.profiles.apply_profile_env", fake_apply_profile_env)
        monkeypatch.setattr(
            "pcode.remote.spawn_host",
            lambda **kwargs: ("beef1234", SimpleNamespace(pid=4243), tmp_path / "beef1234.log"),
        )

        args = argparse.Namespace(
            spawn_only="ask",
            workspace=None,
            resume=None,
            fork=False,
            fork_turn=None,
            session_dir=None,
            no_save=False,
            worktree=None,
            no_worktree=False,
            sandbox=False,
            no_sandbox=False,
            model=None,
            task=None,
            conductor=True,
        )
        out = app_spawn.spawn_for_app(args)
        assert out["id"] == "beef1234"
        assert applied_profiles == ["work-profile-id"]


def test_host_client_set_conductor_context_and_isolation(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    import os

    from pcode.extensions.conductor import _find_running
    from pcode.host import SessionHost, _Client
    from pcode.host_protocol import list_hosts as proto_list_hosts

    monkeypatch.setenv("PCODE_HOST_DIR", str(tmp_path))
    cond_entry = HostEntry(
        id="cccc3333",
        pid=os.getpid(),
        model="test",
        workspace=str(tmp_path / "conductor"),
        session_id="sess-cond-3",
        state="idle",
        conductor=True,
    )
    write_entry(cond_entry, tmp_path)

    # Hidden from default list_hosts and _find_running, visible with include_conductor=True.
    assert [e.id for e in proto_list_hosts(tmp_path)] == []
    assert [e.id for e in proto_list_hosts(tmp_path, include_conductor=True)] == ["cccc3333"]
    assert _find_running("cccc3333", tmp_path) is None

    host = SessionHost(cond_entry, directory=tmp_path)
    client = _Client(host, 1)
    # Ignored when conductor_mode is False.
    client.set_conductor_context({"scope": "project", "project_name": "pcode"})
    assert host.controller.conductor_context is None

    # Forwarded when conductor_mode is True.
    host.controller.conductor_mode = True
    client.set_conductor_context({"scope": "project", "project_name": "pcode"})
    assert host.controller.conductor_context == {"scope": "project", "project_name": "pcode"}

    # start_mcp_defaults is a no-op in conductor_mode.
    host.controller.mcp_defaults_requested = True
    host.controller.start_mcp_defaults()
    assert host.controller.mcp_defaults_requested is False


def test_app_spawn_conductor_recovers_from_deleted_saved_session(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    import tempfile

    from pcode import app_spawn

    with tempfile.TemporaryDirectory(dir="/tmp", prefix="pcode-h-") as short_hosts:
        monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path / "cfg"))
        monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path / "state"))
        monkeypatch.setenv("PCODE_HOST_DIR", short_hosts)
        save_preferences(model="antigravity:gemini-4-neon")

        captured: dict = {}

        def fake_spawn_host(**kwargs):
            captured.update(kwargs)
            return ("cafe1234", SimpleNamespace(pid=4244), tmp_path / "cafe1234.log")

        monkeypatch.setattr("pcode.remote.spawn_host", fake_spawn_host)

        args = argparse.Namespace(
            spawn_only="ask",
            workspace=None,
            resume="deleted-session-id-does-not-exist",
            fork=False,
            fork_turn=None,
            session_dir=tmp_path / "sessions",
            no_save=False,
            worktree=None,
            no_worktree=False,
            sandbox=False,
            no_sandbox=False,
            model=None,
            task=None,
            conductor=True,
        )
        out = app_spawn.spawn_for_app(args)
        assert out["id"] == "cafe1234"
        assert captured["resume"] is None
        assert captured["conductor"] is True


@pytest.mark.anyio
async def test_conductor_context_skipped_and_mutations_refused_during_aside() -> None:
    from pydantic_ai.exceptions import ToolFailed

    from pcode.antigravity_tools import BRIDGED_CAPABILITIES, WORKER_EXCLUDED_TOOLS
    from pcode.aside_guard import REFUSED_TOOLS, AsideGuard

    assert WorkspaceControlCapability.bridge_to_acp is True
    assert "conductor_workspace" in BRIDGED_CAPABILITIES
    assert PARENT_ONLY_TOOLS <= WORKER_EXCLUDED_TOOLS
    assert PARENT_ONLY_TOOLS <= REFUSED_TOOLS

    state = {"scope": "project", "project_name": "pcode", "unread_count": 2}
    cap = WorkspaceControlCapability(context_provider=lambda: state)
    msg = ModelRequest(parts=[UserPromptPart(content="Side question")])
    ctx = SimpleNamespace(
        run_id="aside-1",
        agent=SimpleNamespace(name="pcode-conductor"),
        capabilities={"aside": AsideGuard(), "conductor_workspace": cap},
        messages=[msg],
    )
    req = SimpleNamespace(messages=[msg])
    out = await cap.before_model_request(ctx, req)
    assert len(out.messages[0].parts) == 1
    assert "<conductor-context>" not in str(out.messages[0].parts[0].content)

    guard = AsideGuard()

    async def allow(args):
        return {"allowed": args}

    for mutating in sorted(PARENT_ONLY_TOOLS):
        with pytest.raises(ToolFailed):
            await guard.wrap_tool_execute(
                ctx,
                call=SimpleNamespace(tool_name=mutating),
                tool_def=None,
                args={},
                handler=allow,
            )

    for readonly in ("list_workspace_sessions", "get_workspace_context", "list_tasks"):
        res = await guard.wrap_tool_execute(
            ctx,
            call=SimpleNamespace(tool_name=readonly),
            tool_def=None,
            args={"project": "pcode"},
            handler=allow,
        )
        assert res == {"allowed": {"project": "pcode"}}


@pytest.mark.anyio
async def test_conductor_context_post_cancel_and_provider_continuation() -> None:
    from pcode.antigravity import PROVIDER_CONTINUATION_PROMPT
    from pcode.live import CANCELLED_MARKER, UNANSWERED_MARKER

    state = {"scope": "project", "project_name": "alpha", "unread_count": 1}
    cap = WorkspaceControlCapability(context_provider=lambda: state)

    # 1. Post-cancel merged request with prior <conductor-context> gets fresh context after marker.
    state = {"scope": "project", "project_name": "beta", "unread_count": 4}
    msg_after_cancel = ModelRequest(
        parts=[
            UserPromptPart(content="Old question"),
            UserPromptPart(
                content="<conductor-context>\nActive scope: project alpha\n</conductor-context>"
            ),
            UserPromptPart(content=CANCELLED_MARKER),
            UserPromptPart(content="New question"),
        ]
    )
    ctx1 = SimpleNamespace(
        run_id="run-after-cancel",
        agent=SimpleNamespace(name="pcode-conductor"),
        messages=[msg_after_cancel],
    )
    await cap.before_model_request(ctx1, SimpleNamespace(messages=[msg_after_cancel]))
    assert len(msg_after_cancel.parts) == 5
    assert "Active scope: project beta" in str(msg_after_cancel.parts[-1].content)

    # 2. Post-failure merged request after a ToolReturnPart also gets fresh context after marker.
    msg_after_tool_fail = ModelRequest(
        parts=[
            ToolReturnPart(tool_name="list_tasks", content="{}", tool_call_id="t1"),
            UserPromptPart(content=UNANSWERED_MARKER),
            UserPromptPart(content="Retry summary"),
        ]
    )
    ctx2 = SimpleNamespace(
        run_id="run-after-fail",
        agent=SimpleNamespace(name="pcode-conductor"),
        messages=[msg_after_tool_fail],
    )
    await cap.before_model_request(ctx2, SimpleNamespace(messages=[msg_after_tool_fail]))
    assert len(msg_after_tool_fail.parts) == 4
    assert "<conductor-context>" in str(msg_after_tool_fail.parts[-1].content)

    # 3. Antigravity synthetic provider_continuation turn stays single-part untouched.
    cont_msg = ModelRequest(parts=[UserPromptPart(content=PROVIDER_CONTINUATION_PROMPT)])
    ctx3 = SimpleNamespace(
        run_id="run-continuation",
        agent=SimpleNamespace(name="pcode-conductor"),
        messages=[cont_msg],
    )
    await cap.before_model_request(ctx3, SimpleNamespace(messages=[cont_msg]))
    assert len(cont_msg.parts) == 1
    assert cont_msg.parts[0].content == PROVIDER_CONTINUATION_PROMPT


def test_conductor_state_dir_isolates_non_default_profiles(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    from pcode.conductor_tools import conductor_state_dir
    from pcode.profiles import DEFAULT_PROFILE_ID

    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path))
    base = tmp_path / "pcode" / "conductor"

    assert conductor_state_dir() == base
    assert conductor_state_dir(DEFAULT_PROFILE_ID) == base
    assert conductor_state_dir(DEFAULT_PROFILE_ID.lower()) == base

    work_id = "11111111-2222-3333-4444-555555555555"
    work_dir = conductor_state_dir(work_id)
    assert work_dir == base / "profiles" / work_id
    assert work_dir.is_dir()

    # Path traversal strings fall back safely to the base conductor dir.
    assert conductor_state_dir("../escape") == base


def test_app_spawn_conductor_uses_profile_dir_and_blocks_cross_profile_resume(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    import tempfile

    from pcode import app_spawn
    from pcode.conductor_tools import conductor_state_dir
    from pcode.sessions import SavedSession

    with tempfile.TemporaryDirectory(dir="/tmp", prefix="pcode-h-") as short_hosts:
        monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path / "cfg"))
        monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path / "state"))
        monkeypatch.setenv("PCODE_HOST_DIR", short_hosts)
        work_id = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
        save_preferences(conductor_profile=work_id, model="antigravity:gemini-4-neon")

        # Create a saved session belonging to the Default profile's Conductor directory.
        sessions_root = tmp_path / "sessions"
        default_ws = conductor_state_dir().resolve()
        saved = SavedSession.create("antigravity:gemini-4-neon", default_ws, root=sessions_root)
        default_sess_id = saved.info.id
        saved.close()

        monkeypatch.setattr(
            "pcode.profiles.apply_profile_env",
            lambda workspace=None, *, profile_id=None, **kwargs: SimpleNamespace(
                profile=SimpleNamespace(id=profile_id)
            ),
        )
        captured: dict = {}

        def fake_spawn_host(**kwargs):
            captured.update(kwargs)
            return ("dead1234", SimpleNamespace(pid=4245), tmp_path / "dead1234.log")

        monkeypatch.setattr("pcode.remote.spawn_host", fake_spawn_host)

        args = argparse.Namespace(
            spawn_only="ask",
            workspace=None,
            resume=default_sess_id,
            fork=False,
            fork_turn=None,
            session_dir=sessions_root,
            no_save=False,
            worktree=None,
            no_worktree=False,
            sandbox=False,
            no_sandbox=False,
            model=None,
            task=None,
            conductor=True,
        )
        out = app_spawn.spawn_for_app(args)
        assert out["id"] == "dead1234"
        assert captured["workspace"] == conductor_state_dir(work_id).resolve()
        # Must NOT resume the Default profile's Conductor session when spawning for Work.
        assert captured["resume"] is None


def test_format_conductor_context_includes_profile_name() -> None:
    rendered = _format_conductor_context(
        {
            "profile_name": "Work",
            "scope": "project",
            "project_name": "api",
            "project_path": "/tmp/work/api",
        }
    )
    assert "Profile: Work" in rendered
    assert "Active scope: project api (/tmp/work/api)" in rendered


@pytest.mark.anyio
async def test_conductor_resume_rejects_other_profile_conductor_session(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    from pcode.conductor_tools import conductor_state_dir
    from pcode.sessions import SavedSession

    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path / "state"))
    default_ws = conductor_state_dir().resolve()
    work_ws = conductor_state_dir("11111111-2222-3333-4444-555555555555").resolve()

    sessions_root = tmp_path / "sessions"
    saved = SavedSession.create("test", default_ws, root=sessions_root)
    sess_id = saved.info.id
    saved.close()

    controller = SessionController(_DummyView(), Activity())
    controller.workspace = work_ws
    controller.session_dir = sessions_root
    controller.conductor_mode = True
    with pytest.raises(ValueError, match="for this profile"):
        await controller.resume_session(sess_id)


def test_conductor_reset_skips_mcp_note_so_empty_state_returns() -> None:
    resets: list[str] = []

    class _ResetView(_DummyView):
        def conversation_reset(self, title: str) -> None:
            resets.append(title)

    view = _ResetView()
    controller = SessionController(view, Activity())
    controller.conductor_mode = True
    controller.runtime = SimpleNamespace(reset=lambda: None, session=None, agent=None)

    controller.new("")
    assert resets == ["New conversation"]
    assert view.notes == []
    assert controller.mcp_defaults_requested is False


def test_app_spawn_conductor_never_kills_running_coding_host(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    import os
    import tempfile

    from pcode import app_spawn
    from pcode.conductor_tools import conductor_state_dir
    from pcode.sessions import SavedSession

    with tempfile.TemporaryDirectory(dir="/tmp", prefix="pcode-h-") as short_hosts:
        monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path / "cfg"))
        monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path / "state"))
        monkeypatch.setenv("PCODE_HOST_DIR", short_hosts)
        work_id = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
        save_preferences(conductor_profile=work_id, model="antigravity:gemini-4-neon")

        coding_ws = tmp_path / "repo"
        coding_ws.mkdir()
        sessions_root = tmp_path / "sessions"
        saved = SavedSession.create("antigravity:gemini-4-neon", coding_ws, root=sessions_root)
        coding_sid = saved.info.id
        saved.close()

        # Simulate a live coding host for that session ID (conductor=False, profile_id="").
        write_entry(
            HostEntry(
                id="12345678",
                pid=os.getpid(),
                model="antigravity:gemini-4-neon",
                workspace=str(coding_ws.resolve()),
                session_id=coding_sid,
                state="idle",
                conductor=False,
                profile_id="",
            ),
            Path(short_hosts),
        )

        stopped: list[str] = []

        async def fake_stop_entry(entry, **_kwargs):
            stopped.append(entry.id)
            return True

        monkeypatch.setattr("pcode.remote.stop_entry", fake_stop_entry)
        monkeypatch.setattr(
            "pcode.profiles.apply_profile_env",
            lambda workspace=None, *, profile_id=None, **kwargs: SimpleNamespace(
                profile=SimpleNamespace(id=profile_id)
            ),
        )
        captured: dict = {}
        monkeypatch.setattr(
            "pcode.remote.spawn_host",
            lambda **kwargs: (
                captured.update(kwargs)
                or ("cafe9999", SimpleNamespace(pid=4246), tmp_path / "cafe9999.log")
            ),
        )

        args = argparse.Namespace(
            spawn_only="ask",
            workspace=None,
            resume=coding_sid,
            fork=False,
            fork_turn=None,
            session_dir=sessions_root,
            no_save=False,
            worktree=None,
            no_worktree=False,
            sandbox=False,
            no_sandbox=False,
            model=None,
            task=None,
            conductor=True,
        )
        out = app_spawn.spawn_for_app(args)
        assert out["id"] == "cafe9999"
        assert stopped == []
        assert captured["resume"] is None
        assert captured["workspace"] == conductor_state_dir(work_id).resolve()


def test_fallback_sessions_and_tasks_filter_by_active_conductor_profile(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    import os

    from pydantic_ai.exceptions import ToolFailed

    from pcode.conductor_tools import _fallback_sessions, _fallback_tasks
    from pcode.profiles import Profile, ProfilesConfig, save_profiles

    cfg_dir = tmp_path / "cfg"
    hosts_dir = tmp_path / "hosts"
    sessions_dir = tmp_path / "sessions"
    personal_repo = tmp_path / "personal" / "repo-a"
    work_repo = tmp_path / "work" / "repo-b"
    for d in (cfg_dir, hosts_dir, sessions_dir, personal_repo, work_repo):
        d.mkdir(parents=True, exist_ok=True)

    monkeypatch.setenv("PCODE_CONFIG_DIR", str(cfg_dir))
    monkeypatch.setenv("PCODE_HOST_DIR", str(hosts_dir))
    monkeypatch.setenv("PCODE_SESSION_DIR", str(sessions_dir))

    work_id = "11111111-2222-3333-4444-555555555555"
    save_profiles(
        ProfilesConfig(
            profiles=[
                Profile(id=work_id, name="Work", directories=[str((tmp_path / "work").resolve())])
            ]
        )
    )
    monkeypatch.setenv("PCODE_PROFILE_ID", work_id)

    write_entry(
        HostEntry(
            id="aaaa1111",
            pid=os.getpid(),
            model="test",
            workspace=str(personal_repo.resolve()),
            session_id="sess-personal",
            state="idle",
        ),
        hosts_dir,
    )
    write_entry(
        HostEntry(
            id="bbbb2222",
            pid=os.getpid(),
            model="test",
            workspace=str(work_repo.resolve()),
            session_id="sess-work",
            state="idle",
        ),
        hosts_dir,
    )

    sessions = _fallback_sessions()
    assert [s["session_id"] for s in sessions["sessions"]] == ["sess-work"]

    with pytest.raises(ToolFailed, match="different profile"):
        _fallback_tasks(str(personal_repo))
    work_tasks = _fallback_tasks(str(work_repo))
    assert work_tasks["ok"] is True
