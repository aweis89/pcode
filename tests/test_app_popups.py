"""What a terminal command does after its handler: the pop-up or step it runs, once.

`run_command` is the only way in, as the editor's queue and a session host use it.
"""

import asyncio
from contextlib import asynccontextmanager
from dataclasses import replace
from io import StringIO
from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock

import pytest
from prompt_toolkit.buffer import Buffer
from prompt_toolkit.output import DummyOutput
from rich.console import Console

from pcode import popup_surface, theme
from pcode.app import PreviewApp
from pcode.pick_ui import Picked
from pcode.popup_surface import PopupSurface
from pcode.workers import Worker

# Where the app keeps what these tests replace or read.
STEPS = {
    "/config": "browse_config",
    "/agents": "read_workers",
    "/tree": "choose_tree",
    "/resume": "choose_session",
    "/import": "choose_outside_session",
    "/todo": "browse_todos",
    "/status": "show_session_info",
    "/tools": "inspect_tools",
    "/tools failed": "inspect_tools",
    "/diffs": "browse_diffs",
    "/links": "choose_link",
    "/copy": "choose_copy",
    "/paste-image": "_paste_image",
    "/attach abc": "switch_session",
    "/fork": "fork_session",
    "/fork go": "fork_session",
    "/new go": "start_host_session",
    "/restart": "restart_host",
    "/restart all": "restart_stale_hosts",
    "/detach": "move_to_host",
}


def owner_of(app, step):
    owners = (
        app.conversation_pickers,
        app.session_pickers,
        app.session_hosts,
        app.connection,
        app,
    )
    return next(owner for owner in owners if hasattr(owner, step))


def show_popups_on(monkeypatch, app, surface, opened=None) -> None:
    @asynccontextmanager
    async def popup(**options):
        if opened is not None:
            opened.append(options.get("title"))
        yield surface

    monkeypatch.setattr(app.popups, "open", popup)


def full_screen_on(monkeypatch, app, surface) -> None:
    """Open the full screen without a terminal, claiming the popup as it does."""

    @asynccontextmanager
    async def full_screen():
        app.popups._claim()
        yield surface

    monkeypatch.setattr(app.popups, "_full_screen", full_screen)


def open_popup(app, **options):
    return app.popups.open(**options)


def set_action(app, **actions) -> None:
    app.session_pickers.actions = replace(app.session_pickers.actions, **actions)


def popup_stamp(app):
    """The tag a command typed now is sent with."""
    return app.popups.stamp()


def running_tag(app):
    return app.popups._command


def overlays_available(app) -> bool:
    return app.popups.overlays_available()


def make_app(*, model="m", runtime=None, console=None, **options) -> PreviewApp:
    app = PreviewApp(
        model=model,
        runtime=runtime or SimpleNamespace(session=None),
        console=console or Console(file=StringIO(), width=200),
        **options,
    )
    app.prompt_session = SimpleNamespace(
        app=SimpleNamespace(output=DummyOutput(), input=None, style=None, invalidate=lambda: None),
        default_buffer=Buffer(),
    )
    return app


def text_of(app) -> str:
    return app.transcript.console.file.getvalue()


def run(app, *commands, tag=None) -> None:
    async def main():
        for command in commands:
            await app.run_command(command, idle=True, tag=tag)

    asyncio.run(main())


# --- The step a command asks for ---


def record_steps(monkeypatch, app) -> list[str]:
    ran: list[str] = []

    def stub(name):
        async def step(*args, **options):
            ran.append(name)

        return step

    for name in set(STEPS.values()):
        monkeypatch.setattr(owner_of(app, name), name, stub(name))
    return ran


class Saved(SimpleNamespace):
    """A runtime with a saved session, in this process or (`remote`) in a host."""

    def __init__(self, remote=False):
        super().__init__(
            session=SimpleNamespace(info=SimpleNamespace(id="sess-1")),
            session_id="sess-1",
            remote=remote,
            id="host0001",
        )


@pytest.mark.parametrize("command", STEPS)
def test_a_command_runs_the_one_step_it_asks_for(monkeypatch, command):
    app = make_app(runtime=Saved(remote=command == "/restart"))
    app.transcript.output = Mock()  # /status prints plain notes without an editor.
    app.activity.workers.items.append(Worker(call_id="c1", agent="worker", task="check"))
    ran = record_steps(monkeypatch, app)
    run(app, command)
    assert ran == [STEPS[command]]


