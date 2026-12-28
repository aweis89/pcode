"""`/fork`: a copy of the conversation in a host and worktree of its own."""

import asyncio
import subprocess
from io import StringIO
from pathlib import Path
from types import SimpleNamespace

import pytest
from prompt_toolkit.output import DummyOutput
from rich.console import Console

from pcode.app import PreviewApp
from pcode.host import fork_worktree, observer_history
from pcode.session_connection import Exit
from pcode.session_ui import SessionBrowser, fork_forest
from pcode.sessions import SavedSession, SessionInfo, list_sessions, read_info


def git(cwd: Path, *args: str) -> str:
    return subprocess.run(
        ["git", "-C", str(cwd), *args], capture_output=True, text=True, check=True
    ).stdout.strip()


@pytest.fixture
def repo(tmp_path, monkeypatch):
    path = (tmp_path / "repo").resolve()
    path.mkdir()
    git(path, "init", "-q", "-b", "main")
    git(path, "config", "user.email", "t@example.com")
    git(path, "config", "user.name", "t")
    (path / "README").write_text("hello\n")
    git(path, "add", "README")
    git(path, "commit", "-q", "-m", "init")
    monkeypatch.delenv("GIT_DIR", raising=False)
    return path


def info(identity: str, updated: str, forked_from: str | None = None) -> SessionInfo:
    return SessionInfo(
        id=identity,
        model="m",
        workspace="/w",
        created=updated,
        updated=updated,
        forked_from=forked_from,
        packages={},
    )


def test_a_copy_records_the_session_it_came_from(tmp_path):
    root = tmp_path / "sessions"
    saved = SavedSession.create("test:local", tmp_path, root)
    saved.close()
    copy = SavedSession.open(saved.info.id, root, fork=True)
    copy.close()
    assert read_info(copy.directory).forked_from == saved.info.id
    # The original is no fork, and a copy of a copy names its own original.
    assert read_info(saved.directory).forked_from is None
    again = SavedSession.open(copy.info.id, root, fork=True)
    again.close()
    assert read_info(again.directory).forked_from == copy.info.id


def test_fork_forest_nests_forks_under_their_original():
    records = [
        info("c", "2026-01-05", forked_from="a"),
        info("b", "2026-01-04"),
        info("d", "2026-01-03", forked_from="c"),
        info("e", "2026-01-02", forked_from="a"),
        info("a", "2026-01-01"),
        info("orphan", "2025-12-31", forked_from="deleted"),
    ]
    rows = [(row.id, guide) for row, guide in fork_forest(records)]
    # `a`'s family is placed by `c`, its newest member, so it leads.
    assert rows == [
        ("a", ""),
        ("c", "├─ "),
        ("d", "│  └─ "),
        ("e", "└─ "),
        ("b", ""),
        ("orphan", ""),
    ]


def test_fork_forest_lists_a_cycle_rather_than_losing_it():
    records = [info("a", "2", forked_from="b"), info("b", "1", forked_from="a")]
    assert [row.id for row, _ in fork_forest(records)] == ["a", "b"]


def test_resume_shows_forks_as_a_tree_and_flattens_to_search(tmp_path):
    root = tmp_path / "sessions"
    original = SavedSession.create("test:local", tmp_path, root)
    original.append("turn_started", prompt="Plan the parser")
    original.append("turn_completed")
    original.close()
    other = SavedSession.create("test:local", tmp_path, root)
    other.append("turn_started", prompt="Unrelated")
    other.append("turn_completed")
    other.close()
    copy = SavedSession.open(original.info.id, root, fork=True)
    copy.close()
    browser = SessionBrowser(
        list_sessions(root), root=root, workspace=tmp_path, output=DummyOutput()
    )
    assert [row.id for row in browser.visible] == [
        original.info.id,
        copy.info.id,
        other.info.id,
    ]
    rows = browser.list.text.splitlines()
    assert f"└─ {copy.info.id[:8]}  Plan the parser" in rows[1]
    assert rows[0].index(original.info.id[:8]) == rows[2].index(other.info.id[:8])

    browser.query.text = "parser"
    assert "└─" not in browser.list.text
    browser.query.text = ""
    assert "└─" in browser.list.text
    heading = browser.heading(read_info(copy.directory), 1, 1)
    assert f"forked from {original.info.id[:8]}" in heading


