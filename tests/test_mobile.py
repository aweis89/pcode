"""`pcode mobile`: sessions and transcripts as the iPhone app receives them."""

import asyncio
import base64
import json
import os
import stat
import subprocess
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from dataclasses import replace
from pathlib import Path

import pytest
from mobile_phone import phone_connected
from test_session_host import Script, start_host, stop_host, until
from test_session_host import host_dir as host_dir
from websockets.exceptions import ConnectionClosed

from pcode import auto_model, mobile, mobile_reports, mobile_sessions, mobile_start, mobile_uploads
from pcode.closing_question import ends_asking, session_ends_asking
from pcode.host_protocol import HostEntry, remember_stopped, write_entry
from pcode.job_notices import WAKE_SOURCE
from pcode.mobile import Transcript
from pcode.prompt_images import attach
from pcode.queue_holds import HoldKind
from pcode.remote import request_host
from pcode.rpc import encode
from pcode.runtime import Message, TextDelta, ToolStarted, ToolSummary
from pcode.sessions import SavedSession, now, write_info


@pytest.fixture(autouse=True)
def session_dir(tmp_path, monkeypatch):
    """No test lists the sessions of whoever runs it."""
    monkeypatch.setenv("PCODE_SESSION_DIR", str(tmp_path / "sessions"))


def event(value) -> tuple:
    return "turn_event", [encode(value)], {}


def shown(transcript: Transcript) -> list[tuple]:
    return [(row["kind"], row["text"], row.get("state")) for row in transcript.rows]


def test_streamed_text_becomes_one_answer_row_and_only_changes_are_taken():
    transcript = Transcript()
    transcript.call("turn_started", ["hi"], {"echo": True})
    transcript.call(*event(TextDelta("Hel")))
    assert [row["kind"] for row in transcript.take_changed()] == ["prompt", "answer"]
    transcript.call(*event(TextDelta("lo")))
    transcript.call(*event(Message("Hello")))
    assert [row["text"] for row in transcript.take_changed()] == ["Hello"]
    assert transcript.take_changed() == []
    assert shown(transcript) == [("prompt", "hi", None), ("answer", "Hello", "done")]


def test_tools_settle_by_call_and_a_workers_own_calls_are_left_out():
    transcript = Transcript()
    transcript.call(*event(ToolStarted("shell", "ls", "c1", purpose="listing files")))
    transcript.call(*event(ToolStarted("grep", "x", "c1:1", parent_call_id="c1")))
    transcript.call(*event(ToolStarted("shell", "sleep", "c2")))
    transcript.call(*event(ToolSummary("shell", "ls", failed=True, call_id="c1")))
    transcript.call("cancelled", [], {})
    transcript.call("after_turn", ["cancelled"], {})
    assert shown(transcript) == [
        ("tool", "listing files", "failed"),
        ("tool", "sleep", "stopped"),
        ("note", "Stopped", "stopped"),
    ]


def test_a_worker_reporting_what_it_does_stays_one_step():
    transcript = Transcript()
    transcript.call("turn_started", ["hi"], {})
    transcript.call(*event(ToolStarted("delegate_task", "review", "c1", activity="Starting")))
    transcript.call(*event(TextDelta("Meanwhile")))
    transcript.take_changed()
    transcript.call(*event(ToolStarted("delegate_task", "review", "c1", activity="Working")))
    assert transcript.take_changed() == []
    transcript.call(*event(ToolStarted("delegate_task", "another", "c2")))
    transcript.call(*event(ToolSummary("delegate_task", "review", call_id="c1")))
    assert shown(transcript)[1:] == [
        ("tool", "review", "done"),
        ("answer", "Meanwhile", "done"),
        ("tool", "another", "running"),
    ]
    # A later turn can use the id for another call.
    again = ToolStarted("read_file", "a.py", "c1", run_id="r2")
    transcript.call(*event(again))
    assert shown(transcript)[-1] == ("tool", "a.py", "running")
    transcript.call(*event(replace(again, activity="Reading")))
    # Nor does it come back once its step was left out.
    transcript.trim(1)
    transcript.call(*event(ToolStarted("delegate_task", "another", "c2", activity="Reading")))
    transcript.call("after_turn", ["completed"], {})
    assert "another" not in [row["text"] for row in transcript.rows]


def test_history_keeps_merged_side_questions_and_skips_prompts_the_user_did_not_write():
    transcript = Transcript()
    records = [
        {"kind": "turn_started", "run_id": "a", "prompt": "real"},
        {"kind": "Message", "run_id": "a", "markdown": "answer"},
        {"kind": "turn_completed", "run_id": "a"},
        {"kind": "turn_started", "run_id": "b", "prompt": "aside", "aside": True},
        {"kind": "Message", "run_id": "b", "markdown": "side answer"},
        {"kind": "turn_started", "run_id": "c", "prompt": "job done", "source": "job"},
        {"kind": "turn_failed", "run_id": "c", "error": {"message": "overloaded"}},
        {"kind": "turn_failed", "run_id": "c", "error": {"type": "TimeoutError", "message": ""}},
    ]
    assert transcript.call("history", [records], {}) is True
    assert shown(transcript) == [
        ("prompt", "real", None),
        ("answer", "answer", "done"),
        ("prompt", "aside", None),
        ("answer", "side answer", "done"),
        ("note", "overloaded", "failed"),
        ("note", "TimeoutError", "failed"),
    ]


def test_a_note_while_text_streams_does_not_split_the_answer():
    transcript = Transcript()
    transcript.call(*event(TextDelta("Hello ")))
    transcript.call("note", ["by the way"], {})
    transcript.call(*event(TextDelta("world")))
    transcript.call(*event(Message("Hello world")))
    assert shown(transcript) == [("answer", "Hello world", "done"), ("note", "by the way", "done")]


def test_a_job_ending_after_its_row_was_trimmed_sends_nothing():
    transcript = Transcript()
    transcript.call(*event(ToolStarted("shell", "old", "c1")))
    transcript.call(*event(ToolStarted("shell", "new", "c2")))
    assert transcript.trim(1) is False and len(transcript.rows) == 1
    transcript.take_changed()
    transcript.call(*event(ToolSummary("shell", "old", call_id="c1")))
    transcript.call(*event(ToolSummary("shell", "new", call_id="c2")))
    assert [row["text"] for row in transcript.take_changed()] == ["new"]


async def receive(socket, kind: str) -> dict:
    async with asyncio.timeout(10):
        while (message := json.loads(await socket.recv()))["type"] != kind:
            pass
    return message


def test_a_phone_sends_a_message_and_stops_the_turn(tmp_path, host_dir):
    async def run():
        host = await start_host("aaaa1111", tmp_path, Script())
        try:
            async with mobile.listen(0) as server:
                async with phone_connected(server) as socket:
                    seen: list[dict] = []

                    async def read() -> None:
                        async for frame in socket:
                            seen.append(json.loads(frame))

                    async def ask(**message) -> str:
                        tag = f"t{len(seen)}"
                        await socket.send(
                            json.dumps({"session": "aaaa1111", "tag": tag, **message})
                        )
                        await until(lambda: any(m.get("tag") == tag for m in seen))
                        return next(m["error"] for m in seen if m.get("tag") == tag)

                    async def until_status(working: bool, queued: list[str]) -> None:
                        def latest():
                            return [m for m in seen if m["type"] == "status"][-1:]

                        await until(
                            lambda: (
                                [(m["working"], m["queued"]) for m in latest()]
                                == [(working, queued)]
                            )
                        )

                    reading = asyncio.create_task(read())
                    await socket.send(json.dumps({"type": "open", "session": "aaaa1111"}))
                    await until_status(False, [])
                    assert await ask(type="send", text="hang on") == ""
                    await until(lambda: "Started." in json.dumps(seen))
                    # A second one waits, and says so, until the turn can take it.
                    assert await ask(type="send", text="and this") == ""
                    await until_status(True, ["and this"])
                    assert await ask(type="stop") == ""
                    await until_status(False, [])
                    assert host.entry.attached == 0 and not host.clients

                    assert await ask(type="send", text="  ") == "There was nothing to send."
                    assert "isn't running" in await ask(type="stop", session="gone")
                    reading.cancel()
        finally:
            await stop_host(host)

    asyncio.run(run())


def test_a_phone_attaches_files_in_pieces(tmp_path, monkeypatch):
    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path / "state"))
    monkeypatch.setattr(mobile_uploads, "MAX_UPLOAD_BYTES", 100)
    png = b"\x89PNG\r\n\x1a\n" + b"0" * 40

    async def run():
        async with mobile.listen(0) as server:
            async with phone_connected(server) as socket:
                assert (await receive(socket, "hello"))["upload_limit"] > 0

                async def upload(file: str, data: bytes, **fields) -> dict:
                    piece = base64.b64encode(data).decode()
                    message = {"type": "upload", "file": file, "tag": "t", "data": piece}
                    await socket.send(json.dumps(message | fields))
                    return await receive(socket, "done")

                # Two at once don't mix.
                assert (await upload("b", png[:20]))["file"] == ""
                assert (await upload("a", b"other"))["error"] == ""
                image = (await upload("b", png[20:], name="Screenshot 1.png"))["file"]
                text = (await upload("c", b"notes", name="../My notes.txt"))["file"]
                assert "100" not in (await upload("d", b"x" * 90))["error"]
                assert "limit" in (await upload("d", b"x" * 90))["error"]
                await socket.send(json.dumps({"type": "upload", "file": "e", "data": "%"}))
                assert "whole" in (await receive(socket, "done"))["error"]
                assert "empty" in (await upload("f", b"", name="none"))["error"]
                return image, text

    image, text = asyncio.run(run())
    attached = attach(f"What is this?\n\n{image}\n{text}", tmp_path)
    assert attached.content[2].data == png and not attached.problems
    # The message shows them, so the note about it is left out.
    transcript = Transcript()
    transcript.call("note", [attached.report("claude:claude-haiku-5-5")[0]], {})
    assert transcript.rows == []
    path = Path(text)
    assert path.parent == tmp_path / "state" / "pcode" / "pastes"
    assert path.name.startswith("file-") and path.name.endswith("-My-notes.txt")
    assert path.read_bytes() == b"notes" and stat.S_IMODE(path.stat().st_mode) == 0o600


def test_a_crash_report_from_the_phone_is_kept_and_what_it_opened_is_logged(
    tmp_path, host_dir, monkeypatch, caplog
):
    monkeypatch.setattr(mobile_reports, "MAX_REPORTS", 2)
    monkeypatch.setattr(mobile_reports, "MAX_REPORT_BYTES", 10)
    saved = saved_session(tmp_path, title="Secret title", status="complete", updated=now())
    folder = tmp_path / "state" / "pcode" / "phone-reports"

    async def broken(folder: Path, *options: str) -> dict:
        raise mobile_start.StartError("The folder /clients/secret is gone.")

    monkeypatch.setattr(mobile_start, "_spawn_host", broken)

    async def run():
        async with mobile.listen(0) as server:
            async with phone_connected(server) as socket:
                assert (await receive(socket, "hello"))["reports"] is True

                async def report(name: str, *pieces: bytes) -> str:
                    for piece in pieces:
                        data = base64.b64encode(piece).decode()
                        sent = {"type": "upload", "file": name, "tag": "u", "data": data}
                        await socket.send(json.dumps(sent))
                        assert (await receive(socket, "done"))["error"] == ""
                    sent = {"type": "report", "file": name, "name": name, "tag": "r"}
                    await socket.send(json.dumps(sent))
                    return (await receive(socket, "done"))["error"]

                assert await report("../crash 1", b"{", b"}") == ""
                [first] = folder.iterdir()
                assert first.name.startswith("crash-1-") and first.read_bytes() == b"{}"
                assert stat.S_IMODE(first.stat().st_mode) == 0o600
                # Its answer was lost, so it comes again.
                assert await report("../crash 1", b"[]") == ""
                assert [path.read_bytes() for path in folder.iterdir()] == [b"[]"]
                assert "too long" in await report("long", b"x" * 11)
                assert "empty" in await report("nothing")
                os.utime(first, (1, 1))
                for name in ("two", "three"):
                    assert await report(name, b"{}") == ""
                assert not first.exists() and len(list(folder.iterdir())) == 2

                await socket.send(json.dumps({"type": "open", "session": saved.info.id}))
                await receive(socket, "transcript")
                await socket.send(json.dumps({"type": "fork", "session": saved.info.id}))
                assert "/clients/secret" in (await receive(socket, "done"))["error"]

    with caplog.at_level("INFO", logger="pcode"):
        asyncio.run(run())
    lines = [record.getMessage() for record in caplog.records]
    assert sum(f"Sent session {saved.info.id}, " in line for line in lines) == 1
    assert any(line.endswith("connected") for line in lines)
    assert any("as nothing" in line and "with a problem" in line for line in lines)
    assert "Secret title" not in caplog.text and "/clients/secret" not in caplog.text