@pytest.mark.parametrize(
    "command",
    [
        "/links x",
        "/diffs x",
        "/copy x",
        "/paste-image x",
        "/status x",
        "/tools nope",
        "/attach new go",
        "/attach -",
        "/restart",
        "/restart x",
        "/detach",
        "/detach x",
        "/fork",
        "/agents",
        "/help",
        "/nonsense",
    ],
)
def test_a_command_that_is_refused_or_done_at_once_runs_no_step(monkeypatch, command):
    app = make_app()
    ran = record_steps(monkeypatch, app)
    run(app, command, "/help")
    assert ran == []
    assert text_of(app)


def test_new_with_a_prompt_and_no_model_runs_no_step(monkeypatch):
    app = make_app(model=None)
    ran = record_steps(monkeypatch, app)
    run(app, "/new go", "/help")
    assert ran == [] and "/new PROMPT needs a model" in text_of(app)


@pytest.mark.parametrize(
    ("command", "step", "argument"),
    [("/fork go on", "fork_session", "go on"), ("/new go on", "start_host_session", "go on")],
)
def test_a_step_gets_the_commands_argument(monkeypatch, command, step, argument):
    app = make_app(runtime=Saved())
    ran = AsyncMock()
    monkeypatch.setattr(owner_of(app, step), step, ran)
    run(app, command)
    ran.assert_awaited_once_with(argument)


def test_attach_looks_for_the_host_it_names(monkeypatch):
    app = make_app()
    asked = []

    def find_host(selector):
        asked.append(selector)
        raise LookupError("No such host")

    monkeypatch.setattr("pcode.host_protocol.find_host", find_host)
    monkeypatch.setattr("pcode.session_hosts.stopped_session", lambda *_: None)
    run(app, "/attach abc")
    assert asked == ["abc"] and "No such host" in text_of(app)


@pytest.fixture
def inspector(monkeypatch):
    """Every /tools browser opened, as (failed, edits)."""
    opened, archives = [], []

    class Inspector:
        error = None

        def __init__(self, archive, **options):
            opened.append((options["failed"], options["edits"]))
            archives.append(archive)

        async def run(self):
            if self.error is not None:
                raise self.error

    monkeypatch.setattr("pcode.inspector_ui.ToolInspector", Inspector)
    return SimpleNamespace(opened=opened, archives=archives, kind=Inspector)


def test_tools_opens_on_the_calls_asked_for(monkeypatch, inspector):
    app = make_app()
    show_popups_on(monkeypatch, app, PopupSurface(None, None))
    run(app, "/tools", "/tools failed", "/tools edits", "/help")
    assert inspector.opened == [(False, False), (True, False), (False, True)]


def test_a_step_that_fails_is_not_run_again(monkeypatch, inspector):
    app = make_app()
    show_popups_on(monkeypatch, app, PopupSurface(None, None))
    inspector.kind.error = RuntimeError("broken")
    with pytest.raises(RuntimeError, match="broken"):
        run(app, "/tools", tag=0)
    assert running_tag(app) is None
    run(app, "/help")
    assert len(inspector.opened) == 1


def test_a_superseded_command_opens_nothing_then_or_later(monkeypatch, inspector):
    app = make_app()
    full_screen_on(monkeypatch, app, PopupSurface(None, None))
    stale = popup_stamp(app)

    async def main():
        async with open_popup(app):
            pass
        await app.run_command("/tools", idle=True, tag=stale)
        assert inspector.opened == [] and running_tag(app) is None
        await app.run_command("/help", idle=True, tag=popup_stamp(app))
        assert inspector.opened == []
        await app.run_command("/tools", idle=True, tag=popup_stamp(app))

    asyncio.run(main())
    assert inspector.opened == [(False, False)]


# --- Whose popup it is ---


def test_a_command_may_open_a_second_popup_but_one_sent_beside_it_may_not(monkeypatch):
    """`/todo` shows a list, then a task's actions; `/links` typed meanwhile is dropped."""
    app = make_app()
    full_screen_on(monkeypatch, app, "surface")
    sent = popup_stamp(app)
    shown = []

    async def main():
        app.command_started(sent)
        for _ in range(2):
            async with open_popup(app) as surface:
                shown.append(surface)
        app.command_finished()
        app.command_started(sent)
        assert await app.choose_model([], (), None) is None
        await app.browse_jobs()
        app.command_finished()

    monkeypatch.setattr("pcode.jobs_ui.JobBrowser", Mock(side_effect=AssertionError("opened")))
    asyncio.run(main())
    assert shown == ["surface"] * 2


