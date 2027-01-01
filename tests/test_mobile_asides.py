"""Tests for `/btw` side threads over `pcode mobile`."""

from __future__ import annotations

import asyncio
import json

import pytest
from mobile_phone import phone_connected
from test_session_host import Script, start_host, stop_host, until
from test_session_host import host_dir as host_dir

from pcode import mobile, mobile_asides
from pcode.mobile_files import AnswerFiles
from pcode.sessions import SavedSession, SessionInfo, now, write_info


@pytest.fixture(autouse=True)
def session_dir(tmp_path, monkeypatch):
    monkeypatch.setenv("PCODE_SESSION_DIR", str(tmp_path / "sessions"))


def test_aside_argument_prefixes_model_and_effort_unless_typed():
    assert mobile_asides.aside_argument("why?", "", "") == "why?"
    assert mobile_asides.aside_argument("why?", "claude:claude-sonnet-5", "") == (
        "$claude:claude-sonnet-5 why?"
    )
    assert mobile_asides.aside_argument("why?", "claude:claude-sonnet-5", "high") == (
        "$claude:claude-sonnet-5+high why?"
    )
    assert mobile_asides.aside_argument("why?", "", "low") == "+low why?"
    # Team/auto models are not passed as $targets.
    assert mobile_asides.aside_argument("why?", "team:review", "") == "why?"
    assert mobile_asides.aside_argument("why?", "auto", "medium") == "+medium why?"
    # User-typed target words win over pill target.
    assert (
        mobile_asides.aside_argument("$openai:gpt-5 why?", "claude:claude-sonnet-5", "high")
        == "$openai:gpt-5 why?"
    )
    assert mobile_asides.aside_argument("+low why?", "", "high") == "+low why?"

    # Quoted lines containing target words do not suppress the pill target.
    quoted = "explain this\n\n> From reply:\n>\n> $openai:gpt-5 +low"
    assert mobile_asides.aside_argument(quoted, "claude:claude-sonnet-5", "high").startswith(
        "$claude:claude-sonnet-5+high "
    )


def test_answer_files_scans_side_media_and_preserves_across_row_reset(tmp_path):
    pic = tmp_path / "shot.png"
    pic.write_bytes(b"\x89PNG\r\n\x1a\n")
    files = AnswerFiles("sess-1")
    running = {"id": "a1", "question": "look", "status": "running", "answer": f"![s]({pic})"}
    settled = {"id": "a2", "question": "look", "status": "answered", "answer": f"![s]({pic})"}
    # Running aside's answer is not scanned until settled.
    assert files.aside_media_paths(running) == []
    assert files.aside_media_paths(settled) == [str(pic)]
    # Subsequent emits still return the paths so cached media stays attached.
    assert files.aside_media_paths(settled) == [str(pic)]
    # Resetting transcript rows preserves side-thread media registration.
    files.reset_rows()
    assert str(pic) in files._names


def test_aside_follower_keeps_media_across_read_updates(tmp_path):
    pic = tmp_path / "shot.png"
    pic.write_bytes(b"\x89PNG\r\n\x1a\n")
    sent: list[dict] = []
    described_calls = 0

    async def send(**msg):
        sent.append(msg)

    async def describe(path: str) -> dict:
        nonlocal described_calls
        described_calls += 1
        return {"path": path, "bytes": 8, "stamp": "1"}

    files = AnswerFiles("s1")
    follower = mobile_asides.AsideFollower(
        index=None,  # type: ignore[arg-type]
        send=send,
        files=lambda: files,
        describe=describe,
        spawn=asyncio.create_task,
        looks=set(),
        appends=True,
        saved_state=lambda _: (),
        follow_seconds=1.0,
        look_seconds=1.0,
    )

    async def run():
        base = {
            "id": "a1",
            "question": "q",
            "status": "answered",
            "answer": f"![s]({pic})",
            "thread": "a1",
            "read": False,
        }
        await follower._send_one("s1", dict(base))
        # Marking read sends a fresh dict; cached media must stay attached without re-describing.
        await follower._send_one("s1", dict(base, read=True))

    asyncio.run(run())
    assert described_calls == 1
    assert len(sent) == 2
    assert sent[0]["aside"]["media"] == [{"path": str(pic), "bytes": 8, "stamp": "1"}]
    assert sent[1]["aside"]["media"] == [{"path": str(pic), "bytes": 8, "stamp": "1"}]
    assert sent[1]["aside"]["read"] is True


