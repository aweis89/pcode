import os
import subprocess
import sys
import types
from pathlib import Path
from unittest.mock import patch

import pytest

from pcode import worktree
from pcode.app import PreviewApp, main
from pcode.preferences import preferences_path, save_preferences
from pcode.sessions import SavedSession

pytestmark = pytest.mark.skipif(
    subprocess.run(["git", "--version"], capture_output=True).returncode != 0,
    reason="git is required",
)


def git(cwd: Path, *args: str) -> str:
    return subprocess.run(
        ["git", "-C", str(cwd), *args], capture_output=True, text=True, check=True
    ).stdout.strip()


@pytest.fixture
def repo(tmp_path, monkeypatch):
    # Git resolves symlinks (tmp on macOS lives under /private), so compare
    # against the resolved path everywhere.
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


def commit(path: Path, name: str, text: str = "x\n") -> None:
    (path / name).write_text(text)
    git(path, "add", name)
    git(path, "commit", "-q", "-m", f"add {name}")


@pytest.mark.parametrize("location", ["main", "linked", "external", "subdir"])
def test_session_browser_groups_repository_worktrees(repo, tmp_path, location):
    from prompt_toolkit.input import create_pipe_input
    from prompt_toolkit.output import DummyOutput

    from pcode.session_ui import SessionBrowser
    from pcode.sessions import list_sessions

    linked = worktree.create(repo, "feature").path
    external = tmp_path / "external"
    git(repo, "worktree", "add", "-b", "external", str(external))
    subdir = linked / "nested"
    subdir.mkdir()
    unrelated = tmp_path / "unrelated"
    unrelated.mkdir()
    git(unrelated, "init", "-q")
    missing = tmp_path / "missing"
    paths = {"main": repo, "linked": linked, "external": external, "subdir": subdir}
    root = tmp_path / "sessions"
    ids = set()
    for path in [*paths.values(), unrelated, missing]:
        saved = SavedSession.create("test:local", path, root)
        saved.append("turn_started", prompt="Shared search term")
        saved.close()
        if path in paths.values():
            ids.add(saved.info.id)
    records = list_sessions(root)
    with (
        create_pipe_input() as pipe,
        patch("pcode.worktree.main_checkout", wraps=worktree.main_checkout) as resolve,
    ):
        browser = SessionBrowser(
            records, root=root, workspace=paths[location], input=pipe, output=DummyOutput()
        )
        assert browser.workspace == repo
        assert [info.id for info in browser.visible] == [r.id for r in records if r.id in ids]
        calls = resolve.call_count
        browser.query.text = "shared"
        assert {info.id for info in browser.visible} == ids
        browser.everywhere = True
        browser.refresh()
        assert browser.visible == records
        browser.everywhere = False
        browser.refresh()
        assert {info.id for info in browser.visible} == ids
        assert resolve.call_count == calls  # No git processes on search or redraw.


def test_create_describes_and_lists(repo):
    created = worktree.create(repo, "feature")
    assert created.path == repo / ".worktrees" / "feature"
    assert created.branch == "feature"
    assert created.main == repo
    assert git(created.path, "symbolic-ref", "--short", "HEAD") == "feature"
    assert worktree.describe(repo) is None
    assert worktree.describe(created.path) == created
    assert worktree.is_linked(created.path)
    assert not worktree.is_linked(repo)
    assert "feature" in worktree.listing(repo)


def test_location_names_the_branch_and_whether_the_checkout_is_linked(repo, tmp_path):
    created = worktree.create(repo, "feature")
    assert worktree.location(repo) == ("main", False)
    assert worktree.location(created.path) == ("feature", True)
    git(created.path, "checkout", "-q", "--detach")
    assert worktree.location(created.path) == ("", True)
    git(repo, "checkout", "-q", "--detach")
    assert worktree.location(repo) == ("", False)
    plain = tmp_path / "plain"
    plain.mkdir()
    assert worktree.location(plain) == ("", False)


@pytest.mark.parametrize("status", ["running", "completed", "failed", "cancelled"])
def test_task_children_and_parent_are_protected_from_generic_cleanup(repo, status):
    from pcode.task_worktrees import TaskWorktrees

    parent = worktree.create(repo, "parent")
    manager = TaskWorktrees(parent.path)
    record = manager.create()
    task = worktree.describe(Path(record.worktree))
    # Work the parent lacks: a finished task with none would be settled.
    commit(task.path, "worker-only")
    if status != "running":
        manager.finish(record.task_id, status)
    assert "awaiting integration" in worktree.keep_reason(task)
    assert "owns task" in worktree.keep_reason(parent)
    for tree in (task, parent):
        with pytest.raises(worktree.WorktreeError, match="task"):
            worktree.remove(tree, force=True)
    with pytest.raises(worktree.WorktreeError, match="task integration"):
        worktree.merge(task)
    with pytest.raises(worktree.WorktreeError, match="task"):
        worktree.finish(task)
    worktree.clean(repo)
    assert parent.path.exists()
    assert task.path.exists()
    listed = worktree.listing(repo)
    assert f"parent={parent.path}" in listed
    assert f"{status}, awaiting integration" in listed


def test_integrated_task_cleanup_uses_parent_history_not_mainline(repo):
    from pcode.task_worktrees import TaskWorktrees

    parent = worktree.create(repo, "parent")
    commit(parent.path, "parent-only")
    manager = TaskWorktrees(parent.path)
    record = manager.create()
    commit(Path(record.worktree), "worker-only")
    task = worktree.describe(Path(record.worktree))
    manager.finish(record.task_id, "completed")
    manager.integrate(record.task_id)
    assert worktree.unmerged_commits(task) > 0
    assert worktree.keep_reason(task) == ""
    assert "integrated)" in worktree.listing(repo)
    worktree.clean(repo)
    assert not task.path.exists()
    assert parent.path.exists()
    assert manager.get(record.task_id).status == "discarded"
    assert not (repo / "worker-only").exists()


