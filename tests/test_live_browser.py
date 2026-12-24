"""The live browser's relay: one driver at a time, enforced in front of Chrome."""

import asyncio
import json
import os
import subprocess
import sys

import pytest
from websockets.asyncio.client import connect
from websockets.asyncio.server import serve
from websockets.exceptions import ConnectionClosed

from pcode import live_browser
from pcode.browser import BrowserState
from pcode.live_browser import FENCED, Control, LiveBrowser, sweep_stale

# Starts like Chrome does: a port file in its profile, then it stays up.
FAKE_CHROME = """#!/bin/sh
for argument; do case "$argument" in --user-data-dir=*) profile="${argument#*=}";; esac; done
sleep 0.3
printf '1\\n/devtools/browser/x\\n' > "$profile/DevToolsActivePort"
exec sleep 60
"""

pytestmark = pytest.mark.anyio


@pytest.fixture
async def rig(monkeypatch, tmp_path):
    """A relay in front of a fake Chrome that records and answers every command."""
    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path))
    seen: list[dict] = []

    async def chrome(socket):
        async for raw in socket:
            message = json.loads(raw)
            seen.append(message)
            await socket.send(json.dumps({"id": message["id"], "result": {}}))

    async with serve(chrome, "127.0.0.1", 0) as server:
        live = LiveBrowser()
        live.chrome_url = f"ws://127.0.0.1:{server.sockets[0].getsockname()[1]}"
        live._start_relay()
        try:
            yield live, seen
        finally:
            await live.close()


async def ask(socket, **message):
    await socket.send(json.dumps(message))
    while True:
        reply = json.loads(await asyncio.wait_for(socket.recv(), 2))
        if reply.get("id") == message.get("id"):
            return reply


async def test_taking_over_refuses_the_agent_until_handed_back(rig):
    live, seen = rig
    async with connect(live.agent_url) as agent, connect(live.control_url) as viewer:
        assert "result" in await ask(agent, id=1, method="Input.insertText", params={})
        assert (await ask(viewer, id=7, type="take", held=True))["type"] == "taken"

        for number, method in enumerate(["Input.dispatchMouseEvent", "Page.navigate"], 2):
            refused = await ask(agent, id=number, method=method, params={}, sessionId="s")
            assert refused["error"]["message"] == FENCED
            assert refused["sessionId"] == "s"  # Playwright routes the reply by it.
        # Bookkeeping passes, or a popup the user opens never reaches the agent.
        assert "result" in await ask(agent, id=4, method="Page.enable")

        await viewer.send(json.dumps({"type": "release"}))
        assert await asyncio.wait_for(live.wait_for_agent_turn(), 2) is True
        assert "result" in await ask(agent, id=5, method="Page.navigate", params={})
        assert await live.wait_for_agent_turn() is False
    assert [m["method"] for m in seen if m["id"] in (2, 3)] == []


async def test_taking_over_mid_click_lets_go_without_clicking(rig):
    live, seen = rig
    async with connect(live.agent_url) as agent, connect(live.control_url) as viewer:
        press = {"type": "mousePressed", "x": 10, "y": 10, "button": "left"}
        await ask(agent, id=1, method="Input.dispatchMouseEvent", params=press, sessionId="s")
        await ask(viewer, id=1, type="take", held=False)
        # Chrome had everything of the agent's before the app was told it may send input.
        assert [m["method"] for m in seen][-2:] == [
            "Input.dispatchMouseEvent",
            "Browser.getVersion",
        ]
        up = seen[-2]
        assert up["sessionId"] == "s"
        assert (up["params"]["type"], up["params"]["x"]) == ("mouseReleased", -1)
        # The relay's own replies stay out of Playwright's stream.
        await agent.send(json.dumps({"id": 2, "method": "Page.enable"}))
        assert json.loads(await agent.recv())["id"] == 2


async def test_clicking_holds_control_only_briefly(rig, monkeypatch):
    monkeypatch.setattr(live_browser, "BRIEF_HOLD_SECONDS", 0.2)
    live, _ = rig
    async with connect(live.control_url) as viewer:
        await ask(viewer, id=1, type="take", held=False)
        assert live.control.user_driving
        assert await asyncio.wait_for(live.wait_for_agent_turn(), 2) is True