def test_fork_worktree_starts_from_the_originals_commit(repo, tmp_path):
    from pcode.app import _enter_worktree

    parent, _ = _enter_worktree(repo, "parent", always=True)
    (parent / "work.txt").write_text("done\n")
    git(parent, "add", "work.txt")
    git(parent, "commit", "-q", "-m", "parent work")

    root = tmp_path / "sessions"
    saved = SavedSession.create("test:local", parent, root)
    saved.close()
    copy = SavedSession.open(saved.info.id, root, fork=True)
    try:
        created = fork_worktree(copy, parent)
    finally:
        copy.close()
    assert created.name == f"pcode-{copy.info.id[:8]}"
    head = git(parent, "rev-parse", "HEAD")
    assert git(created, "rev-parse", "HEAD") == head
    assert (created / "work.txt").exists()
    recorded = read_info(copy.directory)
    assert recorded.workspace == str(created)
    # Its own work, for /diffs and tidying, starts at the fork point.
    assert recorded.start_commit == head
    assert read_info(saved.directory).workspace == str(parent.resolve())


def forked_worktree(repo, tmp_path):
    """A fork of a session whose worktree holds a commit the mainline lacks."""
    from pcode.app import _enter_worktree

    parent, _ = _enter_worktree(repo, "parent", always=True)
    (parent / "work.txt").write_text("done\n")
    git(parent, "add", "work.txt")
    git(parent, "commit", "-q", "-m", "parent work")
    root = tmp_path / "sessions"
    saved = SavedSession.create("test:local", parent, root)
    saved.info.turns = 1
    saved.save_info()
    saved.close()
    copy = SavedSession.open(saved.info.id, root, fork=True)
    return fork_worktree(copy, parent), copy


def test_a_fork_that_did_nothing_is_tidied_away_on_exit(repo, tmp_path):
    from pcode.worktree import leave_worktree

    created, copy = forked_worktree(repo, tmp_path)
    notes = []
    try:
        leave_worktree(created, copy, ask=None, notify=notes.append)
    finally:
        copy.close()
    assert not created.exists()
    assert f"pcode-{copy.info.id[:8]}" not in git(repo, "branch")
    # The original's commit is still on its own branch, and never reached main.
    assert "parent work" in git(repo, "log", "--oneline", "pcode-parent")
    assert "parent work" not in git(repo, "log", "--oneline", "main")


def test_a_fork_with_work_of_its_own_is_kept(repo, tmp_path):
    from pcode.worktree import leave_worktree

    created, copy = forked_worktree(repo, tmp_path)
    (created / "fork.txt").write_text("mine\n")
    git(created, "add", "fork.txt")
    git(created, "commit", "-q", "-m", "fork work")
    notes = []
    try:
        leave_worktree(created, copy, ask=None, notify=notes.append)
    finally:
        copy.close()
    assert created.exists()
    assert "unmerged commit" in notes[-1]


def test_fork_worktree_outside_git_shares_the_directory(tmp_path):
    root = tmp_path / "sessions"
    saved = SavedSession.create("test:local", tmp_path, root)
    saved.close()
    copy = SavedSession.open(saved.info.id, root, fork=True)
    try:
        assert fork_worktree(copy, tmp_path) == tmp_path
    finally:
        copy.close()


class Busy:
    """A session running in this terminal, mid-turn."""

    remote = False

    def __init__(self, session=None):
        self.session = session


def app_with(runtime) -> PreviewApp:
    app = PreviewApp(model="m", runtime=runtime, console=Console(file=StringIO()))
    app.activity.busy = True
    return app