def test_a_popup_without_a_command_or_a_tag_is_never_superseded(monkeypatch):
    """A sandbox confirmation, or a command a headless caller sent without a tag."""
    app = make_app()
    full_screen_on(monkeypatch, app, "surface")

    async def main():
        async with open_popup(app):
            pass
        async with open_popup(app):
            pass
        app.command_started(None)
        async with open_popup(app) as surface:
            return surface

    assert asyncio.run(main()) == "surface"


def test_commands_carried_into_a_host_are_sent_in_the_generation_of_the_move(monkeypatch):
    app = make_app(runtime=Saved())
    full_screen_on(monkeypatch, app, "surface")
    host, here = Mock(runtime=SimpleNamespace(lost=False)), []
    app.connection.run_in_terminal = lambda text, tag: here.append((text, tag))

    async def shown():
        async with open_popup(app):
            pass

    asyncio.run(shown())
    app.controller.command("/compact", tag="old")
    app.controller.command("/links", tag="old")
    commands = []
    app.connection._carry_typed(app.controller, host, commands)
    app.connection._run_carried(commands)
    now = popup_stamp(app)
    host.command.assert_called_once_with("/compact", now)
    assert here == [("/links", now)] and now != 0


# --- Where a popup opens ---


@pytest.fixture
def overlay_terminal(monkeypatch):
    monkeypatch.setattr(theme, "popup_supported", lambda: True)
    monkeypatch.setattr(theme, "native_pick_supported", lambda: False)
    for name in ("SSH_CONNECTION", "SSH_TTY"):
        monkeypatch.delenv(name, raising=False)
    return Console(file=StringIO(), width=200, force_terminal=True)


def test_overlays_need_a_local_terminal_that_opens_them(monkeypatch, overlay_terminal):
    app = make_app(console=overlay_terminal)
    assert overlays_available(app)
    assert not overlays_available(make_app())  # Its output is no terminal.
    for name in ("SSH_CONNECTION", "SSH_TTY"):
        with monkeypatch.context() as remote:
            remote.setenv(name, "1")
            assert not overlays_available(app)
    app.apply_config(["set", "popup_view", "popup"])
    assert not overlays_available(app)
    app.apply_config(["unset", "popup_view"])
    monkeypatch.setattr(theme, "popup_supported", lambda: False)
    assert not overlays_available(app)


def test_overlays_stop_after_two_failures_running(monkeypatch, overlay_terminal):
    app = make_app(console=overlay_terminal)
    full_screen_on(monkeypatch, app, "full screen")
    works = iter([False, True, False, False])
    tried = []

    @asynccontextmanager
    async def overlay(*args, **options):
        tried.append(options["title"])
        if not next(works):
            raise popup_surface.OverlayUnavailable("no")
        yield "overlay"

    monkeypatch.setattr(popup_surface, "overlay", overlay)

    async def main():
        shown = []
        for number in range(5):
            async with open_popup(app, title=str(number)) as surface:
                shown.append(surface)
        # A secret is typed on the full screen whatever overlays do.
        async with open_popup(app, title="secret", overlay=False) as surface:
            shown.append(surface)
        return shown

    shown = asyncio.run(main())
    assert shown == ["full screen", "overlay", *["full screen"] * 4]
    assert tried == ["0", "1", "2", "3"]
    assert text_of(app).count("popups take the full screen for the rest") == 1


# --- What the pickers do with a choice ---


def test_a_prefill_from_the_sub_agent_view_goes_before_the_draft(monkeypatch):
    app = make_app()
    show_popups_on(monkeypatch, app, PopupSurface(None, None))
    app.activity.workers.items.append(Worker(call_id="c1", agent="worker", task="check"))
    app.prompt_session.default_buffer.text = "use tabs"
    browser = SimpleNamespace(run=AsyncMock(return_value="Answer for w1: "))
    monkeypatch.setattr("pcode.worker_ui.WorkerBrowser", lambda workers, **_: browser)
    run(app, "/agents")
    buffer = app.prompt_session.default_buffer
    assert buffer.text == "Answer for w1: use tabs"
    assert buffer.cursor_position == len("Answer for w1: ")


