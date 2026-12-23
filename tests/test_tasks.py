"""Tests for the local one-file-per-task store, shared fixtures, and `pcode task` CLI."""

from __future__ import annotations

import json
import os
import subprocess
from pathlib import Path

import pytest

from pcode.tasks import (
    TaskClaimedError,
    TaskError,
    TaskNotFoundError,
    TaskStore,
    format_task,
    main,
    parse_task,
    project_key,
)

FIXTURE = json.loads((Path(__file__).parent / "data" / "task_cases.json").read_text("utf-8"))


@pytest.mark.parametrize("case", FIXTURE["project_keys"], ids=lambda c: c["path"])
def test_shared_project_key_fixtures(case):
    assert project_key(case["path"]) == case["key"]


@pytest.mark.parametrize("case", FIXTURE["parse_cases"], ids=lambda c: c["name"])
def test_shared_parse_and_format_fixtures(case):
    task = parse_task(case["markdown"], fallback_id=case["fallback_id"])
    expected = case["expected"]
    assert task.id == expected["id"]
    assert task.title == expected["title"]
    assert task.body == expected["body"]
    assert "ready" not in dict(task.extra)
    assert task.done is expected["done"]
    assert task.created_at == expected["created_at"]
    assert task.updated_at == expected["updated_at"]
    assert list(task.blocked_by) == expected["blocked_by"]
    assert task.discovered_from == expected["discovered_from"]
    assert task.session_id == expected["session_id"]
    assert format_task(task) == case["canonical"]
    # Round-trip must be completely idempotent.
    assert format_task(parse_task(format_task(task))) == case["canonical"]


@pytest.mark.parametrize("case", FIXTURE["invalid_cases"], ids=lambda c: c["name"])
def test_shared_invalid_fixtures(case):
    with pytest.raises(TaskError):
        parse_task(case["markdown"])


def test_store_crud_and_prefix_lookup(tmp_path):
    project = tmp_path / "repo"
    project.mkdir()
    root = tmp_path / "state"
    store = TaskStore(project, root=root)

    t1 = store.create("First card", body="Details here")
    t2 = store.create("Second card", blocked_by=[t1.id])

    assert [t.id for t in store.list()] == sorted([t1.id, t2.id], reverse=True) or set(
        t.id for t in store.list()
    ) == {t1.id, t2.id}
    assert store.get(t1.id[:4]).id == t1.id
    assert [b.id for b in store.active_blockers(t2)] == [t1.id]

    t1_done = store.update(t1.id, done=True)
    assert t1_done.done is True
    assert store.active_blockers(t2) == []
    assert [t.id for t in store.list(include_done=False)] == [t2.id]

    deleted = store.delete(t2.id)
    assert deleted.id == t2.id
    with pytest.raises(TaskNotFoundError):
        store.get(t2.id)


def test_store_shares_across_git_worktrees(tmp_path):
    main_repo = tmp_path / "main-repo"
    main_repo.mkdir()
    subprocess.run(["git", "init", "-b", "main", str(main_repo)], check=True, capture_output=True)
    subprocess.run(
        ["git", "-C", str(main_repo), "config", "user.email", "test@example.com"],
        check=True,
    )
    subprocess.run(
        ["git", "-C", str(main_repo), "config", "user.name", "Test"],
        check=True,
    )
    (main_repo / "README.md").write_text("hi\n", encoding="utf-8")
    subprocess.run(["git", "-C", str(main_repo), "add", "README.md"], check=True)
    subprocess.run(
        ["git", "-C", str(main_repo), "commit", "-m", "init"], check=True, capture_output=True
    )

    wt = tmp_path / "linked-wt"
    subprocess.run(
        ["git", "-C", str(main_repo), "worktree", "add", "-b", "feat", str(wt)],
        check=True,
        capture_output=True,
    )

    root = tmp_path / "tasks"
    main_store = TaskStore(main_repo, root=root)
    wt_store = TaskStore(wt, root=root)

    assert main_store.directory == wt_store.directory
    created = wt_store.create("Filed from worktree", discovered_from="sess1234")
    assert [t.id for t in main_store.list()] == [created.id]