def test_a_session_busy_outside_a_turn_can_be_stopped_and_one_that_never_started_says_so(
    tmp_path, host_dir
):
    async def run():
        host = await start_host("aaaa1111", tmp_path, Script())
        try:
            async with mobile.listen(0) as server:
                async with phone_connected(server) as socket:
                    # Waiting for MCP servers, say: busy, though no turn has begun.
                    host.controller.holds.take(HoldKind.MCP)
                    send = {"type": "send", "session": "aaaa1111", "tag": "t", "text": "held"}
                    await socket.send(json.dumps(send))
                    assert (await receive(socket, "done"))["error"] == ""
                    await socket.send(json.dumps({"type": "open", "session": "aaaa1111"}))
                    status = await receive(socket, "status")
                    assert (status["working"], status["queued"]) == (True, ["held"])

                    host.controller.startup_error = RuntimeError("no such model")
                    await socket.send(json.dumps(send))
                    assert "could not start" in (await receive(socket, "done"))["error"]
        finally:
            await stop_host(host)

    asyncio.run(run())


def test_a_stuck_session_holds_up_only_its_own_requests(monkeypatch):
    done = []

    class Socket:
        async def send(self, frame):
            done.append(json.loads(frame)["tag"])

    async def run():
        release = asyncio.Event()

        async def act(self, message):
            if message["tag"] == "stuck":
                await release.wait()
            return ""

        monkeypatch.setattr(mobile._Connection, "_act", act)
        phone = mobile._Connection(Socket(), mobile._Keeper(), mobile.SessionIndex())
        first = asyncio.create_task(phone._answer({"tag": "stuck"}, None))
        second = asyncio.create_task(phone._answer({"tag": "after"}, first))
        await phone._answer({"tag": "other"}, None)
        assert done == ["other"]
        release.set()
        await asyncio.gather(first, second)
        assert done == ["other", "stuck", "after"]

    asyncio.run(run())


def test_a_failure_is_told_to_the_phone_instead_of_leaving_it_stale(
    tmp_path, host_dir, monkeypatch
):
    async def broken(*args):
        raise KeyError("text")

    async def run():
        host = await start_host("aaaa1111", tmp_path, Script())
        try:
            async with mobile.listen(0) as server:
                monkeypatch.setattr(mobile._Connection, "_observe", broken)
                async with phone_connected(server) as socket:
                    await socket.send(json.dumps({"type": "open", "session": "aaaa1111"}))
                    assert "could not show" in (await receive(socket, "ended"))["message"]
                monkeypatch.setattr(mobile._Connection, "_watch_sessions", broken)
                async with phone_connected(server) as socket:
                    with pytest.raises(ConnectionClosed):
                        await receive(socket, "sessions")
        finally:
            await stop_host(host)

    asyncio.run(run())


def test_a_phone_lists_sessions_and_follows_one_without_attaching(tmp_path, host_dir):
    async def run():
        host = await start_host("aaaa1111", tmp_path, Script())
        try:
            async with mobile.listen(0) as server:
                async with phone_connected(server) as socket:
                    [session] = (await receive(socket, "sessions"))["sessions"]
                    assert (session["id"], session["project"]) == ("aaaa1111", tmp_path.name)
                    await socket.send(json.dumps({"type": "open", "session": "aaaa1111"}))
                    assert (await receive(socket, "transcript"))["rows"] == []
                    host.emit("turn_started", ("hi",), {"echo": True})
                    host.emit("turn_event", (Message("hello"),), {})
                    texts = []
                    while "hello" not in texts:
                        rows = (await receive(socket, "rows"))["rows"]
                        texts += [row["text"] for row in rows]
                    assert texts == ["hi", "hello"]
                    assert host.entry.attached == 0

                    # Not a session: never used as a path.
                    await socket.send(json.dumps({"type": "open", "session": "../evil"}))
                    assert (await receive(socket, "ended"))["session"] == "../evil"
        finally:
            await stop_host(host)

    asyncio.run(run())


def test_projects_are_the_folders_of_saved_sessions_without_scratch_ones(tmp_path, monkeypatch):
    from types import SimpleNamespace

    home, scratch = tmp_path / "home", tmp_path / "scratch"
    for folder in (home / "one", home / "two", scratch / "x"):
        folder.mkdir(parents=True)
    monkeypatch.setattr(mobile.tempfile, "gettempdir", lambda: str(scratch))
    monkeypatch.setattr(mobile, "SCRATCH", Path("/nowhere"))
    paths = [home / "two", scratch / "x", home / "gone", home / "one", home / "two"]
    saved = [SimpleNamespace(project=str(path), workspace="") for path in paths]
    monkeypatch.setattr("pcode.sessions.list_sessions", lambda: saved)
    assert [project["name"] for project in mobile.list_projects()] == ["two", "one"]


def test_a_phone_starts_a_session_which_stays_up_with_no_terminal(tmp_path, host_dir, monkeypatch):
    project = str(tmp_path)

    async def run():
        host = None

        async def spawn(folder, option, asked) -> dict:
            nonlocal host
            assert (str(folder), option, asked) == (project, "--workspace", project)
            host = await start_host("aaaa1111", tmp_path, Script())
            return {"id": "aaaa1111", "pid": os.getpid(), "log": ""}

        monkeypatch.setattr(mobile_start, "_spawn_host", spawn)
        monkeypatch.setattr(mobile, "list_projects", lambda: [{"path": project, "name": "p"}])
        try:
            async with mobile.listen(0) as server:
                async with phone_connected(server) as socket:
                    assert (await receive(socket, "projects"))["projects"][0]["path"] == project
                    start = {"type": "start", "tag": "t", "project": "/etc", "text": "hang on"}
                    await socket.send(json.dumps(start))
                    assert "isn't on your Mac" in (await receive(socket, "done"))["error"]
                    assert host is None
                    await socket.send(json.dumps({**start, "project": project}))
                    done = await receive(socket, "done")
                    assert (done["error"], done["session"]) == ("", "aaaa1111")
                await until(lambda: host.busy)
                await request_host(host.entry, "cancel")
                await until(lambda: not host.busy_with())
                # The phone has gone, and the host still has a reason to run.
                assert not host.idle() and host.entry.attached == 0
                # Nor does Pcode.app put it to sleep: it is told to ask again later.
                assert await request_host(host.entry, "release") is False
            await until(host.idle)
            assert await request_host(host.entry, "release") is True
        finally:
            if host is not None:
                await stop_host(host)

    asyncio.run(run())


def test_a_session_being_started_is_listed_as_running_under_its_message(
    tmp_path, host_dir, monkeypatch
):
    """Its host is idle while it starts, which listed it in To Do without a title."""
    project = str(tmp_path)

    async def run():
        host, hold, ready, started = None, None, asyncio.Event(), mobile_start._started

        async def spawn(folder, *options) -> dict:
            return {"id": "aaaa1111", "pid": os.getpid(), "log": ""}

        async def slowly(spawned):
            nonlocal host, hold
            host = await start_host("aaaa1111", tmp_path, Script())
            # Waiting for MCP servers, say: the message is queued and no turn begins.
            hold = host.controller.holds.take(HoldKind.MCP)
            await ready.wait()
            return await started(spawned)

        monkeypatch.setattr(mobile_start, "_spawn_host", spawn)
        monkeypatch.setattr(mobile_start, "_started", slowly)
        monkeypatch.setattr(mobile, "list_projects", lambda: [{"path": project, "name": "p"}])
        monkeypatch.setattr(mobile, "SESSION_POLL_SECONDS", 0.02)

        async def listed(socket) -> list[tuple]:
            rows = (await receive(socket, "sessions"))["sessions"]
            return [(row["title"], row["group"], "done" in row) for row in rows]

        running = [("fix the login", "running", False)]
        try:
            async with mobile.listen(0) as server:
                async with phone_connected(server) as socket, phone_connected(server) as other:
                    assert await listed(socket) == await listed(other) == []
                    start = {"type": "start", "tag": "t", "project": project}
                    await socket.send(json.dumps({**start, "text": "fix the login"}))
                    assert await listed(other) == running
                    assert host.entry.state == "idle"
                    ready.set()
                    # The phone that asked has a row of its own until just before it is told.
                    assert await listed(socket) == running
                    assert (await receive(socket, "done"))["error"] == ""
                    # Still so while the message waits, for longer than `_settle` takes to look.
                    await asyncio.sleep(0.5)
                    async with phone_connected(server) as late:
                        assert await listed(late) == running
                    assert host.entry.state == "idle"
                    hold.release()
                    async with asyncio.timeout(10):
                        while (rows := await listed(other)) == running:
                            pass
                    assert [(title, group) for title, group, _ in rows] == [
                        ("fix the login", "unread")
                    ]
        finally:
            if host is not None:
                await stop_host(host)

    asyncio.run(run())


def test_a_new_session_goes_by_its_host_once_its_message_was_taken(tmp_path, host_dir):
    hosted(tmp_path, 1, time.time(), state="idle")
    index = mobile.SessionIndex()
    index.begin(f"{1:08x}", "")
    [row] = index.rows()
    assert (row["title"], row["group"], row["state"]) == ("s1", "running", "starting")
    index.settle(f"{1:08x}")
    [row] = index.rows()
    assert (row["title"], row["group"], row["state"]) == ("s1", "read", "idle")


def test_a_fork_is_listed_once_while_its_worktree_is_set_up(tmp_path, host_dir):
    saved = saved_session(tmp_path, title="Main", turns=1, status="complete", updated=now())
    # In a process of its own, as a host sets signals and the environment.
    script = """
import json, sys
from pcode import host, mobile_sessions

def set_up(saved, workspace):
    print(json.dumps(mobile_sessions.SessionIndex().rows()))
    raise SystemExit

host.fork_worktree = set_up
host.main(sys.argv[1:])
"""
    options = ["--id", "aaaa1111", "--model", "m", "--workspace", str(tmp_path)]
    options += ["--resume", saved.info.id, "--session-dir", str(tmp_path / "sessions")]
    result = subprocess.run(
        [sys.executable, "-c", script, *options, "--fork", "--worktree"],
        capture_output=True, text=True, timeout=60,
    )  # fmt: skip
    rows = json.loads(result.stdout.splitlines()[0])
    found = {(row["host"], row.get("forked_from"), row["group"]) for row in rows}
    assert found == {("", None, "read"), ("aaaa1111", saved.info.id, "running")}


def test_an_untrusted_project_is_not_started(tmp_path, monkeypatch):
    replies = [
        ({"trust": {"key": "k", "code": [".pcode/extensions"]}}, "not trusted"),
        ({"error": "no model"}, "no model"),
    ]
    for reply, expected in replies:

        class Process:
            async def communicate(self):
                return b"login noise\n" + json.dumps(reply).encode() + b"\n", None

        async def execute(*args, **options):
            assert options["cwd"] == tmp_path
            return Process()

        monkeypatch.setattr(mobile_start.asyncio, "create_subprocess_exec", execute)
        with pytest.raises(mobile_start.StartError, match=expected):
            asyncio.run(mobile_start._spawn_host(tmp_path))