def test_integrated_task_cleanup_after_parent_removed(repo):
    from pcode.task_worktrees import TaskWorktrees

    parent = worktree.create(repo, "parent")
    manager = TaskWorktrees(parent.path)
    record = manager.create()
    manager.finish(record.task_id, "completed")
    manager.integrate(record.task_id)
    task = worktree.describe(Path(record.worktree))
    worktree.remove(parent)
    worktree.remove(task)
    assert not task.path.exists()


def test_clean_can_remove_integrated_parent_and_child_in_one_pass(repo):
    from pcode.task_worktrees import TaskWorktrees

    parent = worktree.create(repo, "aaa-parent")
    manager = TaskWorktrees(parent.path)
    record = manager.create()
    manager.finish(record.task_id, "completed")
    manager.integrate(record.task_id)
    worktree.clean(repo)
    assert not parent.path.exists()
    assert not Path(record.worktree).exists()


@pytest.mark.parametrize("status", ["completed", "failed", "cancelled"])
def test_clean_settles_finished_tasks_the_parent_already_holds(repo, status):
    from pcode.task_worktrees import TaskWorktrees

    parent = worktree.create(repo, "aaa-parent")
    manager = TaskWorktrees(parent.path)
    record = manager.create()
    commit(Path(record.worktree), "worker")
    manager.finish(record.task_id, status)
    git(parent.path, "merge", "-q", record.branch)  # Merged by hand, never `integrate`d.
    git(repo, "merge", "-q", parent.branch)
    worktree.clean(repo)
    assert not Path(record.worktree).exists()
    assert not parent.path.exists()
    assert manager.get(record.task_id).status == "discarded"


def test_settle_leaves_dirty_or_unmerged_tasks_alone(repo):
    from pcode.task_worktrees import TaskWorktrees, settle

    parent = worktree.create(repo, "parent")
    manager = TaskWorktrees(parent.path)
    dirty, unmerged = manager.create(), manager.create()
    (Path(dirty.worktree) / "scratch").write_text("work\n")
    commit(Path(unmerged.worktree), "worker")
    for record in (dirty, unmerged):
        manager.finish(record.task_id, "completed")
    settle(repo)
    assert {manager.get(r.task_id).status for r in (dirty, unmerged)} == {"completed"}


def test_settle_discards_a_task_whose_checkout_and_branch_are_gone(repo):
    from pcode.task_worktrees import TaskWorktrees, settle

    parent = worktree.create(repo, "parent")
    manager = TaskWorktrees(parent.path)
    record = manager.create()
    commit(Path(record.worktree), "worker")
    manager.finish(record.task_id, "completed")
    git(repo, "worktree", "remove", record.worktree)
    git(repo, "branch", "-D", record.branch)
    settle(repo)
    assert manager.get(record.task_id).status == "discarded"
    assert worktree.keep_reason(parent) == ""


def test_half_removed_checkout_is_cleaned(repo):
    (repo / ".gitignore").write_text(".venv/\n")
    commit(repo, "tracked", "y\n")
    git(repo, "add", ".gitignore")
    git(repo, "commit", "-q", "-m", "ignore")

    def remove_partly(tree, *extra):
        for name in (".gitignore", "tracked", *extra):
            (tree.path / name).unlink()
        (tree.path / ".venv").mkdir()
        (tree.path / ".venv" / "leftover").write_text("x\n")

    half = worktree.create(repo, "half")
    remove_partly(half)
    # A session's own uncommitted `rm` looks the same, and is work.
    assert not worktree.half_removed(half.path)
    assert worktree.keep_reason(half) == "uncommitted or untracked files"
    worktree._removing_marker(half).touch()  # pcode started removing it.
    assert worktree.half_removed(half.path)
    assert worktree.keep_reason(half) == ""
    # Even marked, a real untracked file is work: kept.
    other = worktree.create(repo, "other")
    worktree._removing_marker(other).touch()
    remove_partly(other)
    (other.path / "notes").write_text("mine\n")
    assert not worktree.half_removed(other.path)
    worktree.clean(repo)
    assert not half.path.exists()
    assert other.path.exists()


def test_a_refused_removal_leaves_no_marker(repo):
    tree = worktree.create(repo, "dirty")
    (tree.path / "notes").write_text("mine\n")
    with pytest.raises(worktree.WorktreeError):
        worktree.remove(tree)
    assert not worktree._removing_marker(tree).exists()


def test_settle_skips_a_corrupt_record(repo):
    from pcode.task_worktrees import TaskWorktrees, settle

    manager = TaskWorktrees(repo)
    (manager.directory / f"{'0' * 32}.json").write_text('{"status": ["x"]}')
    settle(repo)  # No TypeError.


def test_sweep_skips_young_open_and_hand_made_worktrees(repo, tmp_path, monkeypatch):
    root = tmp_path / "sessions"
    old = worktree.create(repo, "pcode-old")
    young = worktree.create(repo, "pcode-young")
    busy = worktree.create(repo, "pcode-busy")
    hand = worktree.create(repo, "feature")
    saved = SavedSession.create("test:local", busy.path, root)
    worktree.claim(busy, saved.info.id)
    created = {old.path: 0.0, busy.path: 0.0, hand.path: 0.0}
    monkeypatch.setattr(worktree, "_created", lambda tree: created.get(tree.path, 1e12))
    try:
        report = worktree.sweep(repo, root)
    finally:
        saved.close()
    assert not old.path.exists()
    assert young.path.exists() and busy.path.exists() and hand.path.exists()
    assert f"kept {busy.path} (open in a session)" in report
    assert f"kept {young.path} (created recently)" in report
    # Closed, its session resumes into a recreated worktree (`restore`).
    assert f"removed {busy.path}" in worktree.sweep(repo, root)


