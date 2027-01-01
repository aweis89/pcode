"""The live browser's relay: one driver at a time, enforced in front of Chrome."""

import asyncio
import contextlib
import json
import os
import plistlib
import shutil
import signal
import subprocess
import sys
import threading
import time
from pathlib import Path
from types import SimpleNamespace

import pytest
from pydantic_ai.exceptions import SkipToolExecution
from websockets.asyncio.client import connect
from websockets.asyncio.server import serve
from websockets.exceptions import ConnectionClosed

from pcode import live_browser, live_browser_logins, live_chrome, live_passkeys
from pcode.browser import BrowserState
from pcode.live_browser import FENCED, Control, LiveBrowser, sweep_stale
from pcode.live_browser_logins import ProjectLogins
from pcode.notifications import load_attention, message_arrived, message_sent
from pcode.preferences import preferences_path, save_preferences
from pcode.steering import Steering
from pcode.worker_channel import WorkerHandle, bind_worker, unbind_worker

# Starts like Chrome does: it says where it listens, then stays up.
FAKE_CHROME = """#!/bin/sh
[ "$1" = --version ] && { echo "Google Chrome 159.0.8154.113"; exit; }
printf '%s\\n' "$@" > "${0%/*}/arguments"
sleep 0.3
echo "DevTools listening on ws://127.0.0.1:1/devtools/browser/x" >&2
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
            if message.get("method") == "Test.emit":  # A test having Chrome say something.
                await socket.send(json.dumps(message["params"]))
                continue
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


class Dialogs:
    """Playwright's end of the relay, on a tab whose page opens dialogs."""

    def __init__(self, live, agent, seen):
        self.live, self.agent, self.seen = live, agent, seen

    async def emit(self, method, session="tab", **params):
        event = {"method": method, "params": params, "sessionId": session}
        await self.agent.send(json.dumps({"id": 0, "method": "Test.emit", "params": event}))

    async def attach(self, session, target, kind="page", parent=""):
        info = {"targetId": target, "type": kind}
        await self.emit("Target.attachedToTarget", parent, sessionId=session, targetInfo=info)

    async def opens(self, kind="confirm", session="tab", message="Delete?") -> dict | None:
        """Open a dialog; the relay's answer to it, or None when it is left to the user."""
        before = len(self.answers())
        await self.emit("Page.javascriptDialogOpening", session, type=kind, message=message)
        await self.emit("Test.mark", session)
        heard = []
        while True:
            event = json.loads(await asyncio.wait_for(self.agent.recv(), 2))
            if event.get("method") == "Test.mark":
                break
            heard.append(event.get("method"))
        assert "Page.javascriptDialogOpening" not in heard  # Or Playwright answers as well.
        await asyncio.sleep(0.05)
        return (self.answers()[before:] or [None])[0]

    def answers(self):
        return [m["params"] for m in self.seen if m["method"] == "Page.handleJavaScriptDialog"]


@pytest.fixture
async def dialogs(rig):
    live, seen = rig
    async with connect(live.agent_url) as agent:
        page = Dialogs(live, agent, seen)
        await page.attach("tab", "T1")
        yield page


DISMISSED = {"accept": False}


@pytest.fixture
async def viewer(dialogs):
    """The app, with the page on screen."""
    async with connect(dialogs.live.control_url) as socket:
        await socket.send(json.dumps({"type": "shown", "target": "T1"}))
        yield socket


async def drives(live, viewer):
    """The user clicks, and then leaves it alone for longer than that holds the agent off."""
    await ask(viewer, id=1, type="take", held=False)
    live.control.brief_until = 0.0


async def test_a_dialog_the_user_set_off_waits_for_them(dialogs, viewer):
    live = dialogs.live
    await drives(live, viewer)
    assert await dialogs.opens() is None
    live.control.brief_until = 0.0  # However long they think about it.
    waiting = asyncio.create_task(live.wait_for_agent_turn())
    await asyncio.sleep(0.1)
    assert not waiting.done()
    await dialogs.emit("Page.javascriptDialogClosed")
    await asyncio.sleep(0.05)
    live.control.brief_until = 0.0
    assert await asyncio.wait_for(waiting, 2) is True

    # From a frame of another site, too.
    await dialogs.attach("frame", "F1", kind="iframe", parent="tab")
    assert await dialogs.opens(session="frame") is None
    assert live.take_dialogs() == []


async def test_the_users_late_dialog_is_theirs_while_the_agent_works_elsewhere(dialogs, viewer):
    live = dialogs.live
    await dialogs.attach("other", "T9")
    await live.set_target("T9")
    await drives(live, viewer)
    await live.answer_next_dialog(accept=True)
    await live.begin_action()
    assert await dialogs.opens() is None  # Never the agent's to accept.
    await live.end_action()


async def test_a_dialog_where_the_agent_acted_last_is_the_agents(dialogs, viewer):
    live = dialogs.live
    await live.set_target("T1")
    await drives(live, viewer)
    await live.begin_action()
    assert await dialogs.opens() == DISMISSED
    await live.end_action()


async def test_accepting_reaches_only_the_agents_tab_and_its_popups(dialogs):
    live = dialogs.live
    await live.set_target("T9")
    await live.answer_next_dialog(accept=True)
    assert await dialogs.opens() == DISMISSED
    assert live.take_dialogs() == []  # Nor is it told to repeat something for it.
    info = {"targetId": "T10", "type": "page", "openerId": "T9"}
    await dialogs.emit("Target.attachedToTarget", "", sessionId="popup", targetInfo=info)
    assert await dialogs.opens(session="popup") == {"accept": True}


