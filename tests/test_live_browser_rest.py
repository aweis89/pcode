"""Closing Chrome while nobody uses the live browser, and bringing it back."""

import asyncio
import json

import pytest
from test_live_browser import FAKE_CHROME, ask, connect

from pcode import live_browser_rest
from pcode.live_browser import LiveBrowser
from pcode.live_browser_rest import Rested

pytestmark = pytest.mark.anyio


@pytest.fixture
async def live(monkeypatch, tmp_path):
    """A running browser that may be closed at once, with Chrome's own answers stubbed."""
    chrome = tmp_path / "chrome"
    chrome.write_text(FAKE_CHROME)
    chrome.chmod(0o755)
    monkeypatch.setenv("PCODE_BROWSER_CHROME", str(chrome))
    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path))
    monkeypatch.setattr(live_browser_rest, "REST_SECONDS", 0)
    rested = Rested([("old", "http://localhost:1/")])

    async def look(url, ours):
        return rested

    async def bring_back(url, given):
        assert given is rested
        return {"old": "new"}

    monkeypatch.setattr(live_browser_rest, "look", look)

    async def refuse(url, ready):
        ready()

    monkeypatch.setattr(live_browser_rest, "bring_back", bring_back)
    monkeypatch.setattr("pcode.live_passkeys.refuse", refuse)
    browser = LiveBrowser()
    await browser.ensure()
    yield browser
    await browser.close()


async def test_chrome_goes_and_the_agent_gets_its_tab_back(live):
    await live.set_target("old")
    await live._rest()
    assert not live.running and live.profile.exists()
    assert await live.ensure() is True
    assert live.running and live.reopened and live.control.target == "new"


async def test_the_agent_bringing_it_back_puts_nothing_on_screen(live, monkeypatch):
    from pcode.browser import BrowserState

    state = BrowserState()
    state.live = live
    await live._rest()
    assert await state.ensure_chrome() == ""  # A note is what shows it (`_start`).
    assert live.running


async def test_it_stays_for_whoever_is_using_it(live, monkeypatch):
    assert live._may_rest()
    async with connect(live.control_url) as viewer:
        await viewer.recv()
        assert not live._may_rest()  # An app that doesn't say is taken to be showing it.
        await viewer.send(json.dumps({"type": "visible", "on": False}))
        await ask(viewer, id=1, type="take", held=True)
        assert not live._may_rest()
        await viewer.send(json.dumps({"type": "release"}))
        await viewer.send(json.dumps({"type": "visible", "on": True}))
        await ask(viewer, id=2, type="take", held=False)
        live.control.release()
        assert not live._may_rest()
        await viewer.send(json.dumps({"type": "visible", "on": False}))
        await ask(viewer, id=3, type="take", held=False)
        live.control.release()
        assert live._may_rest()
    await live.begin_action("click")
    assert not live._may_rest()
    await live.end_action()
    assert live._may_rest()
    monkeypatch.setattr(live_browser_rest, "REST_SECONDS", 60)
    assert not live._may_rest()


async def test_a_page_with_something_in_it_keeps_chrome_open(live, monkeypatch):
    async def look(url, ours):
        return None

    monkeypatch.setattr(live_browser_rest, "look", look)
    await live._rest()
    assert live.running


async def test_use_that_begins_during_the_look_wins(live, monkeypatch):
    async def look(url, ours):
        await live.begin_action("click")
        return Rested()

    monkeypatch.setattr(live_browser_rest, "look", look)
    await live._rest()
    assert live.running


@pytest.mark.parametrize(
    ("url", "typed", "kept"),
    [
        ("https://a.example/", False, [("t", "https://a.example/")]),
        ("https://a.example/", True, None),
        ("https://a.example/", None, None),  # It didn't answer.
        ("blob:https://a.example/1", False, None),
        ("about:blank", True, []),
        ("chrome-extension://x/hello.html", True, []),
    ],
)
async def test_what_can_be_brought_back(monkeypatch, url, typed, kept):
    async def chrome_says(address, *commands, **_):
        if commands[0][0].startswith("Page."):
            assert address == "ws://127.0.0.1:9/devtools/page/t"
            return [{"frameTree": {"frame": {"id": "f"}}, "executionContextId": 1}]
        if commands[0][0] == "Runtime.evaluate":
            return [{"result": {} if typed is None else {"value": typed}}]
        return [
            {"targetInfos": [{"targetId": "t", "type": "page", "url": url}]},
            {"cookies": [{"name": "sid"}]},
        ]

    monkeypatch.setattr(live_browser_rest, "ask", chrome_says)
    found = await live_browser_rest.look("ws://127.0.0.1:9/devtools/browser/b", {"t"})
    assert (found and found.pages) == kept


