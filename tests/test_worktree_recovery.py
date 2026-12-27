# ruff: noqa: F811 (`repo` is a fixture)
"""A deleted session worktree comes back, silently only when nothing can have been lost."""

import asyncio
import os
import shutil
import signal
import subprocess
import sys
import threading
import time
from pathlib import Path

import pytest
from pydantic_ai.messages import ToolReturnPart, UserPromptPart
from pydantic_ai.models.function import DeltaToolCall, FunctionModel
from test_worktree_exit import commit, git, make, repo  # noqa: F401

from pcode import worktree, worktree_recovery
from pcode.agent import create_agent
from pcode.app import _resume_workspace
from pcode.session_paths import workspace_present
from pcode.sessions import SavedSession, SessionError
from pcode.task_worktrees import parent_operation
from pcode.worktree_recovery import Notice, restore, take_notice


def leave(created, session, **kw):
    notes = []
    worktree.leave_worktree(created.path, session, ask=None, notify=notes.append, **kw)
    return " ".join(notes)


@pytest.mark.parametrize("hibernate", [False, True])
def test_a_session_opened_after_the_first_check_keeps_its_worktree(
    repo,
    tmp_path,
    monkeypatch,
    hibernate,
):
    """The old host asks again under the lock its successor waits for."""
    created, session, _ = make(repo, tmp_path, turns=1)
    session.close()
    successors = []
    real = worktree.remove

    def remove(linked, **kw):
        successors.append(SavedSession.open(session.info.id, tmp_path / "sessions"))
        return real(linked, **kw)

    monkeypatch.setattr(worktree, "remove", remove)
    try:
        assert "is open again" in leave(created, session, hibernate=hibernate)
        assert workspace_present(created.path)
        assert successors[0].info.workspace == str(created.path)
    finally:
        successors[0].close()


def test_a_session_opened_while_its_worktree_goes_waits_and_gets_it_back(
    repo,
    tmp_path,
    monkeypatch,
    capsys,
):
    created, session, _ = make(repo, tmp_path, turns=1)
    session.info.project = str(repo)
    session.save_info()
    session.close()
    removing = threading.Event()
    real = worktree._remove

    def slow(*args, **kw):
        removing.set()
        time.sleep(0.5)  # The successor opens here: past the check, before the end.
        return real(*args, **kw)

    monkeypatch.setattr(worktree, "_remove", slow)
    old = threading.Thread(target=leave, args=(created, session), kwargs={"hibernate": True})
    old.start()
    assert removing.wait(10)
    successor = SavedSession.open(session.info.id, tmp_path / "sessions")
    try:
        assert _resume_workspace(successor.info, None) == created.path
        old.join(10)
        assert workspace_present(created.path)
        assert take_notice(created.path) is None, "nothing was lost, so nothing is said"
    finally:
        successor.close()


def test_resuming_never_moves_to_the_main_checkout_during_a_removal(
    repo,
    tmp_path,
    monkeypatch,
):
    created, session, _ = make(repo, tmp_path, turns=1)
    session.info.project = str(repo)
    session.close()
    worktree.remove(created)
    monkeypatch.setattr(worktree_recovery, "REMOVAL_WAIT", 0.1)
    with (
        parent_operation(created.path, repo),
        pytest.raises(worktree.WorktreeBusy, match="being removed"),
    ):
        _resume_workspace(session.info, None)


def test_a_verified_removal_is_restored_without_a_word(repo, tmp_path):
    created, session, _ = make(repo, tmp_path, turns=1)
    session.close()
    assert "removed untouched" in leave(created, session, hibernate=True)
    assert restore(created.path) is None
    assert workspace_present(created.path) and take_notice(created.path) is None


def test_an_old_receipt_does_not_vouch_for_a_later_checkout(repo, tmp_path):
    created, session, _ = make(repo, tmp_path, turns=1)
    session.close()
    leave(created, session, hibernate=True)
    restore(created.path)
    git(repo, "worktree", "remove", "--force", str(created.path))
    assert "may be lost" in restore(created.path)


