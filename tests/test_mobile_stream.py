"""An answer as it is written, sent to a phone, and pings."""

import asyncio
import json

import pytest
from mobile_phone import phone_connected
from test_session_host import Script, start_host, stop_host
from test_session_host import host_dir as host_dir

from pcode import mobile
from pcode.mobile import Transcript
from pcode.rpc import encode
from pcode.runtime import Message, TextDelta, Thinking, ThinkingDelta, ToolStarted


@pytest.fixture(autouse=True)
def state(tmp_path, monkeypatch):
    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path / "state"))
    monkeypatch.setenv("PCODE_SESSION_DIR", str(tmp_path / "sessions"))
    monkeypatch.setattr(mobile, "list_models", lambda: [])


class App:
    """What the iPhone app has on screen (`Transcript.apply` in Models.swift)."""

    def __init__(self) -> None:
        self.rows: dict[str, dict] = {}
        self.frames: list[dict] = []

    async def send(self, frame: str) -> None:
        message = json.loads(frame)
        self.frames.append(message)
        if message["type"] == "transcript":
            self.rows = {}
        for row, text in message.get("appended", {}).items():
            self.rows[row]["text"] += text
        self.rows |= {row["id"]: row for row in message.get("rows", [])}

    def take(self) -> list[dict]:
        frames, self.frames = self.frames, []
        return frames


def connection(app: App, appends: bool = True) -> mobile._Connection:
    phone = mobile._Connection(app, mobile._Keeper(), mobile.SessionIndex())
    phone._appends = appends
    return phone


def say(transcript: Transcript, *events) -> None:
    for value in events:
        transcript.call("turn_event", [encode(value)], {})


@pytest.mark.parametrize("appends", [True, False])
def test_only_what_is_new_of_an_answer_is_sent_to_an_app_that_adds_it(appends):
    async def run():
        app, transcript = App(), Transcript()
        phone = connection(app, appends)
        transcript.call("turn_started", ["hi"], {})
        say(transcript, TextDelta("One"))
        await phone._send_transcript("s", transcript)
        app.take()

        async def flushed(*events) -> list[dict]:
            say(transcript, *events)
            await phone._send_changed("s", transcript)
            assert list(app.rows.values()) == transcript.rows
            return app.take()

        for text in (" two", " thr\u00e9e", "\n\n\U0001f600"):
            [frame] = await flushed(TextDelta(text))
            if appends:
                assert (frame["rows"], frame["appended"]) == ([], {"r1": text})
            else:
                assert "appended" not in frame and frame["rows"][0]["text"].endswith(text)
        assert await flushed() == []
        # Beside a step that began, the answer is done, so it goes whole.
        [frame] = await flushed(TextDelta("."), ToolStarted("shell", "ls", "c1"))
        assert [row["id"] for row in frame["rows"]] == ["r1", "r2"] and "appended" not in frame
        # The next answer: whole at first, then what is new, then as it turned out in the end.
        [frame] = await flushed(TextDelta("Now"))
        assert frame["rows"][0]["text"] == "Now"
        [frame] = await flushed(TextDelta(" what"), ToolStarted("delegate_task", "x", "c1:1"))
        [frame] = await flushed(TextDelta("Then"))
        [frame] = await flushed(Message("Rewritten"))
        assert [row["text"] for row in frame["rows"]] == ["Rewritten"]
        transcript.call("after_turn", ["completed"], {})
        await flushed()
        assert phone._written == {}

    asyncio.run(run())


def test_thinking_appends_then_settles_apart_from_the_answer():
    async def run():
        app, transcript = App(), Transcript()
        phone = connection(app)
        transcript.call("turn_started", ["hi"], {})
        say(transcript, ThinkingDelta("Check"))
        await phone._send_transcript("s", transcript)
        assert app.rows["r1"] == {
            "id": "r1",
            "kind": "thinking",
            "text": "Check",
            "state": "running",
        }
        app.take()
        say(transcript, ThinkingDelta(" this"))
        await phone._send_changed("s", transcript)
        [frame] = app.take()
        assert (frame["rows"], frame["appended"]) == ([], {"r1": " this"})
        say(transcript, Thinking("Check this.", elapsed_seconds=1.5), TextDelta("Yes"))
        await phone._send_changed("s", transcript)
        assert app.rows["r1"] == {
            "id": "r1",
            "kind": "thinking",
            "text": "Check this.",
            "state": "done",
            "seconds": 1.5,
        }
        assert app.rows["r2"]["kind"] == "answer"
        assert list(phone._written) == ["r2"]
        assert list(app.rows.values()) == transcript.rows

    asyncio.run(run())