def test_a_session_is_kept_until_an_hour_after_its_last_turn(tmp_path, host_dir, monkeypatch):
    monkeypatch.setattr(mobile, "KEEP_SECONDS", 0.2)
    monkeypatch.setattr(mobile, "KEEP_CHECK_SECONDS", 0.01)

    async def run():
        host = await start_host("aaaa1111", tmp_path, Script())
        keeper = mobile._Keeper()
        try:
            await request_host(host.entry, "send", "hang on", "steering")
            await until(lambda: host.entry.state == "working")
            keeper.keep(host.entry)
            await asyncio.sleep(0.6)
            assert host.holding
            await request_host(host.entry, "cancel")
            await until(lambda: not host.holding)
        finally:
            await keeper.close()
            await stop_host(host)

    asyncio.run(run())


def test_a_phone_gets_the_models_known_then_those_the_account_offers_now(
    host_dir, monkeypatch, tmp_path
):
    from pcode import model_usage

    monkeypatch.setattr(model_usage, "_path", lambda: tmp_path / "usage.json")
    model_usage.record("antigravity:new")
    model_usage.record("other:unavailable")
    known = [{"id": "antigravity:old", "detail": "", "effort": True}]
    monkeypatch.setattr(mobile, "list_models", lambda: list(known))
    monkeypatch.setattr(
        mobile, "refresh_models", lambda: known.append(known[0] | {"id": "antigravity:new"})
    )

    async def run():
        async with mobile.listen(0) as server, phone_connected(server) as socket:
            initial = await receive(socket, "models")
            assert len(initial["models"]) == 1 and not initial["frequent"]
            updated = await receive(socket, "models")
            assert len(updated["models"]) == 2 and updated["frequent"] == ["antigravity:new"]
            model_usage.record("antigravity:old")
            model_usage.record("antigravity:old")
            await socket.send(json.dumps({"type": "models"}))
            ordered = await receive(socket, "models")
            assert ordered["models"] == updated["models"]
            assert ordered["frequent"] == ["antigravity:old", "antigravity:new"]

    asyncio.run(run())


def test_a_phone_sees_and_changes_the_model(tmp_path, host_dir, monkeypatch):
    models = [{"id": "function:other", "detail": "", "effort": False}]
    monkeypatch.setattr(mobile, "list_models", lambda: models)

    async def run():
        host = await start_host("aaaa1111", tmp_path, Script())
        switched = []

        async def switch(model, *, save=False):
            if model == "function:broken":
                raise ValueError("no such model")
            switched.append((model, save))
            host.controller.session_model.start_on(model)
            host.push_state()

        monkeypatch.setattr(host.controller.session_model, "switch", switch)
        try:
            async with mobile.listen(0) as server:
                async with phone_connected(server) as socket:
                    listed = await receive(socket, "models")
                    assert listed["models"] == models and "high" in listed["efforts"]
                    await socket.send(json.dumps({"type": "open", "session": "aaaa1111"}))
                    now = await receive(socket, "model")
                    assert (now["choice"], now["effort"]) == ("function:script", "")

                    async def tune(**change) -> str:
                        message = {"type": "tune", "session": "aaaa1111", "tag": "t", **change}
                        await socket.send(json.dumps(message))
                        return (await receive(socket, "done"))["error"]

                    await socket.send(
                        json.dumps({"type": "tune", "session": "aaaa1111", "tag": "t",
                                    "model": "function:other"})
                    )  # fmt: skip
                    assert (await receive(socket, "model"))["model"] == "function:other"
                    assert (await receive(socket, "done"))["error"] == ""
                    assert "stays on function:other" in await tune(model="function:broken")
                    assert "not a model" in await tune(model="x --save")
                    assert "not a model" in await tune(effort="high; rm")
                    # This model takes none.
                    assert "Could not set the effort" in await tune(effort="high")
                    assert switched == [("function:other", False)]
        finally:
            await stop_host(host)

    asyncio.run(run())


def test_usage_lists_the_plans_that_are_signed_in_and_reads_again_only_when_asked(
    tmp_path, monkeypatch
):
    monkeypatch.setattr(auto_model, "_cache_path", lambda: tmp_path / "usage.json")
    window = {"key": "5h", "label": "5h", "used_percent": 24, "reset_at": 1.0}
    old = {"at": 5.0, "tried": 5.0, "error": "", "windows": [window], "groups": []}
    (tmp_path / "usage.json").write_text(json.dumps({"claude": old}))
    asked = []

    def answer(provider: str) -> dict:
        asked.append(provider)
        if provider == "claude":
            return {"windows": [{**window, "used_percent": 30}]}
        if provider == "grok":
            raise auto_model.UsageUnavailable("Grok did not answer in time.")
        raise auto_model.UsageUnavailable(f"No {provider} login; run /login {provider}.")

    monkeypatch.setattr(auto_model, "usage_summary", answer)
    plans = mobile.list_usage(refresh=False)
    assert asked == []
    assert [(plan["name"], plan["windows"]) for plan in plans] == [("Claude", [window])]
    plans = mobile.list_usage(refresh=True)
    assert sorted(asked) == sorted(auto_model.USAGE_PROVIDERS)
    assert [plan["provider"] for plan in plans] == ["claude", "grok"]  # Signed out of the others.
    assert plans[0]["windows"][0]["used_percent"] == 30 and plans[0]["error"] == ""
    assert plans[1]["error"] == "Grok did not answer in time." and plans[1]["at"] == 0
    # Just read, so a second phone doesn't ask the providers once more.
    mobile.list_usage(refresh=True)
    assert len(asked) == len(auto_model.USAGE_PROVIDERS)


def test_phones_asking_for_usage_at_once_share_one_reading(tmp_path, monkeypatch):
    monkeypatch.setattr(auto_model, "_cache_path", lambda: tmp_path / "usage.json")
    release, asked = threading.Event(), []

    def answer(provider: str) -> dict:
        asked.append(provider)
        release.wait(20)
        return {"windows": [{"key": "5h", "label": "5h", "used_percent": 1}]}

    monkeypatch.setattr(auto_model, "usage_summary", answer)
    with ThreadPoolExecutor() as pool:
        lists = [pool.submit(mobile.list_usage, refresh=True) for _ in range(3)]
        time.sleep(0.2)
        assert not any(plans.done() for plans in lists)
        release.set()
        assert [len(plans.result(20)) for plans in lists] == [4, 4, 4]
    assert sorted(asked) == sorted(auto_model.USAGE_PROVIDERS)


def test_a_team_or_auto_is_the_choice_and_not_only_its_model():
    state = {"model": "claude:m", "effort": "high"}
    assert mobile.model_message(state) == {
        "model": "claude:m", "choice": "claude:m", "effort": "high",
    }  # fmt: skip
    assert mobile.model_message({**state, "auto": {"model": "m"}})["choice"] == "auto"
    assert mobile.model_message({**state, "team": {"name": "a"}})["choice"] == "team:a"
    assert mobile.model_message({**state, "effort": "n/a"})["effort"] == ""


def saved_session(tmp_path, **changes) -> SavedSession:
    saved = SavedSession.create("claude:m", tmp_path, tmp_path / "sessions")
    for name, value in changes.items():
        setattr(saved.info, name, value)
    saved.close()
    saved.directory.mkdir(exist_ok=True)  # One with nothing in it goes as it closes.
    write_info(saved.directory, saved.info)
    return saved


def test_sessions_are_listed_in_the_groups_of_the_status_view(tmp_path, host_dir):
    recent, old = now(), "2020-01-01T00:00:00+00:00"
    saved = {
        name: saved_session(tmp_path, title=name, turns=2, **changes)
        for name, changes in {
            "read": {"status": "complete", "updated": recent},
            "failed": {"status": "failed", "updated": recent},
            "cut off": {"status": "running", "updated": recent},
            "failed long ago": {"status": "failed", "updated": old},
            "archived": {"status": "complete", "updated": recent, "archived_at": recent},
            "finished alone": {"status": "complete", "updated": recent},
            "asked": {"status": "complete", "updated": recent},
        }.items()
    }
    saved_session(tmp_path)  # Nothing was ever sent in it.
    alone = saved["finished alone"].info.id
    remember_stopped(HostEntry("cccc3333", 1, "m", str(tmp_path), session_id=alone, unseen=True))
    (saved["asked"].directory / "attention.json").write_text(
        json.dumps({"session_id": saved["asked"].info.id, "kind": "question", "message": "?"})
    )
    index = mobile.SessionIndex()
    rows = {row["title"]: row for row in index.rows()}
    assert {title: (row["group"], row["state"]) for title, row in rows.items()} == {
        "read": ("read", "idle"),
        "failed": ("needs", "failed"),
        "cut off": ("needs", "failed"),
        "failed long ago": ("read", "failed"),
        "finished alone": ("unread", "idle"),
        "asked": ("needs", "waiting"),
    }
    assert rows["read"]["mark"] == "2:complete" and rows["read"]["host"] == ""
    # A changed one is read again.
    saved["read"].info.turns = 3
    write_info(saved["read"].directory, saved["read"].info)
    assert {row["title"]: row for row in index.rows()}["read"]["mark"] == "3:complete"
    assert index.find("../../etc").info is None


def hosted(tmp_path, number: int, updated: float, status="complete", **entry) -> str:
    """A saved session with a running host, listed under its title."""
    saved = saved_session(tmp_path, title=f"s{number}", turns=1, status=status)
    host = HostEntry(
        f"{number:08x}", os.getpid(), "m", str(tmp_path), session_id=saved.info.id,
        updated=updated, **entry,
    )  # fmt: skip
    write_entry(host, touch=False)
    return saved.info.id


def test_a_running_row_says_whether_it_is_quiet_or_only_waits_for_a_command(tmp_path, host_dir):
    at = time.time()
    hosted(tmp_path, 1, at, "running", state="working")
    hosted(tmp_path, 2, at, "running", state="working", quiet_since=at)
    hosted(tmp_path, 3, at, state="idle", running_commands=2)
    hosted(tmp_path, 4, at, state="idle")
    # Both need the user, whatever else still runs.
    hosted(tmp_path, 5, at, "running", state="working", waiting_for_user=True, quiet_since=at)
    hosted(tmp_path, 6, at, "failed", state="idle", running_commands=1)
    rows = {row["title"]: row for row in mobile.SessionIndex().rows()}
    assert {title: (row["group"], row.get("activity")) for title, row in rows.items()} == {
        "s1": ("running", "active"),
        "s2": ("running", "quiet"),
        "s3": ("running", "command"),
        "s4": ("read", None),
        "s5": ("needs", None),
        "s6": ("needs", None),
    }


def test_what_waits_or_runs_is_listed_oldest_first_and_the_rest_newest_first(tmp_path, host_dir):
    at = time.time()
    hosted(tmp_path, 1, at - 10, state="idle")
    hosted(tmp_path, 2, at - 20, state="idle")
    hosted(tmp_path, 3, at - 30, "running", state="working")
    hosted(tmp_path, 4, at - 40, state="idle", running_commands=1)
    hosted(tmp_path, 5, at - 90, "failed", state="idle")
    hosted(tmp_path, 6, at - 50, "running", state="working", waiting_for_user=True)
    hosted(tmp_path, 7, at - 60, "running", state="working", waiting_for_user=True)
    pinned = hosted(tmp_path, 8, at - 35, "running", state="working")
    (tmp_path / "app-pinned.json").write_text(json.dumps({"sessions": [pinned]}))
    titles = [row["title"] for row in mobile.SessionIndex().rows()]
    assert titles == ["s7", "s6", "s5", "s4", "s8", "s3", "s1", "s2"]