def test_claim_prevents_race_and_evicts_stale_pid(tmp_path):
    project = tmp_path / "repo"
    project.mkdir()
    store = TaskStore(project, root=tmp_path / "tasks")
    task = store.create("Race card")

    claimed = store.claim(task.id, owner_pid=os.getpid())
    assert claimed.id == task.id
    with pytest.raises(TaskClaimedError):
        store.claim(task.id, owner_pid=os.getpid())

    # Stale claim from a dead PID is reclaimed cleanly.
    store.update_claim(task.id, owner_pid=999_999)
    reclaimed = store.claim(task.id, owner_pid=os.getpid())
    assert reclaimed.id == task.id

    bound = store.bind_session(task.id, "abcd1234")
    assert bound.session_id == "abcd1234"
    assert not store._claim_path(task.id).exists()
    with pytest.raises(TaskClaimedError):
        store.claim(task.id)

    finished = store.mark_done_for_session("abcd1234")
    assert [t.id for t in finished] == [task.id]
    assert store.get(task.id).done is True


def test_cli_lifecycle(tmp_path, monkeypatch, capsys):
    project = tmp_path / "proj"
    project.mkdir()
    monkeypatch.setenv("PCODE_TASK_DIR", str(tmp_path / "tasks"))

    assert main(["add", "Fix", "flaky", "test", "-C", str(project), "--json"]) == 0
    created = json.loads(capsys.readouterr().out)
    tid = created["id"]
    assert created["title"] == "Fix flaky test"
    assert "ready" not in created

    assert main(["list", "-C", str(project), "--backlog", "--json"]) == 0
    listed = json.loads(capsys.readouterr().out)
    assert [t["id"] for t in listed] == [tid]

    assert main(["edit", tid, "--body", "Reproduce with -k resize", "-C", str(project)]) == 0
    capsys.readouterr()

    assert main(["show", tid, "-C", str(project)]) == 0
    shown = capsys.readouterr().out
    assert "Reproduce with -k resize" in shown

    assert main(["done", tid, "-C", str(project)]) == 0
    capsys.readouterr()
    assert main(["list", "-C", str(project)]) == 0
    assert "No tasks." in capsys.readouterr().out
    assert main(["list", "--all", "-C", str(project)]) == 0
    assert "[done]" in capsys.readouterr().out

    assert main(["delete", tid, "-C", str(project)]) == 0
    assert "Deleted" in capsys.readouterr().out


def test_tasks_extension_files_to_backlog_with_discovered_from(tmp_path, monkeypatch):
    import asyncio
    from types import SimpleNamespace

    from pcode.ext import ExtensionAPI
    from pcode.extensions import tasks as tasks_ext

    project = tmp_path / "proj"
    project.mkdir()
    monkeypatch.setenv("PCODE_TASK_DIR", str(tmp_path / "tasks"))

    api = ExtensionAPI("tasks", project, SimpleNamespace())
    tasks_ext.setup(api)
    caps = api.capabilities()
    assert len(caps) == 1
    cap = getattr(caps[0], "wrapped", caps[0])
    tool = cap.tools[0]
    assert tool.name == "task_create"

    ctx = SimpleNamespace(conversation_id="sess9876543210")
    result = asyncio.run(
        tool.function(
            ctx,
            title="Investigate race condition",
            body="Saw intermittent failure in resize loop.",
            blocked_by=["abc12345"],
        )
    )
    assert result["column"] == "backlog"
    assert result["discovered_from"] == "sess9876543210"
    assert result["blocked_by"] == ["abc12345"]

    store = TaskStore(project)
    saved = store.get(result["id"])
    assert saved.done is False
    assert saved.discovered_from == "sess9876543210"
    assert saved.body == "Saw intermittent failure in resize loop."


