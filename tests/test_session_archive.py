"""Archiving sessions: hidden from listings, reversible, and carrying their board tasks."""

import json
import sys

import pytest

from pcode.history_serve import SessionListing
from pcode.sessions import (
    SavedSession,
    SessionError,
    archive_session,
    list_sessions,
    read_info,
    resolve_session,
    unarchive_session,
    write_info,
)
from pcode.tasks import TaskStore


def saved(tmp_path, root):
    session = SavedSession.create("test:local", tmp_path, root)
    session.close()
    return session.info.id


def test_archive_hides_a_session_until_restored(tmp_path):
    root = tmp_path / "sessions"
    kept, archived = saved(tmp_path, root), saved(tmp_path, root)
    before = read_info(root / archived)

    info = archive_session(archived, root)

    assert info.archived_at
    # Stored in the manifest, where Pcode.app reads it, with `updated` kept.
    manifest = json.loads((root / archived / "session.json").read_text())
    assert manifest["archived_at"] == info.archived_at
    assert manifest["updated"] == before.updated
    assert [s.id for s in list_sessions(root)] == [kept]
    assert {s.id for s in list_sessions(root, include_archived=True)} == {kept, archived}
    assert [s.id for s in SessionListing()(root)] == [kept]
    # An ID still finds it; "latest" passes over it.
    assert resolve_session(archived[:8], root) == root / archived
    assert resolve_session("latest", root) == root / kept

    restored = unarchive_session(archived, root)

    assert restored.archived_at is None
    assert json.loads((root / archived / "session.json").read_text())["archived_at"] is None
    assert {s.id for s in list_sessions(root)} == {kept, archived}


def test_archive_refuses_an_open_or_missing_session(tmp_path):
    root = tmp_path / "sessions"
    session = SavedSession.create("test:local", tmp_path, root)
    try:
        with pytest.raises(SessionError, match="open in another process"):
            archive_session(session.info.id, root)
    finally:
        session.close()
    assert read_info(root / session.info.id).archived_at is None
    with pytest.raises(SessionError, match="No such session"):
        archive_session("0" * 8, root)


def test_archive_marks_and_restore_unmarks_bound_tasks(tmp_path):
    root = tmp_path / "sessions"
    identity = saved(tmp_path, root)
    store = TaskStore(tmp_path)
    bound = store.update(store.create("Bound", session_id=identity).id, done=True)
    open_task = store.create("Still open", session_id=identity)
    other = store.create("Unrelated", session_id="someone-else")

    archive_session(identity, root)

    # Default listings hide archived tasks; include_archived still sees them.
    assert [t.id for t in store.list(include_done=True)] == [other.id]
    tasks = {task.id: task for task in store.list(include_done=True, include_archived=True)}
    assert tasks[bound.id].archived and ("archived", "true") in tasks[bound.id].extra
    assert tasks[open_task.id].archived and ("archived", "true") in tasks[open_task.id].extra
    assert not tasks[other.id].archived and ("archived", "true") not in tasks[other.id].extra
    # Direct lookup by ID/prefix still works for archived tasks.
    assert store.get(open_task.id[:4]).archived
    # An unfinished archived task still counts as an active blocker for dependent tasks.
    dependent = store.create("Depends on archived", blocked_by=(open_task.id,))
    assert [b.id for b in store.active_blockers(dependent)] == [open_task.id]
    # Archiving never changes whether a task is done.
    assert tasks[bound.id].done and not tasks[open_task.id].done

    unarchive_session(identity, root)

    tasks = {task.id: task for task in store.list(include_done=True)}
    for task_id in (bound.id, open_task.id):
        assert not tasks[task_id].archived
        assert all(key != "archived" for key, _ in tasks[task_id].extra)
    assert tasks[bound.id].done and not tasks[open_task.id].done


