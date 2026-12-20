"""Exercise the opt-in native benchmark without launching an app or host."""

import asyncio
import json
import plistlib
import subprocess
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock

import pytest


@pytest.fixture
def bench(monkeypatch):
    monkeypatch.syspath_prepend(str(Path(__file__).parents[1] / "dev"))
    import native_session_bench

    return native_session_bench


def test_requires_disposable_bundle(bench, tmp_path, monkeypatch):
    bundle = tmp_path / "Bench.app"
    binary = bundle / "Contents/MacOS/ghostty"
    binary.parent.mkdir(parents=True)
    binary.touch(mode=0o700)
    plist = bundle / "Contents/Info.plist"
    running = Mock(return_value=b"")
    defaults = Mock(return_value=SimpleNamespace(returncode=0))
    monkeypatch.setattr(subprocess, "check_output", running)
    monkeypatch.setattr(subprocess, "run", defaults)
    plist.write_bytes(plistlib.dumps({"CFBundleIdentifier": "com.pcode.terminal"}))
    with pytest.raises(SystemExit, match="isolated"):
        bench.executable(bundle, reuse=True)
    running.assert_not_called()
    identifier = "com.pcode.terminal.test123"
    plist.write_bytes(plistlib.dumps({"CFBundleIdentifier": identifier}))
    with pytest.raises(SystemExit, match="updates disabled"):
        bench.executable(bundle, reuse=True)
    plist.write_bytes(
        plistlib.dumps({"CFBundleIdentifier": identifier, "SUEnableAutomaticChecks": False})
    )
    with pytest.raises(SystemExit, match="preferences"):
        bench.executable(bundle, reuse=False)
    defaults.assert_called_once_with(["/usr/bin/defaults", "read", identifier], capture_output=True)
    assert bench.executable(bundle, reuse=True) == binary.resolve()
    running.return_value = b"ASN:0x123"
    with pytest.raises(SystemExit, match="already running"):
        bench.executable(bundle, reuse=True)
    binary.unlink()
    binary.symlink_to(Path(bench.sys.executable))
    with pytest.raises(SystemExit, match="isolated"):
        bench.executable(bundle, reuse=True)


def test_fresh_environment(bench, monkeypatch, tmp_path):
    monkeypatch.setenv("UNRELATED_TOKEN", "unwanted")
    monkeypatch.setenv("GHOSTTY_DEBUG_SOCKET", "/other")
    env = bench.environment(tmp_path)
    assert "UNRELATED_TOKEN" not in env and "GHOSTTY_DEBUG_SOCKET" not in env
    for key in (
        "HOME",
        "CFFIXED_USER_HOME",
        "XDG_CONFIG_HOME",
        "XDG_STATE_HOME",
        "PCODE_SESSION_DIR",
        "PCODE_CONFIG_DIR",
        "PCODE_HOST_DIR",
    ):
        assert Path(env[key]).is_relative_to(tmp_path)
    assert env["PCODE_BACKGROUND_LAUNCH"] == "1"
    assert env["PCODE_SPARE_HOST"] == "0"
    assert (
        json.loads((Path(env["PCODE_CONFIG_DIR"]) / "preferences.json").read_text())[
            "default_model"
        ]
        == "test"
    )
    with pytest.raises(FileExistsError):
        bench.environment(tmp_path)


def test_native_view_ignores_covered_transcript(bench):
    transcript = {"class": "container", "children": [{"class": "PCodeTranscriptScrollView"}]}
    tree = {"class": "window", "children": [transcript, {"class": "PCodeComposerTextView"}]}
    assert bench.selected_view(tree) == "activity"
    transcript["alpha"] = 0
    with pytest.raises(SystemExit, match="identify"):
        bench.selected_view(tree)
    tree["children"].append({"class": "PCodeSelectableProseView"})
    assert bench.selected_view(tree) == "results"
    tree["children"][1]["hidden"] = True
    with pytest.raises(SystemExit, match="native composer"):
        bench.selected_view(tree)