async def test_the_agent_hears_what_was_dismissed_and_can_accept_it(dialogs):
    live = dialogs.live
    await live.begin_action()
    assert await dialogs.opens() == DISMISSED
    await live.end_action()
    assert live.take_dialogs() == ['confirm "Delete?": dismissed']

    await live.answer_next_dialog(accept=True, text="yes")
    await live.begin_action()
    assert await dialogs.opens("beforeunload") == {"accept": True}
    assert await dialogs.opens("prompt") == {"accept": True, "promptText": "yes"}
    assert await dialogs.opens() == DISMISSED  # One dialog, not every one after it.
    await live.end_action()
    assert live.take_dialogs() == ['prompt "Delete?": accepted', 'confirm "Delete?": dismissed']

    for _ in range(20):
        live.control.dialogs.append("alert")
    assert len(live.take_dialogs()) == 6


async def test_accepting_lapses_unused_or_when_the_user_takes_over(dialogs):
    live = dialogs.live
    await live.answer_next_dialog(accept=True)
    for _ in range(2):
        await live.begin_action()
        await live.end_action()
    assert await dialogs.opens() == DISMISSED

    await live.answer_next_dialog(accept=True)
    async with connect(live.control_url) as viewer:
        await ask(viewer, id=1, type="take", held=False)
    assert await dialogs.opens() == DISMISSED


@pytest.mark.parametrize("how", ["leaves", "vanishes", "hands back", "never shows it"])
async def test_a_dialog_the_user_cannot_answer_is_cancelled(dialogs, viewer, how, monkeypatch):
    live = dialogs.live
    # Out of reach for the others, or it would answer in place of what they test.
    shown_seconds = 0.1 if how == "never shows it" else 60
    monkeypatch.setattr(live_browser, "DIALOG_SHOWN_SECONDS", shown_seconds)
    await drives(live, viewer)
    answer = await dialogs.opens()
    # The short wait can be over before a slow runner has looked.
    assert answer is None or how == "never shows it"
    if how == "leaves":
        await viewer.send(json.dumps({"type": "shown", "target": "T2"}))
    elif how == "vanishes":
        await viewer.close()
    elif how == "hands back":
        await viewer.send(json.dumps({"type": "release"}))
    async with asyncio.timeout(10):
        while not dialogs.answers():
            await asyncio.sleep(0.01)
    await asyncio.sleep(0.1)  # Room for a second answer, which would be wrong.
    assert dialogs.answers() == [DISMISSED]
    assert not live.control.dialog_open


async def test_a_dialog_on_screen_is_left_alone(dialogs, viewer, monkeypatch):
    monkeypatch.setattr(live_browser, "DIALOG_SHOWN_SECONDS", 0.1)
    live = dialogs.live
    await drives(live, viewer)
    assert await dialogs.opens() is None
    for on in (True, False):  # A file picker closing doesn't answer the dialog.
        await viewer.send(json.dumps({"type": "busy", "on": on}))
    await live.request_user("Sign in")
    await live.cancel_request()  # Nor does stopping the agent.
    await asyncio.sleep(0.2)
    assert dialogs.answers() == [] and live.control.user_driving

    await dialogs.emit("Target.detachedFromTarget", "", sessionId="tab")  # Its tab closed.
    await asyncio.sleep(0.05)
    assert not live.control.dialog_open


async def test_a_file_picker_keeps_the_agent_waiting(rig):
    live, _ = rig
    async with connect(live.control_url) as viewer:
        await viewer.send(json.dumps({"type": "busy", "on": True}))
        await ask(viewer, id=1, type="take", held=False)
        live.control.brief_until = 0.0
        assert live.control.user_driving
        await viewer.send(json.dumps({"type": "busy", "on": False}))
        assert await asyncio.wait_for(live.wait_for_agent_turn(), 4) is True


async def test_logins_are_kept_only_when_saved_and_until_forgotten(
    fake_chrome, monkeypatch, tmp_path
):
    project = tmp_path / "shop"
    project.mkdir()
    told = []

    async def chrome_says(url, *commands, strict=True):
        told.extend(commands)
        if ("Browser.close", {}) in commands:
            [draft] = set(live_browser.live_root().iterdir()) - {first.profile}
            os.kill(json.loads((draft / "owner.json").read_text())["chrome"], signal.SIGTERM)
        kept = {"name": "kept", "value": "1", "session": False, "size": 5}
        cookies = [kept, {"name": "brief", "value": "2", "session": True}]
        return [{"cookies": cookies} for _ in commands]

    monkeypatch.setattr(live_browser_logins, "SETTLE_SECONDS", 0)
    monkeypatch.setattr(live_browser_logins, "ask", chrome_says)

    async def change(viewer, kind):
        await viewer.send(json.dumps({"type": kind}))
        while (reply := json.loads(await asyncio.wait_for(viewer.recv(), 5)))["type"] != "logins":
            pass
        return reply["error"]

    first = LiveBrowser(project)
    await first.ensure()
    (first.profile / "site").write_text("signed in")
    (first.profile / "Cookies").write_text("half written")
    try:
        async with connect(first.control_url) as viewer:
            state = json.loads(await viewer.recv())
            assert state["logins"] == {"project": "shop", "saved": False, "sites": []}
            assert await change(viewer, "save_logins") == ""
            assert first.logins.saved
            # Only cookies the site meant to outlive the browser.
            [(_, given)] = [c for c in told if c[0] == "Storage.setCookies"]
            assert given == {"cookies": [{"name": "kept", "value": "1"}]}
            assert sorted(p.name for p in first.logins.path.iterdir()) == ["site"]

            second = LiveBrowser(project)
            await second.ensure()
            assert (second.profile / "site").read_text() == "signed in"
            (second.profile / "site").write_text("someone else")
            await second.close()
            assert (first.logins.path / "site").read_text() == "signed in"

            assert await change(viewer, "forget_logins") == ""
            assert not first.logins.saved
    finally:
        await first.close()
    assert list(live_browser.live_root().iterdir()) == []