def test_fork_with_a_prompt_leaves_a_busy_session_running(tmp_path):
    saved = SavedSession.create("test:local", tmp_path, tmp_path / "sessions")
    app = app_with(Busy(saved))
    try:
        app.fork("try the other approach")
        assert app.next_step.func == app.session_hosts.fork_session
        assert app.next_step.args == ("try the other approach",)
        with pytest.raises(ValueError, match="leaving it stops its turn"):
            app.fork("")
        # Once it is due to move into a host, it says the wait is short.
        app.connection.move_when_idle = True
        with pytest.raises(ValueError, match="then moves into a background host"):
            app.fork("")
    finally:
        saved.close()


def test_switch_no_longer_forks(tmp_path):
    saved = SavedSession.create("test:local", tmp_path, tmp_path / "sessions")
    app = app_with(Busy(saved))
    app.activity.busy = False
    try:
        app.switch("fork")
        # Read as a host ID prefix, like any other word.
        assert app.next_step.func == app.session_hosts.switch_session
        assert app.next_step.args == ("fork",)
    finally:
        saved.close()


def test_forking_starts_a_host_on_a_copy_in_its_own_worktree(tmp_path):
    from unittest.mock import patch

    root = tmp_path / "sessions"
    saved = SavedSession.create("test:local", tmp_path, root)
    app = app_with(Busy(saved))
    with (
        patch("pcode.remote.spawn_host", side_effect=RuntimeError("stop here")) as spawn,
        pytest.raises(RuntimeError, match="stop here"),
    ):
        asyncio.run(app.session_hosts.start_host_session("go", resume=saved.info.id, fork=True))
    saved.close()
    options = spawn.call_args.kwargs
    assert (options["resume"], options["fork"], options["worktree"]) == (
        saved.info.id,
        True,
        True,
    )


def test_fork_session_forks_the_active_session(tmp_path):
    root = tmp_path / "sessions"
    saved = SavedSession.create("test:local", tmp_path, root)
    app = app_with(Busy(saved))
    app.controller.workspace = tmp_path
    started = []

    async def start_host_session(prompt="", *, resume=None, note=None, fork=False):
        started.append((prompt, resume, fork))

    app.session_hosts.start_host_session = start_host_session
    try:
        asyncio.run(app.session_hosts.fork_session("go"))
    finally:
        saved.close()
    assert started == [("go", saved.info.id, True)]


def test_fork_needs_a_saved_conversation():
    app = app_with(Busy())
    app.activity.busy = False
    with pytest.raises(ValueError, match="Nothing to fork yet"):
        app.fork("")
    with pytest.raises(ValueError, match="Nothing to fork yet"):
        app.fork("go")


@pytest.mark.parametrize(
    "text,prompt,terminal",
    [
        ("/new", None, False),
        ("/new  ", None, False),
        ("/new go", "go", True),
        ("/new\ttry  this", "try  this", True),
        ("/newer go", None, False),
        ("/attach", None, True),
        ("/switch -", None, True),
        ("/compact", None, False),
    ],
)
def test_new_with_a_prompt_is_the_terminals(text, prompt, terminal):
    from pcode.controller import background_prompt, runs_in_terminal

    assert background_prompt(text) == prompt
    assert runs_in_terminal(text) is terminal


def test_attach_points_the_old_switch_new_at_new(tmp_path):
    app = app_with(Busy())
    app.activity.busy = False
    with pytest.raises(ValueError, match="/new PROMPT now"):
        app.switch("new go")


def test_new_with_a_prompt_starts_a_background_session(tmp_path):
    saved = SavedSession.create("test:local", tmp_path, tmp_path / "sessions")
    app = app_with(Busy(saved))  # Mid-turn: this terminal stays, so that is fine.
    started = []

    async def start_host_session(prompt="", *, resume=None, note=None, fork=False):
        started.append((prompt, resume, fork))

    app.session_hosts.start_host_session = start_host_session
    try:
        asyncio.run(app.run_command("/new try this", idle=False, tag=None))
    finally:
        saved.close()
    assert started == [("try this", None, False)]


