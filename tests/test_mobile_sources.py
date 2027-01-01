import asyncio
import base64
import json
import os
import subprocess
import threading
import time
from pathlib import Path
from types import SimpleNamespace

import pytest
from mobile_phone import phone_connected
from test_mobile_files import receive
from test_session_host import host_dir as host_dir

from pcode import mac_privacy, mobile, mobile_files, mobile_sources, session_changes
from pcode.host import observer_history
from pcode.mobile_sessions import Found
from pcode.mobile_sources import PIECE_BYTES, SourceFiles, named_in, references
from pcode.mobile_transcript import Transcript
from pcode.sessions import SavedSession


@pytest.fixture
def project(tmp_path, monkeypatch):
    monkeypatch.setenv("PCODE_SESSION_DIR", str(tmp_path / "sessions"))
    folder = tmp_path / "project"
    write(folder / "src/app/gateway.py", "one\ntwo\n")
    write(folder / "README.md", "# Hi\n")
    return folder


def write(path: Path, text: str) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)
    return path


def track(folder: Path) -> None:
    subprocess.run(["git", "init", "-q", str(folder)], check=True)
    subprocess.run(["git", "-C", str(folder), "add", "-A"], check=True)


def session(workspace: Path, project: Path | None = None) -> SourceFiles:
    info = SimpleNamespace(
        id="s", workspace=str(workspace), project=str(project) if project else None
    )
    return SourceFiles("s", lambda _: Found(None, info))


def find(files: SourceFiles, text: str, at: float | None = None) -> list[dict]:
    return files.find([("r0", references(text), at)]).get("r0", [])


def ask(files: SourceFiles, path: str, stamp: str = "", offset=0, session: str = "s") -> dict:
    return files.answer({"session": session, "path": path, "stamp": stamp, "offset": offset})


@pytest.mark.parametrize(
    ("text", "found"),
    [
        ("See `src/a.py:342`.", [("src/a.py:342", "src/a.py", 342, None)]),
        ("in src/a.py:3-9, and", [("src/a.py:3-9", "src/a.py", 3, 9)]),
        ("`a.py:12:5`", [("a.py:12:5", "a.py", 12, None)]),
        ("[the code](src/a.py#L3-L9)", [("src/a.py#L3-L9", "src/a.py", 3, 9)]),
        ("[x](/tmp/p/a.py:7)", [("/tmp/p/a.py:7", "/tmp/p/a.py", 7, None)]),
        ("It is in src/a.py.", [("src/a.py", "src/a.py", None, None)]),
        ("a.py:99999999999999999999", [("a.py:99999999999999999999", "a.py", None, None)]),
        ("run `pytest tests/test_a.py -k x`", [("tests/test_a.py", "tests/test_a.py", None, None)]),
        ("the `Makefile` here", [("Makefile", "Makefile", None, None)]),
        ("![shot](/tmp/a.png) and https://example.com/src/a.py", []),
        ("[site](https://example.com/a.py)", []),
        ("```py\nopen('src/a.py')\n```\nplain words only", []),
        ("~~~\nsrc/a.py\n~~~", []),
    ],
)
def test_what_could_be_a_file(text, found):
    assert [tuple(each) for each in references(text)] == found


def test_only_files_that_are_there_become_links(project):
    files = session(project)
    text = "`src/app/gateway.py:2`, `src/app/gone.py`, `src/app` and e.g. this"
    assert find(files, text, at=5.0) == [
        {"text": "src/app/gateway.py:2", "path": "src/app/gateway.py", "line": 2, "at": 5.0}
    ]
    assert ask(files, "src/app/gone.py")["error"]
    assert ask(files, "README.md")["error"]  # It is there, but nothing named it.
    answer = ask(files, "src/app/gateway.py")
    assert base64.b64decode(answer["data"]) == b"one\ntwo\n"
    assert answer["source"]["name"] == "src/app/gateway.py"
    assert not answer["source"]["moved"]
    assert ask(files, "src/app/gateway.py", session="other")["error"]