async def test_a_failed_save_keeps_the_last_one_and_says_why(fake_chrome, monkeypatch, tmp_path):
    async def chrome_says(url, *commands, strict=True):
        raise RuntimeError("Chrome refused")

    monkeypatch.setattr(live_browser_logins, "SETTLE_SECONDS", 0)
    monkeypatch.setattr(live_browser_logins, "ask", chrome_says)
    live = LiveBrowser(tmp_path)
    live.logins.path.mkdir(parents=True)
    (live.logins.path / "site").write_text("signed in")
    await live.ensure()
    try:
        with pytest.raises(RuntimeError, match="refused"):
            await live.logins.save(live.profile, live.chrome_url, str(tmp_path / "chrome"))
        assert (live.logins.path / "site").read_text() == "signed in"
        assert list(live_browser.live_root().iterdir()) == [live.profile]
    finally:
        await live.close()


@pytest.fixture
def logins(monkeypatch, tmp_path):
    """A project whose saved logins are 200 files, copied slowly."""
    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path / "state"))
    logins = ProjectLogins(tmp_path)
    for number in range(200):
        site = logins.path / str(number) / "site"
        site.parent.mkdir(parents=True)
        site.write_text("old")
    copy = shutil.copyfile
    monkeypatch.setattr(shutil, "copyfile", lambda *a, **k: (time.sleep(0.005), copy(*a, **k))[1])
    live_browser.live_root().mkdir(parents=True)
    return logins


async def cancel(work, after):
    task = asyncio.create_task(work)
    await asyncio.sleep(after)
    task.cancel()
    await asyncio.wait({task})
    assert task.cancelled()


async def test_a_start_cancelled_while_copying_leaves_no_logins_behind(logins):
    profile = live_browser.live_root() / "new"
    await cancel(logins.copy_to(profile), 0.2)
    await asyncio.sleep(0.1)
    assert not profile.exists()  # So the next try copies all of it.
    await logins.copy_to(profile)
    assert len(list(profile.rglob("site"))) == 200


async def test_a_save_cut_short_loses_nothing(logins, monkeypatch):
    running = live_browser.live_root() / "running"
    shutil.copytree(logins.path, running)

    async def chrome_says(url, *commands, strict=True):
        return [{"cookies": []} for _ in commands]

    monkeypatch.setattr(live_browser_logins, "SETTLE_SECONDS", 0)
    monkeypatch.setattr(live_browser_logins, "ask", chrome_says)
    await cancel(logins.save(running, "ws://x", "/bin/echo"), 0.3)
    await asyncio.sleep(0.1)
    assert list(live_browser.live_root().iterdir()) == [running]

    # Cut short while swapping them: either the old or the new, whole.
    remove = shutil.rmtree
    monkeypatch.setattr(shutil, "rmtree", lambda *a, **k: (time.sleep(0.2), remove(*a, **k))[1])
    draft = live_browser.live_root() / "draft"
    shutil.copytree(running, draft)
    (draft / "new").touch()
    await cancel(live_browser_logins._in_thread(logins._keep, draft, ""), 0.1)
    assert (logins.path / "new").exists() and len(list(logins.path.rglob("site"))) == 200


async def test_a_host_that_died_replacing_logins_loses_none(logins):
    logins.path.rename(logins._aside("old"))
    profile = live_browser.live_root() / "new"
    await logins.copy_to(profile)
    assert logins.saved and len(list(profile.rglob("site"))) == 200
    assert not logins._beside("old")


async def test_forgetting_wins_over_a_save_under_way(logins):
    stop = threading.Event()
    token = logins._token(stop)
    draft = live_browser.live_root() / "draft"
    draft.mkdir()
    logins.path.with_name(f"{logins.path.name}.dead.old").mkdir()
    await logins.forget()
    assert [p.suffix for p in logins.path.parent.iterdir()] == [".lock"]
    with pytest.raises(RuntimeError, match="forgotten"):
        logins._keep(draft, token, stop)
    assert not logins.saved
    logins._keep(draft, logins._token(stop), stop)  # One begun afterwards is wanted.
    assert logins.saved


async def test_the_app_adds_refreshes_and_drops_a_site(fake_chrome, monkeypatch, tmp_path):
    asked = []

    async def save_site(self, site, *_, add, update):
        asked.append((site, add))
        self.path.mkdir(parents=True, exist_ok=True)
        (self.path / live_browser_logins.SITES).write_text(json.dumps([site]))

    monkeypatch.setattr(ProjectLogins, "save_site", save_site)
    live = LiveBrowser(tmp_path)
    await live.ensure()
    try:
        async with connect(live.control_url) as viewer:

            async def change(kind, **more):
                await viewer.send(json.dumps({"type": kind, "site": "Shop.com", **more}))
                async with asyncio.timeout(5):
                    while (message := json.loads(await viewer.recv()))["type"] != "logins":
                        state = message
                return state["logins"]["sites"], message

            # The user was told nothing about what a first save means.
            sites, reply = await change("add_site", update=True)
            assert sites == [] and "forgotten" in reply["error"] and not asked
            sites, reply = await change("add_site")
            assert sites == ["shop.com"]
            assert reply == {"type": "logins", "action": "add", "site": "shop.com", "error": ""}
            await change("refresh_site", update=True)
            assert asked == [("shop.com", True), ("shop.com", False)]
            assert (await change("drop_site"))[0] == []
    finally:
        await live.close()