def test_replayed_thoughts_are_display_text_only_and_trim_before_answers():
    transcript = Transcript()
    transcript.load(
        [
            {"kind": "turn_started", "prompt": "hi"},
            {"kind": "Thinking", "text": "", "signature": "hidden"},
            {"kind": "Thinking", "text": "First", "signature": "hidden"},
            {"kind": "Thinking", "text": "Then", "elapsed_seconds": 0.5},
            {"kind": "Message", "markdown": "Yes"},
            {"kind": "turn_completed"},
        ]
    )
    prompt, first, second, answer = transcript.rows
    assert first == {"id": "r1", "kind": "thinking", "text": "First", "state": "done"}
    assert second["seconds"] == 0.5 and answer["final"]
    assert not transcript.trim(2)
    assert transcript.rows == [prompt, answer] and "omitted" not in prompt


def test_unfinished_thinking_stops_at_an_answer_or_cancellation():
    transcript = Transcript()
    say(transcript, ThinkingDelta("First"), Message("Yes"), ThinkingDelta("Then"))
    transcript.call("cancelled", [], {})
    assert [(row["kind"], row["state"]) for row in transcript.rows] == [
        ("thinking", "done"),
        ("answer", "done"),
        ("thinking", "done"),
        ("note", "stopped"),
    ]


def test_rows_of_another_conversation_with_the_same_names_are_not_added_to():
    async def run():
        app = App()
        phone = connection(app)
        for text in ("Hel", "Hello"):  # The second begins like the first.
            transcript = Transcript()
            transcript.call("turn_started", ["hi"], {})
            await phone._send_transcript("s", transcript)
            say(transcript, TextDelta(text))
            await phone._send_changed("s", transcript)
            assert app.rows["r1"]["text"] == text

    asyncio.run(run())


def test_text_that_came_while_files_were_looked_at_is_sent_once(monkeypatch):
    async def run():
        app, transcript = App(), Transcript()
        phone = connection(app)
        transcript.call("turn_started", ["hi"], {})
        say(transcript, TextDelta("a"))
        await phone._send_transcript("s", transcript)
        looked = phone._look

        async def look(*args):
            await looked(*args)
            say(transcript, TextDelta("c"))
            monkeypatch.setattr(phone, "_look", looked)

        monkeypatch.setattr(phone, "_look", look)
        say(transcript, TextDelta("b"))
        app.take()
        for _ in range(3):
            await phone._send_changed("s", transcript)
        assert [frame["appended"] for frame in app.take()] == [{"r1": "bc"}]
        assert app.rows["r1"]["text"] == "abc"

    asyncio.run(run())


async def receive(socket, wanted) -> dict:
    async with asyncio.timeout(10):
        while not wanted(message := json.loads(await socket.recv())):
            pass
    return message


def test_a_long_answer_costs_about_its_length(tmp_path, host_dir, monkeypatch):
    """Over a real connection, opened again halfway."""
    monkeypatch.setattr(mobile, "FLUSH_SECONDS", 0.005)
    parts = [f"part {n} " for n in range(120)]

    async def run() -> tuple[int, str]:
        host = await start_host("aaaa1111", tmp_path, Script())
        app, size = App(), 0
        try:
            async with mobile.listen(0) as server, phone_connected(server) as socket:

                async def take(kind: str) -> None:
                    nonlocal size
                    message = await receive(socket, lambda message: message["type"] == kind)
                    size += len(json.dumps(message))
                    await app.send(json.dumps(message))

                opened = json.dumps({"type": "open", "session": "aaaa1111", "appends": True})
                await socket.send(opened)
                await take("transcript")
                host.emit("turn_started", ("hi",), {"echo": True})
                for number, part in enumerate(parts):
                    if number == 60:
                        await socket.send(opened)
                        await take("transcript")
                    host.emit("turn_event", (TextDelta(part),), {})
                    while not any(row["text"].endswith(part) for row in app.rows.values()):
                        await take("rows")
                return size, app.rows
        finally:
            await stop_host(host)

    size, rows = asyncio.run(run())
    text = "".join(parts)
    assert [row["text"] for row in rows.values() if row["kind"] == "answer"] == [text]
    whole = sum(len("".join(parts[:n])) for n in range(len(parts)))
    assert size < whole / 3


