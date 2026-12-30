import asyncio
import base64
import json
import os
import struct
import threading
import time
from pathlib import Path
from types import SimpleNamespace

import pytest
from mobile_phone import phone_connected
from test_session_host import Script, start_host, stop_host
from test_session_host import host_dir as host_dir

from pcode import mac_privacy, mobile, mobile_files
from pcode.mobile_files import AnswerFiles, describe, picture_size, shown_files
from pcode.mobile_transcript import Transcript
from pcode.rpc import encode
from pcode.runtime import Message, TextDelta

CASES = json.loads((Path(__file__).parent / "data" / "media_cases.json").read_text())["cases"]


@pytest.fixture(autouse=True)
def session_dir(tmp_path, monkeypatch):
    """No test lists the sessions of whoever runs it."""
    monkeypatch.setenv("PCODE_SESSION_DIR", str(tmp_path / "sessions"))


def png(width: int, height: int, more: bytes = b"") -> bytes:
    return b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR" + struct.pack(">II", width, height) + b"\x08\x06" + more


def jpeg(width: int, height: int, orientation: int = 0) -> bytes:
    data = b"\xff\xd8\xff\xe0\0\x10JFIF" + bytes(10)
    if orientation:
        tiff = b"MM\0*\0\0\0\x08\0\x01" + struct.pack(">HHIHH", 0x0112, 3, 1, orientation, 0)
        exif = b"Exif\0\0" + tiff
        data += b"\xff\xe1" + struct.pack(">H", len(exif) + 2) + exif
    return data + b"\xff\xc2\0\x11\x08" + struct.pack(">HH", height, width) + bytes(12)


def showing(*paths, session: str = "s") -> AnswerFiles:
    """What a phone may ask for once an answer shows `paths`."""
    files = AnswerFiles(session)
    text = "\n".join(f"![x](<{path}>)" for path in paths)
    files.take([{"id": "r0", "kind": "answer", "text": text, "state": "done"}])
    return files


def ask(files: AnswerFiles, path, stamp: str = "", offset=0, session: str = "s") -> dict:
    return files.answer({"session": session, "path": str(path), "stamp": stamp, "offset": offset})


@pytest.mark.parametrize("case", CASES, ids=lambda case: case["name"])
def test_the_files_an_answer_shows(case):
    assert shown_files(case["markdown"]) == case["files"]


@pytest.mark.parametrize(
    ("head", "size"),
    [
        (png(1200, 800), (1200, 800)),
        (b"GIF89a" + struct.pack("<HH", 320, 200), (320, 200)),
        (jpeg(640, 480), (640, 480)),
        # Shown upright, whichever way the camera was held.
        (jpeg(640, 480, orientation=6), (480, 640)),
        (jpeg(640, 480, orientation=3), (640, 480)),
        (b"RIFF\0\0\0\0WEBPVP8 " + bytes(10) + struct.pack("<HH", 300, 150), (300, 150)),
        (b"RIFF\0\0\0\0WEBPVP8L\0\0\0\0\x2f" + struct.pack("<I", 299 | 149 << 14) + bytes(9),
         (300, 150)),
        (b"RIFF\0\0\0\0WEBPVP8X" + bytes(8) + b"\x2b\x01\0\x95\0\0", (300, 150)),
        (b'<?xml version="1.0"?><svg width="40px" height="20.4" viewBox="0 0 1 1">', (40, 20)),
        (b'<svg width="100%" viewBox="0 0 710 300">', (710, 300)),
        (png(0, 5), None),
        (b"\xff\xd8\xff\xe0", None),
        (png(9, 9)[:20], None),
        (b"<svg>", None),
        (b'<svg width="99999999999999999999" height="1">', None),
        (b'<svg width="' + b"9" * 400 + b'" height="1">', None),
        (b"plain text", None),
    ],
)  # fmt: skip
def test_a_pictures_size_is_read_from_its_header(head, size):
    assert picture_size(head) == size