def test_deleting_the_folder_keeps_commits_and_staged_files(repo):
    created = worktree.create(repo, "pcode-abc")
    commit(created.path, "kept.txt")
    (created.path / "staged.txt").write_text("staged\n")
    git(created.path, "add", "staged.txt")
    (created.path / "new.txt").write_text("gone\n")
    shutil.rmtree(created.path)
    notice = restore(created.path)
    assert "may be lost" in notice and "staged" in notice
    assert (created.path / "kept.txt").exists()
    assert (created.path / "staged.txt").read_text() == "staged\n"
    assert git(created.path, "status", "--porcelain") == "A  staged.txt"
    assert take_notice(created.path, "one") == Notice(notice), "nothing for the user to do"
    assert take_notice(created.path, "one") is None, "delivered once"
    assert take_notice(created.path, "fork").text == notice, "a session sharing it hears it too"
    assert take_notice(created.path, "new", time.time()) is None, "not one started since"


def test_restoring_one_worktree_keeps_what_is_known_of_another(repo):
    first, second = (worktree.create(repo, name) for name in ("pcode-one", "pcode-two"))
    (second.path / "staged.txt").write_text("staged\n")
    git(second.path, "add", "staged.txt")
    shutil.rmtree(first.path)
    shutil.rmtree(second.path)
    restore(first.path)
    restore(second.path)
    assert (second.path / "staged.txt").exists()


def test_a_deleted_branch_comes_back_at_its_last_commit(repo):
    created = worktree.create(repo, "pcode-abc")
    commit(created.path, "work.txt")
    tip = git(created.path, "rev-parse", "HEAD")
    shutil.rmtree(created.path)
    git(repo, "update-ref", "-d", "refs/heads/pcode-abc")
    # The registration names only the branch, so its reflog is what is left.
    assert "commits not merged" not in restore(created.path)
    assert git(created.path, "rev-parse", "HEAD") == tip
    assert git(created.path, "branch", "--show-current") == "pcode-abc"


def test_a_checkout_on_another_branch_comes_back_on_it(repo):
    created = worktree.create(repo, "pcode-abc")
    git(created.path, "switch", "-qc", "fix/thing")
    commit(created.path, "work.txt")
    shutil.rmtree(created.path)
    restore(created.path)
    assert git(created.path, "branch", "--show-current") == "fix/thing"
    assert (created.path / "work.txt").exists()


def test_restore_works_while_the_mainline_is_on_no_branch(repo):
    created = worktree.create(repo, "pcode-abc")
    commit(created.path, "work.txt")
    shutil.rmtree(created.path)
    git(repo, "checkout", "-q", "--detach")
    restore(created.path)
    assert (created.path / "work.txt").exists()


def test_a_running_turn_gets_the_same_commit_back(repo, tmp_path):
    created, session, _ = make(repo, tmp_path, turns=1)
    session.close()
    tip = git(created.path, "rev-parse", "HEAD")
    leave(created, session, hibernate=True)
    commit(repo, "newer.txt")
    assert restore(created.path, at_tip=True) is None
    assert git(created.path, "rev-parse", "HEAD") == tip


def test_a_half_removed_folder_is_no_workspace_and_its_files_are_kept(repo):
    created = worktree.create(repo, "pcode-abc")
    git(repo, "worktree", "remove", str(created.path))
    created.path.mkdir()
    (created.path / "late.txt").write_text("written during the removal\n")
    assert not workspace_present(created.path)
    notice = restore(created.path)
    aside = created.path.with_name("pcode-abc.leftover-1")
    assert str(aside) in notice
    warning = take_notice(created.path).warning
    assert str(aside) in warning and "may be lost" not in warning
    assert (aside / "late.txt").read_text() == "written during the removal\n"
    assert workspace_present(created.path)


def test_a_partial_removal_says_so_and_leaves_no_receipt(repo, monkeypatch):
    created = worktree.create(repo, "pcode-abc")
    real = worktree._git

    def stops_partway(cwd, *args, **kw):
        result = real(cwd, *args, **kw)
        if args[:2] == ("worktree", "remove"):
            created.path.mkdir()
            (created.path / "late.txt").write_text("x")
            result.returncode, result.stderr = 255, "Directory not empty"
        return result

    with monkeypatch.context() as patched:
        patched.setattr(worktree, "_git", stops_partway)
        with pytest.raises(worktree.WorktreeError, match="removed only part"):
            worktree.remove(created, in_use=lambda: "")
    assert "may be lost" in restore(created.path)