def test_a_sites_cookies_are_those_sent_to_its_host():
    def sent(site, domain):
        return live_browser_logins._sent_to(site, {"domain": domain})

    assert sent("app.shop.com", "app.shop.com") and sent("app.shop.com", ".shop.com")
    assert sent("shop.com", ".shop.com")
    assert not sent("app.shop.com", "shop.com")  # Without the dot it is that host's alone.
    assert not sent("shop.com", ".app.shop.com") and not sent("badshop.com", ".shop.com")


@pytest.fixture
def one_site(logins, monkeypatch):
    """Save a site without Chrome: what would be written is left in the profile."""
    held = [{"domain": "shop.com", "name": "a", "value": "1", "session": False}]

    async def cookies(url):
        return held if url == "ws://live" else []

    @contextlib.asynccontextmanager
    async def finishing(executable, draft):
        yield str(draft)

    async def write(draft, cookies):
        (Path(draft) / "written").write_text(json.dumps(cookies))

    monkeypatch.setattr(live_browser_logins, "_cookies", cookies)
    monkeypatch.setattr(live_browser_logins, "_finishing", finishing)
    monkeypatch.setattr(live_browser_logins, "_write_cookies", write)

    def save(site, *, add, update=False):
        profile = live_browser.live_root() / "x"
        return logins.save_site(site, profile, "ws://live", "", add=add, update=update)

    save.held = held
    return save


async def test_a_site_is_saved_again_only_while_it_is_listed(logins, one_site):
    with pytest.raises(RuntimeError, match="off the list"):
        await one_site("shop.com", add=False)
    await one_site("shop.com", add=True)
    assert logins.sites == ["shop.com"]
    assert len(list(logins.path.rglob("site"))) == 200 and (logins.path / "written").exists()
    await one_site("shop.com", add=False)
    await logins.stop_saving("shop.com")
    assert logins.sites == [] and logins.saved
    await one_site("shop.com", add=True)
    await logins.forget()
    assert logins.sites == [] and not logins.saved
    with pytest.raises(RuntimeError, match="off the list"):
        await one_site("shop.com", add=False)
    with pytest.raises(RuntimeError, match="forgotten"):  # Decided once it has the lock.
        await one_site("shop.com", add=True, update=True)
    assert not logins.saved and not list(live_browser.live_root().iterdir())


async def test_saving_everything_keeps_the_list_of_sites_as_it_is_now(logins, one_site):
    await one_site("shop.com", add=True)
    draft = live_browser.live_root() / "draft"
    draft.mkdir()
    (draft / live_browser_logins.SITES).write_text('["dropped.com"]')  # From when it started.
    stop = threading.Event()
    logins._keep(draft, logins._token(stop), stop)
    assert logins.sites == ["shop.com"]


async def test_a_site_with_nothing_lasting_to_keep_is_not_listed(logins, one_site):
    one_site.held[0]["session"] = True
    with pytest.raises(RuntimeError, match="outlasts"):
        await one_site("shop.com", add=True)
    with pytest.raises(RuntimeError, match="outlasts"):
        await one_site("elsewhere.com", add=True)
    assert logins.sites == []


async def test_saving_a_site_cut_short_loses_nothing_and_lets_go(logins, one_site):
    await cancel(one_site("shop.com", add=True), 0.2)
    assert logins.sites == [] and not list(live_browser.live_root().iterdir())
    await asyncio.wait_for(one_site("shop.com", add=True), 10)
    assert len(list(logins.path.rglob("site"))) == 200


async def test_refused_cookies_are_not_called_saved(monkeypatch):
    async def refuse(url, *commands, strict=True):
        return [None for _ in commands]

    monkeypatch.setattr(live_browser_logins, "ask", refuse)
    with pytest.raises(RuntimeError, match="accept any"):
        await live_browser_logins._write_cookies("ws://x", [{"name": "a", "value": "1"}])
    await live_browser_logins._write_cookies("ws://x", [])


async def test_an_update_of_forgotten_logins_asks_first(fake_chrome, tmp_path):
    live = LiveBrowser(tmp_path)
    await live.ensure()
    try:
        async with connect(live.control_url) as viewer:
            await viewer.send(json.dumps({"type": "save_logins", "update": True}))
            while (reply := json.loads(await viewer.recv()))["type"] != "logins":
                pass
        assert "forgotten" in reply["error"] and not live.logins.saved
    finally:
        await live.close()


def test_chrome_is_not_left_running_when_it_cannot_be_recorded(fake_chrome, monkeypatch, tmp_path):
    started = []
    popen = subprocess.Popen
    monkeypatch.setattr(
        live_chrome.subprocess,
        "Popen",
        lambda *a, **k: started.append(popen(*a, **k)) or started[0],
    )
    profile = tmp_path / "profile"
    (profile / "owner.json").mkdir(parents=True)  # Can't be written.
    with pytest.raises(OSError):
        live_chrome.start(str(tmp_path / "chrome"), profile, None)
    assert started[0].poll() is not None


async def test_every_tab_and_frame_is_told_it_has_no_passkeys_before_it_runs():
    seen = []

    async def chrome(socket):
        async for raw in socket:
            message = json.loads(raw)
            seen.append((message.get("sessionId"), message["method"]))
            if message["method"] == "Target.setAutoAttach":
                assert message["params"]["waitForDebuggerOnStart"]
                if not (parent := message.get("sessionId")):
                    found = "tab"
                elif parent == "tab":
                    found = "frame"
                else:
                    continue
                event = {"method": "Target.attachedToTarget", "params": {"sessionId": found}}
                await socket.send(json.dumps(event))
            elif seen[-1] == ("tab", "Runtime.runIfWaitingForDebugger"):
                await asyncio.sleep(0.1)
                await socket.close()  # Chrome quit.

    async with serve(chrome, "127.0.0.1", 0) as server:
        url = f"ws://127.0.0.1:{server.sockets[0].getsockname()[1]}"
        await asyncio.wait_for(live_passkeys.refuse(url), 5)
    for session in ("tab", "frame"):
        assert [method for found, method in seen if found == session] == [
            "Page.enable",
            "Page.addScriptToEvaluateOnNewDocument",
            "Target.setAutoAttach",
            "Runtime.runIfWaitingForDebugger",
        ]