def test_a_page_full_of_unfinished_titles_is_read_quickly():
    started = time.monotonic()
    assert mobile_files.page_title(b"<title>" * 30_000) == ""
    assert mobile_files.page_title(b"<title" * 30_000) == ""
    assert time.monotonic() - started < 1


def test_a_file_is_described_before_it_is_fetched(tmp_path, monkeypatch):
    (tmp_path / "a b.png").write_bytes(png(1200, 800))
    page = tmp_path / "report.html"
    page.write_text("<!doctype html><title>\n Sales &amp; costs</title><p>x")
    found = describe(str(tmp_path / "a b.png"))
    assert (found["width"], found["height"], found["bytes"]) == (1200, 800, len(png(1, 1)))
    assert describe(f"file://{tmp_path}/a%20b.png")["stamp"] == found["stamp"]
    assert describe(str(page))["title"] == "Sales & costs"
    monkeypatch.setenv("HOME", str(tmp_path))
    (tmp_path / "a%20b.png").write_bytes(png(7, 7))
    assert describe("~/a%20b.png")["width"] == 7
    assert describe("~/a b.png")["width"] == 1200
    gone = describe(str(tmp_path / "gone.png"))
    assert "no longer" in gone["missing"] and "refused" not in gone and "stamp" not in gone


def test_only_files_an_answer_can_show_are_sent(tmp_path, monkeypatch):
    secret = tmp_path / "secret.txt"
    secret.write_text("secret")
    (tmp_path / "link.png").symlink_to(secret)
    (tmp_path / "folder.png").mkdir()
    os.mkfifo(tmp_path / "pipe.png")
    (tmp_path / "device.png").symlink_to("/dev/zero")
    (tmp_path / "loop.png").symlink_to(tmp_path / "loop.png")
    (tmp_path / "empty.png").touch()
    (tmp_path / "large.mov").write_bytes(b"0" * 200)
    monkeypatch.setattr(mobile_files, "MAX_FILE_BYTES", 100)
    names = ["link.png", "folder.png", "pipe.png", "device.png", "loop.png", "empty.png"]
    paths = [secret, *(tmp_path / name for name in [*names, "large.mov"]), "/tmp/a\0.png"]
    files = showing(*paths)
    for path in paths:
        reply = ask(files, path)
        assert reply["error"] and "data" not in reply, path
        assert describe(str(path))["missing"] == reply["error"]
    refused = {path for path in paths if describe(str(path)).get("refused")}
    # Trying again can help with the others.
    assert refused == {secret, *(tmp_path / n for n in [*names[:4], "large.mov"])}
    # A link to a picture is fine.
    (tmp_path / "real.png").write_bytes(png(2, 2))
    (tmp_path / "good.png").symlink_to(tmp_path / "real.png")
    assert "stamp" in describe(str(tmp_path / "good.png"))


def test_a_phone_gets_only_what_the_open_session_shows(tmp_path):
    shown, other = tmp_path / "shown.png", tmp_path / "other.png"
    for path in (shown, other):
        path.write_bytes(png(2, 2))
    files, stamp = showing(shown), describe(str(shown))["stamp"]
    assert ask(files, shown, stamp)["error"] == ""
    refusal = "No answer in this session shows this file."
    assert ask(files, other, describe(str(other))["stamp"])["error"] == refusal
    assert ask(files, shown, stamp, session="another")["error"] == refusal
    # Nor by another way to write it.
    assert ask(files, f"{tmp_path}/x/../shown.png", stamp)["error"] == refusal
    for offset in (-1, 10_000, "0", None, True):
        assert "doesn't exist" in ask(files, shown, stamp, offset)["error"]
    # What the user or a tool named is not shown, nor is an answer that isn't finished.
    rows = [
        {"id": "r1", "kind": "prompt", "text": f"![x]({other})", "state": "done"},
        {"id": "r2", "kind": "answer", "text": f"![x]({other})", "state": "running"},
    ]
    assert files.take(rows) == []
    assert ask(files, other)["error"] == refusal