def test_the_sweep_keeps_what_restoring_needs(repo, tmp_path):
    created = worktree.create(repo, "pcode-abc")
    (created.path / "staged.txt").write_text("staged\n")
    git(created.path, "add", "staged.txt")
    shutil.rmtree(created.path)
    worktree.sweep(repo, tmp_path / "sessions")
    restore(created.path)
    assert (created.path / "staged.txt").exists()


def run_turn(app, agent, respond):
    """A turn as the controller runs one: watched, restored, then the agent."""

    async def turn():
        await app.controller.workspace_keeper.start_turn()
        return await agent.run("go", model=FunctionModel(stream_function=respond))

    return asyncio.run(turn())


def parts(messages, kind):
    return [part for message in messages for part in message.parts if isinstance(part, kind)]


@pytest.mark.parametrize("lossy", [False, True])
def test_a_turn_survives_its_worktree_going_away(
    repo,
    tmp_path,
    monkeypatch,
    lossy,
):
    """Nothing lost: the call just runs. Otherwise it does not, and the model hears why."""
    monkeypatch.delenv("EXA_API_KEY", raising=False)
    created, session, app = make(repo, tmp_path, turns=1)
    warnings, notes = [], []
    app.transcript.warning = lambda text, **_: warnings.append(text)
    app.transcript.note = notes.append
    agent = create_agent("test", created.path)
    seen = []

    async def respond(messages, info):
        seen.append(messages)
        if len(seen) == 1:
            if lossy:
                shutil.rmtree(created.path)
            else:
                worktree.remove(created, in_use=lambda: "", drop_branch=True)
            yield {0: DeltaToolCall(name="read_file", json_args='{"path": "README"}')}
        else:
            yield "done"

    try:
        assert run_turn(app, agent, respond).output == "done"
    finally:
        session.close()
    answer = str(parts(seen[1], ToolReturnPart)[-1].content)
    if lossy:
        assert "Not run." in answer and "may be lost" in answer
        assert notes == ["Worktree recreated"]
    else:
        assert "hello" in answer
        assert notes == []
    assert warnings == []


def test_a_turn_survives_a_tool_deleting_the_worktree(repo, tmp_path, monkeypatch):
    """The next model request reads the folder again, before any tool call would."""
    monkeypatch.delenv("EXA_API_KEY", raising=False)
    created, session, app = make(repo, tmp_path, turns=1)
    app.transcript.warning = lambda text, **_: None
    agent = create_agent("test", created.path)
    seen = []

    async def respond(messages, info):
        seen.append(messages)
        if len(seen) == 1:
            command = f"cd {repo} && git worktree remove .worktrees/pcode-abc && echo removed"
            yield {0: DeltaToolCall(name="shell", json_args=f'{{"command": "{command}"}}')}
        else:
            yield "done"

    try:
        assert run_turn(app, agent, respond).output == "done"
    finally:
        session.close()
    assert "removed" in str(parts(seen[1], ToolReturnPart)[-1].content)
    assert "may be lost" in str(parts(seen[1], UserPromptPart))


def test_the_next_turn_is_told_what_another_process_restored(
    repo,
    tmp_path,
    monkeypatch,
):
    monkeypatch.delenv("EXA_API_KEY", raising=False)
    created, session, app = make(repo, tmp_path, turns=1)
    warnings, notes = [], []
    app.transcript.warning = lambda text, **_: warnings.append(text)
    app.transcript.note = notes.append
    agent = create_agent("test", created.path)
    shutil.rmtree(created.path)
    restore(created.path)
    seen = []

    async def respond(messages, info):
        seen.append(messages)
        yield "done"

    try:
        run_turn(app, agent, respond)
        run_turn(app, agent, respond)
    finally:
        session.close()
    assert notes == ["Worktree recreated"] and warnings == []
    assert "may be lost" in str(parts(seen[0], UserPromptPart))
    assert "may be lost" not in str(parts(seen[1], UserPromptPart))