def test_a_row_names_its_project_folder_and_the_branch_it_changed(tmp_path, host_dir):
    saved = saved_session(
        tmp_path, title="a", turns=1, status="complete", updated=now(), project="/code/app"
    )
    index = mobile.SessionIndex()

    def branch(**record) -> str | None:
        path = saved.directory / "changes.json"
        path.write_text(json.dumps({"version": 1, **record}))
        stamp = path.stat().st_mtime_ns + 1_000_000
        os.utime(path, ns=(stamp, stamp))
        return index.rows()[0].get("branch")

    [row] = index.rows()
    assert (row["project"], row["project_path"]) == ("app", "/code/app")
    assert "branch" not in row and "activity" not in row

    own = {"root": "/w", "base": "main"}
    assert branch(**own, branch="fix/a") == "fix/a"
    assert branch(**own, branch="main") is None
    assert branch(**own, branch="(detached)") is None
    made = [
        {"branch": "fix/b", "base": "main", "gone": False},
        {"branch": "fix/c", "base": "main", "gone": True},
    ]
    assert branch(worktrees=made) == "fix/b"
    assert branch(worktrees=made[1:]) == "fix/c"
    assert branch(**own, branch="fix/a", worktrees=made[1:]) == "fix/a"


def test_what_pcode_app_has_as_unread_is_unread_on_the_phone(tmp_path, host_dir):
    saved = {
        name: saved_session(tmp_path, title=name, turns=2, status="complete", updated=now())
        for name in ("open in the app", "read there", "finished since", "read")
    }
    ids = {name: session.info.id for name, session in saved.items()}
    shared = time.time()
    for name, host, finished in (
        ("read there", "cccc3333", shared - 60),
        ("finished since", "dddd4444", shared + 60),
    ):
        remember_stopped(
            HostEntry(
                host, 1, "m", str(tmp_path), session_id=ids[name], unseen=True, updated=finished
            )
        )

    def groups() -> dict[str, str]:
        return {row["title"]: row["group"] for row in mobile.SessionIndex().rows()}

    # Without the app, or with one that doesn't share it, only the hosts say.
    assert groups() == {
        "open in the app": "read",
        "read there": "unread",
        "finished since": "unread",
        "read": "read",
    }
    path = tmp_path / "app-unread.json"
    path.write_text(json.dumps({"updated": shared, "sessions": [ids["open in the app"]]}))
    assert groups() == {
        "open in the app": "unread",
        "read there": "read",
        "finished since": "unread",
        "read": "read",
    }
    path.write_text("[]")
    assert groups()["read there"] == "unread"


def test_phone_read_and_unread_sync_with_pcode_app(tmp_path, host_dir):
    saved = {
        name: saved_session(tmp_path, title=name, turns=2, status="complete", updated=now())
        for name in ("a", "b")
    }
    ids = {name: session.info.id for name, session in saved.items()}
    app_path = tmp_path / "app-unread.json"
    shared = time.time() - 10
    app_path.write_text(json.dumps({"updated": shared, "sessions": [ids["a"]]}))
    index = mobile.SessionIndex()

    def groups() -> dict[str, str]:
        return {row["title"]: row["group"] for row in index.rows()}

    assert groups() == {"a": "unread", "b": "read"}

    # Marking a read on the phone clears it right away and records mobile-unread.json.
    assert index.set_unread(ids["a"], False)
    assert groups() == {"a": "read", "b": "read"}

    # Another session changing in app-unread.json before Pcode.app absorbs the mobile mark
    # (mobile_applied still 0) must not flip a back to unread.
    app_path.write_text(
        json.dumps({"updated": time.time(), "sessions": [ids["a"]], "mobile_applied": 0})
    )
    assert groups()["a"] == "read"

    # A new turn finishing while Pcode.app is still closed makes a unread again.
    saved["a"].info.turns = 3
    write_info(saved["a"].directory, saved["a"].info)
    assert groups()["a"] == "unread"

    # Marking b unread on the phone moves it into Unread right away.
    assert index.set_unread(ids["b"], True)
    assert groups()["b"] == "unread"

    # Once Pcode.app absorbs mobile-unread.json and advances mobile_applied, it wins again.
    mobile_saved = json.loads((tmp_path / "mobile-unread.json").read_text())
    applied = max(item["updated"] for item in mobile_saved["sessions"].values())
    app_path.write_text(
        json.dumps({"updated": time.time(), "sessions": [ids["a"]], "mobile_applied": applied})
    )
    assert groups() == {"a": "unread", "b": "read"}

    # One malformed entry in mobile-unread.json does not wipe valid ones.
    mobile_saved["sessions"]["bad"] = {"unread": True, "updated": "not-a-number"}
    (tmp_path / "mobile-unread.json").write_text(json.dumps(mobile_saved))
    assert index.set_unread(ids["a"], False)
    reloaded = json.loads((tmp_path / "mobile-unread.json").read_text())["sessions"]
    assert ids["a"] in reloaded and ids["b"] in reloaded and "bad" not in reloaded


def test_mobile_websocket_handles_read_and_unread(tmp_path, host_dir):
    saved = saved_session(tmp_path, title="sync me", turns=2, status="complete", updated=now())
    identity = saved.info.id

    async def read_until_done(socket, tag: str) -> list[dict]:
        seen = []
        async with asyncio.timeout(5):
            while True:
                msg = json.loads(await socket.recv())
                if msg["type"] in ("sessions", "done"):
                    seen.append(msg)
                if msg.get("type") == "done" and msg.get("tag") == tag:
                    return seen

    async def run():
        async with mobile.listen(0) as server:
            async with phone_connected(server) as socket:
                [row] = (await receive(socket, "sessions"))["sessions"]
                assert row["id"] == identity and row["group"] == "read"

                # Mark unread: updated sessions arrives before done.
                await socket.send(
                    json.dumps({"type": "read", "session": identity, "unread": True, "tag": "u1"})
                )
                frames = await read_until_done(socket, "u1")
                assert [f["type"] for f in frames] == ["sessions", "done"]
                assert frames[0]["sessions"][0]["group"] == "unread"
                assert frames[1] == {"type": "done", "tag": "u1", "error": ""}

                # A delayed read of the preceding reply must not clear this one on the Mac.
                receipt = {"type": "read", "session": identity, "unread": False}
                await socket.send(json.dumps(dict(receipt, tag="late", mark="1:complete")))
                frames = await read_until_done(socket, "late")
                assert frames[-1]["error"] == ""
                assert mobile.SessionIndex().rows()[0]["group"] == "unread"

                # Mark read: updated sessions arrives before done.
                await socket.send(json.dumps(dict(receipt, tag="r1", mark=row["mark"])))
                frames = await read_until_done(socket, "r1")
                assert [f["type"] for f in frames] == ["sessions", "done"]
                assert frames[0]["sessions"][0]["group"] == "read"
                assert frames[1] == {"type": "done", "tag": "r1", "error": ""}

                # Pin: updated sessions arrives before done.
                await socket.send(
                    json.dumps({"type": "pin", "session": identity, "pinned": True, "tag": "p1"})
                )
                frames = await read_until_done(socket, "p1")
                assert [f["type"] for f in frames] == ["sessions", "done"]
                assert frames[0]["sessions"][0]["pinned"] is True
                assert frames[1] == {"type": "done", "tag": "p1", "error": ""}

                # Unpin: updated sessions arrives before done.
                await socket.send(
                    json.dumps({"type": "pin", "session": identity, "pinned": False, "tag": "p2"})
                )
                frames = await read_until_done(socket, "p2")
                assert [f["type"] for f in frames] == ["sessions", "done"]
                assert frames[0]["sessions"][0]["pinned"] is False
                assert frames[1] == {"type": "done", "tag": "p2", "error": ""}

    asyncio.run(run())


def test_phone_pin_and_unpin_sync_with_pcode_app(tmp_path, host_dir):
    saved = {
        name: saved_session(tmp_path, title=name, turns=2, status="complete", updated=now())
        for name in ("a", "b")
    }
    ids = {name: session.info.id for name, session in saved.items()}
    app_path = tmp_path / "app-pinned.json"
    app_path.write_text(json.dumps({"updated": time.time() - 10, "sessions": [ids["a"]]}))
    index = mobile.SessionIndex()

    def pins() -> dict[str, bool]:
        return {row["title"]: row["pinned"] for row in index.rows()}

    assert pins() == {"a": True, "b": False}

    # Unpinning a on the phone takes effect immediately and survives stale app-pinned.json writes.
    assert index.set_pinned(ids["a"], False)
    assert pins() == {"a": False, "b": False}
    app_path.write_text(
        json.dumps({"updated": time.time(), "sessions": [ids["a"]], "mobile_applied": 0})
    )
    assert pins()["a"] is False

    # Pinning b on the phone takes effect immediately.
    assert index.set_pinned(ids["b"], True)
    assert pins() == {"a": False, "b": True}

    # Once Pcode.app absorbs mobile-pinned.json and advances mobile_applied, it wins again.
    mobile_saved = json.loads((tmp_path / "mobile-pinned.json").read_text())
    applied = max(item["updated"] for item in mobile_saved["sessions"].values())
    app_path.write_text(
        json.dumps({"updated": time.time(), "sessions": [ids["a"]], "mobile_applied": applied})
    )
    assert pins() == {"a": True, "b": False}

    # One malformed entry in mobile-pinned.json does not wipe valid ones.
    mobile_saved["sessions"]["bad"] = {"pinned": True, "updated": "not-a-number"}
    (tmp_path / "mobile-pinned.json").write_text(json.dumps(mobile_saved))
    assert index.set_pinned(ids["a"], False)
    reloaded = json.loads((tmp_path / "mobile-pinned.json").read_text())["sessions"]
    assert ids["a"] in reloaded and ids["b"] in reloaded and "bad" not in reloaded
    assert index.set_pinned("no-such-session", True) is False

    # A pinned stopped session older than SESSION_LIMIT still appears in rows().
    oldest = saved_session(
        tmp_path, title="old", turns=1, status="complete", updated="2020-01-01T00:00:00+00:00"
    )
    assert index.set_pinned(oldest.info.id, True)
    # Limit check with a tiny monkeypatch-free slice: verify pinned flag is preserved even when old.
    row_by_id = {row["id"]: row for row in index.rows()}
    assert row_by_id[oldest.info.id]["pinned"] is True


def test_a_stopped_session_is_shown_and_a_message_starts_it_again(tmp_path, host_dir, monkeypatch):
    async def run():
        first = await start_host("bbbb2222", tmp_path, Script())
        await request_host(first.entry, "send", "hi", "steering")
        await until(lambda: first.entry.turns == 1 and first.idle())
        identity, host = first.entry.session_id, None
        await stop_host(first)
        first.controller.runtime.session.close()

        async def spawn(folder, *options) -> dict:
            nonlocal host
            assert options == ("--continue", identity) and folder == tmp_path and host is None
            await asyncio.sleep(0.2)
            again = SavedSession.open(identity, tmp_path / "sessions", tmp_path)
            host = await start_host("aaaa1111", tmp_path, Script(), again)
            return {"id": "aaaa1111", "pid": os.getpid(), "log": ""}

        monkeypatch.setattr(mobile_start, "_spawn_host", spawn)
        try:
            async with mobile.listen(0) as server:
                async with phone_connected(server) as socket:
                    [row] = (await receive(socket, "sessions"))["sessions"]
                    assert (row["id"], row["host"], row["state"]) == (identity, "", "idle")
                    await socket.send(json.dumps({"type": "open", "session": identity}))
                    rows = (await receive(socket, "transcript"))["rows"]
                    assert rows[0]["text"] == "hi" and len(rows) > 1
                    assert (await receive(socket, "model"))["choice"] == "function:script"
                    # Only looking at it starts nothing.
                    assert host is None
                    message = {"type": "send", "session": identity, "tag": "t", "text": "hang on"}
                    await socket.send(json.dumps(message))
                    started = answered = False
                    async with asyncio.timeout(10):
                        while not (started and answered):
                            seen = json.loads(await socket.recv())
                            assert seen.get("error", "") == ""
                            assert seen.get("session", identity) == identity
                            started = started or seen.get("working", False)
                            answered = answered or seen["type"] == "done"
                    await request_host(host.entry, "cancel")
                    # `/new` on the Mac: the phone goes on showing the session it opened.
                    await until(lambda: not host.busy_with())
                    monkeypatch.setattr(host, "push_state", lambda: None)
                    host.update(session_id="another")
                    assert (await receive(socket, "transcript"))["rows"][0]["text"] == "hi"
        finally:
            if host is not None:
                await stop_host(host)

    asyncio.run(run())