@pytest.fixture
def chosen_browser(monkeypatch, tmp_path):
    """Another browser, chosen over Chrome in the settings."""
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path / "config"))
    monkeypatch.delenv("PCODE_BROWSER_CHROME", raising=False)
    app = tmp_path / "Other Browser.app"
    (app / "Contents" / "MacOS").mkdir(parents=True)
    (app / "Contents" / "Info.plist").write_bytes(
        plistlib.dumps({"CFBundleExecutable": "Other Browser"})
    )
    program = app / "Contents" / "MacOS" / "Other Browser"
    program.write_text("#!/bin/sh\necho Microsoft Edge 159.0.4402.72\n")
    program.chmod(0o755)
    save_preferences(live_browser_app=str(app))
    return program


def test_a_chosen_browser_is_never_swapped_for_chrome(chosen_browser, tmp_path):
    app = live_chrome.browser_app()
    assert live_chrome.executable(app) == str(chosen_browser)
    # Chrome may be the one they are avoiding, so nothing falls back to it.
    (chosen_browser.parents[1] / "Info.plist").write_text("<plist>cut")
    with pytest.raises(RuntimeError, match="Settings > Browser"):
        live_chrome.executable(app)
    for broken in ('{"live_browser_app": "/x",}', '{"live_browser_app": 3}'):
        preferences_path().write_text(broken)
        with pytest.raises(ValueError):
            LiveBrowser(tmp_path)
    preferences_path().write_text('{"live_browser_app": "Microsoft Edge"}')
    with pytest.raises(RuntimeError, match="isn't a browser"):
        live_chrome.executable(live_chrome.browser_app())


def test_vivaldi_is_refused(chosen_browser):
    info = {"CFBundleExecutable": "Other Browser", "CFBundleIdentifier": "com.vivaldi.Vivaldi"}
    (chosen_browser.parents[1] / "Info.plist").write_bytes(plistlib.dumps(info))
    with pytest.raises(RuntimeError, match="wrong size"):
        live_chrome.executable(live_chrome.browser_app())


@pytest.mark.parametrize(
    ("policy", "warns"),
    [
        ({"CloudManagementEnrollmentToken": "t"}, True),
        ({"ExtensionInstallForcelist": ["abc"]}, True),
        ({"ExtensionSettings": {"abc": {"installation_mode": "force_installed"}}}, True),
        ({"ExtensionSettings": {"*": {"installation_mode": "blocked"}}}, False),
        ({"HomepageLocation": "https://example.com"}, False),
    ],
)
def test_a_managed_browser_is_named_with_one_to_use_instead(monkeypatch, tmp_path, policy, warns):
    def app(name, bundle_id, runs="echo Microsoft Edge 159.0.4402.72"):
        contents = tmp_path / "Applications" / f"{name}.app" / "Contents"
        (contents / "MacOS").mkdir(parents=True)
        (contents / "Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": bundle_id}))
        program = contents / "MacOS" / name
        program.write_text(f"#!/bin/sh\n{runs}\n")
        program.chmod(0o755)
        return program

    chrome, edge = app("Google Chrome", "com.google.Chrome"), app("Microsoft Edge", "com.ms.Edge")
    app("Chromium", "org.chromium.Chromium", runs="exit 1")  # Damaged, so never offered.
    policies = tmp_path / "Managed"
    policies.mkdir()
    (policies / "com.google.Chrome.plist").write_bytes(plistlib.dumps(policy))
    monkeypatch.setattr(live_chrome, "MANAGED_PREFERENCES", policies)
    monkeypatch.setattr(live_chrome, "APPLICATIONS", tmp_path / "Applications")
    instead = str(edge.parents[2])
    expected = {"browser": "Google Chrome", "instead": instead} if warns else None
    assert live_chrome.managed(str(chrome)) == expected
    assert live_chrome.managed(str(edge)) is None


def test_a_running_browser_keeps_to_the_one_it_began_with(chosen_browser, tmp_path):
    live = LiveBrowser(tmp_path)
    kept = live.logins.path
    save_preferences(live_browser_app=f"{chosen_browser.parents[2]}/")
    assert LiveBrowser(tmp_path).logins.path == kept  # The same app, spelled otherwise.
    save_preferences(live_browser_app=None)
    assert live._app and live.logins.path == kept
    assert LiveBrowser(tmp_path).logins.path != kept


def test_a_repository_cannot_choose_the_browser():
    from pcode.preferences import USER_ONLY

    assert "live_browser_app" in USER_ONLY


def test_edge_is_used_only_where_there_is_no_chrome(monkeypatch, tmp_path):
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path / "config"))
    monkeypatch.delenv("PCODE_BROWSER_CHROME", raising=False)
    apps = {}
    for name, bundle_id in (
        ("Google Chrome", "com.google.Chrome"),
        ("Microsoft Edge", "com.microsoft.edgemac"),
    ):
        contents = (tmp_path / f"{name}.app" / "Contents").resolve()
        (contents / "MacOS").mkdir(parents=True)
        info = {"CFBundleIdentifier": bundle_id, "CFBundleExecutable": name}
        (contents / "Info.plist").write_bytes(plistlib.dumps(info))
        apps[name] = contents / "MacOS" / name
        apps[name].write_text("#!/bin/sh\n")
        apps[name].chmod(0o755)
    chrome, edge = apps.values()
    monkeypatch.setattr("pcode.browser.CHROME_CANDIDATES", (str(chrome), str(edge)))
    assert live_chrome.browser_app() == ""
    # Choosing Chrome outright keeps the logins it had by default.
    save_preferences(live_browser_app=str(chrome.parents[2]))
    assert live_chrome.kept_for(live_chrome.browser_app()) == ""
    # Kept apart while it was thought another browser: they come along.
    before = ProjectLogins(tmp_path, live_chrome.browser_app()).path
    before.mkdir(parents=True)
    assert LiveBrowser(tmp_path).logins.saved and not before.exists()
    save_preferences(live_browser_app=None)
    chrome.unlink()
    app = live_chrome.browser_app()
    assert app == str(edge.parents[2]) == live_chrome.kept_for(app)
    assert live_chrome.executable(app) == str(edge)