def test_sweep_soon_runs_at_most_once_per_interval(repo, monkeypatch):
    monkeypatch.delenv("PCODE_WORKTREE_SWEEP")
    started = []
    fake = types.SimpleNamespace(
        run=subprocess.run, DEVNULL=subprocess.DEVNULL, Popen=lambda *a, **k: started.append(a)
    )
    monkeypatch.setattr(worktree, "subprocess", fake)
    worktree.sweep_soon(repo)
    worktree.sweep_soon(repo)
    assert len(started) == 1
    assert started[0][0][-2:] == ["pcode.worktree", "sweep"]


def test_create_reuses_existing_branch_and_rejects_bad_names(repo):
    git(repo, "branch", "old")
    assert worktree.create(repo, "old").branch == "old"
    with pytest.raises(worktree.WorktreeError, match="already exists"):
        worktree.create(repo, "old")
    for name in ("a/b", ".hidden", "", "has space"):
        with pytest.raises(worktree.WorktreeError, match="plain name"):
            worktree.create(repo, name)


def test_outside_git_is_none(tmp_path):
    plain = tmp_path / "plain"
    plain.mkdir()
    assert worktree.main_checkout(plain) is None
    assert worktree.describe(plain) is None
    with pytest.raises(worktree.WorktreeError, match="not inside a git repository"):
        worktree.create(plain, "x")


def test_merge_fast_forwards_mainline(repo):
    created = worktree.create(repo, "feature")
    commit(created.path, "feature.txt")
    commit(repo, "main.txt")  # mainline moved: merge must bring it in first
    assert worktree.unmerged_commits(created) == 1
    assert worktree.merge(created) == "merged feature into main"
    assert (repo / "feature.txt").exists()
    assert (created.path / "main.txt").exists()
    assert worktree.unmerged_commits(created) == 0


def test_merge_refuses_dirty_worktree_and_conflicts(repo):
    created = worktree.create(repo, "feature")
    (created.path / "README").write_text("dirty\n")
    with pytest.raises(worktree.WorktreeError, match="uncommitted"):
        worktree.merge(created)
    git(created.path, "checkout", "README")
    commit(created.path, "README", "theirs\n")
    commit(repo, "README", "ours\n")
    with pytest.raises(worktree.WorktreeError, match="conflicts"):
        worktree.merge(created)
    # The mainline checkout is untouched; the conflict lives in the worktree.
    assert (repo / "README").read_text() == "ours\n"
    assert git(repo, "status", "--porcelain") == ""


def test_merge_refuses_when_mainline_has_conflicting_edits(repo):
    created = worktree.create(repo, "feature")
    commit(created.path, "README", "theirs\n")
    (repo / "README").write_text("uncommitted\n")
    with pytest.raises(worktree.WorktreeError, match="fast-forward"):
        worktree.merge(created)


def test_remove_keeps_branch_and_never_forces_user_work(repo):
    created = worktree.create(repo, "feature")
    (created.path / "scratch").write_text("x")
    with pytest.raises(worktree.WorktreeError, match="--force"):
        worktree.remove(created)
    assert created.path.exists()
    (created.path / "scratch").unlink()
    assert "removed" in worktree.remove(created)
    assert not created.path.exists()
    assert "feature" in git(repo, "branch", "--list", "feature")


def test_setup_scripts_user_then_project_gated(repo):
    user_script = preferences_path().parent / "worktree-setup"
    user_script.parent.mkdir(parents=True)
    user_script.write_text('#!/bin/sh\necho user >> "$PCODE_WORKTREE/log"\n')
    project = repo / ".pcode"
    project.mkdir()
    # Not executable: run through sh.
    (project / "worktree-setup").write_text(
        'echo "project $PCODE_BRANCH $(pwd)" >> log; test -d "$PCODE_MAIN"\n'
    )
    created = worktree.create(repo, "feature")
    assert worktree.setup_scripts(created) == [user_script]
    save_preferences(project_extensions="on")
    assert worktree.setup_scripts(created) == [user_script, project / "worktree-setup"]
    worktree.run_setup(created)
    assert (created.path / "log").read_text().splitlines() == [
        "user",
        f"project feature {created.path}",
    ]
    # A committed script is read from the checkout itself, so a branch that
    # changes it is set up by its own version.
    committed = repo / ".pcode" / "worktree-setup"
    committed.write_text("echo committed >> log\n")
    git(repo, "add", ".pcode")
    git(repo, "commit", "-q", "-m", "setup")
    committed.write_text("echo local >> log\n")
    other = worktree.create(repo, "other")
    assert worktree.setup_scripts(other) == [user_script, other.path / ".pcode" / "worktree-setup"]
    worktree.run_setup(other)
    assert (other.path / "log").read_text().splitlines() == ["user", "committed"]


def test_setup_script_failure_raises(repo):
    save_preferences(project_extensions="on")
    (repo / ".pcode").mkdir()
    (repo / ".pcode" / "worktree-setup").write_text("exit 3\n")
    created = worktree.create(repo, "feature")
    with pytest.raises(worktree.WorktreeError, match="exited 3"):
        worktree.run_setup(created)


