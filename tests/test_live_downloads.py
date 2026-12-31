"""The live browser's downloads: whose they are, and what the app hears of them."""

import asyncio
import json
from pathlib import Path

import pytest
from websockets.asyncio.client import connect
from websockets.asyncio.server import serve

from pcode import live_browser_logins, live_downloads
from pcode.live_browser import LiveBrowser
from pcode.live_downloads import Downloads

pytestmark = pytest.mark.anyio


def begin(guid: str, name: str = "a.pdf", frame: str = "tab") -> dict:
    params = {"guid": guid, "suggestedFilename": name, "frameId": frame, "url": "https://x"}
    return {"method": "Browser.downloadWillBegin", "params": params}


def progress(guid: str, state: str, **more: str) -> dict:
    params = {"guid": guid, "state": state, "totalBytes": 1, "receivedBytes": 1, **more}
    return {"method": "Browser.downloadProgress", "params": params}


async def follow(events: list[dict], folder: Path, is_users=lambda frame: True):
    """What the app is told of `events`, after which Chrome goes away."""
    asked: list[dict] = []
    told: list[dict] = []

    async def chrome(socket):
        asked.append(json.loads(await socket.recv()))
        for event in events:
            await socket.send(json.dumps(event))

    async with serve(chrome, "127.0.0.1", 0) as server:
        downloads = Downloads(is_users, told.append)
        url = f"ws://127.0.0.1:{server.sockets[0].getsockname()[1]}"
        await asyncio.wait_for(downloads.follow(url, folder), 5)
    return asked, told, downloads


async def test_the_app_hears_where_the_users_download_went(tmp_path):
    # Playwright's folder, not ours: the event says so whoever chose it.
    path = "/tmp/playwright-artifacts/1"
    events = [begin("1"), progress("1", "inProgress"), progress("1", "completed", filePath=path)]
    asked, told, downloads = await follow(events, tmp_path / "d")
    assert asked[0]["params"]["downloadPath"] == str(tmp_path / "d")
    assert [(m["state"], m["name"], m["path"]) for m in told] == [
        ("started", "a.pdf", ""),
        ("completed", "a.pdf", path),
    ]
    assert not downloads.running


async def test_the_agents_downloads_are_not_the_users(tmp_path):
    events = [begin("1"), progress("1", "completed", filePath="/tmp/1")]
    _, told, _ = await follow(events, tmp_path, is_users=lambda frame: False)
    assert told == []


async def test_a_download_cut_off_by_the_browser_closing_did_not_finish(tmp_path):
    _, told, downloads = await follow([begin("1")], tmp_path)
    assert [m["state"] for m in told] == ["started", "canceled"]
    assert not downloads.running


def test_a_download_is_the_users_if_they_drove_that_tab_last(monkeypatch, tmp_path):
    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path))
    live = LiveBrowser()
    control, is_users = live.control, live._download_is_users
    control.target, control.shown = "agents", "mine"
    assert not is_users("mine")
    control.take(held=False)
    # Theirs or the agent's by its tab, even while they drive another.
    assert is_users("mine") and not is_users("agents")
    control.release()
    # Some begin long after the click, when the agent is at work elsewhere.
    control.set_agent_active(True)
    assert is_users("mine")
    assert not is_users("agents")
    assert not is_users("unknown")
    live._frame_tabs["frame"] = "mine"
    live._openers |= {"popup": "mine", "agents-popup": "agents"}
    assert is_users("frame") and is_users("popup")
    control.set_agent_active(False)
    assert not is_users("agents-popup")


async def test_the_browser_stays_open_for_a_download(monkeypatch, tmp_path):
    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path))
    live = LiveBrowser()
    monkeypatch.setattr(LiveBrowser, "running", True)
    live._used_at -= 100_000
    assert live._may_rest()
    live._downloads.running.add("1")
    assert not live._may_rest()


async def test_the_app_is_told_over_the_relay(monkeypatch, tmp_path):
    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path))
    live = LiveBrowser()
    live._start_relay()
    try:
        async with connect(live.control_url) as viewer:
            await viewer.recv()
            live._loop.call_soon_threadsafe(live._tell_viewers, {"type": "download"})
            assert json.loads(await asyncio.wait_for(viewer.recv(), 2)) == {"type": "download"}
    finally:
        await live.close()


def test_downloads_are_not_kept_with_saved_logins():
    assert live_downloads.FOLDER in live_browser_logins._LEFT_OUT("", [live_downloads.FOLDER])