def test_a_message_to_a_stopped_session_is_sent_once_though_the_phone_goes_away(
    tmp_path, host_dir, monkeypatch
):
    saved = saved_session(tmp_path, title="old", turns=1, status="complete")
    resumed, sent = [], []

    async def resume(found):
        resumed.append(found.info.id)
        await asyncio.sleep(0.3)
        return HostEntry("aaaa1111", os.getpid(), "m", str(tmp_path), session_id=found.info.id)

    async def request(entry, method, *args, **options):
        return {}

    async def send(entry, text):
        sent.append(text)

    monkeypatch.setattr(mobile, "resume_session", resume)
    monkeypatch.setattr("pcode.remote.request_host", request)
    monkeypatch.setattr("pcode.gateway.send_nowait", send)

    async def run():
        async with mobile.listen(0) as server:
            for text in ("one", "two"):
                async with phone_connected(server) as socket:
                    message = {"type": "send", "session": saved.info.id, "tag": "t", "text": text}
                    await socket.send(json.dumps(message))
                    await receive(socket, "models")
            await until(lambda: sorted(sent) == ["one", "two"])
        assert resumed == [saved.info.id]

    monkeypatch.setattr(mobile, "list_models", lambda: [])
    asyncio.run(run())


def test_a_copy_of_a_session_opened_elsewhere_is_not_written_to(tmp_path, host_dir, monkeypatch):
    saved = saved_session(tmp_path, title="old", turns=1, status="complete")
    stopped = []

    async def spawn(folder, *options):
        return {}

    async def started(spawned):
        return HostEntry("aaaa1111", 1, "m", str(tmp_path), session_id="a-copy"), ""

    async def stop(entry):
        stopped.append(entry.id)

    monkeypatch.setattr(mobile_start, "_spawn_host", spawn)
    monkeypatch.setattr(mobile_start, "_started", started)
    monkeypatch.setattr("pcode.remote.stop_entry", stop)
    with pytest.raises(mobile_start.StartError, match="just opened"):
        asyncio.run(mobile_start.resume_session(mobile.Found(info=saved.info)))
    assert stopped == ["aaaa1111"]


def test_a_turns_last_answer_is_the_one_to_read_and_the_rest_is_progress():
    transcript = Transcript()
    records = [
        {"kind": "turn_started", "prompt": "fix it", "time": "2026-01-01T00:00:00+00:00"},
        {"kind": "Message", "markdown": "Looking."},
        {"kind": "ToolStarted", "name": "read_file", "detail": "a.py", "call_id": "c1"},
        {"kind": "ToolStarted", "name": "shell", "purpose": "running tests", "call_id": "c2"},
        {"kind": "Message", "markdown": "Fixed."},
        {"kind": "turn_completed", "time": "2026-01-01T00:01:05+00:00"},
        {"kind": "turn_started", "prompt": "more"},
        {"kind": "Message", "markdown": "Cut off here"},
        {"kind": "turn_started", "prompt": "and now"},
        {"kind": "Message", "markdown": "Working on it"},
    ]
    transcript.load(records)
    answers = [row for row in transcript.rows if row["kind"] == "answer"]
    assert [(row["text"], row["final"], row.get("seconds")) for row in answers] == [
        ("Looking.", False, None),
        ("Fixed.", True, 65.0),
        ("Cut off here", True, None),
        ("Working on it", False, None),
    ]
    labels = [row["label"] for row in transcript.rows if row["kind"] == "tool"]
    assert labels == ["Read a.py", "Running tests"]
    transcript.call("after_turn", [], {})
    transcript.call("after_turn", [], {})
    assert transcript.rows[-1]["final"] is True


def test_a_long_turn_loses_its_oldest_steps_and_not_what_was_said():
    transcript = Transcript()
    for turn in range(2):
        transcript.call("turn_started", [f"ask {turn}"], {})
        for step in range(50):
            transcript.call(*event(ToolStarted("shell", "ls", f"{turn}-{step}")))
        transcript.call(*event(Message(f"answer {turn}")))
        transcript.call("after_turn", [], {})
    assert transcript.trim(34) is False
    assert len(transcript.rows) == 34
    said = [(row["text"], row.get("omitted")) for row in transcript.rows if row["kind"] != "tool"]
    assert said == [("ask 0", 50), ("answer 0", None), ("ask 1", 20), ("answer 1", None)]
    # Nor does it lose the notes on the way.
    noted = Transcript()
    noted.call("turn_started", ["ask"], {})
    for step in range(5):
        noted.call(*event(Message(f"note {step}")))
        noted.call(*event(ToolStarted("shell", "ls", f"{step}")))
    assert noted.trim(7) is False
    assert [row["text"] for row in noted.rows if row["kind"] == "answer"] == [
        f"note {step}" for step in range(5)
    ]
    # Only then what was said, from the start.
    assert transcript.trim(2) is True
    assert [row["text"] for row in transcript.rows] == ["ask 1", "answer 1"]


def finals(transcript: Transcript) -> list[tuple]:
    return [(row["text"], row["final"]) for row in transcript.rows if row["kind"] == "answer"]


def test_an_answer_the_user_wrote_right_after_is_not_folded_away():
    """The message arrives before the turn has closed, so the turn goes on past its answer."""
    records = [
        {"kind": "turn_started", "prompt": "why not the CLI?", "run_id": "t1"},
        {"kind": "Message", "markdown": "Looking."},
        {"kind": "ToolStarted", "name": "shell", "call_id": "c1"},
        {"kind": "steering", "prompt": "quickly please"},
        {"kind": "ToolStarted", "name": "shell", "call_id": "c2"},
        {"kind": "Message", "markdown": "Four reasons."},
        {"kind": "steering", "prompt": "was there a tos issue"},
        {"kind": "ToolStarted", "name": "search_web", "call_id": "c3"},
        {"kind": "Message", "markdown": "Yes."},
        {"kind": "turn_completed", "run_id": "t1"},
    ]
    replayed = Transcript()
    replayed.load(records)
    assert finals(replayed) == [("Looking.", False), ("Four reasons.", True), ("Yes.", True)]
    answers = [row for row in replayed.rows if row["kind"] == "answer"]
    assert [row.get("turn") for row in answers] == [None, "t1", "t1"]

    live = Transcript()
    live.call("turn_started", ["why not the CLI?"], {})
    live.call(*event(TextDelta("Four reasons.")))
    live.call(*event(Message("Four reasons.")))
    # A finished job reporting in is not the user replying to it.
    live.call("user", ["[j1] exit 0"], {"source": WAKE_SOURCE})
    assert finals(live) == [("Four reasons.", False)]
    live.take_changed()
    live.call("user", ["was there a tos issue"], {})
    assert [row["text"] for row in live.take_changed()] == [
        "Four reasons.",
        "was there a tos issue",
    ]
    assert finals(live) == [("Four reasons.", True)]

    # What was written to the user on purpose is what they reply to, not the note beside it.
    noted = Transcript()
    noted.call("turn_started", ["big job"], {})
    noted.call(*event(Message("Running the tests next.")))
    noted.call(*event(Message("Found it.", phase="to_user")))
    noted.call("user", ["great"], {})
    assert finals(noted) == [("Running the tests next.", False), ("Found it.", True)]


def test_a_reply_to_what_the_user_said_during_a_turn_is_not_folded_away():
    transcript = Transcript()
    transcript.call("turn_started", ["big job"], {})
    transcript.call(*event(Message("On it.")))
    transcript.call(*event(ToolStarted("shell", "ls", "c1")))
    transcript.call("user", ["what is X?"], {})
    transcript.call(*event(TextDelta("X is 42.")))
    transcript.call(*event(Message("X is 42.")))
    transcript.call(*event(ToolStarted("shell", "ls", "c2")))
    transcript.call(*event(Message("Halfway there.", phase="to_user")))
    transcript.call(*event(Message("Still going.")))
    transcript.call(*event(ToolStarted("shell", "ls", "c3")))
    transcript.call(*event(Message("Done.")))
    transcript.call("after_turn", [], {})
    assert finals(transcript) == [
        ("On it.", False),
        ("X is 42.", True),
        ("Halfway there.", True),
        ("Still going.", False),
        ("Done.", True),
    ]
    timed = [row["text"] for row in transcript.rows if row.get("seconds") is not None]
    assert timed == ["Done."]


MUTED_NOTES = json.loads((Path(__file__).parent / "data/muted_notes.json").read_text())


@pytest.mark.parametrize("case", MUTED_NOTES, ids=lambda case: case["name"])
def test_short_messages_on_the_way_are_muted(case):
    """The cases the Mac app's transcript is held to as well (`TurnWorkTests`)."""
    records = [{"kind": "turn_started", "prompt": "ask", "run_id": "t1"}]
    for index, step in enumerate(case["turn"]):
        [(kind, value)] = step.items()
        text = f"{index} ".ljust(value, "x") if isinstance(value, int) else ""
        call = {"kind": "ToolStarted", "call_id": f"c{index}"}
        table = f"{index} kinds:\n\n| Kind |\n|---|\n| a |"
        records.append(
            {
                "say": {"kind": "Message", "markdown": text},
                "tell": {"kind": "Message", "markdown": text, "phase": "to_user"},
                "table": {"kind": "Message", "markdown": table},
                "think": {"kind": "Thinking", "text": text},
                "steer": {"kind": "steering", "prompt": text},
                "wake": {"kind": "steering", "prompt": "[j1] exit 0", "source": WAKE_SOURCE},
                "ask": {**call, "name": "ask_user"},
                "call": {**call, "name": value},
            }[kind]
        )
    records.append({"kind": "turn_completed", "run_id": "t1"})
    transcript = Transcript()
    transcript.load(records)
    answers = [row for row in transcript.rows if row["kind"] == "answer"]
    assert [int(row["text"].split()[0]) for row in answers if row.get("muted")] == case["muted"]


def test_a_note_is_muted_as_soon_as_the_model_goes_on():
    transcript = Transcript()
    transcript.call("turn_started", ["big job"], {"run_id": "t1"})
    transcript.call(*event(Message("Looking.")))
    assert "muted" not in transcript.rows[-1]
    transcript.take_changed()
    transcript.call(*event(ToolStarted("shell", "ls", "c1")))
    assert [(row["text"], row.get("muted")) for row in transcript.take_changed()] == [
        ("Looking.", True),
        ("ls", None),
    ]
    # Cut off there, it is the last thing that was said.
    transcript.call("cancelled", [], {})
    assert "muted" not in transcript.rows[1]


def test_side_questions_merged_with_no_turn_running_show_their_answers():
    transcript = Transcript()
    for question in ("one", "two"):
        transcript.call("user", [question], {})
        transcript.call(*event(Message(f"answer {question}")))
    assert finals(transcript) == [("answer one", True), ("answer two", True)]