def test_the_move_into_a_host_waits_for_an_idle_session(tmp_path):
    from pcode.message_queue import HANDOFF_TAG

    saved = SavedSession.create("test:local", tmp_path, tmp_path / "sessions")
    app = app_with(Busy(saved))
    queued = []
    app.controller.command = lambda text, tag=None: queued.append((text, tag))
    try:
        app.connection.queue_idle_move()
        assert queued == [], "not asked for"
        app.connection.move_when_idle = True
        app.connection.queue_idle_move()
        assert queued == [], "mid-turn: a turn cannot move"
        app.activity.busy = False
        app.connection.queue_idle_move()
        app.connection.queue_idle_move()
        assert queued == [("/detach", HANDOFF_TAG)], "queued once"
        # Busy again by the time it runs: it waits for the next turn's end, quietly.
        app.activity.busy = True
        app.connection.idle_move_due()
        assert app.next_step is None and app.connection._move_queued is None
        app.activity.busy = False
        app.connection.queue_idle_move()
        app.connection.idle_move_due()
        assert app.next_step.func == app.connection.move_to_host
    finally:
        saved.close()


def test_a_handoff_dropped_with_the_queue_is_queued_again(tmp_path):
    saved = SavedSession.create("test:local", tmp_path, tmp_path / "sessions")
    app = app_with(Busy(saved))
    app.activity.busy = False
    app.connection.move_when_idle = True
    queued = []
    app.controller.command = lambda text, tag=None: queued.append(text)
    try:
        app.connection.queue_idle_move()
        # Ctrl+C: the queued /detach is never dispatched.
        app.controller.clear_queue()
        app.connection.queue_idle_move()
        assert queued == ["/detach", "/detach"]
    finally:
        saved.close()


def test_a_pending_handoff_holds_back_leaving_while_a_side_question_runs(tmp_path):
    from unittest.mock import PropertyMock, patch

    saved = SavedSession.create("test:local", tmp_path, tmp_path / "sessions")
    app = app_with(Busy(saved))
    app.activity.busy = False
    try:
        with patch.object(type(app.asides), "running", new_callable=PropertyMock, return_value=1):
            app.switch("-x")  # Nothing pending: an idle session may be left.
            app.connection.move_when_idle = True
            with pytest.raises(ValueError, match="until it is idle"):
                app.switch("-x")
    finally:
        saved.close()


def test_the_handoff_is_not_carried_to_the_host_as_typed(tmp_path):
    from pcode.message_queue import HANDOFF_TAG

    saved = SavedSession.create("test:local", tmp_path, tmp_path / "sessions")
    app = app_with(Busy(saved))
    try:
        app.controller.command("/detach", HANDOFF_TAG)
        app.controller.command("/status")
        assert app.controller.queue.take_typed() == [("/status", "command")]
    finally:
        saved.close()


def test_a_move_carries_what_was_typed_in_the_order_it_was_typed(tmp_path):
    saved = SavedSession.create("test:local", tmp_path, tmp_path / "sessions")
    app = app_with(Busy(saved))
    sent, here = [], []

    class Host:
        runtime = SimpleNamespace(lost=False)

        def submit(self, text, mode):
            sent.append((text, mode))

        def command(self, text, tag=None):
            sent.append((text, "command"))

    app.connection.run_in_terminal = lambda text, tag: here.append(text)
    controller = app.controller
    try:
        controller.command("/effort high")
        controller.submit("first", "queue")
        controller.command("/help")  # The terminal's own: run here, not in the host.
        controller.submit("second", "steering")
        controller.command("/compact")
        output = app.transcript.console.file
        commands = []
        app.connection._carry_typed(controller, Host(), commands)
        assert sent == [
            ("/effort high", "command"),
            ("first", "queue"),
            ("second", "steering"),
            ("/compact", "command"),
        ]
        assert here == []  # Not until the move is over: it may be about the session's host.
        app.connection._run_carried(commands)
        assert here == ["/help"] and "Not run" not in output.getvalue()
        # Exiting for an app restart, which would cancel it unrun: named.
        app.connection.exit = Exit.APP_RESTART
        controller.command("/links")
        commands = []
        app.connection._carry_typed(controller, Host(), commands)
        app.connection._run_carried(commands)
        assert here == ["/help"] and "wanted: /links" in output.getvalue()
    finally:
        saved.close()