def test_a_project_pastes_folder_still_allows_answer_image_links(tmp_path):
    target = tmp_path / "original.png"
    target.write_bytes(png(2, 2))
    link = tmp_path / "pastes" / "paste-0123456789ab.png"
    link.parent.mkdir()
    link.symlink_to(target)
    assert ask(showing(link), link, describe(str(link))["stamp"])["error"] == ""


def test_prompt_pictures_only_allow_the_sessions_own_pastes(tmp_path, monkeypatch):
    from pcode.prompt_images import reference, save_paste

    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path / "state with spaces"))
    image = save_paste(png(24, 16))
    other = save_paste(png(30, 20))
    outside = tmp_path / "pcode" / "pastes" / image.name
    outside.parent.mkdir(parents=True)
    outside.write_bytes(png(10, 10))
    row = {
        "kind": "prompt",
        "id": "r0",
        "text": f"Compare {reference(image)} and {reference(image)}\n{outside}",
    }
    files = AnswerFiles("s")
    assert files.take([row]) == [(row, [str(image)])]
    assert row["media"] == [{"path": str(image), "pending": True}]
    assert files.take([row]) == []
    stamp = describe(str(image))["stamp"]
    assert base64.b64decode(ask(files, image, stamp)["data"]) == image.read_bytes()
    assert ask(files, outside)["error"] and ask(files, other)["error"]
    assert ask(files, image, stamp, session="another")["error"]
    image.unlink()
    image.symlink_to(other)
    assert "missing" in describe(str(image))
    assert ask(files, image, describe(str(other))["stamp"])["error"]


def test_a_video_has_a_picture_before_it_is_fetched(tmp_path, monkeypatch):
    clip, other = tmp_path / "a.mp4", tmp_path / "b.mp4"
    for path in (clip, other):
        path.write_bytes(b"clip")
    (picture := tmp_path / "c.png").write_bytes(png(4, 3))
    commands = []

    def run(command, **options):
        commands.append(command)
        if command[0].endswith("qlmanage"):
            (Path(command[command.index("-o") + 1]) / "a.mp4.png").write_bytes(b"frame")
        else:
            # Too large for one answer until it is squeezed.
            size = mobile_files.PIECE_BYTES + 1 if "65" in command else 9
            Path(command[-1]).write_bytes(b"j" * size)

    monkeypatch.setattr(mobile_files.subprocess, "run", run)
    files, stamp = showing(clip, picture), describe(str(clip))["stamp"]

    def poster(path, stamp, session="s"):
        return files.poster({"session": session, "path": str(path), "stamp": stamp})

    reply = poster(clip, stamp)
    assert (reply["error"], base64.b64decode(reply["data"])) == ("", b"j" * 9)
    assert len(commands) == 3
    # Only of what the open session shows, as it was described, and only of a video.
    assert poster(other, describe(str(other))["stamp"])["error"]
    assert poster(clip, stamp, session="t")["error"]
    assert poster(clip, "old")["error"]
    assert poster(picture, describe(str(picture))["stamp"])["error"]
    assert len(commands) == 3
    # Quick Look says that all went well when it can't read one.
    monkeypatch.setattr(mobile_files.subprocess, "run", lambda *_, **__: None)
    assert poster(clip, stamp) == {"error": "This video has no preview."}


def test_a_changed_file_says_so_and_what_it_is_now(tmp_path):
    path = tmp_path / "a.png"
    path.write_bytes(png(2, 2))
    files, old = showing(path), describe(str(path))["stamp"]
    path.write_bytes(png(3, 3, b"more"))
    reply = ask(files, path, old)
    assert reply["error"] == "This file has changed on your Mac."
    assert reply["media"]["width"] == 3 and reply["media"]["stamp"] != old
    assert ask(files, path, reply["media"]["stamp"])["error"] == ""