def test_usage_websocket_returns_profiles_and_routes_by_profile(tmp_path, host_dir, monkeypatch):
    from pcode.mobile_usage import UNKNOWN_PROFILE_ERROR, UsageReader
    from pcode.profiles import DEFAULT_PROFILE_ID, Profile, ProfilesConfig, save_profiles

    work_id = "22222222-2222-2222-2222-222222222222"
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path / "config"))
    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path / "state"))
    save_profiles(
        ProfilesConfig(
            profiles=[
                Profile(id=DEFAULT_PROFILE_ID, name="Default"),
                Profile(id=work_id, name="Work"),
            ]
        )
    )
    refreshed = []

    async def fake_refresh(profile_id: str):
        refreshed.append(profile_id)
        used = 15 if profile_id == DEFAULT_PROFILE_ID else 80
        plan = {
            "provider": "claude",
            "name": "Claude",
            "at": 100.0,
            "error": "",
            "windows": [{"key": "5h", "label": "5h", "used_percent": used, "reset_at": 200.0}],
            "groups": [],
        }
        return [plan], ""

    async def run():
        async with mobile.listen(0, usage=UsageReader(refresher=fake_refresh)) as server:
            async with phone_connected(server) as socket:
                await socket.send(json.dumps({"type": "usage", "tag": "u1", "refresh": True}))
                first = await receive(socket, "done")
                assert first["tag"] == "u1" and first["error"] == ""
                assert first["profile"] == DEFAULT_PROFILE_ID
                assert [p["name"] for p in first["profiles"]] == ["Default", "Work"]
                assert first["plans"][0]["windows"][0]["used_percent"] == 15

                await socket.send(
                    json.dumps({"type": "usage", "tag": "u2", "refresh": True, "profile": work_id})
                )
                second = await receive(socket, "done")
                assert second["tag"] == "u2" and second["error"] == ""
                assert second["profile"] == work_id
                assert second["plans"][0]["windows"][0]["used_percent"] == 80

                await socket.send(
                    json.dumps(
                        {"type": "usage", "tag": "u3", "refresh": False, "profile": "deleted"}
                    )
                )
                third = await receive(socket, "done")
                assert third["tag"] == "u3" and third["error"] == UNKNOWN_PROFILE_ERROR
                assert third["profile"] == "" and third["plans"] == []
                assert [p["id"] for p in third["profiles"]] == [DEFAULT_PROFILE_ID, work_id]

        class _BrokenReader(UsageReader):
            async def read(self, profile=None, *, refresh: bool = False) -> dict:
                raise RuntimeError("boom")

        async with mobile.listen(0, usage=_BrokenReader()) as server:
            async with phone_connected(server) as socket:
                await socket.send(json.dumps({"type": "usage", "tag": "u4", "refresh": True}))
                fourth = await receive(socket, "done")
                assert fourth["tag"] == "u4"
                assert fourth["error"] == "Your Mac could not read your usage."
                assert fourth["profile"] == "" and fourth["plans"] == []

    monkeypatch.setattr(mobile, "list_models", lambda: [])
    asyncio.run(run())
    assert refreshed == [DEFAULT_PROFILE_ID, work_id]


def test_finished_answers_carry_their_turn_id_and_fork_markers_show():
    transcript = Transcript()
    transcript.load(
        [
            {"kind": "turn_started", "run_id": "t1", "prompt": "first"},
            {"kind": "Message", "run_id": "t1", "markdown": "answer 1"},
            {"kind": "turn_completed", "run_id": "t1"},
            {"kind": "forked", "source": "parent", "title": "Parent session", "run_id": "t1"},
            {"kind": "turn_started", "run_id": "t2", "prompt": "second"},
            {"kind": "Message", "run_id": "t2", "markdown": "answer 2"},
            {"kind": "turn_completed", "run_id": "t2"},
        ]
    )
    answers = [(row["text"], row.get("turn")) for row in transcript.rows if row["kind"] == "answer"]
    assert answers == [("answer 1", "t1"), ("answer 2", "t2")]
    notes = [row["text"] for row in transcript.rows if row["kind"] == "note"]
    assert notes == ["Forked from Parent session"]

    # A live turn with tools picks up its run_id from ToolStarted; one without tools gets it
    # backfilled via set_turn_id without mutating streaming rows.
    transcript.call("turn_started", ["third"], {})
    transcript.call(*event(TextDelta("working")))
    assert "turn" not in transcript.rows[-1]
    transcript.call(*event(ToolStarted("shell", "ls", "c1", run_id="t3")))
    transcript.call(*event(Message("answer 3")))
    transcript.call("after_turn", [], {})
    assert transcript.rows[-1]["turn"] == "t3"
    assert not transcript.needs_turn_id()

    # Older hosts omit run_id on after_turn, so needs_turn_id / set_turn_id still backfill.
    transcript.call("turn_started", ["fourth"], {})
    transcript.call(*event(Message("answer 4")))
    transcript.call("after_turn", [], {})
    assert transcript.needs_turn_id()
    transcript.set_turn_id("t4")
    assert transcript.rows[-1]["turn"] == "t4" and not transcript.needs_turn_id()

    # Mid-turn answers (message_user / steering replies) wait for the turn to settle before
    # receiving `turn`, so the phone never forks from an unfinished in-flight turn node.
    transcript.call("turn_started", ["fifth"], {})
    transcript.call(*event(ToolStarted("shell", "ls", "c2", run_id="t5")))
    transcript.call(*event(Message("progress note", phase="to_user")))
    assert "turn" not in transcript.rows[-1]
    transcript.call("user", ["steering question"], {})
    transcript.call(*event(TextDelta("mid-turn reply")))
    transcript.call(*event(Message("mid-turn reply")))
    assert "turn" not in transcript.rows[-1]
    transcript.call(*event(Message("answer 5")))
    transcript.call("after_turn", [], {"run_id": "t5"})
    assert [row.get("turn") for row in transcript.rows[-4:] if row["kind"] == "answer"] == [
        "t5",
        "t5",
        "t5",
    ]


def test_observe_delivers_turn_ids_for_live_and_catchup_no_tool_turns(tmp_path, host_dir):
    saved = SavedSession.create("function:script", tmp_path, tmp_path / "sessions")
    saved.info.title = "Live"
    saved.info.turns = 1
    saved.info.status = "complete"
    saved.info.updated = now()
    saved.save_info()

    async def run():
        host = await start_host("aaaa1111", tmp_path, Script(), saved)
        try:
            # First turn settled on disk; second turn buffered in `welcome["calls"]` (catch-up).
            saved.append("turn_started", run_id="t1", prompt="first")
            saved.append("Message", run_id="t1", markdown="first answer")
            saved.append("turn_completed", run_id="t1")
            host.reset_buffer()
            host.emit("turn_started", ("second",), {"echo": True})
            host.emit("turn_event", (Message("second answer"),), {})
            host.emit("after_turn", (), {"run_id": "t2"})
            async with mobile.listen(0) as server:
                async with phone_connected(server) as socket:
                    await socket.send(json.dumps({"type": "open", "session": saved.info.id}))
                    shown_rows = (await receive(socket, "transcript"))["rows"]
                    answers = [
                        (row["text"], row.get("turn"))
                        for row in shown_rows
                        if row["kind"] == "answer"
                    ]
                    assert answers == [("first answer", "t1"), ("second answer", "t2")]

                    # Live no-tool turn finishing while open delivers its turn ID via after_turn.
                    host.emit("turn_started", ("third",), {"echo": True})
                    host.emit("turn_event", (Message("third answer"),), {})
                    host.emit("after_turn", (), {"run_id": "t3"})
                    updated = await receive(socket, "rows")
                    assert any(
                        row["text"] == "third answer" and row.get("turn") == "t3"
                        for row in updated["rows"]
                    )
        finally:
            await stop_host(host)

    asyncio.run(run())


def test_fork_model_recovery_partial_failure_and_unsaved_host(tmp_path, host_dir, monkeypatch):
    saved = saved_session(tmp_path, title="Main", turns=1, status="complete", updated=now())
    source_id = saved.info.id
    fork_hosts: list[tuple] = []

    async def spawn(folder: Path, *options: str) -> dict:
        forked = SavedSession.create("function:script", tmp_path, tmp_path / "sessions")
        forked.info.forked_from = source_id
        forked.info.turns = 1
        forked.save_info()
        forked.fork_draft = "recovering draft"
        host_id = f"r{len(fork_hosts):07d}"
        fork_host = await start_host(host_id, tmp_path, Script(), forked)
        # Simulate a failing source model during startup while `_saved_session` holds `fork_draft`.
        orig_runtime = fork_host.controller.runtime
        fork_host.controller.startup_error = RuntimeError("bad source model")
        fork_host.controller._saved_session = forked
        fork_host.controller.runtime = None
        fork_hosts.append((fork_host, orig_runtime))
        return {"id": host_id, "pid": os.getpid(), "log": ""}

    monkeypatch.setattr(mobile_start, "_spawn_host", spawn)

    async def run():
        unsaved_host = await start_host("bbbb2222", tmp_path, Script())
        try:
            async with mobile.listen(0) as server:
                async with phone_connected(server) as socket:
                    await receive(socket, "hello")
                    # 1. Running host with no saved session yet says so cleanly.
                    ask_new = {"type": "fork", "session": "bbbb2222", "tag": "u1"}
                    await socket.send(json.dumps(ask_new))
                    assert "nothing to fork yet" in (await receive(socket, "done"))["error"]

                    # 2. Forking with a replacement model when startup failed still returns
                    #    the forked session and its handed-back `draft` even if `tune` fails.
                    ask_tune = {
                        "type": "fork",
                        "session": source_id,
                        "model": "function:missing",
                        "tag": "u2",
                    }
                    await socket.send(json.dumps(ask_tune))
                    done = await receive(socket, "done")
                    assert done["session"] and done["error"]
                    assert done["draft"] == "recovering draft"
        finally:
            await stop_host(unsaved_host)
            for fork_host, orig_runtime in fork_hosts:
                fork_host.controller.runtime = orig_runtime
                await stop_host(fork_host)

    asyncio.run(run())


def test_a_phone_forks_from_an_earlier_turn_or_live_tip_while_working(
    tmp_path, host_dir, monkeypatch
):
    saved = saved_session(tmp_path, title="Main", turns=2, status="complete", updated=now())
    source_id = saved.info.id
    spawned_calls: list[tuple[Path, tuple[str, ...]]] = []
    fork_hosts: list = []

    async def spawn(folder: Path, *options: str) -> dict:
        spawned_calls.append((folder, options))
        turn = options[options.index("--fork-turn") + 1] if "--fork-turn" in options else None
        keep_turn = "--fork-keep-turn" in options
        forked = SavedSession.create("function:script", tmp_path, tmp_path / "sessions")
        forked.info.forked_from = source_id
        forked.info.title = "Main"
        forked.info.turns = 1
        forked.save_info()
        if not turn and not keep_turn:
            forked.fork_draft = "in-flight prompt"
        host_id = f"f{len(fork_hosts):07d}"
        fork_host = await start_host(host_id, tmp_path, Script(), forked)
        fork_hosts.append(fork_host)
        return {"id": host_id, "pid": os.getpid(), "log": ""}

    monkeypatch.setattr(mobile_start, "_spawn_host", spawn)

    async def run():
        source_host = await start_host("aaaa1111", tmp_path, Script(), saved)
        try:
            async with mobile.listen(0) as server:
                async with phone_connected(server) as socket:
                    hello = await receive(socket, "hello")
                    assert hello["fork"] is True
                    # Put the source session into an active working turn.
                    send = {"type": "send", "session": source_id, "tag": "s0", "text": "hang on"}
                    await socket.send(json.dumps(send))
                    assert (await receive(socket, "done"))["error"] == ""

                    # 1. Fork from an earlier turn while the source is still running.
                    ask = {"type": "fork", "session": source_id, "turn": "t1", "tag": "f1"}
                    await socket.send(json.dumps(ask))
                    done1 = await receive(socket, "done")
                    assert done1["error"] == "" and done1["session"]
                    assert "draft" not in done1
                    assert spawned_calls[-1] == (
                        tmp_path,
                        ("-c", source_id, "--fork", "--worktree", "--fork-turn", "t1"),
                    )
                    # Forked session shows up in the index with `forked_from`.
                    rows = {row["id"]: row for row in mobile.SessionIndex().rows()}
                    assert rows[done1["session"]]["forked_from"] == source_id

                    # 2. Fork from the live tip with no message hands back the running draft.
                    tip = {"type": "fork", "session": source_id, "tag": "f2"}
                    await socket.send(json.dumps(tip))
                    done2 = await receive(socket, "done")
                    assert done2["error"] == "" and done2["draft"] == "in-flight prompt"
                    assert spawned_calls[-1] == (
                        tmp_path,
                        ("-c", source_id, "--fork", "--worktree"),
                    )

                    # 3. Fork from the live tip with a message passes --fork-keep-turn and sends it.
                    await socket.send(
                        json.dumps(
                            {
                                "type": "fork",
                                "session": source_id,
                                "text": "try another way",
                                "tag": "f3",
                            }
                        )
                    )
                    done3 = await receive(socket, "done")
                    assert done3["error"] == "" and "draft" not in done3
                    assert spawned_calls[-1] == (
                        tmp_path,
                        ("-c", source_id, "--fork", "--worktree", "--fork-keep-turn"),
                    )

                    # 4. Validation errors fail fast without spawning.
                    before = len(spawned_calls)
                    await socket.send(
                        json.dumps({"type": "fork", "session": "missing", "tag": "bad1"})
                    )
                    assert "isn't on your Mac" in (await receive(socket, "done"))["error"]
                    await socket.send(
                        json.dumps(
                            {"type": "fork", "session": source_id, "turn": "--evil", "tag": "bad2"}
                        )
                    )
                    assert "cannot be forked" in (await receive(socket, "done"))["error"]
                    await socket.send(
                        json.dumps(
                            {"type": "fork", "session": source_id, "model": "--bad", "tag": "bad3"}
                        )
                    )
                    assert "not a model" in (await receive(socket, "done"))["error"]
                    assert len(spawned_calls) == before
        finally:
            await stop_host(source_host)
            for fork_host in fork_hosts:
                await stop_host(fork_host)

    asyncio.run(run())