def test_a_browser_on_the_path_is_known_by_where_it_is(monkeypatch, tmp_path):
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path / "config"))
    monkeypatch.delenv("PCODE_BROWSER_CHROME", raising=False)
    monkeypatch.setenv("PATH", str(tmp_path))
    names = ("google-chrome", "microsoft-edge")
    monkeypatch.setattr("pcode.browser.CHROME_CANDIDATES", names)
    for name in names:
        (tmp_path / name).write_text("#!/bin/sh\n")
        (tmp_path / name).chmod(0o755)
    assert live_chrome.browser_app() == ""
    assert live_chrome.executable("") == str(tmp_path / "google-chrome")
    (tmp_path / "google-chrome").unlink()
    assert live_chrome.browser_app() == str(tmp_path / "microsoft-edge")  # Its logins are its own.


def test_launch_follows_the_choice_with_a_profile_of_its_own(chosen_browser, tmp_path):
    from pcode import browser

    executable, profile = browser._browser_to_launch()
    assert executable == str(chosen_browser)
    assert profile != browser.profile_dir()
    chosen_browser.unlink()
    with pytest.raises(ValueError, match="isn't a browser"):  # Not Chrome in its place.
        browser._browser_to_launch()


def test_edge_calls_itself_edge(chosen_browser):
    agent = live_chrome.user_agent(str(chosen_browser))
    assert agent.endswith("Chrome/159.0.0.0 Safari/537.36 Edg/159.0.0.0")


def test_a_projects_worktrees_share_its_logins(tmp_path):
    def git(*args):
        identity = ["-c", "user.name=t", "-c", "user.email=t@example.com"]
        subprocess.run(["git", *identity, *args], cwd=tmp_path, check=True, capture_output=True)

    git("init", "main")
    git("-C", "main", "commit", "--allow-empty", "-m", "x")
    git("-C", "main", "worktree", "add", "../tree")
    main, tree = (ProjectLogins(tmp_path / name) for name in ("main", "tree"))
    assert main.path == tree.path
    assert ProjectLogins(tmp_path).path != main.path


async def test_chrome_does_not_say_it_is_hidden_or_automated(fake_chrome, tmp_path):
    live = LiveBrowser()
    try:
        await live.ensure()
        arguments = (tmp_path / "arguments").read_text()
    finally:
        await live.close()
    assert "Chrome/159.0.0.0 Safari" in arguments and "HeadlessChrome" not in arguments
    assert "--remote-debugging-port=" in arguments
    assert "--disable-back-forward-cache" in arguments  # Or going back never returns.
    assert "--remote-debugging-port=0\n" not in arguments  # Chrome calls that automation.