async def test_a_vanished_viewer_frees_the_agent_unless_it_asked(rig):
    live, _ = rig
    async with connect(live.control_url) as viewer:
        await ask(viewer, id=1, type="take", held=True)
    await asyncio.wait_for(live.wait_for_agent_turn(), 2)

    await live.request_user("Sign in")
    async with connect(live.control_url) as viewer:
        state = json.loads(await viewer.recv())
        while not state["held"]:
            state = json.loads(await asyncio.wait_for(viewer.recv(), 2))
        assert state["reason"] == "Sign in"
    await asyncio.sleep(0.1)
    assert live.control.user_driving


@pytest.mark.parametrize("attack", ["origin", "path"])
async def test_the_relay_refuses_web_pages_and_guesses(rig, attack):
    live, seen = rig
    url = live.agent_url if attack == "origin" else f"ws://127.0.0.1:{live.port}/guess/agent"
    headers = {"Origin": "https://example.com"} if attack == "origin" else {}
    async with connect(url, additional_headers=headers) as socket:
        with pytest.raises(ConnectionClosed):
            await socket.send(json.dumps({"id": 1, "method": "Page.navigate"}))
            await asyncio.wait_for(socket.recv(), 2)
    assert seen == []


async def test_an_interrupted_action_stays_refused_after_a_quick_hand_back(rig):
    live, _ = rig
    async with connect(live.agent_url) as agent, connect(live.control_url) as viewer:
        await live.begin_action()
        await ask(viewer, id=1, type="take", held=True)
        await viewer.send(json.dumps({"type": "release"}))
        await asyncio.wait_for(live.wait_for_agent_turn(), 2)
        script = await ask(agent, id=1, method="Runtime.callFunctionOn", params={})
        # Shaped as a script that threw: Playwright retries anything else until it times out.
        assert FENCED in script["result"]["exceptionDetails"]["exception"]["description"]
        assert await live.end_action() is True
        assert (
            "exceptionDetails"
            not in (await ask(agent, id=2, method="Runtime.callFunctionOn", params={}))["result"]
        )


def test_control_reads_agent_once_released():
    control = Control()
    control.take(held=True)
    assert control.snapshot()["driver"] == "user"
    control.release()
    assert control.snapshot()["driver"] == "agent"


def test_sweep_quits_only_browsers_whose_host_is_gone(tmp_path):
    def profile(name, host):
        directory = tmp_path / name
        directory.mkdir()
        chrome = subprocess.Popen(
            [sys.executable, "-c", "import time; time.sleep(60)", f"--user-data-dir={directory}"]
        )
        (directory / "owner.json").write_text(json.dumps({"host": host, "chrome": chrome.pid}))
        return directory, chrome

    gone = subprocess.Popen([sys.executable, "-c", ""])
    gone.wait()
    orphan, orphaned = profile("orphan", gone.pid)
    mine, running = profile("mine", os.getpid())
    # A reused pid: the profile is stale, but the process is somebody else's.
    reused = tmp_path / "reused"
    reused.mkdir()
    (reused / "owner.json").write_text(json.dumps({"host": gone.pid, "chrome": running.pid}))
    try:
        sweep_stale(tmp_path)
        assert orphaned.wait(5) != 0
        assert running.poll() is None
        assert (orphan.exists(), mine.exists(), reused.exists()) == (False, True, False)
    finally:
        for process in (orphaned, running):
            process.kill()
            process.wait()


async def test_state_builds_the_session_on_the_relay(monkeypatch, tmp_path):
    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path))
    state = BrowserState()
    state.enabled = True
    state.live = live = LiveBrowser()
    state.open()
    assert state.cdp_url == live.agent_url
    assert "live" in state.describe()
    await state.close()
    assert state.live is None


@pytest.fixture
def fake_chrome(monkeypatch, tmp_path):
    chrome = tmp_path / "chrome"
    chrome.write_text(FAKE_CHROME)
    chrome.chmod(0o755)
    monkeypatch.setenv("PCODE_BROWSER_CHROME", str(chrome))
    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path))