def test_new_with_a_prompt_is_never_refused_as_busy(tmp_path):
    """Through the session's dispatch, as typed: bare /new waits, /new PROMPT does not."""
    saved = SavedSession.create("test:local", tmp_path, tmp_path / "sessions")
    output = StringIO()
    app = PreviewApp(model="m", runtime=Busy(saved), console=Console(file=output, width=200))
    app.activity.busy = True
    started = []

    async def start_host_session(prompt="", *, resume=None, note=None, fork=False):
        started.append(prompt)

    app.session_hosts.start_host_session = start_host_session
    try:
        asyncio.run(app.controller.dispatch("/new go", idle=False))
        asyncio.run(app.controller.dispatch("/new", idle=False))
    finally:
        saved.close()
    assert started == ["go"]
    assert output.getvalue().count("unavailable while working") == 1


def test_the_attach_list_says_how_to_start_one_when_empty():
    from pcode import host_ui
    from pcode.pick_ui import PickList

    picker = PickList([], title="t", empty=host_ui.empty([]), actions=(host_ui.NEW_SESSION,))
    assert "No background sessions are running" in str(picker.fragments())
    # The new-session key is in the hint, wherever the list is drawn.
    assert ("n", "New session") in [(s.key, s.label) for s in picker.shortcuts.available()]


def test_saved_session_fork_at_turn_selects_branch_and_rejects_unknown(tmp_path):
    from pcode.sessions import SessionError, list_sessions

    root = tmp_path / "sessions"
    saved = SavedSession.create("test:local", tmp_path, root)
    try:
        saved.append("turn_started", run_id="t1", parent_id=None, prompt="first")
        saved.append("Message", run_id="t1", markdown="reply one")
        saved.append("turn_completed", run_id="t1")
        saved.append("turn_started", run_id="t2", parent_id="t1", prompt="second")
        saved.append("Message", run_id="t2", markdown="reply two")
        saved.append("turn_completed", run_id="t2")

        forked = SavedSession.fork(saved.directory, turn_id="t1")
        try:
            assert forked.info.forked_from == saved.info.id
            assert forked.tree.active == "t1"
            active_turns = [
                r["run_id"] for r in forked.active_records() if r["kind"] == "turn_started"
            ]
            assert active_turns == ["t1"]
            # Original stays at t2, untouched.
            assert saved.tree.active == "t2"
        finally:
            forked.close()

        before_ids = {info.id for info in list_sessions(root)}
        with pytest.raises(SessionError, match="Unknown turn 'missing'"):
            SavedSession.fork(saved.directory, turn_id="missing")
        # Failed fork must not leave an abandoned session behind.
        assert {info.id for info in list_sessions(root)} == before_ids
    finally:
        saved.close()


def mid_turn(tmp_path, *, first_turn: bool = False, **running):
    """A saved session whose last turn has started and not ended, as while it runs."""
    root = tmp_path / "sessions"
    saved = SavedSession.create("test:local", tmp_path, root)
    parent = None
    if not first_turn:
        saved.append("turn_started", run_id="t1", parent_id=None, prompt="first question")
        saved.append("turn_completed", run_id="t1", sync=True)
        parent = "t1"
    running = {"prompt": "second question", **running}
    saved.append("turn_started", run_id="t2", parent_id=parent, **running)
    saved.append("ToolStarted", run_id="t2", name="read_file", call_id="c1", detail="a.py")
    saved.info.status = "running"
    saved.info.context = "88k/200k"
    saved.save_info()
    return root, saved