@pytest.mark.parametrize(
    "said",
    [
        "DevTools listening on ws://[::1]:9/devtools/browser/x\n",
        "ERROR:x] Cannot start http server for devtools.\n",
    ],
)
async def test_a_taken_port_is_reported_at_once(tmp_path, said):
    (tmp_path / live_chrome.LOG).write_text(said)
    with pytest.raises(RuntimeError, match="Try again"):
        await live_chrome.ready(SimpleNamespace(poll=lambda: None), tmp_path)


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
    assert "Pcode's own" in state.describe()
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

    sessions = tmp_path / "sessions"
    (sessions / "s1").mkdir(parents=True)

    def flagged():
        flag = load_attention(sessions, "s1")
        return flag and (flag.kind, flag.message)

    def load():
        loaded = load_extensions(tmp_path, ui, session_dir=sessions)
        return next(e for e in loaded.extensions if e.name == "browser")

    state.live, state.enabled = LiveBrowser(tmp_path), True
    state.open()

    async def nothing(*args):
        return ""

    monkeypatch.setattr(state, "arm", nothing)
    monkeypatch.setattr(state.toolset, "navigate", nothing)
    capability = load().capabilities[0]
    tools = capability.get_toolset().toolsets[0].tools
    assert "browser_open" not in tools

    ctx = SimpleNamespace(capabilities={}, tool_call_id="1", conversation_id="s1")
    try:
        waiting = asyncio.create_task(tools["browser_request_human"].function(ctx, "Sign in"))
        while not asked or asked[-1][0] != "live_request":
            assert not waiting.done()
            await asyncio.sleep(0.01)
        action, params = asked[-1]
        assert (action, params["reveal"]) == ("live_request", True)
        assert params["control"] == state.live.control_url
        assert flagged() == ("handover", "Sign in")
        message_arrived(sessions, "s1")  # Nobody signed in by that; the wait settles it.
        async with connect(params["control"]) as viewer:
            assert not waiting.done() and flagged()
            await viewer.send(json.dumps({"type": "release"}))
            assert "handed the browser back" in await asyncio.wait_for(waiting, 2)
        assert flagged() is None

        # Quitting the browser from the app wins over the agent's request, and stays quit.
        waiting = asyncio.create_task(tools["browser_request_human"].function(ctx, "Sign in"))
        await asyncio.sleep(0.2)
        state.enabled = False
        await state.live.cancel_request()
        assert "closed the browser" in await asyncio.wait_for(waiting, 2)
        with pytest.raises(SkipToolExecution):
            call = SimpleNamespace(name="browser_tabs")
            await capability.before_tool_execute(None, call=None, tool_def=call, args={})
        state.enabled = True

        # A message is for the agent now, not after a hand-back that may never come.
        sent: list[str] = []
        steering = Steering(lambda: sent, lambda: bool(sent))
        steered = SimpleNamespace(capabilities={"steering": steering}, tool_call_id="1")
        # Taken just before: other tools' results wait for this one, and still don't end it.
        monkeypatch.setattr("pcode.steering.holding_back_results", lambda ctx: True)
        waiting = asyncio.create_task(tools["browser_request_human"].function(steered, "Sign in"))
        await asyncio.sleep(0.2)
        assert not waiting.done()
        sent.append("use the address in my profile")
        assert "A message arrived" in await asyncio.wait_for(waiting, 3)
        assert not state.live.control.held and steering.has_messages()

        # A sub-agent has no steering: it hears of messages to its parent, or to itself.
        worker = WorkerHandle(id="w1", call_id="c1")
        for message, said in (
            (message_sent, "your parent agent"),
            (lambda: worker.inbox.append("try the other account"), "A message arrived"),
        ):
            token = bind_worker(worker)
            waiting = asyncio.create_task(tools["browser_request_human"].function(ctx, "Sign in"))
            unbind_worker(token)
            await asyncio.sleep(0.2)
            assert not waiting.done()
            message()
            assert said in await asyncio.wait_for(waiting, 3)
            assert not state.live.control.held

        # Hidden or not, the user is shown the agent's first use of the browser, and only that.
        async with connect(state.live.control_url):
            await asyncio.sleep(0.05)
            asked.clear()
            call = SimpleNamespace(name="click")
            for _ in range(2):
                await capability.before_tool_execute(None, call=None, tool_def=call, args={})
            assert [(action, params["reveal"]) for action, params in asked] == [("live_open", True)]

        # Chrome dying mid-request ends the wait: nobody could press Hand Back.
        waiting = asyncio.create_task(tools["browser_request_human"].function(ctx, "Sign in"))
        await asyncio.sleep(0.2)
        assert not waiting.done()
        running = False
        assert "stopped" in await asyncio.wait_for(waiting, 2)
        assert not state.live.control.user_driving
    finally:
        await state.close()


async def test_the_app_hears_an_offered_tab_and_shows_the_agents_mouse(rig):
    live, _ = rig
    async with connect(live.control_url) as viewer, connect(live.agent_url) as agent:
        assert json.loads(await viewer.recv())["type"] == "state"
        await viewer.send(json.dumps({"type": "offer", "target": "tab-2"}))
        press = {"type": "mousePressed", "x": 5, "y": 6, "button": "left"}
        await ask(agent, id=1, method="Input.dispatchMouseEvent", params=press)
        assert json.loads(await asyncio.wait_for(viewer.recv(), 2)) == {
            "type": "pointer",
            "x": 5,
            "y": 6,
            "pressed": True,
        }
        assert live.control.offered == "tab-2"
        await live.begin_action("navigate", "example.com")
        doing = json.loads(await asyncio.wait_for(viewer.recv(), 2))["action"]
        assert doing == {"name": "navigate", "detail": "example.com"}
        await live.end_action()
        assert json.loads(await asyncio.wait_for(viewer.recv(), 2))["action"] is None


class Tab:
    def __init__(self, context, url):
        self.context, self.url = context, url


async def test_the_agent_starts_on_the_tab_the_user_was_looking_at():
    from pcode.browser import _toolset_class

    context = SimpleNamespace(pages=[])
    blank, theirs = Tab(context, "about:blank"), Tab(context, "http://localhost:3000/")
    context.pages = [blank, theirs]
    session = SimpleNamespace(page=blank, pages=[blank], closed=[])

    async def ensure_page():
        return session.page

    async def close_tab(page):
        session.closed.append(page)
        session.page = None

    session.ensure_page, session.close_tab = ensure_page, close_tab
    session.adopt = session.pages.append
    live = SimpleNamespace(control=Control())
    toolset = _toolset_class().__new__(_toolset_class())
    toolset._session = session

    async def target_id(page):
        return {blank: "a", theirs: "b"}[page]

    toolset._target_id = target_id

    live.control.offered = "gone"
    await toolset.adopt_offered_tab(live)
    assert session.page is blank

    live.control.offered = "b"
    await toolset.adopt_offered_tab(live)
    assert session.page is theirs and theirs in session.pages
    assert session.closed == [blank]  # Only ever opened to connect.
    assert live.control.offered == ""


@pytest.fixture
def controller(monkeypatch, tmp_path):
    from pcode import browser as browser_state
    from pcode.controller import SessionController
    from pcode.queue_holds import QueueHolds

    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path))
    state = BrowserState()
    monkeypatch.setattr(browser_state, "STATE", state)

    async def ensure(self):
        self.chrome_url = "ws://127.0.0.1:1/devtools/browser/x"
        return True

    async def nothing():
        return None

    monkeypatch.setattr(LiveBrowser, "ensure", ensure)
    monkeypatch.setattr(state, "arm", nothing)
    made = object.__new__(SessionController)
    made.workspace = tmp_path
    made.shown = []

    async def browser_action(action, params):
        made.shown.append((action, params))
        return {"ok": True}

    async def reload():
        made.reload_requested = False
        made.reloads += 1

    made.reloads = 0
    made.holds = QueueHolds()
    made._browser_lock = asyncio.Lock()
    made.extensions = SimpleNamespace(disabled=())
    made.runtime = SimpleNamespace(replace_agent=None)
    made.session_model = SimpleNamespace(name="m", model="m")
    made.turns = SimpleNamespace(running=False, starting=False)
    made.side_questions = SimpleNamespace(asides=SimpleNamespace(running=0))
    made.activity = SimpleNamespace(busy=False, queued_prompts=[])
    made.view = SimpleNamespace(
        browser_action=browser_action, session_changed=lambda: None, note=lambda *a: None
    )
    made.reload_requested = made.reload_pending = False
    made.reload_extensions = reload
    made.state = state
    return made