def test_the_user_is_warned_only_of_what_needs_them(repo, tmp_path):
    created, session, app = make(repo, tmp_path, turns=1)
    warnings, notes = [], []
    app.transcript.warning = lambda text, **_: warnings.append(text)
    app.transcript.note = notes.append
    git(repo, "worktree", "remove", str(created.path))
    created.path.mkdir()
    (created.path / "late.txt").write_text("x")
    try:
        asyncio.run(app.controller.workspace_keeper.start_turn())
    finally:
        session.close()
    aside = created.path.with_name("pcode-abc.leftover-1")
    assert notes == []
    assert warnings == [f"Worktree recreated. Files still in the old folder were moved to {aside}."]
    assert "may be lost" in app.controller.workspace_keeper.notes[0], "the model hears it all"


def test_two_processes_racing_never_leave_a_session_without_its_worktree(
    repo,
    tmp_path,
):
    """Real processes and locks: whoever wins, the opener ends up in the worktree."""
    root = tmp_path / "sessions"
    leaver = """
import sys
from pathlib import Path
from pcode import worktree
from pcode.sessions import SavedSession
session = SavedSession.open(sys.argv[1], Path(sys.argv[2]))
print("ready", flush=True); sys.stdin.readline()
session.close()
path = Path(session.info.workspace)
worktree.leave_worktree(path, session, ask=None, notify=print, hibernate=True)
"""
    for delay in (0.0, 0.05, 0.15):
        created = worktree.create(repo, f"pcode-r{int(delay * 100)}")
        session = SavedSession.create("test:local", created.path, root)
        session.info.turns, session.info.project = 1, str(repo)
        session.save_info()
        session.close()
        old = subprocess.Popen(
            [sys.executable, "-c", leaver, session.info.id, str(root)],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            text=True,
        )
        assert old.stdout.readline() == "ready\n"
        old.stdin.write("\n")
        old.stdin.flush()
        time.sleep(delay)
        while True:
            try:
                successor = SavedSession.open(session.info.id, root)
                break
            except SessionError:
                time.sleep(0.005)
        try:
            assert _resume_workspace(successor.info, None) == created.path
            old.communicate(timeout=30)
            assert workspace_present(created.path)
            assert Path(successor.info.workspace) == created.path
        finally:
            successor.close()


def test_a_second_opener_hears_the_notice_while_setup_still_runs(repo, monkeypatch):
    created = worktree.create(repo, "pcode-abc")
    shutil.rmtree(created.path)
    heard = []

    def setup(tree, stream=None):
        heard.append(take_notice(tree.path, "other"))
        raise worktree.WorktreeError("setup exited 1")

    monkeypatch.setattr(worktree, "run_setup", setup)
    restore(created.path)
    assert "may be lost" in heard[0].text
    assert "setup exited 1" in take_notice(created.path, "other").warning


def test_a_failing_checkout_hook_does_not_make_the_restore_silent(repo):
    created = worktree.create(repo, "pcode-abc")
    (created.path / "staged.txt").write_text("staged\n")
    git(created.path, "add", "staged.txt")
    shutil.rmtree(created.path)
    hook = repo / ".git" / "hooks" / "post-checkout"
    hook.parent.mkdir(exist_ok=True)
    hook.write_text("#!/bin/sh\necho no lfs >&2\nexit 1\n")
    hook.chmod(0o755)
    notice = restore(created.path, ("owner",))
    assert "no lfs" in notice and "may be lost" in notice
    assert (created.path / "staged.txt").exists()
    assert worktree.owners_of(worktree.describe(created.path)) == {"owner"}


def test_a_folder_git_forgot_but_could_not_empty_is_recovered(repo):
    created = worktree.create(repo, "pcode-abc")
    (repo / ".git" / "info" / "exclude").write_text("cache/\n/.worktrees/\n")
    cache = created.path / "cache"
    cache.mkdir()
    (cache / "f").write_text("x")
    cache.chmod(0o555)
    try:
        with pytest.raises(worktree.WorktreeError, match="removed only part"):
            worktree.remove(created, in_use=lambda: "")
        assert not workspace_present(created.path)
        assert "leftover-1" in restore(created.path)
        assert git(created.path, "status", "--porcelain") == ""
    finally:
        for folder in repo.glob(".worktrees/*/cache"):
            folder.chmod(0o755)


def test_a_removal_cut_short_is_undone(repo, tmp_path):
    created, session, _ = make(repo, tmp_path, turns=1)
    marker = worktree._removing_marker(created)
    marker.touch()
    (created.path / "README").unlink()
    session.close()
    assert restore(created.path) is None
    assert (created.path / "README").exists() and not marker.exists()
    (created.path / "README").unlink()  # The session's own deletion, later on.
    restore(created.path)
    assert not (created.path / "README").exists()


