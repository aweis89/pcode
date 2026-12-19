"""The terminal's copy of a host's journal and jobs, for hosts whose disk it cannot read."""

import asyncio
import base64
import json
import shutil
import tempfile
from pathlib import Path

import pytest
from test_session_host import Script, attach, start_host, stop_host, until

from pcode.host_mirror import LOG_TAIL, MIRROR_ENV, MirrorSink, MirrorSource, mirror_first
from pcode.remote import JobsView
from pcode.runtime import EditCompleted, Message, TextDelta


@pytest.fixture
def host_dir(monkeypatch):
    directory = Path(tempfile.mkdtemp(prefix="pcm-", dir="/tmp"))
    monkeypatch.setenv("PCODE_HOST_DIR", str(directory))
    yield directory
    shutil.rmtree(directory, ignore_errors=True)


def sync(source: MirrorSource, sink: MirrorSink, session: Path | None, jobs: Path | None = None):
    delta = source.delta(str(session or ""), str(jobs or ""))
    if delta is not None:
        sink.apply(json.loads(json.dumps(delta)))  # As it crosses the channel.
    return delta


def test_the_transcript_is_copied_in_whole_records_and_follows_appends(tmp_path):
    session = tmp_path / "host" / "20261219-abc"
    session.mkdir(parents=True)
    (session / "session.json").write_text('{"id": "x"}')
    transcript = session / "transcript.jsonl"
    transcript.write_bytes(b'{"kind": "a"}\n{"kind": "b"')  # Second line still being written.
    source, sink = MirrorSource(), MirrorSink(tmp_path / "mirror")
    sync(source, sink, session)
    copy = Path(sink.session_dir(str(session)))
    assert (copy / "transcript.jsonl").read_bytes() == b'{"kind": "a"}\n'
    assert (copy / "session.json").read_text() == '{"id": "x"}'
    assert sync(source, sink, session) is None  # Nothing new, nothing sent.
    with transcript.open("ab") as file:
        file.write(b'}\n{"kind": "c"}\n')
    sync(source, sink, session)
    assert (copy / "transcript.jsonl").read_bytes() == transcript.read_bytes()
    # A replaced journal (a rewrite) is sent again from its start.
    transcript.unlink()
    transcript.write_bytes(b'{"kind": "z"}\n')
    sync(source, sink, session)
    assert (copy / "transcript.jsonl").read_bytes() == b'{"kind": "z"}\n'


def test_job_state_and_the_tail_of_each_log_are_copied(tmp_path):
    home = tmp_path / "jobs" / "123"
    (home / "j1").mkdir(parents=True)
    registry = {
        "jobs": {
            "j1": {
                "command": "make test",
                "directory": str(home / "j1"),
                "supervisor_pid": 99999,
                "started_at": 1.0,
            }
        }
    }
    (home / "registry.json").write_text(json.dumps(registry))
    (home / "j1" / "output.log").write_bytes(b"x" * (LOG_TAIL + 10) + b"\nend")
    source, sink = MirrorSource(), MirrorSink(tmp_path / "mirror")
    sync(source, sink, None, home)
    view = JobsView(Path(sink.jobs_dir(str(home))), mirrored=True)
    view.refresh()
    job = view.get("j1")
    assert job.running and job.output_path.parent == sink.root / "jobs" / "j1"
    output, _ = view.read_output(job)
    assert output.endswith("\nend") and job.output_path.stat().st_size == LOG_TAIL
    (home / "j1" / "status.json").write_text('{"pid": 5, "exit_code": 0, "ended_at": 2.0}')
    with (home / "j1" / "output.log").open("ab") as file:
        file.write(b" more")
    sync(source, sink, None, home)
    view.refresh()
    assert view.get("j1").exit_code == 0
    assert view.read_output(job)[0].endswith("end more")


def test_deltas_stay_within_a_byte_budget_and_carry_whole_records(tmp_path, monkeypatch):
    """However long the journal, no single notification can outgrow the line limit."""
    from pcode import host_mirror

    monkeypatch.setattr(host_mirror, "DELTA_BUDGET", 40)
    session = tmp_path / "20261219-abc"
    session.mkdir()
    records = b"".join(b'{"kind": "r%d"}\n' % i for i in range(20))
    (session / "transcript.jsonl").write_bytes(records)
    source, sink = MirrorSource(), MirrorSink(tmp_path / "mirror")
    copy = Path(sink.session_dir(str(session))) / "transcript.jsonl"
    sizes = []
    while (delta := source.delta(str(session), "")) is not None:
        sizes.append(sum(len(base64.b64decode(f["data"])) for f in delta["files"]))
        sink.apply(json.loads(json.dumps(delta)))
        assert copy.read_bytes().endswith(b"\n")  # Never half a record.
    assert copy.read_bytes() == records
    assert len(sizes) > 1 and max(sizes) <= 40