def test_app_spawn_claims_task_and_respects_trust_order(tmp_path, monkeypatch):
    import tempfile
    from types import SimpleNamespace

    import pcode.app_spawn as app_spawn
    import pcode.remote as remote

    project = tmp_path / "proj"
    project.mkdir()
    monkeypatch.setenv("PCODE_TASK_DIR", str(tmp_path / "tasks"))
    with tempfile.TemporaryDirectory(dir="/tmp") as short_hosts:
        monkeypatch.setenv("PCODE_HOST_DIR", short_hosts)
        store = TaskStore(project)
        task = store.create("Build kanban")

        # Untrusted project code must return trust prompt WITHOUT leaving a claim behind.
        (project / ".pcode" / "extensions").mkdir(parents=True)
        (project / ".pcode" / "extensions" / "custom.py").write_text("def setup(p): pass\n")
        args = SimpleNamespace(
            spawn_only="ask",
            workspace=project,
            resume=None,
            fork=False,
            fork_turn=None,
            fork_keep_turn=False,
            session_dir=None,
            model="preview",
            no_save=False,
            worktree=None,
            no_worktree=False,
            sandbox=False,
            no_sandbox=False,
            task=task.id,
        )
        trust_reply = app_spawn.spawn_for_app(args)
        assert "trust" in trust_reply
        assert not store._claim_path(task.id).exists()

        # Once skipped/trusted, spawn claims the task and forwards task_id to spawn_host.
        spawned_calls = []

        def fake_spawn_host(**kwargs):
            spawned_calls.append(kwargs)
            proc = SimpleNamespace(pid=os.getpid())
            return ("abcd1234", proc, tmp_path / "abcd1234.log")

        monkeypatch.setattr(remote, "spawn_host", fake_spawn_host)
        args.spawn_only = "skip"
        reply = app_spawn.spawn_for_app(args)
        assert reply["id"] == "abcd1234"
        assert len(spawned_calls) == 1
        assert spawned_calls[0]["task_id"] == task.id
        assert store._claim_path(task.id).exists()

        # Second concurrent starter fails cleanly because the claim is held by a live PID.
        with pytest.raises(TaskClaimedError):
            app_spawn.spawn_for_app(args)


def test_task_model_field_round_trips_and_seeds_spawn(tmp_path, monkeypatch):
    import dataclasses
    import tempfile
    from types import SimpleNamespace

    import pcode.app_spawn as app_spawn
    import pcode.remote as remote

    project = tmp_path / "proj"
    project.mkdir()
    monkeypatch.setenv("PCODE_TASK_DIR", str(tmp_path / "tasks"))
    with tempfile.TemporaryDirectory(dir="/tmp") as short_hosts:
        monkeypatch.setenv("PCODE_HOST_DIR", short_hosts)
        store = TaskStore(project)
        plain = store.create("No model")
        assert plain.model == ""
        task = store.save(
            dataclasses.replace(
                store.create("Pick a model"), extra=(("model", "anthropic:claude-x"),)
            )
        )
        assert store.get(task.id).model == "anthropic:claude-x"
        assert "model: anthropic:claude-x" in store.task_path(task.id).read_text()

        spawned = []

        def fake_spawn_host(**kwargs):
            spawned.append(kwargs)
            return ("abcd1234", SimpleNamespace(pid=os.getpid()), tmp_path / "h.log")

        monkeypatch.setattr(remote, "spawn_host", fake_spawn_host)
        base = dict(
            spawn_only="skip",
            workspace=project,
            resume=None,
            fork=False,
            fork_turn=None,
            fork_keep_turn=False,
            session_dir=None,
            no_save=False,
            worktree=None,
            no_worktree=True,
            sandbox=False,
            no_sandbox=False,
        )
        app_spawn.spawn_for_app(SimpleNamespace(**base, model=None, task=task.id))
        assert spawned[-1]["model"] == "anthropic:claude-x"

        # An explicit --model beats the task's.
        store.release_claim(task.id)
        app_spawn.spawn_for_app(SimpleNamespace(**base, model="preview", task=task.id))
        assert spawned[-1]["model"] == "preview"


def test_task_effort_field_reads_only_known_levels(tmp_path, monkeypatch):
    import dataclasses

    monkeypatch.setenv("PCODE_TASK_DIR", str(tmp_path / "tasks"))
    store = TaskStore(tmp_path)
    task = store.create("Effort")
    assert task.effort == ""
    saved = store.save(dataclasses.replace(task, extra=(("effort", "High"),)))
    assert store.get(saved.id).effort == "high"
    assert dataclasses.replace(task, extra=(("effort", "turbo"),)).effort == ""