@pytest.mark.parametrize(
    ("options", "tip"),
    [({}, "t1"), ({"fork_keep_turn": True}, "t2"), ({"fork_turn": "t1"}, "t1")],
)
def test_a_fork_marks_where_its_copied_conversation_ends(tmp_path, options, tip):
    root, saved = mid_turn(tmp_path)
    saved.info.title = "Fix the parser"
    saved.save_info()
    copy = SavedSession.open(saved.info.id, root, fork=True, **options)
    try:
        # Shown on the branch the fork continues, below everything it copied.
        mark = list(copy.transcript_records())[-1]
        assert (mark["kind"], mark["source"], mark["title"], mark["run_id"]) == (
            "forked",
            saved.info.id,
            "Fix the parser",
            tip,
        )
        assert observer_history(copy)[-1]["kind"] == "forked"
    finally:
        copy.close()
        saved.close()


def test_a_half_written_answer_is_copied_above_the_mark(tmp_path):
    root, saved = mid_turn(tmp_path)
    saved.append("TextDelta", text="half an ans", run_id="t2")
    copy = SavedSession.open(saved.info.id, root, fork=True, fork_keep_turn=True)
    try:
        assert [r["kind"] for r in copy.transcript_records()][-2:] == ["partial", "forked"]
    finally:
        copy.close()
        saved.close()


def test_the_terminal_says_where_the_copied_conversation_ends(tmp_path):
    root, saved = mid_turn(tmp_path)
    saved.info.title = "Fix the parser"
    saved.save_info()
    copy = SavedSession.open(saved.info.id, root, fork=True)
    app = PreviewApp(console=Console(file=StringIO(), width=200))
    notes = []
    app.transcript.retained_note = notes.append
    try:
        app.replay(copy)
        assert notes[-1] == (
            f"Forked from “Fix the parser” (session {saved.info.id[:8]}). "
            "Nothing below is in the original."
        )
    finally:
        copy.close()
        saved.close()


def test_a_fork_with_nothing_copied_has_no_mark(tmp_path):
    saved = SavedSession.create("test:local", tmp_path, tmp_path / "sessions")
    saved.close()
    copy = SavedSession.open(saved.info.id, tmp_path / "sessions", fork=True)
    try:
        assert not list(copy.records())
    finally:
        copy.close()


def test_a_fork_made_mid_turn_rests_before_that_turn_with_its_prompt_to_edit(tmp_path):
    root, saved = mid_turn(tmp_path)
    before = (saved.directory / "transcript.jsonl").read_bytes()
    copy = SavedSession.open(saved.info.id, root, fork=True)
    try:
        assert copy.fork_draft == "second question"
        assert copy.tree.active == "t1"
        # The turn's steps so far are still there, one /tree selection away.
        assert copy.tree.nodes["t2"].tools[0]["label"] == "a.py"
        written = read_info(copy.directory)
        # It runs nothing, so a list never shows it working; the source still is.
        assert written.status == "complete"
        assert written.context is None
        assert read_info(saved.directory).status == "running"
        assert (saved.directory / "transcript.jsonl").read_bytes() == before
    finally:
        copy.close()
        saved.close()
    # Resumed later, it is still before that turn.
    reopened = SavedSession.open(copy.info.id, root)
    try:
        assert reopened.tree.active == "t1" and not reopened.fork_draft
    finally:
        reopened.close()


def test_a_fork_made_during_the_first_turn_starts_empty_with_its_prompt(tmp_path):
    root, saved = mid_turn(tmp_path, first_turn=True)
    copy = SavedSession.open(saved.info.id, root, fork=True)
    try:
        assert copy.fork_draft == "second question"
        assert copy.tree.active is None
        assert read_info(copy.directory).status == "new"
    finally:
        copy.close()
        saved.close()


def test_a_fork_given_a_prompt_keeps_the_running_turn_under_it(tmp_path):
    root, saved = mid_turn(tmp_path)
    copy = SavedSession.open(saved.info.id, root, fork=True, fork_keep_turn=True)
    try:
        assert copy.fork_draft == ""
        assert copy.tree.active == "t2"
        # Copied the way a crash leaves a turn, but nothing failed here: no list
        # shows the copy as running or as failed.
        assert read_info(copy.directory).status == "cancelled"
        assert read_info(copy.directory).context == "88k/200k"
    finally:
        copy.close()
        saved.close()