def test_an_adopted_jobs_files_are_found_where_they_really_are(tmp_path):
    """A job adopted from another process keeps that process's directory, maybe named j1 too."""
    home = tmp_path / "jobs" / "200"
    elsewhere = tmp_path / "jobs" / "100" / "j1"
    for directory in (home / "j1", elsewhere):
        directory.mkdir(parents=True)
    (home / "j1" / "output.log").write_text("mine\n")
    (elsewhere / "output.log").write_text("adopted\n")
    entry = {"command": "x", "supervisor_pid": 99999, "started_at": 1.0}
    registry = {
        "jobs": {
            "j1": {**entry, "directory": str(home / "j1")},
            "j2": {**entry, "directory": str(elsewhere)},
        }
    }
    (home / "registry.json").write_text(json.dumps(registry))
    local = JobsView(home)
    local.refresh()
    assert local.read_output(local.get("j2"))[0] == "adopted\n"
    source, sink = MirrorSource(), MirrorSink(tmp_path / "mirror")
    sync(source, sink, None, home)
    mirrored = JobsView(Path(sink.jobs_dir(str(home))), mirrored=True)
    mirrored.refresh()
    assert mirrored.read_output(mirrored.get("j1"))[0] == "mine\n"
    assert mirrored.read_output(mirrored.get("j2"))[0] == "adopted\n"


def test_a_copy_that_cannot_be_written_is_cleared_for_a_full_resend(tmp_path):
    sink = MirrorSink(tmp_path / "mirror")
    (sink.root / "jobs").write_text("a file where a directory belongs")
    assert not sink.apply({"files": [{"path": "jobs/j1/output.log", "data": "eA=="}]})
    assert list(sink.root.iterdir()) == []
    source = MirrorSource()
    session = tmp_path / "20261219-abc"
    session.mkdir()
    (session / "session.json").write_text("{}")
    assert source.delta(str(session), "") is not None
    assert source.delta(str(session), "") is None
    source.reset()
    assert source.delta(str(session), "") is not None


def test_a_host_cannot_write_outside_the_mirror(tmp_path):
    sink = MirrorSink(tmp_path / "mirror")
    for path in ("../escape", "session/../../escape", "/etc/passwd", "session/.hidden"):
        sink.apply({"files": [{"path": path, "mode": "replace", "data": "eA=="}]})
    assert not (tmp_path / "escape").exists()
    assert [p.name for p in sink.root.rglob("*")] == []


def test_only_view_calls_that_read_the_disk_wait_for_the_mirror():
    edit = EditCompleted("c1", "a.py", "edit", "", 1, 1)
    assert mirror_first("turn_event", (edit,))
    assert not mirror_first("turn_event", (TextDelta("hi"),))
    assert mirror_first("replay_conversation", ())
    assert not mirror_first("redraw", ())


def test_a_mirroring_terminal_reads_the_conversation_from_its_copy(tmp_path, host_dir, monkeypatch):
    monkeypatch.setenv(MIRROR_ENV, "1")
    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path / "state"))

    async def run():
        host = await start_host("aaaa2222", tmp_path, Script())
        try:
            terminal, view, _ = await attach(host)
            assert terminal.mirror is not None
            terminal.submit("hello", "queue")
            await until(lambda: view.count("after_turn"))
            assert Message("Echo: hello") in view.events()
            saved = host.controller.runtime.session
            await until(lambda: terminal.runtime.session_id == saved.info.id)
            journal = terminal.runtime.session
            assert journal.directory != saved.directory
            assert journal.directory.is_relative_to(terminal.mirror.root)
            assert [node.prompt for node in journal.tree.nodes.values() if node.prompt] == ["hello"]
            # A second turn reaches the copy before the terminal hears it ended.
            terminal.submit("again", "queue")
            await until(lambda: view.count("after_turn") == 2)
            prompts = [node.prompt for node in journal.tree.nodes.values() if node.prompt]
            assert prompts == ["hello", "again"]
            # A terminal attaching later has the whole journal as attach returns,
            # though it took many deltas to send.
            from pcode import host_mirror

            monkeypatch.setattr(host_mirror, "DELTA_BUDGET", 256)
            late, _, _ = await attach(host)
            copied = late.runtime.session.tree.nodes.values()
            assert [node.prompt for node in copied if node.prompt] == ["hello", "again"]
            late.close()
            root = terminal.mirror.root
            terminal.close()
            assert not root.exists()  # The copy goes with the connection.
        finally:
            await stop_host(host)

    asyncio.run(run())