def test_a_short_name_is_the_one_file_it_can_be(project):
    write(project / "a/same.py", "")
    write(project / "b/same.py", "")
    track(project)
    files = session(project)
    found = find(files, "`gateway.py:2`, `app/gateway.py`, `same.py`")
    assert [each["path"] for each in found] == ["gateway.py", "app/gateway.py"]
    assert ask(files, "gateway.py")["source"]["name"] == "src/app/gateway.py"


def test_files_outside_the_project_and_secrets_stay_on_the_mac(project, tmp_path):
    outside = write(tmp_path / "other/notes.py", "x")
    (project / "link.py").symlink_to(outside)
    for name in (".env", ".env.local", "server.pem", "secrets.yaml", ".git/config.txt"):
        write(project / name, "token")
    (project / "harmless.txt").symlink_to(project / ".env")
    write(project / ".env.example", "TOKEN=")
    write(project / "secrets.py", "def read(): ...")
    write(project / "shot.png", "x")
    text = (
        f"`{outside}` `../other/notes.py` `link.py` `.env` `.env.local` `server.pem` "
        "`secrets.yaml` `.git/config.txt` `harmless.txt` `shot.png` `.env.example` `secrets.py`"
    )
    assert [each["path"] for each in find(session(project), text)] == [".env.example", "secrets.py"]


@pytest.mark.parametrize(
    "name",
    ["prod.env", "a.tfvars.json", "a.tfstate.backup", ".pgpass", ".aws/config", ".kube/config",
     ".docker/config.json", "service-account.json", ".ssh/id_ed25519_work", "auth.json",
     ".GIT/config", ".Ssh/config"],
)  # fmt: skip
def test_more_that_may_hold_a_secret(project, name):
    write(project / name, "token")
    assert find(session(project), f"`{name}`") == []


def test_git_is_refused_however_it_is_written(project):
    track(project)
    files = session(project)
    files._names.add(".GIT/config")
    assert find(files, "`.GIT/config`") == []
    assert "data" not in ask(files, ".GIT/config")


def test_a_path_outside_is_refused_without_a_look_at_the_disk(project, monkeypatch):
    looked = []
    is_file = Path.is_file
    monkeypatch.setattr(Path, "is_file", lambda path: looked.append(str(path)) or is_file(path))
    files = session(project)
    assert len(find(files, f"`/Volumes/dead/a.py` `~/b.py` `{project}/README.md`")) == 1
    assert looked == [str(project / "README.md")]


def test_a_folder_that_becomes_a_link_is_not_followed(project, tmp_path, monkeypatch):
    write(tmp_path / "other/gateway.py", "private")
    files = session(project)
    find(files, "`src/app/gateway.py`")
    check = files._source

    def swapped(name, folders):
        source = check(name, folders)
        (project / "src/app").rename(project / "src/old")
        (project / "src/app").symlink_to(tmp_path / "other")
        return source

    monkeypatch.setattr(files, "_source", swapped)
    assert "data" not in ask(files, "src/app/gateway.py")


def test_a_new_file_is_found_by_its_short_name(project, monkeypatch):
    track(project)
    files = session(project)
    assert find(files, "`new.py`") == []
    write(project / "src/new.py", "")
    monkeypatch.setattr(mobile_sources, "_INDEX_SECONDS", -1.0)
    assert len(find(files, "`new.py`")) == 1


def test_a_guarded_folder_is_not_listed_until_it_is_allowed(project, monkeypatch):
    track(project)
    monkeypatch.setattr(mac_privacy, "guarded", lambda _: "Documents")
    monkeypatch.setattr(mac_privacy, "access", lambda _: pytest.fail("asked"))
    monkeypatch.setattr(mobile_files, "_answers", {})
    files = session(project)
    assert find(files, "`gateway.py`") == []
    mobile_files._answers["Documents"] = mac_privacy.READABLE, 0.0
    assert len(find(files, "`gateway.py`")) == 1