async def test_the_button_opens_shows_and_quits_the_browser(controller):
    state = controller.state
    assert await controller.set_live_browser(True) == {"ok": True}
    live = state.live
    assert state.enabled and controller.reloads == 1
    assert controller.shown[-1][0] == "live_open" and controller.shown[-1][1]["reveal"]

    assert await controller.set_live_browser(True) == {"ok": True}  # Already open: just show it.
    assert state.live is live and controller.reloads == 1 and len(controller.shown) == 2

    assert await controller.set_live_browser(False) == {"ok": True}
    assert not state.enabled and controller.reloads == 2


async def test_the_button_says_why_it_cannot_open(controller, monkeypatch):
    controller.state.enabled = controller.state.pane = True
    refused = await controller.set_live_browser(True)
    assert not refused["ok"] and "a browser window of its own" in refused["error"]

    controller.state.enabled = controller.state.pane = False

    async def fail(self):
        raise RuntimeError("The live browser needs Google Chrome installed.")

    monkeypatch.setattr(LiveBrowser, "ensure", fail)
    refused = await controller.set_live_browser(True)
    assert "Google Chrome" in refused["error"]
    assert controller.state.live is None and not controller.state.enabled  # Free to try again.


@pytest.fixture
async def window(controller, monkeypatch):
    """The live browser is open; what a window would do is stubbed, and can be changed."""
    from pcode import browser

    made = SimpleNamespace(opened=[], closed=[], connects=True, meanwhile=lambda: None)

    async def ready(self):
        return ""

    class Toolset:
        def __init__(self, session, **_):
            self.session = session

        async def navigate(self, url):
            assert controller.state.live is not None  # Not closed before there is a window.
            made.opened.append(url)
            made.meanwhile()
            if made.connects:
                self.session.page = SimpleNamespace(url=url)
            return "Browser unavailable: connection refused"

    close = BrowserState.close

    async def closing(self):
        made.closed.append("live" if self.live else "window")
        await close(self)

    await controller.set_live_browser(True)
    monkeypatch.setattr(browser, "_browser_to_launch", lambda: ("/chrome", Path("/profile")))
    monkeypatch.setattr(browser, "_toolset_class", lambda: Toolset)
    monkeypatch.setattr(BrowserState, "arm", ready)
    monkeypatch.setattr(BrowserState, "ensure_chrome", ready)
    monkeypatch.setattr(BrowserState, "close", closing)
    return made


async def test_a_window_takes_over_once_it_is_open(controller, window):
    state = controller.state
    assert await controller.set_live_browser(False, "https://a.example/") == {"ok": True}
    assert window.opened == ["https://a.example/"] and window.closed == ["live"]
    assert state.live is None and state.enabled and "chrome" in state.describe()
    assert controller.reloads == 2  # The agent's tools drive the window now.
    refused = await controller.set_live_browser(False, "file:///etc/passwd")
    assert "isn't open" in refused["error"]


async def test_a_window_that_does_not_work_loses_nothing(controller, window):
    live = controller.state.live
    window.connects = False
    refused = await controller.set_live_browser(False, "javascript:alert(1)")
    assert "connection refused" in refused["error"]
    assert window.opened == ["about:blank"] and window.closed == ["window"]
    assert controller.state.live is live and controller.state.enabled


@pytest.mark.parametrize("late", [False, True])
@pytest.mark.parametrize("busy", ["turn", "side", "saving", "quit"])
async def test_nobody_loses_the_browser_they_are_using(controller, window, monkeypatch, busy, late):
    def begin():
        if busy == "turn":
            controller.turns.running = True
        elif busy == "side":
            controller.side_questions.asides.running = 1
        elif busy == "saving":
            monkeypatch.setattr(LiveBrowser, "saving_logins", True)
        else:
            controller.state.enabled = False

    if late:
        window.meanwhile = begin
    else:
        begin()
    refused = await controller.set_live_browser(False, "https://a.example/")
    assert not refused["ok"] and controller.state.live is not None
    assert window.closed == (["window"] if late else [])


async def test_a_live_browser_that_will_not_close_leaves_the_window(
    controller, window, monkeypatch
):
    async def fail(self):
        raise RuntimeError("stuck")

    monkeypatch.setattr(LiveBrowser, "close", fail)
    assert await controller.set_live_browser(False, "https://a.example/") == {"ok": True}
    assert controller.state.session.page is not None and controller.reloads == 2


async def test_the_browser_opens_before_the_session_has_a_model(controller):
    controller.runtime = None  # Still starting.
    assert await controller.set_live_browser(True) == {"ok": True}
    assert controller.state.enabled and controller.reload_pending and controller.reloads == 0
    assert await controller.set_live_browser(False) == {"ok": True}
    assert controller.state.live is None


async def test_a_failed_reload_is_tried_again_at_the_next_turn(controller):
    async def fail():
        controller.reload_requested = False
        raise RuntimeError("bad extension")

    controller.reload_extensions = fail
    refused = await controller.set_live_browser(True)
    assert refused == {"ok": False, "error": "bad extension"}
    assert controller.reload_pending