def test_a_folder_macos_guards_is_not_read_until_it_is_allowed(tmp_path, monkeypatch):
    path = tmp_path / "a.png"
    path.write_bytes(png(2, 2))
    answers = [mac_privacy.WAITING, mac_privacy.READABLE]
    monkeypatch.setattr(mac_privacy, "guarded", lambda path: "Documents")
    monkeypatch.setattr(mac_privacy, "access", lambda path: answers.pop(0))
    monkeypatch.setattr(mobile_files, "_answers", {})
    entry = describe(str(path))
    assert "Documents" in entry["missing"] and "refused" not in entry
    # Another file there doesn't ask again right away.
    assert describe(str(path)) == entry and len(answers) == 1
    monkeypatch.setattr(mobile_files, "_REFUSED_SECONDS", -1)
    assert "stamp" in describe(str(path)) and "stamp" in describe(str(path))


async def receive(socket, kind: str) -> dict:
    async with asyncio.timeout(10):
        while (message := json.loads(await socket.recv()))["type"] != kind:
            pass
    return message


def test_a_phone_fetches_a_picture_in_pieces(tmp_path, host_dir, monkeypatch):
    data = png(1200, 800, os.urandom(2500))
    (tmp_path / "a.png").write_bytes(data)
    monkeypatch.setattr(mobile_files, "PIECE_BYTES", 1000)

    async def run():
        host = await start_host("aaaa1111", tmp_path, Script())
        try:
            async with mobile.listen(0) as server:
                async with phone_connected(server) as socket:

                    async def fetch(path: Path, stamp: str) -> bytes:
                        whole = b""
                        while True:
                            ask = {"type": "file", "session": "aaaa1111", "tag": "t"}
                            ask |= {"path": str(path), "offset": len(whole), "stamp": stamp}
                            await socket.send(json.dumps(ask))
                            reply = await receive(socket, "done")
                            assert (reply["tag"], reply["error"]) == ("t", "")
                            piece = base64.b64decode(reply["data"])
                            assert 0 < len(piece) <= 1000
                            whole += piece
                            if len(whole) == reply["bytes"]:
                                return whole

                    # Before a session is open there is nothing to ask for.
                    ask = {"type": "file", "session": "", "tag": "t", "path": "/a.png"}
                    await socket.send(json.dumps(ask))
                    assert (await receive(socket, "done"))["error"]

                    await socket.send(json.dumps({"type": "open", "session": "aaaa1111"}))
                    await receive(socket, "transcript")
                    host.emit("turn_event", (TextDelta(f"![New](<{tmp_path}/a"),), {})
                    while "a" not in (rows := (await receive(socket, "rows"))["rows"])[-1]["text"]:
                        pass
                    while rows[-1]["state"] == "running":
                        assert "media" not in rows[-1]
                        host.emit("turn_event", (Message(f"![New](<{tmp_path}/a.png>)"),), {})
                        rows = (await receive(socket, "rows"))["rows"]
                    [entry] = rows[-1]["media"]
                    assert (entry["width"], entry["height"]) == (1200, 800)
                    assert entry["bytes"] == len(data)
                    assert await fetch(tmp_path / "a.png", entry["stamp"]) == data
        finally:
            await stop_host(host)

    asyncio.run(run())


class Phone:
    """The socket of a phone that only listens."""

    def __init__(self) -> None:
        self.sent: list[dict] = []

    async def send(self, frame) -> None:
        self.sent.append(json.loads(frame))


def test_an_answer_too_old_to_be_sent_still_counts(tmp_path, monkeypatch):
    path = tmp_path / "old.png"
    path.write_bytes(png(4, 3))
    monkeypatch.setattr(mobile, "ROW_LIMIT", 1)

    async def run():
        phone = mobile._Connection(Phone(), mobile._Keeper(), mobile.SessionIndex())
        transcript = Transcript()
        texts = f"![x]({path})", "No files."
        transcript.load([{"kind": "Message", "markdown": text} for text in texts])
        await phone._send_transcript("s", transcript)
        assert [row["text"] for row in phone.channel.sent[0]["rows"]] == ["No files."]
        assert ask(phone._files, path, describe(str(path))["stamp"])["error"] == ""
        # Another session, or none.
        await phone._stop_following()
        assert ask(phone._files, path, describe(str(path))["stamp"])["error"]

    asyncio.run(run())