def test_the_lock_lasts_as_long_as_the_git_that_deletes(repo):
    """Killing the host does not stop its `git worktree remove`."""
    code = """
import subprocess, sys, os
from pathlib import Path
from pcode.task_worktrees import parent_operation
with parent_operation(Path(sys.argv[1]), Path(sys.argv[2])) as lock:
    subprocess.Popen(["sleep", "30"], pass_fds=(lock,), stdout=subprocess.DEVNULL)
    print("ready", flush=True)
    os._exit(1)
"""
    created = worktree.create(repo, "pcode-abc")
    holder = subprocess.Popen(
        [sys.executable, "-c", code, str(created.path), str(repo)],
        stdout=subprocess.PIPE,
        text=True,
        start_new_session=True,
    )
    assert holder.stdout.readline() == "ready\n"
    holder.wait(10)
    try:
        with pytest.raises(worktree.WorktreeBusy), parent_operation(created.path, repo):
            pass
    finally:
        os.killpg(holder.pid, signal.SIGKILL)


def test_opening_a_checkout_drops_the_receipt_of_an_earlier_one(repo, tmp_path):
    created, session, _ = make(repo, tmp_path, turns=1)
    session.close()
    leave(created, session, hibernate=True)
    git(repo, "worktree", "add", "-q", "-b", "pcode-abc", str(created.path))
    worktree_recovery.wait_for_removal(created.path)
    git(repo, "worktree", "remove", "--force", str(created.path))
    assert "may be lost" in restore(created.path)


def test_a_failed_restore_keeps_what_it_knew(repo):
    created = worktree.create(repo, "pcode-abc")
    (created.path / "staged.txt").write_text("staged\n")
    git(created.path, "add", "staged.txt")
    shutil.rmtree(created.path)
    real = worktree.create
    with pytest.MonkeyPatch.context() as patched:

        def fail(*args, **kw):
            raise worktree.WorktreeError("no")

        patched.setattr(worktree, "create", fail)
        assert restore(created.path) is None
    assert worktree.create is real and not created.path.exists()
    assert "staged" in restore(created.path)
    assert (created.path / "staged.txt").exists()


def test_a_detached_checkout_names_what_it_could_not_bring_back(repo):
    created = worktree.create(repo, "pcode-abc")
    git(created.path, "checkout", "-q", "--detach")
    commit(created.path, "loose.txt")
    tip = git(created.path, "rev-parse", "HEAD")
    (created.path / "staged.txt").write_text("staged\n")
    git(created.path, "add", "staged.txt")
    shutil.rmtree(created.path)
    notice = restore(created.path)
    assert tip[:12] in notice and tip[:12] in take_notice(created.path).warning
    tree = notice.split("is in git tree ")[1].split(".")[0]
    assert "staged.txt" in git(repo, "ls-tree", "--name-only", tree)


def test_relative_worktree_paths_are_recovered(repo):
    git(repo, "config", "worktree.useRelativePaths", "true")
    created = worktree.create(repo, "pcode-abc")
    commit(created.path, "work.txt")
    assert workspace_present(created.path)
    shutil.rmtree(created.path)
    notice = restore(created.path)
    assert (created.path / "work.txt").exists()
    assert take_notice(created.path).text == notice


def test_an_unknown_last_commit_is_said_to_be_unknown(repo):
    created = worktree.create(repo, "pcode-abc")
    git(created.path, "switch", "-qc", "feature")
    commit(created.path, "work.txt")
    git(repo, "worktree", "remove", str(created.path))
    assert "a branch other than pcode-abc" in restore(created.path)


def test_a_side_question_leaves_a_worktree_being_finished_alone(repo, tmp_path, monkeypatch):
    created, session, app = make(repo, tmp_path)
    controller = app.controller

    def finish(linked):
        worktree.remove(linked)
        asyncio.run(controller.workspace_keeper.start_side_question())
        raise worktree.WorktreeError("refused")

    with pytest.raises(worktree.WorktreeError), controller._removing_workspace():
        finish(created)
    session.close()
    assert not created.path.exists()
    assert controller.workspace_removed is False, "a failure gives it back"