def test_saved_asides_reads_journaled_btw_branches(tmp_path):
    directory = tmp_path / "sessions" / "sess-saved"
    directory.mkdir(parents=True)
    ts = now()
    info = SessionInfo(
        id="sess-saved",
        created=ts,
        updated=ts,
        cwd=str(tmp_path),
        workspace=str(tmp_path),
        model="test:model",
        title="Demo",
        status="idle",
        packages={},
    )
    write_info(directory, info)
    session = SavedSession(directory, info)
    session.append("turn_started", sync=True, prompt="hello", run_id="t1")
    session.append("Message", sync=True, markdown="world", run_id="t1")
    session.append("turn_completed", sync=True, run_id="t1")
    session.append(
        "turn_started",
        sync=True,
        prompt="Why recursive descent?",
        run_id="aside-1",
        parent_id="t1",
        continuation=False,
        aside=True,
        side={
            "thread": "aside-1",
            "model": "claude:claude-sonnet-5",
            "label": "",
            "effort": "high",
            "session_id": "",
            "elapsed": 3.25,
        },
    )
    session.append("Message", sync=True, markdown="Better error recovery.", run_id="aside-1")
    session.append(
        "turn_completed", sync=True, run_id="aside-1", side_status="answered", side_error=""
    )
    session.close()

    found = mobile.Found(entry=None, info=info)
    saved = mobile_asides.saved_asides(found)
    assert len(saved) == 1
    assert saved[0]["id"] == "aside-1"
    assert saved[0]["thread"] == "aside-1"
    assert saved[0]["question"] == "Why recursive descent?"
    assert saved[0]["answer"] == "Better error recovery."
    assert saved[0]["model"] == "claude:claude-sonnet-5"
    assert saved[0]["effort"] == "high"
    assert saved[0]["elapsed"] == 3.25
    assert saved[0]["read"] is True
    assert saved[0]["recorded"] is True


def test_mobile_side_thread_roundtrip_and_separate_stop(host_dir, tmp_path):
    project = tmp_path / "proj"
    project.mkdir()

    class AsideScript(Script):
        async def model(self, messages, info):
            prompt = " ".join(str(p.content) for m in messages for p in getattr(m, "parts", ()))
            if "hang on side" in prompt:
                yield "Working on side. "
                await self.gate("side").wait()
                yield "Done."
                return
            async for chunk in super().model(messages, info):
                yield chunk

    script = AsideScript()

    async def run():
        host = await start_host("aaaa7777", project, script)
        try:
            async with mobile.listen(0) as server:
                async with phone_connected(server) as socket:
                    seen: list[dict] = []

                    async def read() -> None:
                        async for frame in socket:
                            seen.append(json.loads(frame))

                    reading = asyncio.create_task(read())
                    try:
                        await until(lambda: any(m["type"] == "hello" for m in seen))
                        hello = next(m for m in seen if m["type"] == "hello")
                        assert hello.get("asides") is True

                        async def ask(**message) -> dict:
                            tag = f"t{len(seen)}"
                            await socket.send(
                                json.dumps({"session": "aaaa7777", "tag": tag, **message})
                            )
                            await until(lambda: any(m.get("tag") == tag for m in seen))
                            return next(m for m in seen if m.get("tag") == tag)

                        await socket.send(
                            json.dumps({"type": "open", "session": "aaaa7777", "appends": True})
                        )
                        await until(lambda: any(m["type"] == "asides" for m in seen))

                        # Start a side thread via ask_aside.
                        reply = await ask(type="ask_aside", text="why this parser?")
                        assert reply["error"] == ""
                        thread = reply["thread"]
                        assert thread

                        await until(
                            lambda: any(
                                m.get("type") == "aside_changed"
                                and m["aside"]["thread"] == thread
                                and m["aside"]["status"] == "answered"
                                for m in seen
                            )
                        )
                        settled = next(
                            m["aside"]
                            for m in seen
                            if m.get("type") == "aside_changed"
                            and m["aside"]["thread"] == thread
                            and m["aside"]["status"] == "answered"
                        )
                        assert "why this parser?" in settled["answer"]
                        assert settled["read"] is False

                        # Mark read from phone.
                        read_reply = await ask(type="asides_read", ids=[settled["id"]])
                        assert read_reply["error"] == ""
                        await until(
                            lambda: any(
                                item.id == settled["id"] and item.read
                                for item in host.controller.side_questions.asides.items
                            )
                        )

                        # Follow up in the same thread.
                        follow_reply = await ask(
                            type="follow_up_aside", thread=thread, text="tell me more"
                        )
                        assert follow_reply["error"] == ""
                        await until(
                            lambda: any(
                                m.get("type") == "aside_changed"
                                and m["aside"]["thread"] == thread
                                and m["aside"]["id"] != settled["id"]
                                and m["aside"]["status"] == "answered"
                                for m in seen
                            )
                        )

                        # Start a long-running side thread, then call main `stop`:
                        # main stop must NOT cancel the running side thread.
                        long_reply = await ask(type="ask_aside", text="hang on side")
                        assert long_reply["error"] == ""
                        long_thread = long_reply["thread"]
                        await until(
                            lambda: any(
                                item.thread == long_thread and item.running
                                for item in host.controller.side_questions.asides.items
                            )
                        )
                        stop_main = await ask(type="stop")
                        assert stop_main["error"] == ""
                        # Running side thread is still alive after main stop!
                        assert any(
                            item.thread == long_thread and item.running
                            for item in host.controller.side_questions.asides.items
                        )

                        # Explicit stop_aside cancels only the side thread.
                        stop_side = await ask(type="stop_aside", thread=long_thread)
                        assert stop_side["error"] == ""
                        await until(
                            lambda: any(
                                item.thread == long_thread and item.status == "cancelled"
                                for item in host.controller.side_questions.asides.items
                            )
                        )
                    finally:
                        reading.cancel()
                        await asyncio.gather(reading, return_exceptions=True)
        finally:
            await stop_host(host)

    asyncio.run(run())