@pytest.mark.parametrize("edit", [True, False])
def test_a_point_in_the_tree_is_gone_to_and_its_prompt_edited(monkeypatch, edit):
    app = make_app(
        runtime=SimpleNamespace(session=None, tree=SimpleNamespace(nodes={"t1": 1}, active="t1"))
    )
    show_popups_on(monkeypatch, app, PopupSurface(None, None))
    app.activity.queued = 1
    app.controller.navigate_tree = AsyncMock(return_value="the prompt")
    options = {}

    def dialog(tree, **given):
        options.update(given)
        return SimpleNamespace(run_async=AsyncMock(return_value=("t1", edit)))

    monkeypatch.setattr("pcode.tree_ui.tree_dialog", dialog)
    app.prompt_session.default_buffer.text = "draft"
    run(app, "/tree")
    app.controller.navigate_tree.assert_awaited_once_with("t1", edit=edit)
    assert app.prompt_session.default_buffer.text == ("the prompt" if edit else "draft")
    assert options["navigable"] is False  # Something is queued: browse only.


def test_diff_notes_go_after_the_draft(monkeypatch):
    app = make_app()
    show_popups_on(monkeypatch, app, PopupSurface(None, None))
    browser = SimpleNamespace(run=AsyncMock(), notes=["one", "two"])
    monkeypatch.setattr("pcode.git_diff.load_review", lambda *_: SimpleNamespace())
    monkeypatch.setattr("pcode.edit_ui.render_review", lambda *_, **__: {})
    monkeypatch.setattr("pcode.edit_ui.DiffBrowser", lambda review, **_: browser)
    monkeypatch.setattr("pcode.edit_ui.notes_prompt", " and ".join)
    app.prompt_session.default_buffer.text = "please \n"
    run(app, "/diffs")
    assert app.prompt_session.default_buffer.text == "please\n\none and two"
    assert "Added 2 review notes to the prompt." in text_of(app)


def test_diffs_outside_git_says_so(monkeypatch, tmp_path):
    app = make_app(workspace=tmp_path)
    opened = []
    show_popups_on(monkeypatch, app, PopupSurface(None, None), opened)
    monkeypatch.setattr("pcode.git_diff.load_review", lambda *_: None)
    run(app, "/diffs")
    assert opened == [] and "is not in a git repository" in text_of(app)


def test_a_review_mark_is_forgotten_with_the_conversation(monkeypatch):
    app = make_app()
    show_popups_on(monkeypatch, app, PopupSurface(None, None))
    marks = []

    def load_review(workspace, paths, start, created, reviewed):
        marks.append(reviewed)
        return SimpleNamespace()

    def browser(review, *, mark, **_):
        mark("checkpoint")
        return SimpleNamespace(run=AsyncMock(), notes=[])

    monkeypatch.setattr("pcode.git_diff.load_review", load_review)
    monkeypatch.setattr("pcode.edit_ui.render_review", lambda *_, **__: {})
    monkeypatch.setattr("pcode.edit_ui.DiffBrowser", browser)
    run(app, "/diffs", "/diffs")
    app.conversation_reset("New conversation")
    run(app, "/diffs")
    assert marks == [None, "checkpoint", None]


@pytest.mark.parametrize("picked", ["sess-2", None])
def test_a_picked_session_is_opened(monkeypatch, tmp_path, picked):
    app = make_app(runtime=Saved(), workspace=tmp_path, session_dir=tmp_path / "sessions")
    show_popups_on(monkeypatch, app, PopupSurface(None, None))
    listed = [SimpleNamespace(workspace=str(tmp_path))]
    monkeypatch.setattr("pcode.sessions.list_sessions", lambda *_, **__: listed)
    given = {}

    def browser(records, **options):
        given.update(options, records=records)
        return SimpleNamespace(run=AsyncMock(return_value=picked))

    monkeypatch.setattr("pcode.session_ui.SessionBrowser", browser)
    resume = app.controller.resume_session = AsyncMock()
    monkeypatch.setattr("pcode.host_protocol.list_hosts", lambda: [])
    run(app, "/resume")
    assert given["records"] is listed and given["active_id"] == "sess-1"
    assert given["root"] == tmp_path / "sessions" and given["workspace"] == app.workspace
    if picked:
        resume.assert_awaited_once_with("sess-2")
    else:
        resume.assert_not_awaited()


