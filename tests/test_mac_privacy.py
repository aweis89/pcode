"""Folders macOS asks about first: finding them, trying them, and saying what holds things up."""

import asyncio
import shlex
import sys
from pathlib import Path

import pytest
from test_jobs import results_of, runtime_with

from pcode import mac_privacy, mobile_start


@pytest.fixture
def home(tmp_path, monkeypatch):
    """A home folder of our own: these tests must never touch the real one's guarded folders."""
    home = tmp_path / "home"
    for name in (*mac_privacy.FOLDERS, "code"):
        (home / name / "project").mkdir(parents=True)
    monkeypatch.setenv("HOME", str(home))
    monkeypatch.setattr(mac_privacy, "_MAC", True)
    monkeypatch.setattr(mac_privacy, "PROBE_SECONDS", 0.3)
    return home


def probe(monkeypatch, script):
    """What listing a folder does: `$1` is the folder."""
    monkeypatch.setattr(mac_privacy, "_LIST", ("/bin/sh", "-c", script, "probe"))


HANG = "exec sleep 30"
REFUSE = 'echo "ls: $1: Operation not permitted" >&2; exit 1'


def test_a_project_is_guarded_by_where_it_really_is(home):
    (home / "code" / "link").symlink_to(home / "Documents" / "project")
    assert mac_privacy.guarded(home / "Documents") == "Documents"
    assert mac_privacy.guarded(home / "code" / "link") == "Documents"
    assert mac_privacy.guarded(home / "downloads" / "new") == "Downloads"
    assert mac_privacy.guarded(home / "code" / "project") is None
    assert mac_privacy.guarded(home) is None


def test_elsewhere_than_macos_nothing_is_guarded(home, monkeypatch):
    monkeypatch.setattr(mac_privacy, "_MAC", False)
    assert mac_privacy.guarded(home / "Documents") is None
    assert mac_privacy.waiting_on("find ~", home) is None


def test_trying_a_folder_tells_allowed_denied_and_unanswered_apart(home, monkeypatch):
    folder = home / "Documents"
    assert mac_privacy.access(folder) == mac_privacy.READABLE
    assert mac_privacy.access(folder / "gone") == mac_privacy.READABLE
    probe(monkeypatch, REFUSE)
    assert mac_privacy.access(folder) == mac_privacy.DENIED
    probe(monkeypatch, HANG)
    assert mac_privacy.access(folder) == mac_privacy.WAITING


@pytest.mark.parametrize(
    ("command", "names"),
    [
        ("ls ~/Documents", ["Documents"]),
        ('git -C "$HOME/Documents/x" log; ls ${HOME}/desktop', ["Desktop", "Documents"]),
        ("cat {home}/Downloads/a.txt", ["Downloads"]),
        ("find ~ -name x", [*mac_privacy.FOLDERS]),
        ("cd /; rg -l foo $HOME", [*mac_privacy.FOLDERS]),
        ('du -sh "{home}"', [*mac_privacy.FOLDERS]),
        ("ls '{home}/Documents'", ["Documents"]),
        ("git commit -m 'grep fix for ~ and ~/Documents paths'", []),
        ("find ~/code -name x", []),
        ("cd ~ && make", []),
        ("make Documents", []),
        ("ls /srv~/Documents", []),
        ("ls ~/DocumentsOld", []),
        ("find . -name x; cd ~", []),
    ],
)
def test_only_folders_a_command_reads_are_tried(home, monkeypatch, command, names):
    probe(monkeypatch, HANG)
    command = command.replace("{home}", str(home))
    assert mac_privacy.waiting_on(command, home / "code") == (names or [None])[0]


def test_the_folder_a_command_runs_in_counts(home, monkeypatch):
    probe(monkeypatch, HANG)
    assert mac_privacy.waiting_on("make", home / "Desktop" / "project") == "Desktop"