def cli(monkeypatch, *argv: str) -> None:
    monkeypatch.setattr(sys, "argv", ["pcode", *argv])
    monkeypatch.setattr(sys.stdin, "isatty", lambda: True)
    monkeypatch.setattr(sys.stdout, "isatty", lambda: True)


def test_cli_worktree_flag_names_after_session(repo, monkeypatch, tmp_path):
    monkeypatch.setenv("PCODE_SESSION_DIR", str(tmp_path / "sessions"))
    cli(monkeypatch, "-m", "test:local", "-C", str(repo), "--worktree")
    with patch("pcode.app.PreviewApp") as app:
        main()
    kwargs = app.call_args.kwargs
    identity = kwargs["session_id"]
    assert identity and kwargs["workspace"] == repo / ".worktrees" / ("pcode-" + identity[:8])
    assert git(kwargs["workspace"], "symbolic-ref", "--short", "HEAD") == "pcode-" + identity[:8]


def test_cli_worktree_name_and_setting(repo, monkeypatch, tmp_path):
    monkeypatch.setenv("PCODE_SESSION_DIR", str(tmp_path / "sessions"))
    cli(monkeypatch, "-m", "test:local", "-C", str(repo), "--worktree", "named")
    with patch("pcode.app.PreviewApp") as app:
        main()
    assert app.call_args.kwargs["workspace"] == repo / ".worktrees" / "pcode-named"

    save_preferences(worktree="on")
    cli(monkeypatch, "-m", "test:local", "-C", str(repo))
    with patch("pcode.app.PreviewApp") as app:
        main()
    assert app.call_args.kwargs["workspace"].parent == repo / ".worktrees"

    cli(monkeypatch, "-m", "test:local", "-C", str(repo), "--no-worktree")
    with patch("pcode.app.PreviewApp") as app:
        main()
    assert app.call_args.kwargs["workspace"] == repo
    assert app.call_args.kwargs["session_id"] is None


def test_cli_worktree_setting_skips_linked_and_non_git(repo, monkeypatch, tmp_path):
    save_preferences(worktree="on")
    inside = worktree.create(repo, "already").path
    cli(monkeypatch, "-m", "test:local", "-C", str(inside))
    with patch("pcode.app.PreviewApp") as app:
        main()
    assert app.call_args.kwargs["workspace"] == inside
    plain = tmp_path / "plain"
    plain.mkdir()
    cli(monkeypatch, "-m", "test:local", "-C", str(plain))
    with patch("pcode.app.PreviewApp") as app:
        main()
    assert app.call_args.kwargs["workspace"] == plain


def test_cli_worktree_flag_outside_git_fails(tmp_path, monkeypatch, capsys):
    plain = tmp_path / "plain"
    plain.mkdir()
    cli(monkeypatch, "-m", "test:local", "-C", str(plain), "--worktree")
    with pytest.raises(SystemExit):
        main()
    assert "needs a git repository" in capsys.readouterr().err


def test_cli_failed_setup_removes_worktree(repo, monkeypatch, capsys):
    save_preferences(project_extensions="on")
    (repo / ".pcode").mkdir()
    (repo / ".pcode" / "worktree-setup").write_text("touch junk; exit 1\n")
    cli(monkeypatch, "-m", "test:local", "-C", str(repo), "--worktree", "broken")
    with pytest.raises(SystemExit):
        main()
    assert "exited 1" in capsys.readouterr().err
    assert not (repo / ".worktrees" / "pcode-broken").exists()


def test_cli_resume_never_creates_worktree(repo, monkeypatch, tmp_path):
    root = tmp_path / "sessions"
    saved = SavedSession.create("test:local", repo, root)
    identity = saved.info.id
    saved.close()
    save_preferences(worktree="on")
    cli(monkeypatch, "-c", identity, "--session-dir", str(root))
    with patch("pcode.app.PreviewApp") as app:
        main()
    assert app.call_args.kwargs["workspace"] == repo
    assert not (repo / ".worktrees").exists()


def test_first_session_takes_worktree_identity(tmp_path):
    root = tmp_path / "sessions"
    app = PreviewApp(model="test:local", workspace=tmp_path, save=True, session_dir=root)
    app._session_id = "11111111-2222-3333-4444-555555555555"
    first = app.controller._create_session()
    second = app.controller._create_session()
    try:
        assert first.info.id == "11111111-2222-3333-4444-555555555555"
        assert second.info.id != first.info.id
    finally:
        first.close()
        second.close()


def test_worktree_command(repo):
    created = worktree.create(repo, "feature")
    app = PreviewApp(workspace=created.path)
    notes = []
    app.transcript.note = lambda text, **_: notes.append(text)
    app.controller.worktree("")
    assert notes[0] == f"Worktree: {created.path} (branch feature)"
    assert notes[2] == "0 unmerged commits"
    commit(created.path, "feature.txt")
    with pytest.raises(ValueError, match="unmerged"):
        app.controller.worktree("remove")
    app.controller.worktree("merge")
    assert notes[-1] == "merged feature into main"
    app.controller.worktree("remove")
    assert not created.path.exists()
    assert "no longer exists" in notes[-1]

    mainline = PreviewApp(workspace=repo)
    mainline.transcript.note = lambda text, **_: notes.append(text)
    mainline.controller.worktree("")
    assert "not a linked worktree" in notes[-1]
    with pytest.raises(ValueError, match="Usage"):
        mainline.registry.dispatch("/worktree bogus")