def test_a_file_slow_to_look_at_holds_up_nothing_else(tmp_path, monkeypatch):
    for name in ("fast.png", "slow.png", "next.png"):
        (tmp_path / name).write_bytes(png(4, 3))
    monkeypatch.setattr(mobile, "LOOK_SECONDS", 0.2)
    release = threading.Event()

    def look(name):
        if name.endswith("slow.png"):
            release.wait(10)
        return describe(name)

    monkeypatch.setattr(mobile, "describe", look)

    async def run():
        phone = mobile._Connection(Phone(), mobile._Keeper(), mobile.SessionIndex())
        sent = phone.channel.sent
        transcript = Transcript()
        texts = [f"![x]({tmp_path}/{name}.png)" for name in ("fast", "slow")]
        transcript.load([{"kind": "Message", "markdown": text} for text in texts])
        transcript.call("turn_event", [encode(TextDelta("Then"))], {})
        # One finishes while the others are looked at.
        finished = Message(f"![x]({tmp_path}/next.png)")
        asyncio.get_running_loop().call_later(
            0.05, lambda: transcript.call("turn_event", [encode(finished)], {})
        )
        await phone._send_transcript("s", transcript)
        [fast], [slow], [late] = (row["media"] for row in sent[0]["rows"])
        assert fast["width"] == 4 and slow == {"path": f"{tmp_path}/slow.png", "pending": True}
        assert late.get("pending") or late["width"] == 4
        release.set()
        async with asyncio.timeout(5):
            while not any(
                row["media"][0]["path"] == slow["path"] and "width" in row["media"][0]
                for message in sent[1:]
                for row in message["rows"]
            ):
                await asyncio.sleep(0.01)

    asyncio.run(run())


def test_a_disk_that_never_answers_is_given_up_on(tmp_path, monkeypatch):
    release = threading.Event()
    monkeypatch.setattr(mobile, "READ_SECONDS", 0.05)
    monkeypatch.setattr(mobile, "describe", lambda name: release.wait(10))
    monkeypatch.setattr(AnswerFiles, "answer", lambda self, message: release.wait(10))

    async def run():
        phone = mobile._Connection(Phone(), mobile._Keeper(), mobile.SessionIndex())
        try:
            assert "too long" in (await phone._describe("/a.png"))["missing"]
            await phone._send_file({"tag": "t"}, phone._files.answer)
            assert "too long" in phone.channel.sent[0]["error"]
        finally:
            release.set()

    asyncio.run(run())


def test_a_file_only_icloud_has_is_refused_before_it_is_opened(tmp_path, monkeypatch):
    path = tmp_path / "a.png"
    path.write_bytes(png(4, 3))
    lstat = os.lstat

    def dataless(name, **options):
        return SimpleNamespace(st_mode=lstat(name, **options).st_mode, st_flags=0x40000000)

    monkeypatch.setattr(os, "lstat", dataless)
    monkeypatch.setattr(os, "open", lambda *args, **kwargs: pytest.fail("opened it"))
    assert "iCloud" in describe(str(path))["missing"]


def test_slow_files_of_the_session_left_do_not_hold_up_the_next(tmp_path, monkeypatch):
    (tmp_path / "fast.png").write_bytes(png(4, 3))
    monkeypatch.setattr(mobile, "LOOK_SECONDS", 0.5)
    release = threading.Event()

    def look(name):
        if Path(name).name.startswith("slow"):
            release.wait(10)
        return describe(name)

    monkeypatch.setattr(mobile, "describe", look)

    async def run():
        phone = mobile._Connection(Phone(), mobile._Keeper(), mobile.SessionIndex())

        def showing(*names):
            transcript = Transcript()
            texts = [f"![x]({tmp_path}/{name}.png)" for name in names]
            transcript.load([{"kind": "Message", "markdown": text} for text in texts])
            return transcript

        try:
            await phone._send_transcript("a", showing(*(f"slow{n}" for n in range(6))))
            await phone._stop_following()
            await phone._send_transcript("b", showing("fast"))
            [row] = phone.channel.sent[-1]["rows"]
            assert row["media"][0]["width"] == 4
        finally:
            release.set()

    asyncio.run(run())