def test_status_leads_with_the_host_a_session_runs_in(monkeypatch):
    app = make_app(runtime=Saved(remote=True))
    app.runtime.pid = 7
    app.transcript.output = Mock()
    show_popups_on(monkeypatch, app, PopupSurface(None, None))
    app.controller.query = AsyncMock(return_value=[("Model", "m")])
    shown = []

    def dialog(rows, **_):
        shown.append(rows)
        return SimpleNamespace(run_async=AsyncMock())

    monkeypatch.setattr("pcode.session_ui.session_info_dialog", dialog)
    monkeypatch.setattr("pcode.host_protocol.find_host", Mock(side_effect=LookupError))
    run(app, "/status")
    app.controller.query.assert_awaited_once_with("session_overview")
    assert shown == [[("Host", "host0001 (pid 7) · not running"), ("Model", "m")]]


@pytest.fixture
def board(monkeypatch, tmp_path):
    """A task board with one task, whose popups answer from `picks`."""
    from pcode.tasks import TaskStore

    monkeypatch.setenv("PCODE_TASK_DIR", str(tmp_path / "tasks"))
    project = tmp_path / "proj"
    project.mkdir()
    app = make_app(workspace=project)
    store = TaskStore(app.workspace)
    task = store.create("Ship it")
    picks = [task.id]

    class Surface:
        async def pick(self, items, **_):
            return Picked(picks.pop(0)) if picks else None

    opened = []
    show_popups_on(monkeypatch, app, Surface(), opened)
    return SimpleNamespace(app=app, store=store, task=task, picks=picks, opened=opened)


def test_todo_lists_tasks_then_what_to_do_with_one(board):
    board.picks.append("done")
    run(board.app, "/todo")
    assert board.opened == ["Tasks", "Ship it"]
    assert board.store.get(board.task.id).done


def test_dismissing_a_tasks_actions_changes_nothing(board):
    run(board.app, "/todo")
    assert board.opened == ["Tasks", "Ship it"]
    assert not board.store.get(board.task.id).done


def test_taking_a_task_sends_its_prompt_here(board):
    board.picks.append("take")
    submit = board.app.controller.submit = Mock()
    bind = board.app.controller.bind_task = Mock()
    board.app.typed.send_mode = "queue"
    run(board.app, "/todo")
    bind.assert_called_once_with(board.task.id)
    submit.assert_called_once_with("Ship it", "queue")


def test_a_task_that_could_not_be_taken_is_released(board):
    board.picks.append("take")
    board.app.controller.bind_task = Mock(side_effect=ValueError("not now"))
    run(board.app, "/todo")
    assert "not now" in text_of(board.app)
    board.store.claim(board.task.id)  # Free again, or this refuses.


def test_starting_a_task_starts_a_host_session_on_it(board, monkeypatch):
    board.picks.append("start")
    monkeypatch.setattr("pcode.worktree.project_checkout", lambda _: None)
    start = AsyncMock()
    set_action(board.app, start_host_session=start)
    run(board.app, "/todo")
    start.assert_awaited_once_with("Ship it", task_id=board.task.id, worktree_flag=False)


def test_a_session_switched_to_is_the_one_the_pickers_read(monkeypatch, inspector):
    """/attach swaps the controller: nothing may still hold the one it left."""
    from pcode.inspection import ToolArchive
    from pcode.runtime import ToolStarted

    app = make_app()
    show_popups_on(monkeypatch, app, PopupSurface(None, None))
    queried = []

    def controller(name):
        archive = ToolArchive()
        archive.event(ToolStarted("read_file", name, name))

        async def query(what):
            queried.append((name, what))
            return []

        return SimpleNamespace(
            model="m",
            runtime=SimpleNamespace(session=None, tree=None, inspections=archive),
            registry=app.controller.registry,
            query=query,
        )

    monkeypatch.setattr(
        "pcode.session_ui.session_info_dialog",
        lambda rows, **_: SimpleNamespace(run_async=AsyncMock()),
    )
    app.transcript.output = Mock()
    for name in ("one", "two"):
        app.connection.controller = controller(name)
        run(app, "/status", "/tools")
    assert queried == [("one", "session_overview"), ("two", "session_overview")]
    assert [[call.call_id for call in archive.calls] for archive in inspector.archives] == [
        ["one"],
        ["two"],
    ]


@pytest.mark.parametrize("prompt", ["/tools", "/resume"])
def test_a_command_in_a_preview_prompt_opens_nothing_for_a_later_one(monkeypatch, prompt):
    """With no model a task titled `/tools`, taken from /todo, reaches the preview as a prompt.

    Nothing awaits the step it asks for there, so the next command must not run it.
    """
    app = make_app(model=None)
    ran = record_steps(monkeypatch, app)
    app.preview_reply(prompt)
    run(app, "/theme")
    assert ran == []