def test_worktree_merge_runs_under_a_system_row_with_a_terminal(repo):
    """With a live terminal the git work is deferred and labelled, not run inline."""
    import asyncio

    created = worktree.create(repo, "feature")
    commit(created.path, "feature.txt")
    app = PreviewApp(workspace=created.path)
    notes, errors = [], []
    app.transcript.note = lambda text, **_: notes.append(text)
    app.transcript.error = lambda text, **_: errors.append(text)
    app.controller.interactive = True

    app.controller.worktree("merge")
    assert notes == [] and app.controller.command_jobs.requested is not None
    label, detail, _ = app.controller.command_jobs.requested
    assert (label, detail) == ("Merging worktree", "feature")

    seen = {}

    async def run():
        task = asyncio.ensure_future(app.controller.command_jobs.perform())
        await asyncio.sleep(0)
        seen["kind"] = app.activity.prompt_kind
        seen["prompt"] = app.activity.prompt
        seen["state"] = app.activity.prompt_state
        seen["busy"] = app.activity.busy
        await task

    asyncio.run(run())
    assert seen == {
        "kind": "system",
        "prompt": "Merging worktree",
        "state": "running",
        "busy": True,
    }
    assert notes == ["merged feature into main"]
    assert app.activity.prompt_state == "done" and not app.activity.busy
    assert app.controller.command_jobs.requested is None

    # A refusal surfaces as a command error and the row ends failed.
    commit(created.path, "README", "theirs\n")
    commit(repo, "README", "ours\n")
    app.controller.worktree("merge")
    asyncio.run(app.controller.command_jobs.perform())
    assert errors and "conflicts" in errors[-1]
    assert app.activity.prompt_state == "failed"
    # Not a model turn, so the editor box's outcome mark is untouched.
    assert app.activity.turn_outcome == ""


def test_worktree_merge_runs_mid_turn_without_taking_the_turns_row(repo):
    """A merge during a turn leaves the turn's live row and busy state alone."""
    import asyncio

    created = worktree.create(repo, "feature")
    commit(created.path, "feature.txt")
    app = PreviewApp(workspace=created.path)
    notes, errors = [], []
    app.transcript.note = lambda text, **_: notes.append(text)
    app.transcript.error = lambda text, **_: errors.append(text)
    app.controller.interactive = True
    app.activity.start_prompt("fix the bug")
    app.activity.busy = True

    app.controller.worktree("merge")
    seen = {}

    async def run():
        task = asyncio.ensure_future(app.controller.command_jobs.perform())
        await asyncio.sleep(0)
        seen["notice"] = app.activity.notice
        await task

    asyncio.run(run())
    assert seen["notice"] == "Merging worktree \u25b8 feature\u2026"
    assert notes == ["merged feature into main"] and not errors
    assert (repo / "feature.txt").exists()
    assert app.activity.prompt == "fix the bug"
    assert app.activity.prompt_kind == "user"
    assert app.activity.prompt_state == "running" and app.activity.busy
    assert app.activity.notice == ""

    # Actions that rewrite or delete the worktree still wait for the turn.
    with pytest.raises(ValueError, match="Wait for the current turn"):
        app.controller.worktree("remove")


def test_module_cli_runs_project_setup_unconditionally(repo, monkeypatch, capsys):
    (repo / ".pcode").mkdir()
    (repo / ".pcode" / "worktree-setup").write_text("touch from-setup\n")
    monkeypatch.chdir(repo)
    assert worktree.main(["new", "cli"]) == 0
    assert (repo / ".worktrees" / "cli" / "from-setup").exists()
    assert "worktree ready" in capsys.readouterr().out
    commit(repo / ".worktrees" / "cli", "f.txt")
    assert worktree.main(["merge", "cli"]) == 0
    assert (repo / "f.txt").exists()
    assert worktree.main(["remove", "cli"]) == 1  # untracked setup output blocks it
    (repo / ".worktrees" / "cli" / "from-setup").unlink()
    assert worktree.main(["remove", "cli"]) == 0
    assert not (repo / ".worktrees" / "cli").exists()
    assert worktree.main(["remove", "cli"]) == 1
    assert "no worktree named cli" in capsys.readouterr().err
    assert worktree.main(["list"]) == 0


def test_conflicts_point_at_resolve_and_the_prompt_names_the_files(repo):
    from prompt_toolkit.completion import CompleteEvent
    from prompt_toolkit.document import Document

    from pcode.commands import SlashCompleter

    created = worktree.create(repo, "feature")
    assert worktree.conflicted_files(created.path) == []
    commit(created.path, "README", "theirs\n")
    commit(repo, "README", "ours\n")
    with pytest.raises(worktree.WorktreeError, match="conflicts .* README; /worktree resolve"):
        worktree.merge(created)
    assert worktree.conflicted_files(created.path) == ["README"]
    with pytest.raises(worktree.WorktreeError, match="already in progress"):
        worktree.merge(created)
    with pytest.raises(worktree.WorktreeError, match="already in progress"):
        worktree.finish(created)

    app = PreviewApp(workspace=created.path, model="test:local")
    app.controller.worktree("resolve")
    prompt = app.controller.skill_requested
    assert "`main` into `feature`" in prompt and "- README" in prompt
    assert "git merge --abort" in prompt
    offline = PreviewApp(workspace=created.path)
    with pytest.raises(ValueError, match="live model"):
        offline.controller.worktree("resolve")

    git(created.path, "checkout", "--theirs", "README")
    git(created.path, "add", "README")
    git(created.path, "commit", "-q", "--no-edit")
    assert worktree.conflicted_files(created.path) == []
    with pytest.raises(ValueError, match="No merge conflicts"):
        app.controller.worktree("resolve")
    assert "merged feature into main" in worktree.finish(created)

    completions = list(
        SlashCompleter(app.registry).get_completions(Document("/worktree re"), CompleteEvent())
    )
    assert {c.text: c.display_meta_text for c in completions} == {
        "resolve": "Ask the model to resolve the conflicts a merge stopped on",
        "remove": "Delete the merged worktree; the branch stays",
    }