def test_cli_task_model_beats_saved_default(tmp_path, monkeypatch):
    import dataclasses
    from unittest.mock import patch

    from pcode import app as pcode_app

    project = tmp_path / "proj"
    project.mkdir()
    monkeypatch.setenv("PCODE_TASK_DIR", str(tmp_path / "tasks"))
    store = TaskStore(project)
    plain = store.create("Default model")
    picked = store.save(
        dataclasses.replace(store.create("Own model"), extra=(("model", "anthropic:claude-x"),))
    )
    monkeypatch.setattr(pcode_app, "load_preferences", lambda **_: {"model": "saved:default"})
    monkeypatch.setattr("sys.stdin.isatty", lambda: True)
    monkeypatch.setattr("sys.stdout.isatty", lambda: True)

    def launch(task_id):
        monkeypatch.setattr(
            "sys.argv",
            ["pcode", "--no-host", "-C", str(project), "--no-worktree", "--task", task_id],
        )
        with patch("pcode.app.PreviewApp") as preview_app:
            preview_app.return_value.hosted = False
            preview_app.return_value.moved_to_host = False
            pcode_app.main()
        return preview_app.call_args.kwargs["model"]

    assert launch(picked.id) == "anthropic:claude-x"
    assert launch(plain.id) == "saved:default"


def test_todo_command_adds_to_backlog(tmp_path, monkeypatch):
    from pcode.app import PreviewApp

    project = tmp_path / "proj"
    project.mkdir()
    monkeypatch.setenv("PCODE_TASK_DIR", str(tmp_path / "tasks"))

    app = PreviewApp(workspace=project)
    app.todo("Add quick-add hotkey")

    tasks = TaskStore(project).list()
    assert len(tasks) == 1
    assert tasks[0].title == "Add quick-add hotkey"
    assert app.next_step is None

    app.todo("")
    assert app.next_step.func == app.session_pickers.browse_todos


def test_controller_binds_task_on_session_create_and_marks_done(tmp_path, monkeypatch):
    from pcode.controller import SessionController
    from pcode.runtime import PreviewRuntime
    from pcode.ui import Activity

    project = tmp_path / "proj"
    project.mkdir()
    sessions_dir = tmp_path / "sessions"
    monkeypatch.setenv("PCODE_TASK_DIR", str(tmp_path / "tasks"))

    store = TaskStore(project)
    task = store.create("Ship it")
    store.claim(task.id)

    class DummyView:
        def __getattr__(self, name):
            return lambda *a, **kw: None

    controller = SessionController(DummyView(), Activity(), PreviewRuntime())
    controller.workspace = project
    controller.session_dir = sessions_dir
    controller.model = "anthropic:claude-sonnet-4-5"
    controller.task_id = task.id

    saved = controller._create_session()
    try:
        assert controller.task_id is None
        bound = store.get(task.id)
        assert bound.session_id == saved.info.id
        assert not store._claim_path(task.id).exists()

        # Simulate worktree finish marking the task done.
        controller.runtime.session = saved
        controller._mark_session_tasks_done(project)
        assert store.get(task.id).done is True
    finally:
        saved.close()


def test_blocked_by_rejects_frontmatter_injection(tmp_path):
    project = tmp_path / "proj"
    project.mkdir()
    store = TaskStore(project, root=tmp_path / "tasks")

    with pytest.raises(TaskError):
        store.create("Card", blocked_by=["a1b2c3d4\nready: true"])
    with pytest.raises(TaskError):
        store.create("Card", blocked_by=["../escape"])


def test_empty_claim_not_evicted_early_and_update_claim_does_not_recreate(tmp_path):
    project = tmp_path / "proj"
    project.mkdir()
    store = TaskStore(project, root=tmp_path / "tasks")
    task = store.create("Atomic card")

    # Fresh empty claim file must NOT be evicted before STALE_CLAIM_SECONDS.
    claim_path = store._claim_path(task.id)
    claim_path.parent.mkdir(parents=True, exist_ok=True)
    claim_path.write_text("", encoding="utf-8")
    with pytest.raises(TaskClaimedError):
        store.claim(task.id)
    claim_path.unlink()

    # Claim, bind (which removes claim), then late update_claim must NOT recreate it.
    store.claim(task.id)
    store.bind_session(task.id, "sess1234")
    assert not claim_path.exists()
    store.update_claim(task.id, owner_pid=os.getpid(), host_id="abcd1234")
    assert not claim_path.exists()