async def test_overlapping_and_cancelled_starts_leave_one_working_browser(fake_chrome):
    live = LiveBrowser()
    try:
        cancelled = asyncio.create_task(live.ensure())
        await asyncio.sleep(0.15)
        cancelled.cancel()
        await asyncio.wait({cancelled})
        assert live.process is None
        assert sorted(await asyncio.gather(*(live.ensure() for _ in range(3)))) == [
            False,
            False,
            True,
        ]
        assert live.running and live.chrome_url
    finally:
        await live.close()
    assert not live.profile.exists()


async def test_closing_during_a_start_ends_it(fake_chrome):
    live = LiveBrowser()
    starting = asyncio.create_task(live.ensure())
    await asyncio.sleep(0.15)
    await live.close()
    with pytest.raises(RuntimeError, match="closed"):
        await starting
    assert live.process is None and not live.profile.exists()


async def test_a_cancelled_action_is_refused_until_it_has_died(rig):
    live, _ = rig
    async with connect(live.agent_url) as agent:
        await live.begin_action()
        done = asyncio.Event()
        live.abandon(asyncio.create_task(done.wait()))
        await asyncio.sleep(0.05)
        refused = await ask(agent, id=1, method="Input.dispatchMouseEvent", params={})
        assert refused["error"]["message"] == FENCED
        next_turn = asyncio.create_task(live.wait_for_agent_turn())
        await asyncio.sleep(0.1)
        assert not next_turn.done()  # The next action can't start under the old one's click.
        done.set()
        await asyncio.wait_for(next_turn, 2)
        assert "result" in await ask(agent, id=2, method="Input.dispatchMouseEvent", params={})


async def test_the_live_command_shows_the_browser_and_waits_for_the_user(monkeypatch, tmp_path):
    from pcode import browser as browser_state
    from pcode.ext import ExtensionUI, load_extensions

    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path))
    state = BrowserState()
    monkeypatch.setattr(browser_state, "STATE", state)
    monkeypatch.setattr("pcode.extensions.browser.STATE", state, raising=False)

    async def ensure(self):
        self.chrome_url = "ws://127.0.0.1:1/devtools/browser/x"
        if self._thread is None:
            self._start_relay()
            return True
        return False

    running = True
    monkeypatch.setattr(LiveBrowser, "ensure", ensure)
    monkeypatch.setattr(LiveBrowser, "running", property(lambda self: running))
    asked: list[tuple[str, dict]] = []

    async def browser_action(action, params):
        asked.append((action, params))
        if action == "live_request":
            await asyncio.Event().wait()  # Answered by the hand-back, seen by the relay first.
        return {"ok": True}

    ui = ExtensionUI(lambda text, level: None, lambda: None, browser_action=browser_action)

    def load():
        loaded = load_extensions(tmp_path, ui)
        return next(e for e in loaded.extensions if e.name == "browser")

    load().commands[0].handler("live")
    assert state.enabled and state.live is not None

    async def nothing(*args):
        return ""

    monkeypatch.setattr(state, "arm", nothing)
    monkeypatch.setattr(state.toolset, "navigate", nothing)
    capability = load().capabilities[0]
    tools = capability.get_toolset().toolsets[0].tools
    assert "browser_open" not in tools

    try:
        waiting = asyncio.create_task(tools["browser_request_human"].function("Sign in"))
        while not asked or asked[-1][0] != "live_request":
            assert not waiting.done()
            await asyncio.sleep(0.01)
        action, params = asked[-1]
        assert (action, params["reveal"]) == ("live_request", True)
        assert params["control"] == state.live.control_url
        async with connect(params["control"]) as viewer:
            assert not waiting.done()
            await viewer.send(json.dumps({"type": "release"}))
            assert "handed the browser back" in await asyncio.wait_for(waiting, 2)

        # Chrome dying mid-request ends the wait: nobody could press Hand Back.
        waiting = asyncio.create_task(tools["browser_request_human"].function("Sign in"))
        await asyncio.sleep(0.2)
        assert not waiting.done()
        running = False
        assert "stopped" in await asyncio.wait_for(waiting, 2)
        assert not state.live.control.user_driving
    finally:
        await state.close()