def test_a_copy_of_a_session_open_elsewhere_is_never_marked_running(tmp_path):
    root, saved = mid_turn(tmp_path)
    copy = SavedSession.open(saved.info.id, root, fork_if_open=True)
    try:
        assert copy.fork_draft == "" and copy.tree.active == "t2"
        assert read_info(copy.directory).status == "cancelled"
    finally:
        copy.close()
        saved.close()


@pytest.mark.parametrize(
    "running",
    [
        {"prompt": "", "continuation": True},
        # /continue after an interrupt: a briefing that wraps the request.
        {"prompt": "Briefing on what ran", "request": "second question"},
    ],
)
def test_a_fork_made_while_a_turn_is_being_continued_keeps_it(tmp_path, running):
    root, saved = mid_turn(tmp_path, **running)
    copy = SavedSession.open(saved.info.id, root, fork=True)
    try:
        assert copy.fork_draft == "" and copy.tree.active == "t2"
        assert read_info(copy.directory).status == "cancelled"
    finally:
        copy.close()
        saved.close()


def test_a_fork_of_a_session_a_crash_left_mid_turn_keeps_the_turn_to_continue(tmp_path):
    root, saved = mid_turn(tmp_path)
    saved.close()  # Nothing holds it: the turn is not running anywhere.
    copy = SavedSession.open(saved.info.id, root, fork=True)
    try:
        assert copy.fork_draft == "" and copy.tree.active == "t2"
        assert read_info(copy.directory).status == "cancelled"
    finally:
        copy.close()


def test_a_fork_of_an_idle_session_has_nothing_to_hand_back(tmp_path):
    root = tmp_path / "sessions"
    saved = SavedSession.create("test:local", tmp_path, root)
    saved.append("turn_started", run_id="t1", parent_id=None, prompt="first question")
    saved.append("turn_completed", run_id="t1", sync=True)
    saved.info.status = "complete"
    saved.save_info()
    saved.close()
    copy = SavedSession.open(saved.info.id, root, fork=True)
    try:
        assert copy.fork_draft == "" and copy.tree.active == "t1"
        assert read_info(copy.directory).status == "complete"
    finally:
        copy.close()


def test_the_fork_draft_goes_once_the_copy_moves_in_its_tree(tmp_path):
    from pydantic_ai import Agent

    from pcode.live import AgentRuntime

    root, saved = mid_turn(tmp_path, first_turn=True)
    copy = SavedSession.open(saved.info.id, root, fork=True)
    try:
        runtime = AgentRuntime(Agent("test"), copy)
        assert copy.fork_draft
        asyncio.run(runtime.navigate(None))
        assert copy.fork_draft == ""
    finally:
        copy.close()
        saved.close()


@pytest.mark.parametrize(("prompt", "keeps"), [("go", True), ("", False)])
def test_only_a_fork_with_a_prompt_keeps_the_running_turn(tmp_path, prompt, keeps):
    from unittest.mock import patch

    root = tmp_path / "sessions"
    saved = SavedSession.create("test:local", tmp_path, root)
    app = app_with(Busy(saved))
    with (
        patch("pcode.remote.spawn_host", side_effect=RuntimeError("stop here")) as spawn,
        pytest.raises(RuntimeError, match="stop here"),
    ):
        asyncio.run(app.session_hosts.start_host_session(prompt, resume=saved.info.id, fork=True))
    saved.close()
    assert spawn.call_args.kwargs["fork_keep_turn"] is keeps


def test_the_editor_takes_a_forks_draft_only_when_empty():
    from types import SimpleNamespace

    from prompt_toolkit.buffer import Buffer

    app = PreviewApp(model="m", console=Console(file=StringIO()))
    assert not app.offer_fork_draft("second question")  # No editor yet.
    app.prompt_session = SimpleNamespace(default_buffer=Buffer())
    assert not app.offer_fork_draft("")
    assert app.offer_fork_draft("second question")
    buffer = app.prompt_session.default_buffer
    assert (buffer.text, buffer.cursor_position) == ("second question", 15)
    assert not app.offer_fork_draft("something else")
    assert buffer.text == "second question"
