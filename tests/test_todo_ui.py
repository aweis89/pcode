"""`/todo` as the terminal's task board: board columns, row order, and actions."""

from __future__ import annotations

import asyncio
from dataclasses import replace
from unittest.mock import AsyncMock

import pytest

from pcode import todo_ui
from pcode.host_protocol import HostEntry
from pcode.tasks import Task, TaskStore, board_status


def host(**fields) -> HostEntry:
    return HostEntry(id="h1", pid=1, model="", workspace="/tmp", session_id="s1", **fields)


@pytest.mark.parametrize(
    ("entry", "expected"),
    [
        (None, "review"),
        (host(state="working"), "running"),
        (host(state="starting"), "running"),
        # Parked on the user beats working, as in the app.
        (host(state="working", waiting_for_user=True), "waiting"),
        (host(state="idle", outcome="failed"), "failed"),
        (host(state="idle", outcome="interrupted", unseen=True), "failed"),
        (host(state="idle", outcome="done", unseen=True), "unread"),
        (host(state="stopped", outcome="done", unseen=True), "unread"),
        (host(state="idle", outcome="done"), "review"),
    ],
)
def test_claimed_task_status_follows_its_session(entry, expected):
    task = Task(id="t1", title="x", session_id="s1")
    assert board_status(task, entry) == expected


def test_unclaimed_task_status():
    assert board_status(Task(id="t", title="x"), None) == "backlog"
    assert board_status(Task(id="t", title="x"), None, blocked=True) == "blocked"
    assert board_status(Task(id="t", title="x", done=True, session_id="s"), host()) == "done"


def test_order_puts_inbox_first_and_caps_done():
    tasks = [
        Task(id="backlog", title="b"),
        Task(id="running", title="w", session_id="s1"),
        Task(id="inbox", title="i", session_id="s2"),
        Task(id="blocked", title="k"),
        *(
            Task(id=f"done{n:02}", title="d", done=True, updated_at=f"2026-01-{n:02}")
            for n in range(1, 13)
        ),
    ]
    statuses = {task.id: board_status(task, None) for task in tasks}
    statuses |= {"running": "running", "inbox": "waiting", "blocked": "blocked"}

    ordered = [task.id for task in todo_ui.order(tasks, statuses)]

    # Blocked cards stay in Backlog, in its newest-first order.
    assert ordered[:4] == ["inbox", "running", "backlog", "blocked"]
    # Newest done first, only DONE_SHOWN of them.
    assert ordered[4:] == [f"done{n:02}" for n in range(12, 12 - todo_ui.DONE_SHOWN, -1)]


def action_ids(task, blocked=False):
    return [row.id for row in todo_ui.actions(task, blocked=blocked)]


def test_actions_depend_on_column():
    assert action_ids(Task(id="t", title="x")) == [
        "start",
        "take",
        "details",
        "edit",
        "done",
        "delete",
    ]
    assert action_ids(Task(id="t", title="x"), blocked=True)[0] == "details"
    assert action_ids(Task(id="t", title="x", session_id="s1")) == [
        "open",
        "details",
        "edit",
        "done",
        "delete",
    ]
    assert action_ids(Task(id="t", title="x", done=True)) == [
        "reopen",
        "details",
        "edit",
        "delete",
    ]


def test_item_and_details_show_session_and_blockers():
    blocker = Task(id="b1", title="first")
    task = Task(
        id="t1",
        title="Fix it",
        body="\nWhy it matters\nmore",
        blocked_by=("b1",),
        session_id="0123456789",
        discovered_from="abc",
    )
    row = todo_ui.item(task, "waiting", [blocker])
    assert (row.label, row.marker) == ("Fix it", "waiting")
    assert row.detail == "t1 · blocked by b1 · session 01234567 · Why it matters"

    text = todo_ui.details(task, "waiting")
    assert text.splitlines()[:2] == ["Fix it", "t1 · waiting"]
    assert "Session: 0123456789" in text
    assert "Filed from session: abc" in text
    assert text.endswith("Why it matters\nmore")


@pytest.fixture
def app(tmp_path, monkeypatch):
    from pcode.app import PreviewApp

    project = tmp_path / "proj"
    project.mkdir()
    monkeypatch.setenv("PCODE_TASK_DIR", str(tmp_path / "tasks"))
    return PreviewApp(workspace=project)


def set_action(app, **actions) -> None:
    app.session_pickers.actions = replace(app.session_pickers.actions, **actions)


def test_reopen_action_moves_a_done_task_back(app):
    store = TaskStore(app.workspace)
    task = store.update(store.create("Ship it").id, done=True)

    asyncio.run(app.session_pickers._todo_action("reopen", task, "done", store))

    assert store.get(task.id).done is False


def test_open_action_shows_the_task_session(app, monkeypatch):
    store = TaskStore(app.workspace)
    task = store.bind_session(store.create("Ship it").id, "sess-1")
    forgotten = []
    monkeypatch.setattr("pcode.host_protocol.forget_stopped", forgotten.append)
    opened = AsyncMock()
    set_action(app, open_saved_session=opened)

    asyncio.run(app.session_pickers._todo_action("open", task, "unread", store))

    assert forgotten == ["sess-1"]
    opened.assert_awaited_once_with("sess-1", app.connection.active_session_id())


class _Popup:
    async def __aenter__(self):
        return None

    async def __aexit__(self, *exc):
        return False


def test_edit_action_runs_the_editor_on_the_task_file(app, monkeypatch):
    store = TaskStore(app.workspace)
    task = store.create("Ship it")
    ran = []

    def fake_run(command, **kwargs):
        ran.append(command)
        path = store.task_path(task.id)
        path.write_text(path.read_text().replace("Ship it", "Ship it today"))

    monkeypatch.setenv("VISUAL", "myeditor --wait")
    monkeypatch.setattr("pcode.popups.subprocess.run", fake_run)
    monkeypatch.setattr(app.popups, "open", lambda **_: _Popup())

    asyncio.run(app.session_pickers._todo_action("edit", task, "backlog", store))

    assert ran == [["myeditor", "--wait", str(store.task_path(task.id))]]
    assert store.get(task.id).title == "Ship it today"


def test_open_action_on_this_session_skips_the_leaving_check(app):
    store = TaskStore(app.workspace)
    task = store.bind_session(store.create("Ship it").id, "sess-1")
    opened = AsyncMock()
    set_action(
        app,
        active_session_id=lambda: "sess-1",
        check_leaving=lambda command: pytest.fail("checked leaving"),
        open_saved_session=opened,
    )

    asyncio.run(app.session_pickers._todo_action("open", task, "running", store))

    opened.assert_awaited_once_with("sess-1", "sess-1")