def test_prompts_carry_turn_ids_and_a_phone_can_edit_a_sent_prompt(tmp_path, host_dir):
    # 1. Transcript attaches turn IDs to main prompts (not steering/asides) immediately on
    #    journal replay and via set_prompt_turn_id / ToolStarted during live turns.
    transcript = Transcript()
    transcript.load(
        [
            {"kind": "turn_started", "run_id": "t1", "prompt": "first prompt"},
            {"kind": "Message", "run_id": "t1", "markdown": "answer 1"},
            {"kind": "turn_completed", "run_id": "t1"},
            {"kind": "turn_started", "run_id": "a1", "prompt": "aside", "aside": True},
            {"kind": "Message", "run_id": "a1", "markdown": "aside answer"},
        ]
    )
    prompts = [(row["text"], row.get("turn")) for row in transcript.rows if row["kind"] == "prompt"]
    assert prompts == [("first prompt", "t1"), ("aside", None)]

    transcript.call("turn_started", ["live prompt"], {})
    assert transcript.needs_prompt_turn_id() == "live prompt"
    # Detached background worker / JobFinished events from an earlier turn must never stamp the
    # active turn's prompt, nor may a previously seen turn ID be reused.
    transcript.call(*event(ToolStarted("shell", "ls", "c-bg", parent_call_id="p1", run_id="t1")))
    transcript.call(*event(ToolStarted("shell", "ls", "c-dup", run_id="t1")))
    assert transcript.needs_prompt_turn_id() == "live prompt"
    transcript.set_prompt_turn_id("t1")
    assert transcript.needs_prompt_turn_id() == "live prompt"
    transcript.set_prompt_turn_id("t2")
    assert transcript.needs_prompt_turn_id() is None
    live_prompt = next(row for row in transcript.rows if row["text"] == "live prompt")
    assert live_prompt["turn"] == "t2"
    # Mid-turn answers and steering prompts do not get stamped until after_turn settles.
    transcript.call(*event(Message("mid-turn note", phase="to_user")))
    assert "turn" not in transcript.rows[-1]
    transcript.call("user", ["steering note"], {})
    assert "turn" not in transcript.rows[-1]
    transcript.call(*event(Message("final answer")))
    transcript.call("after_turn", [], {"run_id": "t2"})
    assert transcript.rows[-1]["turn"] == "t2"

    # 2. End-to-end over WebSocket: edit message routes to host's edit_prompt RPC, validates
    #    missing turn/text, rejects repeated-prompt misattribution, and handles +effort prefix.
    saved = SavedSession.create("function:script", tmp_path, tmp_path / "sessions")
    saved.info.title = "Edit me"
    saved.info.turns = 1
    saved.info.status = "complete"
    saved.info.updated = now()
    saved.save_info()

    async def run():
        host = await start_host("aaaa1111", tmp_path, Script(), saved)
        edited: list[tuple[str, str, str]] = []

        async def fake_edit(identity: str, text: str, mode: str = "queue", *, tag=None) -> None:
            if identity == "missing":
                raise ValueError("That prompt is no longer in this conversation.")
            edited.append((identity, text, mode))

        host.controller.edit_prompt = fake_edit
        try:
            async with mobile.listen(0) as server:
                async with phone_connected(server) as socket:
                    hello = await receive(socket, "hello")
                    assert hello["edit"] is True

                    async def wait_prompt_turn(expected_text: str, expected_turn: str) -> None:
                        async with asyncio.timeout(5):
                            while True:
                                msg = await receive(socket, "rows")
                                if any(
                                    row["kind"] == "prompt"
                                    and row["text"] == expected_text
                                    and row.get("turn") == expected_turn
                                    for row in msg["rows"]
                                ):
                                    return

                    # Live prompt (including +effort prefix) gets its turn ID on session_changed.
                    await socket.send(json.dumps({"type": "open", "session": saved.info.id}))
                    await receive(socket, "transcript")
                    saved.append("turn_started", run_id="t-live", prompt="typo prompt")
                    host.emit("turn_started", ("+high typo prompt",), {"echo": True})
                    host.view.session_changed()
                    await wait_prompt_turn("+high typo prompt", "t-live")
                    saved.append("turn_completed", run_id="t-live")
                    host.emit("after_turn", (), {"run_id": "t-live"})

                    # A repeated prompt never picks up the previous finished turn's ID if
                    # session_changed fires before the new turn is journaled.
                    host.emit("turn_started", ("typo prompt",), {"echo": True})
                    host.view.session_changed()
                    saved.append("turn_started", run_id="t-live-2", prompt="typo prompt")
                    host.view.session_changed()
                    await wait_prompt_turn("typo prompt", "t-live-2")

                    # Valid edit reaches host's edit_prompt.
                    ask = {
                        "type": "edit",
                        "session": saved.info.id,
                        "turn": "t-live",
                        "text": "fixed prompt",
                        "tag": "e1",
                    }
                    await socket.send(json.dumps(ask))
                    assert (await receive(socket, "done"))["error"] == ""
                    assert edited == [("t-live", "fixed prompt", "queue")]

                    # Host error surfaces cleanly.
                    bad_turn = {
                        "type": "edit",
                        "session": saved.info.id,
                        "turn": "missing",
                        "text": "fixed",
                        "tag": "e2",
                    }
                    await socket.send(json.dumps(bad_turn))
                    assert "no longer" in (await receive(socket, "done"))["error"]

                    # Validation errors fail fast without touching host.
                    empty_turn = {
                        "type": "edit",
                        "session": saved.info.id,
                        "turn": "",
                        "text": "fixed",
                        "tag": "e3",
                    }
                    await socket.send(json.dumps(empty_turn))
                    assert "cannot be edited" in (await receive(socket, "done"))["error"]
                    empty_text = {
                        "type": "edit",
                        "session": saved.info.id,
                        "turn": "t-live",
                        "text": "   ",
                        "tag": "e4",
                    }
                    await socket.send(json.dumps(empty_text))
                    assert "nothing to send" in (await receive(socket, "done"))["error"]
        finally:
            await stop_host(host)

    asyncio.run(run())


def test_phone_done_marks_sync_with_pcode_app(tmp_path, host_dir):
    old = "2026-01-01T00:00:00+00:00"
    saved = {
        name: saved_session(tmp_path, title=name, turns=2, **changes)
        for name, changes in {
            "a": {"status": "complete", "updated": now()},
            "quiet": {"status": "complete", "updated": old},
            "pinned": {"status": "complete", "updated": old},
            "failed": {"status": "failed", "updated": now()},
        }.items()
    }
    ids = {name: session.info.id for name, session in saved.items()}
    (tmp_path / "app-pinned.json").write_text(
        json.dumps({"updated": time.time(), "sessions": [ids["pinned"]]})
    )
    index = mobile.SessionIndex()

    def rows() -> dict[str, dict]:
        return {row["title"]: row for row in index.rows()}

    def done() -> dict[str, bool]:
        return {name: row["done"] for name, row in rows().items()}

    def app_says(applied: float = 0, after_days: int = 0, needing=(), **marks) -> None:
        sessions = {
            ids[name]: {"done": True, "turns": 2, "at": time.time(), "automatic": False} | mark
            for name, mark in marks.items()
        }
        saved = {"updated": time.time(), "after_days": after_days, "sessions": sessions}
        saved |= {"mobile_applied": applied, "needing_action": [ids[name] for name in needing]}
        (tmp_path / "app-done.json").write_text(json.dumps(saved))

    # With no word from Pcode.app, what went quiet is done, unless it is in use.
    assert done() == {"a": False, "quiet": True, "pinned": False, "failed": False}
    # The app says whether that rule is on, and what was marked.
    app_says()
    assert not any(done().values())
    app_says(quiet={"automatic": True}, pinned={"automatic": True}, a={"turns": 1})
    assert done() == {"a": False, "quiet": True, "pinned": False, "failed": False}
    app_says(pinned={}, failed={})
    assert done() == {"a": False, "quiet": False, "pinned": True, "failed": True}
    # A failure isn't a counted turn, so one after the mark shows by its time.
    app_says(failed={"at": time.time() - 60})
    assert done()["failed"] is False
    # The app dates its own marks by the session, which it reads to the millisecond.
    app_says(failed={"at": int(mobile_sessions._timestamp(saved["failed"].info.updated))})
    assert done()["failed"] is True
    # Work that came to need the user after the mark brings a session back.
    app_says(needing=["a", "quiet"], a={"needs_action": False}, quiet={"automatic": True})
    assert not done()["a"] and not done()["quiet"]
    app_says(needing=["a"], a={"needs_action": True})
    assert done()["a"] is True
    app_says()

    # A phone's choice holds until the app has it, and reads the session.
    (tmp_path / "app-unread.json").write_text(
        json.dumps({"updated": time.time(), "sessions": [ids["a"]]})
    )
    row = rows()["a"]
    assert row["group"] == "unread"
    assert index.set_done({ids["a"]: "1:complete"}, True)  # It has replied since.
    assert done()["a"] is False
    assert index.set_done({ids["a"]: row["mark"], ids["quiet"]: None}, True)
    assert done()["a"] and done()["quiet"] and rows()["a"]["group"] == "read"
    assert index.set_done({ids["quiet"]: None}, False)
    assert done()["quiet"] is False
    chosen = json.loads((tmp_path / "mobile-done.json").read_text())["sessions"]
    assert chosen[ids["a"]]["done"] is True and chosen[ids["a"]]["turns"] == 2
    app_says(applied=max(item["updated"] for item in chosen.values()))
    assert done()["a"] is False
    assert index.set_done({"no-such-session": None}, True) is False


def test_a_done_session_says_when_it_was_done(tmp_path, host_dir):
    used = "2026-01-01T00:00:00+00:00"
    marked, quiet, open_ = (
        saved_session(tmp_path, title=title, turns=1, status="complete", updated=updated)
        for title, updated in (("marked", used), ("quiet", used), ("open", now()))
    )
    index = mobile.SessionIndex()
    before = time.time()
    assert index.set_done({marked.info.id: None}, True)
    rows = {row["title"]: row for row in index.rows()}
    assert rows["marked"]["done_at"] >= before
    assert rows["quiet"]["done_at"] == rows["quiet"]["updated"]  # By itself: when last used.
    assert "done_at" not in rows["open"]