def test_crlf_title_collapses_to_single_space(tmp_path):
    project = tmp_path / "proj"
    project.mkdir()
    store = TaskStore(project, root=tmp_path / "tasks")
    task = store.create("Line one\r\nLine two")
    assert task.title == "Line one Line two"


def test_tasks_extension_lists_updates_moves_and_deletes(tmp_path, monkeypatch):
    import asyncio
    from types import SimpleNamespace

    from pydantic_ai import ModelRetry
    from pydantic_ai.exceptions import ToolFailed
    from pydantic_ai.tools import ToolDefinition

    from pcode.aside_guard import AsideGuard
    from pcode.ext import ExtensionAPI
    from pcode.extensions import tasks as tasks_ext

    project = tmp_path / "proj"
    project.mkdir()
    monkeypatch.setenv("PCODE_TASK_DIR", str(tmp_path / "tasks"))

    api = ExtensionAPI("tasks", project, SimpleNamespace())
    tasks_ext.setup(api)
    assert api.bridge_to_acp is True
    cap = getattr(api.capabilities()[0], "wrapped", api.capabilities()[0])
    tools = {tool.name: tool.function for tool in cap.tools}
    assert set(tools) == {"task_create", "task_list", "task_update", "task_delete"}

    ctx = SimpleNamespace(conversation_id="sess9876543210.btw-abcdef12")
    t1 = asyncio.run(tools["task_create"](ctx, title="Fix parser", body="Line one\nLine two"))
    # blocked_by resolves unique prefixes to the full task ID.
    t2 = asyncio.run(
        tools["task_create"](
            ctx, title="Follow up", body="Depends on parser", blocked_by=[t1["id"][:4]]
        )
    )
    assert t2["blocked_by"] == [t1["id"]]

    # List open tasks returns body_preview by default and tracks active_blockers.
    listed = asyncio.run(tools["task_list"](ctx))
    assert listed["count"] == 2
    by_id = {item["id"]: item for item in listed["tasks"]}
    assert by_id[t1["id"]]["column"] == "backlog"
    assert by_id[t1["id"]]["body_preview"] == "Line one"
    assert "body" not in by_id[t1["id"]]
    assert by_id[t2["id"]]["active_blockers"] == [t1["id"]]

    # Inspect one task by unique prefix returns full body.
    one = asyncio.run(tools["task_list"](ctx, id=t1["id"][:4]))
    assert one["count"] == 1
    assert one["tasks"][0]["body"] == "Line one\nLine two"

    # Bind to current session ('self' strips .btw suffix) moves card out of backlog into active.
    linked = asyncio.run(tools["task_update"](ctx, id=t1["id"][:4], session_id="self"))
    assert linked["session_id"] == "sess9876543210"
    assert linked["column"] == "active"
    backlog_only = asyncio.run(tools["task_list"](ctx, status="backlog"))
    assert [item["id"] for item in backlog_only["tasks"]] == [t2["id"]]
    active_only = asyncio.run(tools["task_list"](ctx, status="active"))
    assert [item["id"] for item in active_only["tasks"]] == [t1["id"]]

    # Unlink back to backlog and edit title/body/blockers.
    unlinked = asyncio.run(
        tools["task_update"](
            ctx,
            id=t1["id"],
            title="Fix parser edge case",
            body="Updated details",
            session_id="",
        )
    )
    assert unlinked["column"] == "backlog"
    assert unlinked["session_id"] == ""
    assert unlinked["title"] == "Fix parser edge case"
    assert unlinked["body"] == "Updated details"

    # Self-blocking, empty updates, and 'self' with no conversation_id raise ModelRetry.
    with pytest.raises(ModelRetry, match="cannot block itself"):
        asyncio.run(tools["task_update"](ctx, id=t1["id"], blocked_by=[t1["id"][:4]]))
    with pytest.raises(ModelRetry, match="at least one field"):
        asyncio.run(tools["task_update"](ctx, id=t1["id"]))
    with pytest.raises(ModelRetry, match="no saved session ID"):
        asyncio.run(
            tools["task_update"](
                SimpleNamespace(conversation_id=None), id=t1["id"], session_id="self"
            )
        )

    # A live start claim blocks mutating done/session_id or deleting; a stale claim is evicted.
    store = TaskStore(project)
    store.claim(t1["id"], owner_pid=os.getpid())
    with pytest.raises(ToolFailed, match="currently being started"):
        asyncio.run(tools["task_update"](ctx, id=t1["id"], done=True))
    with pytest.raises(ToolFailed, match="currently being started"):
        asyncio.run(tools["task_delete"](ctx, id=t1["id"]))

    store.update_claim(t1["id"], owner_pid=999_999)
    done = asyncio.run(tools["task_update"](ctx, id=t1["id"], done=True))
    assert done["done"] is True
    assert done["column"] == "done"
    assert not store._claim_path(t1["id"]).exists()

    open_after = asyncio.run(tools["task_list"](ctx, status="open", include_body=True))
    assert [item["id"] for item in open_after["tasks"]] == [t2["id"]]
    assert open_after["tasks"][0]["active_blockers"] == []
    assert open_after["tasks"][0]["body"] == "Depends on parser"

    done_list = asyncio.run(tools["task_list"](ctx, status="done"))
    assert [item["id"] for item in done_list["tasks"]] == [t1["id"]]

    # Reopen moves back to backlog.
    reopened = asyncio.run(tools["task_update"](ctx, id=t1["id"], done=False))
    assert reopened["done"] is False
    assert reopened["column"] == "backlog"

    # Delegated workers keep task_list/task_create but cannot see or invoke task_update/task_delete.
    worker_ctx = SimpleNamespace(agent=SimpleNamespace(name="worker"), conversation_id="sess1")
    all_defs = [ToolDefinition(name=n, description="") for n in tools]
    worker_defs = asyncio.run(cap.prepare_tools(worker_ctx, all_defs))
    assert {td.name for td in worker_defs} == {"task_create", "task_list"}
    with pytest.raises(ToolFailed, match="not workers"):
        asyncio.run(tools["task_update"](worker_ctx, id=t1["id"], done=True))
    with pytest.raises(ToolFailed, match="not workers"):
        asyncio.run(tools["task_delete"](worker_ctx, id=t1["id"]))

    worker_api = ExtensionAPI("tasks", project, SimpleNamespace(), is_worker=True)
    tasks_ext.setup(worker_api)
    worker_cap = getattr(worker_api.capabilities()[0], "wrapped", worker_api.capabilities()[0])
    assert {t.name for t in worker_cap.tools} == {"task_create", "task_list"}

    # Headless side questions refuse mutating task tools; interactive /btw allows them.
    async def allow(args):
        return args

    headless_guard = AsideGuard(headless=True)
    for mutating in ("task_create", "task_update", "task_delete"):
        with pytest.raises(ToolFailed, match="headless side question"):
            asyncio.run(
                headless_guard.wrap_tool_execute(
                    ctx,
                    call=SimpleNamespace(tool_name=mutating),
                    tool_def=None,
                    args={},
                    handler=allow,
                )
            )
    assert (
        asyncio.run(
            headless_guard.wrap_tool_execute(
                ctx,
                call=SimpleNamespace(tool_name="task_list"),
                tool_def=None,
                args={},
                handler=allow,
            )
        )
        == {}
    )
    interactive_guard = AsideGuard()
    for tool_name in ("task_create", "task_list", "task_update", "task_delete"):
        assert (
            asyncio.run(
                interactive_guard.wrap_tool_execute(
                    ctx,
                    call=SimpleNamespace(tool_name=tool_name),
                    tool_def=None,
                    args={},
                    handler=allow,
                )
            )
            == {}
        )

    # Delete removes the task cleanly; deleting again raises ModelRetry.
    deleted = asyncio.run(tools["task_delete"](ctx, id=t2["id"][:4]))
    assert deleted == {"deleted": t2["id"], "title": "Follow up"}
    with pytest.raises(ModelRetry, match="not found"):
        asyncio.run(tools["task_delete"](ctx, id=t2["id"]))
    assert [t.id for t in store.list()] == [t1["id"]]