def test_clean_removes_only_what_has_nothing_to_lose(repo):
    spent = worktree.create(repo, "spent")
    dirty = worktree.create(repo, "dirty")
    ahead = worktree.create(repo, "ahead")
    locked = worktree.create(repo, "locked")
    (dirty.path / "scratch").write_text("x")  # untracked is still work
    commit(ahead.path, "feature.txt")
    git(repo, "worktree", "lock", str(locked.path))

    report = "\n".join(worktree.clean(repo))
    assert f"removed {spent.path}" in report
    assert f"kept {dirty.path} (uncommitted or untracked files)" in report
    assert f"kept {ahead.path} (1 unmerged commit)" in report
    assert str(locked.path) not in report

    assert not spent.path.exists()
    assert git(repo, "branch", "--list", "spent") == ""
    assert dirty.path.exists() and ahead.path.exists() and locked.path.exists()
    assert "ahead" in git(repo, "branch", "--list", "ahead")
    assert sorted(worktree.clean(repo)) == sorted(
        [
            f"kept {dirty.path} (uncommitted or untracked files)",
            f"kept {ahead.path} (1 unmerged commit)",
        ]
    )


def test_clean_keeps_the_callers_own_worktree_and_prunes_stale_entries(repo):
    import shutil

    mine = worktree.create(repo, "mine")
    other = worktree.create(repo, "other")
    gone = worktree.create(repo, "gone")
    shutil.rmtree(gone.path)

    notes = []
    app = PreviewApp(workspace=mine.path)
    app.transcript.note = lambda text, **_: notes.append(text)
    app.controller.worktree("clean")

    assert notes == [f"removed {other.path}"]
    assert mine.path.exists() and not other.path.exists()
    assert str(gone.path) not in worktree.listing(repo)
    # Called from inside a worktree, the caller's own directory is kept.
    assert worktree.clean(mine.path) == ["nothing to clean"]


def test_clean_reports_nothing_and_refuses_outside_a_repository(repo, tmp_path, capsys):
    assert worktree.clean(repo) == ["nothing to clean"]
    with pytest.raises(worktree.WorktreeError, match="not inside a git repository"):
        worktree.clean(tmp_path / "elsewhere")
    created = worktree.create(repo, "cli-clean")
    with patch("pathlib.Path.cwd", return_value=repo):
        assert worktree.main(["clean"]) == 0
    assert f"removed {created.path}" in capsys.readouterr().out


def test_run_setup_passes_environment(repo, monkeypatch):
    monkeypatch.setenv("KEEP_ME", "yes")
    user_script = preferences_path().parent / "worktree-setup"
    user_script.parent.mkdir(parents=True)
    user_script.write_text('#!/bin/sh\nprintf "%s %s" "$KEEP_ME" "$PCODE_MAIN" > out\n')
    os.chmod(user_script, 0o755)
    created = worktree.create(repo, "env")
    worktree.run_setup(created)
    assert (created.path / "out").read_text() == f"yes {repo}"


def _try_task_creation(parent, result):
    from pcode.task_worktrees import TaskWorktrees

    try:
        TaskWorktrees(Path(parent)).create()
    except worktree.WorktreeError as error:
        result.put(str(error))
    else:
        result.put("created")


@pytest.mark.parametrize("operation", [worktree.remove, worktree.merge, worktree.finish])
def test_generic_lifecycle_holds_parent_lock_after_ownership_check(repo, monkeypatch, operation):
    import multiprocessing

    from pcode import task_worktrees

    parent = worktree.create(repo, "parent")
    commit(parent.path, "result", "parent result")
    original = task_worktrees.children_reason
    checked = False

    def interleaved_check(path):
        nonlocal checked
        reason = original(path)
        if not checked:
            checked = True
            context = multiprocessing.get_context("spawn")
            result = context.Queue()
            process = context.Process(target=_try_task_creation, args=(str(path), result))
            process.start()
            try:
                assert "Another task operation" in result.get(timeout=10)
            finally:
                process.join(10)
                if process.is_alive():
                    process.terminate()
                    process.join()
            assert process.exitcode == 0
        return reason

    monkeypatch.setattr(task_worktrees, "children_reason", interleaved_check)
    operation(parent)
    assert checked
    assert task_worktrees.records(repo) == []


@pytest.mark.parametrize("operation", [worktree.remove, worktree.merge, worktree.finish])
def test_generic_lifecycle_refuses_parent_with_active_task_before_mainline_change(repo, operation):
    from pcode.task_worktrees import TaskWorktrees

    parent = worktree.create(repo, "parent")
    commit(parent.path, "result", "parent result")
    before = git(repo, "rev-parse", "HEAD")
    record = TaskWorktrees(parent.path).create()
    with pytest.raises(worktree.WorktreeError, match="owns task"):
        operation(parent)
    assert git(repo, "rev-parse", "HEAD") == before
    assert parent.path.exists()
    assert Path(record.worktree).exists()