def test_window_rejects_dialogs_or_wrong_selection(bench, tmp_path, monkeypatch):
    windows = [
        {"title": "Offline performance check abc", "on_screen": False, "key": False},
        {"title": "Configuration Errors"},
    ]
    call = Mock(return_value={"windows": windows})
    monkeypatch.setitem(bench.sys.modules, "gdbg", SimpleNamespace(call=call))
    socket = tmp_path / "app.sock"
    with pytest.raises(SystemExit, match="Configuration Errors"):
        bench.window(socket, {"abc": None})
    windows.pop()
    with pytest.raises(SystemExit, match="selected benchmark host"):
        bench.window(socket, {"def": None})
    call.side_effect = [
        {"windows": windows},
        {
            "tree": {
                "class": "PCodeComposerTextView",
                "children": [{"class": "PCodeTranscriptScrollView"}],
            }
        },
    ]
    assert bench.window(socket, {"abc": None}) == ("activity", False, "abc")


def test_select_activity_rechecks_after_private_click(bench, tmp_path, monkeypatch):
    dump = {
        "windows": [{"title": "Offline performance check abc", "on_screen": False, "key": False}]
    }
    transcript = {"class": "PCodeTranscriptScrollView", "frame": [250, 64, 942, 598]}
    results = {
        "tree": {
            "class": "PCodeComposerTextView",
            "children": [dict(transcript, alpha=0), {"class": "PCodeSelectableProseView"}],
        }
    }
    activity = {"tree": {"class": "PCodeComposerTextView", "children": [transcript]}}
    call = Mock(side_effect=[dump, results, {}, dump, activity])
    monkeypatch.setitem(bench.sys.modules, "gdbg", SimpleNamespace(call=call))
    monkeypatch.setattr(bench.time, "sleep", Mock())
    socket = tmp_path / "app.sock"
    assert bench.window(socket, {"abc": None}, select_activity=True) == ("activity", False, "abc")
    assert call.call_args_list[2].args == (str(socket), {"cmd": "click", "at": [667, 48]})
    assert [c.args[1]["cmd"] for c in call.call_args_list] == [
        "dump",
        "views",
        "click",
        "dump",
        "views",
    ]


def test_requires_exact_attached_hosts_in_expected_phase(bench, tmp_path):
    hosts = {str(i): SimpleNamespace(pid=i) for i in range(5)}
    entries = {}
    for i, host in hosts.items():
        entries[i] = SimpleNamespace(
            pid=host.pid,
            attached=1,
            session_id=i,
            model="test",
            state="working" if i == "0" else "idle",
        )
        (tmp_path / i).write_text("one-writing" if i == "0" else "ready")

    def ready():
        return bench.hosts_ready(tmp_path, hosts, entries, ["0"], "one-writing")

    assert ready()
    (tmp_path / "0").write_text("finished")
    assert not ready()
    (tmp_path / "0").write_text("one-writing")
    for key, wrong in (("pid", 10), ("attached", 0), ("model", "other"), ("state", "working")):
        with pytest.MonkeyPatch.context() as patch:
            patch.setattr(entries["1"], key, wrong)
            assert not ready()
    del entries["2"]
    assert not ready()


@pytest.mark.parametrize("phase", ["waiting", "reasoning", "writing"])
@pytest.mark.anyio
async def test_scripted_host_is_offline_and_paced(bench, tmp_path, phase, monkeypatch):
    from pydantic_ai.models.function import DeltaThinkingPart

    from pcode import agent, host

    monkeypatch.setattr(agent, "resolve_model", None)
    monkeypatch.setattr(host, "main", Mock())
    monkeypatch.setattr(bench.sys, "argv", ["pcode", "--id", "abc"])
    monkeypatch.setenv("HOME", str(tmp_path))
    monkeypatch.setenv("BENCH_PHASE", phase)
    monkeypatch.setenv("BENCH_SECONDS", "1")
    pause = AsyncMock()
    monkeypatch.setattr(asyncio, "sleep", pause)
    bench.run_host()
    with pytest.raises(ValueError, match="offline"):
        agent.resolve_model("other")
    respond = agent.resolve_model("test").stream_function
    assert len([x async for x in respond([], None)]) == 1
    assert (tmp_path / "abc").read_text() == "ready"
    chunks = [x async for x in respond([], None)]
    if phase == "waiting":
        pause.assert_awaited_once_with(6)
        assert len(chunks) == 1
    else:
        assert pause.await_count == 6 * 30 == len(chunks) - 1
        if phase == "reasoning":
            assert isinstance(chunks[0][0], DeltaThinkingPart)
        else:
            assert isinstance(chunks[0], str)
    assert (tmp_path / "abc").read_text() == "finished"