def test_archive_and_delete_forget_stopped_host_entries(tmp_path, monkeypatch):
    import asyncio
    from types import SimpleNamespace

    from pcode.conductor_tools import _fallback_sessions
    from pcode.ext import BUNDLED_DIR, Extension, ExtensionUI, load_extension
    from pcode.host_protocol import HostEntry, list_stopped, remember_stopped
    from pcode.sessions import delete_session

    root = tmp_path / "sessions"
    host_dir = tmp_path / "hosts"
    monkeypatch.setenv("PCODE_HOST_DIR", str(host_dir))
    monkeypatch.setenv("PCODE_SESSION_DIR", str(root))

    archived_id = saved(tmp_path, root)
    deleted_id = saved(tmp_path, root)
    stale_archived_id = saved(tmp_path, root)
    kept_id = saved(tmp_path, root)

    for idx, sid in enumerate((archived_id, deleted_id, kept_id)):
        remember_stopped(
            HostEntry(
                id=f"h{idx}",
                pid=999999,
                model="test:local",
                workspace=str(tmp_path),
                session_id=sid,
                state="idle",
                title=f"Session {idx}",
                unseen=True,
            ),
            directory=host_dir,
        )

    archive_session(archived_id, root)
    delete_session(deleted_id, root)
    assert [entry.session_id for entry in list_stopped(host_dir)] == [kept_id]

    # Even if a stale stopped-host file remains for an already-archived session,
    # list_stopped, /attach, list_hosts, and Conductor's hosts fallback filter it out.
    from pcode.session_hosts import stopped_session

    archive_session(stale_archived_id, root)
    remember_stopped(
        HostEntry(
            id="h-stale",
            pid=999999,
            model="test:local",
            workspace=str(tmp_path),
            session_id=stale_archived_id,
            state="idle",
            title="Stale archived",
            unseen=True,
        ),
        directory=host_dir,
    )
    assert [entry.session_id for entry in list_stopped(host_dir, session_dir=root)] == [kept_id]
    assert stopped_session("h-stale", root) is None
    fallback = _fallback_sessions()
    assert [s["session_id"] for s in fallback["sessions"]] == [kept_id]

    loaded = load_extension(
        Extension("conductor", BUNDLED_DIR / "conductor.py", "bundled"),
        workspace=tmp_path,
        session_dir=root,
        ui=ExtensionUI(),
    )
    assert loaded.error is None
    tools = {
        tool.name: tool.function
        for cap in loaded.capabilities
        for tool in getattr(cap, "tools", ())
    }
    ctx = SimpleNamespace(conversation_id="parent-00000000", agent=None)
    listed = asyncio.run(tools["list_hosts"](ctx))
    assert [h["session_id"] for h in listed["hosts"]] == [kept_id]


def test_archive_survives_a_failing_task_store(tmp_path, monkeypatch):
    root = tmp_path / "sessions"
    identity = saved(tmp_path, root)

    def broken(self, *args, **kwargs):
        raise OSError("read-only")

    monkeypatch.setattr(TaskStore, "set_session_fields", broken)
    assert archive_session(identity, root).archived_at
    assert read_info(root / identity).archived_at


def test_fork_of_an_archived_session_is_not_archived(tmp_path):
    root = tmp_path / "sessions"
    identity = saved(tmp_path, root)
    archive_session(identity, root)
    copy = SavedSession.fork(root / identity)
    try:
        assert copy.info.archived_at is None
    finally:
        copy.close()
    assert read_info(root / copy.info.id).archived_at is None


def test_forking_a_compared_session_leaves_the_comparison(tmp_path):
    root = tmp_path / "sessions"
    identity = saved(tmp_path, root)
    info = read_info(root / identity)
    info.comparison = "abc"
    write_info(root / identity, info)
    copy = SavedSession.open(identity, root, fork=True)
    copy.close()
    assert read_info(root / copy.info.id).comparison is None
    assert read_info(root / identity).comparison == "abc"


def test_cli_archives_lists_restores_and_deletes(tmp_path, monkeypatch, capsys):
    from pcode.app import main

    root = tmp_path / "sessions"
    identity = saved(tmp_path, root)

    def run(*args):
        monkeypatch.setattr(sys, "argv", ["pcode", *args, "--session-dir", str(root)])
        main()
        return " ".join(capsys.readouterr().out.split())

    run("--archive-session", identity)
    assert read_info(root / identity).archived_at
    assert identity not in run("--sessions")
    assert identity in run("--sessions", "--archived")

    run("--unarchive-session", identity)
    assert read_info(root / identity).archived_at is None
    assert identity in run("--sessions")
    assert "No archived sessions." in run("--sessions", "--archived")

    run("--delete-session", identity)
    assert not (root / identity).exists()
    with pytest.raises(SystemExit, match="No such session"):
        run("--archive-session", identity)