def test_sessions_to_do_or_just_done_are_listed_past_the_limit(tmp_path, host_dir, monkeypatch):
    monkeypatch.setattr(mobile_sessions, "SESSION_LIMIT", 0)
    marked, open_ = (
        saved_session(tmp_path, title=title, turns=1, status="complete", updated=now())
        for title in ("marked", "open")
    )
    index = mobile.SessionIndex()
    assert index.set_done({marked.info.id: None}, True)
    assert {row["title"] for row in index.rows()} == {"marked", "open"}
    with monkeypatch.context() as patch:
        patch.setattr(mobile_sessions, "TODO_LIMIT", 0)
        assert [row["title"] for row in index.rows()] == ["marked"]
    monkeypatch.setattr(mobile_sessions, "JUST_DONE_SECONDS", -1)
    assert [row["title"] for row in index.rows()] == ["open"]


def test_a_phone_marks_several_sessions_done_at_once(tmp_path, host_dir):
    ids = [
        saved_session(tmp_path, title=name, turns=1, status="complete", updated=now()).info.id
        for name in "ab"
    ]

    async def run():
        async with mobile.listen(0) as server:
            async with phone_connected(server) as socket:
                assert (await receive(socket, "sessions"))["sessions"][0]["done"] is False
                sessions = [{"session": name, "mark": "1:complete"} for name in ids]
                message = {"type": "finish", "sessions": sessions, "done": True, "tag": "f"}
                await socket.send(json.dumps(message))
                listed = (await receive(socket, "sessions"))["sessions"]
                assert [row["done"] for row in listed] == [True, True]
                assert await receive(socket, "done") == {"type": "done", "tag": "f", "error": ""}

    asyncio.run(run())


def test_open_questions_are_listed_followed_and_dismissed(tmp_path, host_dir, monkeypatch):
    from pcode import notifications as notif

    monkeypatch.setenv("PCODE_NOTIFICATION_DIR", str(tmp_path / "notifications"))
    saved = saved_session(
        tmp_path, title="Cache redesign", turns=1, status="complete", updated=now()
    )
    sroot = tmp_path / "sessions"
    first = notif.publish(
        session_dir=sroot,
        session_id=saved.info.id,
        kind="question",
        message="Need your call before changing the cache",
        questions=(
            notif.AskedQuestion(
                question="Which store should the cache use?",
                header="Store",
                options=(
                    notif.QuestionOption("SQLite", "One local file", recommended=True),
                    notif.QuestionOption("Postgres", "Shared service"),
                ),
            ),
            notif.AskedQuestion(
                question="Which checks should run?",
                header="Checks",
                options=(
                    notif.QuestionOption("Lint"),
                    notif.QuestionOption("Tests"),
                ),
                multi_select=True,
            ),
        ),
    )

    # Also check legacy single-question fallback without `questions` list.
    legacy = saved_session(tmp_path, title="Legacy ask", turns=1, status="complete", updated=now())
    notif.publish(
        session_dir=sroot,
        session_id=legacy.info.id,
        kind="question",
        message="Deploy now?",
        question="Deploy now?",
        options=("Yes", "Wait"),
    )

    # Non-question attention kind must stay in Needs You without a `question` payload
    # and must never be cleared by `dismiss_question`.
    blocked = saved_session(
        tmp_path, title="Blocked task", turns=1, status="complete", updated=now()
    )
    notif.publish(
        session_dir=sroot,
        session_id=blocked.info.id,
        kind="blocked",
        message="Waiting on API credentials",
    )

    async def run():
        async with mobile.listen(0) as server:
            async with phone_connected(server) as socket:
                rows = {row["id"]: row for row in (await receive(socket, "sessions"))["sessions"]}
                row = rows[saved.info.id]
                assert row["group"] == "needs" and row["state"] == "waiting"
                assert row["question"]["id"] == first.id
                assert row["question"]["context"] == "Need your call before changing the cache"
                assert [q["header"] for q in row["question"]["questions"]] == ["Store", "Checks"]
                assert row["question"]["questions"][0]["options"][0] == {
                    "label": "SQLite",
                    "description": "One local file",
                    "recommended": True,
                }
                assert row["question"]["questions"][1]["multi_select"] is True

                legacy_q = rows[legacy.info.id]["question"]
                assert legacy_q["context"] == ""
                assert legacy_q["questions"][0]["question"] == "Deploy now?"
                assert [o["label"] for o in legacy_q["questions"][0]["options"]] == ["Yes", "Wait"]

                assert rows[blocked.info.id]["group"] == "needs"
                assert "question" not in rows[blocked.info.id]

                await socket.send(json.dumps({"type": "open", "session": saved.info.id}))
                pushed = await receive(socket, "question")
                assert pushed["session"] == saved.info.id
                assert pushed["question"]["id"] == first.id

                # Mismatched or empty question ID must not clear the active question.
                for bad_id, tag in (("wrong-id", "d1"), ("", "d1b"), (None, "d1c")):
                    await socket.send(
                        json.dumps(
                            {
                                "type": "dismiss_question",
                                "session": saved.info.id,
                                "id": bad_id,
                                "tag": tag,
                            }
                        )
                    )
                    assert await receive(socket, "done") == {
                        "type": "done",
                        "tag": tag,
                        "error": "",
                    }
                    assert notif.load_attention(sroot, saved.info.id).id == first.id

                # Unknown session / path traversal is refused cleanly.
                await socket.send(
                    json.dumps(
                        {
                            "type": "dismiss_question",
                            "session": "../etc",
                            "id": first.id,
                            "tag": "d-bad",
                        }
                    )
                )
                bad_reply = await receive(socket, "done")
                assert bad_reply["tag"] == "d-bad" and bad_reply["error"]

                # Replacing attention.json while open pushes the new question live.
                second = notif.publish(
                    session_dir=sroot,
                    session_id=saved.info.id,
                    kind="question",
                    message="Follow-up decision",
                    questions=(
                        notif.AskedQuestion(
                            question="Ship today?",
                            header="Release",
                            options=(notif.QuestionOption("Yes"), notif.QuestionOption("Wait")),
                        ),
                    ),
                )
                replaced = await receive(socket, "question")
                assert replaced["question"]["id"] == second.id

                # Matching question ID clears attention.json and pushes null live.
                await socket.send(
                    json.dumps(
                        {
                            "type": "dismiss_question",
                            "session": saved.info.id,
                            "id": second.id,
                            "tag": "d2",
                        }
                    )
                )
                assert await receive(socket, "done") == {"type": "done", "tag": "d2", "error": ""}
                assert notif.load_attention(sroot, saved.info.id) is None
                cleared = await receive(socket, "question")
                assert cleared == {"type": "question", "session": saved.info.id, "question": None}

                # Idempotent dismissal after already cleared still succeeds.
                await socket.send(
                    json.dumps(
                        {
                            "type": "dismiss_question",
                            "session": saved.info.id,
                            "id": second.id,
                            "tag": "d3",
                        }
                    )
                )
                assert await receive(socket, "done") == {"type": "done", "tag": "d3", "error": ""}

                # Non-question attention kind is untouched by dismiss_question.
                await socket.send(
                    json.dumps(
                        {
                            "type": "dismiss_question",
                            "session": blocked.info.id,
                            "id": "any",
                            "tag": "d4",
                        }
                    )
                )
                assert await receive(socket, "done") == {"type": "done", "tag": "d4", "error": ""}
                assert notif.load_attention(sroot, blocked.info.id).kind == "blocked"

    asyncio.run(run())


def test_a_session_still_to_do_says_why_it_may_need_the_user(tmp_path, host_dir, monkeypatch):
    old = "2026-01-01T00:00:00+00:00"
    names = ("plain", "asks", "unread", "open", "unmerged", "pinned", "failed")
    saved = {
        name: saved_session(
            tmp_path,
            title=name,
            turns=1,
            status="failed" if name == "failed" else "complete",
            updated=old,
        )
        for name in names
    }
    ids = {name: session.info.id for name, session in saved.items()}
    message = {"kind": "Message", "run_id": "a", "markdown": "Should I merge it?"}
    (saved["asks"].directory / "transcript.jsonl").write_text(json.dumps(message) + "\n")
    (saved["unmerged"].directory / "changes.json").write_text("{}")
    (saved["failed"].directory / "changes.json").write_text("{}")
    answer, asked = ["Not merged into master"], []

    def unfinished(record: dict, *, ask: bool = True) -> str:
        if ask:
            asked.append(record)
        return answer[0] if ask else "Has uncommitted changes"

    monkeypatch.setattr(mobile_sessions, "unfinished", unfinished)
    shared = {"updated": time.time()}
    for name in ("unread", "pinned"):
        (tmp_path / f"app-{name}.json").write_text(json.dumps(shared | {"sessions": [ids[name]]}))

    def app_says(after_days: int) -> None:
        done = shared | {"after_days": after_days, "sessions": {}}
        done["open_work"] = {ids["open"]: "Pull request is open"}
        (tmp_path / "app-done.json").write_text(json.dumps(done))

    index = mobile.SessionIndex()

    def rows() -> dict[str, dict]:
        return {row["title"]: row for row in index.rows()}

    def held() -> dict[str, str]:
        return {name: row["held"] for name, row in rows().items() if "held" in row}

    def settle() -> None:
        index.rows()
        for _ in range(500):
            if not index._is_asking:
                return
            time.sleep(0.01)
        raise AssertionError("Git was never done")

    app_says(0)
    # What the session's record says will do until Git answers, which nothing waits for.
    assert held()["unmerged"] == "Has uncommitted changes"
    settle()
    assert held() == {
        "asks": "Ended with a question", "open": "Pull request is open",
        "unmerged": "Not merged into master", "failed": "Not merged into master",
    }  # fmt: skip
    # The rule in Settings for quiet sessions leaves the same ones.
    app_says(3)
    listed = rows()
    assert {name for name, row in listed.items() if row["done"]} == {"plain"}
    assert listed["plain"]["quiet"] is True  # Not by hand, so a draft on the phone keeps it.
    # Reading a reply starts the wait again, so it isn't gone at once.
    assert index.set_unread(ids["unread"], False)
    assert rows()["unread"]["done"] is False

    # Git is asked again after a while, until the changes are in.
    app_says(0)
    settle()
    assert len(asked) == 2
    monkeypatch.setattr(mobile_sessions, "CHANGES_SECONDS", -1)
    settle()
    assert len(asked) == 4
    # GitHub knows of a squash merge before Git does.
    done = json.loads((tmp_path / "app-done.json").read_text())
    (tmp_path / "app-done.json").write_text(json.dumps(done | {"merged_work": [ids["unmerged"]]}))
    assert "unmerged" not in held()
    answer[0] = ""
    app_says(0)
    settle()
    assert "unmerged" not in held() and held()["failed"] == "The last turn failed"
    count = len(asked)
    settle()
    assert len(asked) == count


CLOSING_QUESTIONS = json.loads((Path(__file__).parent / "data/closing_questions.json").read_text())


@pytest.mark.parametrize("case", CLOSING_QUESTIONS, ids=lambda case: case["text"][:30])
def test_a_closing_question_is_told_from_one_in_passing(case):
    assert ends_asking(case["text"]) is case["asks"]


def test_the_last_message_of_a_session_says_whether_it_asks(tmp_path):
    def write(*records: dict) -> None:
        lines = "".join(json.dumps(record) + "\n" for record in records)
        (tmp_path / "transcript.jsonl").write_text(lines)

    assert session_ends_asking(tmp_path) is False
    ask = {"kind": "Message", "markdown": "Shall I?"}
    write({"kind": "Message", "markdown": "x" * 300_000}, ask, {"kind": "turn_completed"})
    assert session_ends_asking(tmp_path) is True
    side = {"kind": "turn_started", "run_id": "b", "side": {"thread": 1}}
    write(ask, side, {"kind": "Message", "run_id": "b", "markdown": "It is port 80."})
    assert session_ends_asking(tmp_path) is True
    write(ask, {"kind": "Message", "markdown": "Done."})
    assert session_ends_asking(tmp_path) is False
    write({"kind": "Message", "markdown": "Done."}, ask | {"parent_call_id": "w1"})
    assert session_ends_asking(tmp_path) is False