def test_an_app_that_does_not_say_it_adds_text_gets_whole_rows(tmp_path, host_dir):
    async def run():
        host = await start_host("aaaa1111", tmp_path, Script())
        try:
            async with mobile.listen(0) as server, phone_connected(server) as socket:
                await socket.send(json.dumps({"type": "open", "session": "aaaa1111"}))
                await receive(socket, lambda m: m["type"] == "transcript")
                host.emit("turn_started", ("hi",), {"echo": True})
                for part, text in (("One", "One"), (" two", "One two")):
                    host.emit("turn_event", (TextDelta(part),), {})
                    message = await receive(
                        socket, lambda m: m["type"] == "rows" and m["rows"][-1]["kind"] == "answer"
                    )
                    assert message["rows"][-1]["text"] == text and "appended" not in message
        finally:
            await stop_host(host)

    asyncio.run(run())


def test_answers_a_slow_phone_has_not_taken_do_not_hold_up_what_it_asks(monkeypatch):
    done = asyncio.Event()

    async def act(self, message):
        done.set()
        return ""

    monkeypatch.setattr(mobile._Connection, "_act", act)

    class Stalled:
        """A phone that sends, and takes nothing after the first message."""

        def __init__(self) -> None:
            self.count = 0

        async def send(self, frame: str) -> None:
            self.count += 1
            if self.count > 1:
                await asyncio.Event().wait()

        async def __aiter__(self):
            for message in (
                {"type": "ping", "tag": "p"},
                {"type": "upload", "tag": "u", "file": "f", "data": ""},
                {"type": "stop", "tag": "s", "session": "a"},
            ):
                yield json.dumps(message)
            await asyncio.Event().wait()

    async def run():
        phone = mobile._Connection(Stalled(), mobile._Keeper(), mobile.SessionIndex())
        running = asyncio.create_task(phone.run())
        async with asyncio.timeout(5):
            await done.wait()
        running.cancel()
        await asyncio.gather(running, return_exceptions=True)

    asyncio.run(run())


def test_a_start_gives_up_on_projects_that_never_come(monkeypatch):
    monkeypatch.setattr(mobile, "PROJECT_SECONDS", 0.01)

    async def run():
        app = App()
        never = asyncio.create_task(asyncio.sleep(60))
        await connection(app)._start({"tag": "t", "project": "/p", "text": "hi"}, never)
        assert "too long" in app.take()[0]["error"]
        never.cancel()

    asyncio.run(run())


def test_a_ping_is_answered_even_while_folders_are_slow_to_look_at(monkeypatch):
    import threading

    release = threading.Event()

    def slow():
        release.wait(20)
        return [{"path": "/p", "name": "p"}]

    monkeypatch.setattr(mobile, "list_projects", slow)

    async def run():
        async with mobile.listen(0) as server, phone_connected(server) as socket:
            try:
                assert (await receive(socket, lambda m: m["type"] == "hello"))["pings"] is True
                await socket.send(json.dumps({"type": "ping", "tag": "p1"}))
                assert await receive(socket, lambda m: m["type"] == "done") == {
                    "type": "done", "tag": "p1", "error": "",
                }  # fmt: skip
                # One that starts a session waits until it is known which projects there are.
                start = {"type": "start", "tag": "s1", "project": "/other", "text": "hi"}
                await socket.send(json.dumps(start))
                await socket.send(json.dumps({"type": "start", "tag": "s2", "project": "/p"}))
            finally:
                release.set()
            errors = {}
            while len(errors) < 2:
                message = await receive(socket, lambda m: m["type"] == "done")
                errors[message["tag"]] = message["error"]
            assert "isn't on your Mac" in errors["s1"] and "nothing to send" in errors["s2"]

    asyncio.run(run())