async def test_a_tab_only_an_extension_opened_is_left_to_it(monkeypatch):
    async def chrome_says(address, *commands, **_):
        if commands[0][0].startswith("Page."):
            return [{"frameTree": {"frame": {"id": "f"}}, "executionContextId": 1}]
        if commands[0][0] == "Runtime.evaluate":
            return [{"result": {"value": False}}]
        tab = {"type": "page", "url": "https://a.example/"}
        popup = {**tab, "targetId": "popup", "openerId": "t"}
        return [{"targetInfos": [{**tab, "targetId": "stray"}, popup]}, {"cookies": []}]

    monkeypatch.setattr(live_browser_rest, "ask", chrome_says)
    found = await live_browser_rest.look("ws://127.0.0.1:9/devtools/browser/b", {"t"})
    assert found.pages == [("popup", "https://a.example/")]


async def test_the_app_comes_back_to_the_tab_it_last_showed_and_the_agent_leaves_it(live):
    async with connect(live.control_url) as viewer:
        await viewer.send(json.dumps({"type": "shown", "target": "old"}))
        await ask(viewer, id=1, type="take", held=False)
        live.control.release()
        await viewer.send(json.dumps({"type": "visible", "on": False}))
        await ask(viewer, id=2, type="take", held=False)
        live.control.release()
        await live._rest()
    assert not live.running
    await live.ensure()
    shown = live.for_app(reveal=True)
    assert shown["front"] == "new" and shown["tabs"] == ["new"]
    assert live.control.target == "" and not live.is_agents("new")


async def test_a_reopen_cut_short_is_done_again(live, monkeypatch):
    real, begun = live_browser_rest.bring_back, asyncio.Event()

    async def slow(url, rested):
        begun.set()
        await asyncio.sleep(60)

    await live._rest()
    monkeypatch.setattr(live_browser_rest, "bring_back", slow)
    starting = asyncio.create_task(live.ensure())
    await begun.wait()
    starting.cancel()
    await asyncio.wait({starting})
    assert not live.running
    monkeypatch.setattr(live_browser_rest, "bring_back", real)
    assert await live.ensure() is True and live.reopened


async def test_closing_during_the_rest_leaves_no_chrome(live, monkeypatch):
    process, asked = live.process, asyncio.Event()
    monkeypatch.setattr(process, "terminate", asked.set)  # One slow to quit.
    monkeypatch.setattr(live_browser_rest, "CHECK_SECONDS", 0)
    live._resting.cancel()
    live._resting = asyncio.create_task(live._rest_when_idle())
    await asked.wait()
    await live.close()
    process.wait(5)


async def test_session_cookies_come_back_without_an_expiry(monkeypatch):
    sent = []

    async def chrome_says(address, *commands, **_):
        sent.extend(commands)
        if commands and commands[0][0] == "Target.getTargets":
            return [{"targetInfos": [{"targetId": "b", "type": "page", "url": "about:blank"}]}]
        return [{} if m == "Storage.setCookies" else {"targetId": "new"} for m, _ in commands]

    monkeypatch.setattr(live_browser_rest, "ask", chrome_says)
    cookies = [{"name": "sid", "value": "1", "expires": -1, "session": True}]
    opened = await live_browser_rest.bring_back("ws://x", Rested([("old", "http://a/")], cookies))
    assert opened == {"old": "new"}
    assert ("Storage.setCookies", {"cookies": [{"name": "sid", "value": "1"}]}) in sent
    assert sent[-1] == ("Target.closeTarget", {"targetId": "b"})


async def test_the_timer_closes_it_by_itself(monkeypatch, live):
    monkeypatch.setattr(live_browser_rest, "CHECK_SECONDS", 0.01)
    live._resting.cancel()
    live._resting = None
    await live.ensure()
    async with asyncio.timeout(5):
        while live.running:
            await asyncio.sleep(0.01)