def test_a_disk_that_never_answers_is_waited_for_once(project, monkeypatch):
    monkeypatch.setattr(mobile_sources, "_FIND_SECONDS", 0.05)
    release, calls = threading.Event(), []
    files = session(project)
    monkeypatch.setattr(files, "find", lambda rows: calls.append(1) or release.wait(5) or {})
    transcript = Transcript()
    transcript.record({"kind": "Message", "markdown": "`README.md`"})

    async def twice():
        await files.name(transcript)
        await files.name(transcript)

    try:
        asyncio.run(twice())
    finally:
        release.set()
    assert calls == [1]


def test_a_session_in_the_home_folder_opens_nothing(project, monkeypatch):
    monkeypatch.setenv("HOME", str(project))
    assert find(session(project), "`README.md`") == []


def test_a_worktree_that_is_gone_is_looked_for_in_the_main_checkout(project, tmp_path):
    worktree = tmp_path / "worktrees/fix"
    write(worktree / "src/app/gateway.py", "theirs\n")
    files = session(worktree, project)
    written = f"`src/app/gateway.py` and `{worktree}/src/app/gateway.py`"
    assert len(find(files, written)) == 2
    assert not ask(files, "src/app/gateway.py")["source"]["moved"]
    for path in sorted(worktree.rglob("*"), reverse=True):
        path.rmdir() if path.is_dir() else path.unlink()
    worktree.rmdir()
    for name in ("src/app/gateway.py", f"{worktree}/src/app/gateway.py"):
        answer = ask(files, name)
        assert base64.b64decode(answer["data"]) == b"one\ntwo\n"
        assert answer["source"]["moved"]
        assert answer["source"]["name"] == "src/app/gateway.py"


def test_what_a_worktree_changed_is_read_there(project, tmp_path, monkeypatch):
    worktree = tmp_path / "worktrees/fix"
    write(worktree / "src/app/gateway.py", "theirs\n")
    write(worktree / "README.md", "stale")
    changed = {
        "root": str(worktree), "main": str(project), "gone": False,
        "files": [{"path": "src/app/gateway.py"}],
    }  # fmt: skip
    monkeypatch.setattr(session_changes, "load", lambda _: {"worktrees": [changed]})
    files = session(project)
    find(files, "`src/app/gateway.py` `README.md`")
    assert base64.b64decode(ask(files, "src/app/gateway.py")["data"]) == b"theirs\n"
    assert base64.b64decode(ask(files, "README.md")["data"]) == b"# Hi\n"


def test_a_long_file_comes_in_pieces_and_a_kept_copy_is_not_sent_again(project):
    path = write(project / "long.py", "x" * (PIECE_BYTES + 10))
    files = session(project)
    find(files, "`long.py`")
    first = ask(files, "long.py")
    stamp = first["source"]["stamp"]
    assert first["bytes"] == PIECE_BYTES + 10
    assert len(base64.b64decode(ask(files, "long.py", stamp, PIECE_BYTES)["data"])) == 10
    assert ask(files, "long.py", stamp)["source"]["same"]
    path.write_text("y" * (PIECE_BYTES + 20))
    later = ask(files, "long.py", stamp, PIECE_BYTES)
    assert later["source"]["changed"] and "data" not in later
    assert ask(files, "long.py", stamp)["bytes"] == PIECE_BYTES + 20
    for offset in (-1, "0", True, 10**9):
        assert ask(files, "long.py", "", offset)["error"]


def test_empty_binary_huge_and_missing_files(project, monkeypatch):
    write(project / "empty.py", "")
    (project / "data.bin").write_bytes(b"a\0b")
    path = write(project / "gone.py", "x")
    files = session(project)
    find(files, "`empty.py` `data.bin` `gone.py` `README.md`")
    assert ask(files, "empty.py")["data"] == "" and not ask(files, "empty.py")["error"]
    assert "text file" in ask(files, "data.bin")["error"]
    path.unlink()
    assert "no longer" in ask(files, "gone.py")["error"]
    monkeypatch.setattr("pcode.mobile_sources.MAX_SOURCE_BYTES", 1)
    assert "over" in ask(files, "README.md")["error"]