def test_repo_scope_reads_git_files_without_running_git(repo, tmp_path, monkeypatch):
    """Plain checkouts and linked worktrees group from `.git` alone, matching git."""
    linked = worktree.create(repo, "feature").path
    external = tmp_path / "external"
    git(repo, "worktree", "add", "-q", "-b", "external", str(external))
    (linked / "nested").mkdir()
    plain = (tmp_path / "plain").resolve()
    plain.mkdir()
    missing = (tmp_path / "missing").resolve()
    cases = {
        repo: repo,
        repo / ".worktrees": repo,
        linked: repo,
        linked / "nested": repo,
        external: repo,
        plain: plain,
        missing: missing,  # Deleted: grouped by itself, as git -C fails there.
    }
    with patch("pcode.worktree._git", side_effect=AssertionError("ran git")):
        assert {path: worktree.repo_scope(path) for path in cases} == cases
    # Layouts the files can't vouch for still ask git, and get its answer.
    bare = (tmp_path / "bare.git").resolve()
    git(tmp_path, "init", "-q", "--bare", str(bare))
    nested_bare = repo / "inner.git"
    git(repo, "init", "-q", "--bare", str(nested_bare))
    submodule_like = tmp_path / "sub"
    submodule_like.mkdir()
    (submodule_like / ".git").write_text(f"gitdir: {repo / '.git' / 'modules' / 'sub'}\n")
    for path in (bare, nested_bare, repo / ".git", submodule_like):
        assert worktree._read_main_checkout(path) is worktree._ASK_GIT
    assert worktree.repo_scope(bare) == bare
    assert worktree.repo_scope(nested_bare) == nested_bare
    monkeypatch.setenv("GIT_DIR", str(repo / ".git"))
    assert worktree._read_main_checkout(repo) is worktree._ASK_GIT


def test_spoofed_git_commondir_cannot_escape_repo_scope_or_sandbox_roots(repo, tmp_path):
    from pcode import sandbox

    real_wt = worktree.create(repo, "real-wt").path
    assert worktree.repo_scope(real_wt) == repo
    assert repo in sandbox.base_roots(real_wt)

    # Vector 1: spoofed `.git` + `.fakegit/commondir` pointing at `repo/.git`.
    spoof_fake = (tmp_path / "spoof-fake").resolve()
    fakegit = spoof_fake / ".fakegit"
    fakegit.mkdir(parents=True)
    (fakegit / "HEAD").write_text("ref: refs/heads/main\n")
    (fakegit / "commondir").write_text(f"{repo / '.git'}\n")
    (fakegit / "gitdir").write_text(f"{spoof_fake / '.git'}\n")
    (spoof_fake / ".git").write_text("gitdir: .fakegit\n")

    # Vector 2: `.git` file pointing directly at `repo/.git`.
    spoof_direct = (tmp_path / "spoof-direct").resolve()
    spoof_direct.mkdir()
    (spoof_direct / ".git").write_text(f"gitdir: {repo / '.git'}\n")

    # Vector 3: `.git` file pointing at a real worktree admin dir whose `gitdir` points elsewhere.
    spoof_wt = (tmp_path / "spoof-wt").resolve()
    spoof_wt.mkdir()
    (spoof_wt / ".git").write_text(f"gitdir: {repo / '.git' / 'worktrees' / 'real-wt'}\n")

    # Vector 4: `.git` symlink to a real linked worktree's `.git` file.
    spoof_link = (tmp_path / "spoof-link").resolve()
    spoof_link.mkdir()
    (spoof_link / ".git").symlink_to(real_wt / ".git")

    for spoof in (spoof_fake, spoof_direct, spoof_wt, spoof_link):
        assert worktree._read_main_checkout(spoof) is worktree._ASK_GIT
        assert worktree.main_checkout(spoof) is None
        assert worktree.describe(spoof) is None
        assert worktree.repo_scope(spoof) == spoof
        roots = sandbox.base_roots(spoof)
        assert spoof in roots
        assert repo not in roots


@pytest.fixture
def cloned(repo, tmp_path):
    """`repo` with an origin, and a teammate's clone that can push to it."""
    origin, teammate = tmp_path / "origin.git", tmp_path / "teammate"
    git(tmp_path, "clone", "-q", "--bare", str(repo), str(origin))
    git(repo, "remote", "add", "origin", str(origin))
    git(repo, "fetch", "-q", "origin")
    git(tmp_path, "clone", "-q", str(origin), str(teammate))
    git(teammate, "config", "user.email", "t@example.com")
    git(teammate, "config", "user.name", "t")
    return teammate


def push(teammate: Path, name: str) -> str:
    commit(teammate, name)
    git(teammate, "push", "-q", "origin", "HEAD:main")
    return git(teammate, "rev-parse", "HEAD")


def test_create_starts_from_the_remote_mainline_without_moving_the_checkout(repo, cloned):
    before = git(repo, "rev-parse", "main")
    landed = push(cloned, "theirs")
    created = worktree.create(repo, "pcode-fresh")
    assert git(created.path, "rev-parse", "HEAD") == landed
    assert created.note == ""
    assert git(repo, "rev-parse", "main") == before
    assert not (repo / "theirs").exists()
    # No upstream: a plain push must not aim at the mainline.
    assert not git(repo, "for-each-ref", "--format=%(upstream)", "refs/heads/pcode-fresh")

    # Nothing of its own, although the local mainline lacks what it started from.
    assert worktree.unmerged_commits(created) == 0
    assert worktree.clean(repo) == [f"removed {created.path}"]
    assert not git(repo, "branch", "--list", "pcode-fresh")


def test_create_keeps_unpushed_local_commits(repo, cloned):
    commit(repo, "mine")
    ahead = worktree.create(repo, "pcode-ahead")
    assert (ahead.path / "mine").exists() and ahead.note == ""

    push(cloned, "theirs")
    diverged = worktree.create(repo, "pcode-diverged")
    assert git(diverged.path, "rev-parse", "HEAD") == git(repo, "rev-parse", "main")
    assert "unpushed commits and is 1 commit behind origin/main" in diverged.note