def test_a_folder_that_answers_does_not_hide_one_that_waits(home, monkeypatch):
    probe(monkeypatch, f'case "$1" in */Documents) {HANG};; esac')
    assert mac_privacy.waiting_on("find ~", home / "code") == "Documents"


def slow(text=""):
    return f"{shlex.quote(sys.executable)} -c 'import time; time.sleep(60)' {text}"


@pytest.mark.parametrize(
    ("script", "text", "hinted"),
    [(HANG, "~/Documents", True), ("exit 0", "~/Documents", False), (HANG, "", False)],
)
def test_a_wait_that_ends_says_when_macos_may_be_asking(
    home, tmp_path, monkeypatch, script, text, hinted
):
    probe(monkeypatch, script)
    monkeypatch.setattr("pcode.shell_tools._SLOW_SECONDS", 0.0)
    calls = [
        ("shell", {"command": slow(text), "timeout": 0.5}),
        ("wait_for_job", {"job_id": "j1", "timeout": 0.5}),
        ("job_output", {"job_id": "j1"}),
    ]
    workspace = tmp_path / "workspace"
    workspace.mkdir()
    runtime = runtime_with(calls, workspace)
    try:
        results = results_of(runtime)
        assert len(results) == 3
        for each in results:
            assert ("macOS blocks reads of ~/Documents" in each.result) is hinted
        assert runtime.jobs.get("j1").running
    finally:
        runtime.jobs.stop_all()


def test_a_command_that_ends_during_the_check_reports_its_result(home, tmp_path, monkeypatch):
    probe(monkeypatch, HANG)
    monkeypatch.setattr(mac_privacy, "PROBE_SECONDS", 3.0)
    source = "import time; time.sleep(1.5); print('done')"
    line = f"{shlex.quote(sys.executable)} -c {shlex.quote(source)} ~/Documents"
    runtime = runtime_with([("shell", {"command": line, "timeout": 0.3})], tmp_path)
    (result,) = results_of(runtime)
    assert "done" in result.result and "running" not in result.result


def test_an_interrupt_during_the_check_stops_the_command(home, tmp_path, monkeypatch):
    probe(monkeypatch, HANG)
    checking = asyncio.Event()

    async def note(job):
        checking.set()
        await asyncio.sleep(30)

    monkeypatch.setattr("pcode.shell_tools._prompt_note", note)
    runtime = runtime_with([("shell", {"command": slow(), "timeout": 0.3})], tmp_path)

    async def run():
        async def go():
            async for _ in runtime.stream("go"):
                pass

        task = asyncio.create_task(go())
        async with asyncio.timeout(10):
            await checking.wait()
            assert runtime.jobs.get("j1").waiting
            runtime.jobs.cancel_policy = "stop"
            task.cancel()
            await asyncio.gather(task, return_exceptions=True)

    before = runtime.jobs.cancel_policy
    try:
        asyncio.run(run())
        assert runtime.jobs.get("j1").stopped
    finally:
        runtime.jobs.cancel_policy = before
        runtime.jobs.stop_all()


@pytest.mark.parametrize(
    ("script", "message"), [(HANG, "Click Allow there"), (REFUSE, "allow it for Python")]
)
def test_a_phone_is_told_at_once_why_a_project_cannot_open(home, monkeypatch, script, message):
    def never(folder):
        raise AssertionError("read the project's environment")

    monkeypatch.setattr("pcode.remote.workspace_env", never)
    probe(monkeypatch, script)
    with pytest.raises(mobile_start.StartError, match=message):
        asyncio.run(mobile_start.start_session(str(home / "Documents" / "project"), spawned=print))


@pytest.mark.parametrize("folder", ["Documents", "code"])
def test_a_phone_opens_a_project_macos_lets_it_read(home, monkeypatch, folder):
    # Unreadable, but only the guarded one is tried at all.
    probe(monkeypatch, "exit 0" if folder == "Documents" else HANG)
    asyncio.run(mobile_start._check_readable(Path(home / folder / "project")))