def test_a_step_names_the_file_and_lines_it_read():
    transcript = Transcript()

    def call(name: str, detail: str, result: str, identity: str) -> None:
        for kind, text in (("ToolStarted", detail), ("ToolSummary", f"{detail} → {result}")):
            fields = {"name": name, "detail": text, "call_id": identity}
            transcript.record({"kind": kind, "time": "2026-12-04T02:54:28+00:00", **fields})

    call("read_file", "src/a.py", "lines 20–24 · 5 lines · truncated", "a")
    call("read_file", "src/a.py", "lines 1–24 · 24 lines", "b")
    call("edit_file", "src/b.py", "1 replacement", "c")
    call("shell", "ls a.py", "lines 3–4", "d")
    named = [named_in(row, transcript.targets.get(row["id"])) for row in transcript.rows]
    assert named == [
        [("src/a.py", "src/a.py", 20, 24)],
        [("src/a.py", "src/a.py", None, None)],
        [("src/b.py", "src/b.py", None, None)],
        [],
    ]
    assert transcript.times[transcript.rows[0]["id"]] == pytest.approx(1796352868)


def test_a_step_of_an_older_session_names_its_whole_path(tmp_path):
    path = "src/" + "deep/" * 30 + "a.py"
    started = {
        "kind": "ToolStarted", "name": "read_file", "call_id": "c", "detail": path[:89] + "…",
        "arguments": json.dumps({"path": path}),
    }  # fmt: skip
    (tmp_path / "transcript.jsonl").write_text(json.dumps(started) + "\n")
    journal = SimpleNamespace(directory=tmp_path, tree=SimpleNamespace(nodes={}))
    transcript = Transcript()
    transcript.load(observer_history(journal))
    assert list(transcript.targets.values()) == [(path, None, None)]


def test_text_made_to_be_slow_is_read_quickly():
    began = time.monotonic()
    for text in ("a/" * 50_000, "[" * 50_000, "a." * 50_000, "[a](" * 20_000, "`" * 50_000):
        references(text)
        references("\n".join(text[i : i + 2000] for i in range(0, len(text), 2000)))
    references("```\n" * 20_000)
    assert time.monotonic() - began < 2


def test_a_pipe_is_never_opened(project):
    os.mkfifo(project / "pipe.txt")
    assert find(session(project), "`pipe.txt`") == []


def test_a_phone_opens_a_file_an_answer_names(project, host_dir):
    saved = SavedSession.create("test:local", project)
    saved.append("turn_started", run_id="a", prompt="hi")
    saved.append("Message", run_id="a", markdown="See `src/app/gateway.py:2`.")
    saved.append("turn_completed", run_id="a")
    saved.info.status = "completed"
    saved.save_info()
    saved.close()

    async def run():
        async with mobile.listen(0) as server, phone_connected(server) as socket:
            await socket.send(json.dumps({"type": "open", "session": saved.info.id}))
            [source] = (await receive(socket, "transcript"))["rows"][-1]["sources"]
            assert (source["path"], source["line"]) == ("src/app/gateway.py", 2)
            asked = {"type": "source", "session": saved.info.id, "path": source["path"]}
            await socket.send(json.dumps({**asked, "tag": "t", "offset": 0, "stamp": ""}))
            assert base64.b64decode((await receive(socket, "done"))["data"]) == b"one\ntwo\n"

    asyncio.run(run())


def test_a_file_comes_with_its_colors(project):
    path = write(project / "a.kt", "val a = 1 // why\n")
    files = session(project)
    find(files, "`a.kt`")
    answer = ask(files, "a.kt")
    assert answer["source"]["colors"][:3] == [0, 3, 0]
    # In pieces, with the last.
    path.write_text("val a = 1 // why\n" + "// more\n" * (PIECE_BYTES // 8))
    first = ask(files, "a.kt")
    assert "colors" not in first["source"]
    last = ask(files, "a.kt", first["source"]["stamp"], PIECE_BYTES)
    assert last["source"]["colors"][:3] == [0, 3, 0]
    assert "colors" not in ask(files, "a.kt", first["source"]["stamp"])["source"]