def test_create_offline_uses_what_was_fetched_last(repo, cloned):
    landed = push(cloned, "theirs")
    git(repo, "fetch", "-q", "origin")
    git(repo, "remote", "set-url", "origin", str(repo / "gone.git"))
    created = worktree.create(repo, "pcode-offline")
    assert git(created.path, "rev-parse", "HEAD") == landed
    assert created.note == "could not fetch origin/main, so it may be out of date"


def test_create_does_not_wait_long_for_the_remote(repo, cloned, monkeypatch):
    git(repo, "config", "remote.origin.uploadpack", "sleep 30; git-upload-pack")
    monkeypatch.setattr(worktree, "FETCH_TIMEOUT", 0.2)
    assert "could not fetch" in worktree.create(repo, "pcode-slow").note


def test_create_follows_the_mainlines_own_upstream(repo, cloned, tmp_path):
    fork = tmp_path / "fork.git"
    git(tmp_path, "clone", "-q", "--bare", str(repo), str(fork))
    git(repo, "remote", "rename", "origin", "upstream")
    git(repo, "remote", "add", "origin", str(fork))
    git(repo, "fetch", "-q", "--all")
    git(repo, "branch", "-q", "--set-upstream-to=upstream/main", "main")
    landed = push(cloned, "theirs")
    assert git(worktree.create(repo, "x").path, "rev-parse", "HEAD") == landed


def test_create_records_the_branch_to_compare_with(repo):
    git(repo, "branch", "release")

    def recorded(name, base=None):
        path = worktree.create(repo, name, base).path
        git_dir = git(path, "rev-parse", "--path-format=absolute", "--git-dir")
        return (Path(git_dir) / worktree.BASE_FILE).read_text()

    assert recorded("a") == "main\n"
    assert recorded("b", "release") == "release\n"
    assert recorded("c", git(repo, "rev-parse", "HEAD")) == "main\n"


def test_work_merged_only_on_the_remote_is_merged(repo, cloned):
    tree = worktree.create(repo, "pcode-topic")
    commit(tree.path, "one")
    commit(tree.path, "two")
    git(tree.path, "push", "-q", "origin", "pcode-topic")
    assert worktree.unmerged_commits(tree) == 2

    git(cloned, "fetch", "-q")
    git(cloned, "merge", "-q", "--squash", "origin/pcode-topic")
    git(cloned, "commit", "-q", "-m", "squashed")
    push(cloned, "later")
    git(repo, "fetch", "-q", "origin")
    assert worktree.unmerged_commits(tree) == 0
    assert worktree.clean(repo) == [f"removed {tree.path}"]
    # Its own commits are nowhere else, so the branch stays.
    assert git(repo, "branch", "--list", "pcode-topic")


def test_squash_detection_keeps_anything_not_fully_landed(repo):
    tree = worktree.create(repo, "pcode-topic")
    commit(tree.path, "one")
    git(repo, "merge", "-q", "--squash", "pcode-topic")
    git(repo, "commit", "-q", "-m", "squashed")
    assert worktree.unmerged_commits(tree) == 0
    commit(tree.path, "more")
    assert worktree.unmerged_commits(tree) == 2

    # An experiment the branch undid leaves no changes, but was never merged.
    undone = worktree.create(repo, "pcode-undone")
    commit(undone.path, "try")
    git(undone.path, "revert", "--no-edit", "HEAD")
    assert worktree.unmerged_commits(undone) == 2


def test_branch_diff_leaves_out_what_the_remote_already_has(repo, cloned):
    from pcode import git_diff

    push(cloned, "theirs")
    tree = worktree.create(repo, "pcode-topic")
    commit(tree.path, "mine")
    base, _, _ = git_diff._branch_base(tree)
    assert git(tree.path, "diff", "--name-only", base) == "mine"


def test_squash_merged_branch_survives_losing_its_pushed_copy(repo, cloned):
    tree = worktree.create(repo, "pcode-topic")
    commit(tree.path, "one")
    head = git(tree.path, "rev-parse", "HEAD")
    git(tree.path, "push", "-q", "-u", "origin", "pcode-topic")
    git(cloned, "fetch", "-q")
    git(cloned, "merge", "-q", "--squash", "origin/pcode-topic")
    git(cloned, "commit", "-q", "-m", "squashed")
    git(cloned, "push", "-q", "origin", "HEAD:main", ":pcode-topic")
    git(repo, "fetch", "-q", "origin")
    assert worktree.clean(repo) == [f"removed {tree.path}"]
    git(repo, "fetch", "-q", "--prune", "origin")
    assert git(repo, "rev-parse", "pcode-topic") == head


def test_detached_squash_merged_worktree_is_kept(repo, tmp_path):
    path = tmp_path / "detached"
    git(repo, "worktree", "add", "-q", "--detach", str(path))
    commit(path, "one")
    git(repo, "merge", "-q", "--squash", git(path, "rev-parse", "HEAD"))
    git(repo, "commit", "-q", "-m", "squashed")
    assert worktree.clean(repo) == [f"kept {path.resolve()} (1 unmerged commit)"]


def test_create_from_a_base_while_the_mainline_is_detached(repo):
    git(repo, "branch", "release")
    start = git(repo, "rev-parse", "HEAD")
    git(repo, "checkout", "-q", "--detach")
    assert worktree.create(repo, "a", start).path.exists()
    assert worktree.create(repo, "b", "release").path.exists()
    with pytest.raises(worktree.WorktreeError, match="not on a branch"):
        worktree.create(repo, "c")


def test_a_worktree_git_cannot_compare_is_kept(repo, monkeypatch):
    tree = worktree.create(repo, "pcode-topic")
    monkeypatch.setattr(worktree, "_commits_past", lambda *args: None)
    assert worktree.keep_reason(tree).startswith("could not compare")
