"""What the agent is told after acting on a page."""

import asyncio
import time
from types import SimpleNamespace
from unittest.mock import Mock

import pytest
from playwright.async_api import Error as PlaywrightError

from pcode import browser_reply
from pcode.browser_reply import Watch, changes, timeout_reason

MENU = [f"Menu {n}" for n in range(30)]
FOOTER = [f"Footer {n}" for n in range(30)]


def page(*rows):
    return "\n".join([*MENU, *rows, *FOOTER])


def test_a_reply_leaves_out_the_menus_and_keeps_what_changed():
    said = changes(page("1-50 of 126", "Mail A"), page("51-100 of 126", "Mail B", "Mail C"))
    assert "51-100 of 126\nMail B\nMail C" in said
    assert "Menu 3" not in said and "Footer 9" not in said
    assert "Menu 29" in said and "Footer 0" in said  # Where on the page it is.
    assert "get_text" in said


def test_a_reply_says_what_went_away():
    said = changes(page("Mail from Ann", "Mail from Bob"), page("Mail from Ann"))
    assert "[removed: Mail from Bob]" in said
    said = changes(page("a") + "\nSaved!", page("a"))  # Last on the page.
    assert "[removed: Saved!]" in said
    many = changes(page(*(f"row {n} " + "x" * 90 for n in range(500))), page("empty"))
    assert "[replaced: row 0 " in many and "494 more" in many and len(many) < 1000


def test_a_grid_of_repeating_cells_is_compared_quickly():
    old, new = (
        "\n".join(line for n in range(1300) for line in (f"{name} {n}", "-", "Shipped"))
        for name in ("Old", "New")
    )
    start = time.monotonic()
    changes(old, new)
    assert time.monotonic() - start < 2


def test_a_page_that_did_not_change_says_so():
    assert "as you last read it" in changes(page("a"), page("  a", ""))


def test_a_new_page_comes_whole():
    assert changes(page("a"), "Welcome\n\nSigned in") == "Welcome\n\nSigned in"


def test_rows_that_repeat_elsewhere_are_not_dropped():
    said = changes(page("Amazon", "Shipped", "Dec 20"), page("Amazon", "Delivered", "Dec 20"))
    assert "Amazon\n[replaced: Shipped]\nDelivered\nDec 20" in said


def test_a_reply_waits_for_what_the_action_loads(monkeypatch):
    listeners = {}
    texts = ["before"]

    fake = SimpleNamespace(
        on=lambda event, call: listeners.update({event: call}),
        remove_listener=lambda event, call: listeners.pop(event),
    )

    async def act(finishes):
        request = Mock(resource_type="xhr")
        start = time.monotonic()
        with Watch(fake) as watch:
            listeners["request"](request)

            async def load():
                await asyncio.sleep(0.4)
                texts.append("after")
                if finishes:
                    listeners["requestfinished"](request)

            loading = asyncio.create_task(load())
            loaded = await watch.settled()
            said = texts[-1]
            await loading
        assert not listeners
        return loaded, said, time.monotonic() - start

    loaded, said, took = asyncio.run(act(finishes=True))
    assert loaded and said == "after" and took < 1.5
    monkeypatch.setattr(browser_reply, "SETTLE_SECONDS", 0.6)
    loaded, _, took = asyncio.run(act(finishes=False))  # Held open for news.
    assert not loaded and took < 1.5


FOUND = """Page.click: Timeout 700ms exceeded.
Call log:
  - waiting for locator("#a")
    - locator resolved to <button id="a">Buy</button>
  - attempting click action
"""


@pytest.mark.parametrize(
    ("log", "why"),
    [
        ('Timeout.\nCall log:\n  - waiting for locator("#a")\n', "Nothing matching that selector"),
        (FOUND + "      - element is not visible\n", "hidden"),
        (FOUND + "      - element is not enabled\n", "disabled"),
        (FOUND, "Do not repeat it"),
        (FOUND + "  - element is not visible\n  - performing click action\n", "Do not repeat it"),
        (
            FOUND
            + "      - element is not visible\n"
            + '      - <div id="o" data-id="secret">code 123</div> intercepts pointer events\n',
            'covered by <div id="o">.',
        ),
    ],
)
def test_a_timeout_says_what_was_in_the_way(log, why):
    said = timeout_reason(log)
    assert why in said
    assert "secret" not in said and "123" not in said


def test_a_slow_page_is_not_blamed_on_the_selector():
    assert timeout_reason("Page.goto: Timeout 30000ms exceeded.") is None


def test_a_click_that_worked_is_not_reported_as_failed():
    said = 'Page.inner_text: Timeout 700ms exceeded.\nCall log:\n  - waiting for locator("body")'
    assert browser_reply.done_but_unread(said)
    assert not browser_reply.done_but_unread(FOUND)


async def _opened(texts, script=None, seconds=5.0):
    """What `drawn` makes of a page whose reads give `texts` in turn, the last one for good."""

    async def read():
        return texts.pop(0) if len(texts) > 1 else texts[0]

    async def evaluate(_):
        return True if script is None else await script()

    page = SimpleNamespace(evaluate=evaluate)
    start = time.monotonic()
    said, _ = await browser_reply.drawn(page, read, Watch(page, True), seconds)
    return said, time.monotonic() - start


def test_a_page_that_draws_itself_late_is_waited_for():
    async def none():
        return False

    late = ["", " \n", "Home", "Home\nRecords"]
    assert asyncio.run(_opened(late))[0] == "Home\nRecords"
    said, took = asyncio.run(_opened([""], none))  # An image, or a blank tab.
    assert said == browser_reply.EMPTY and took < 0.5
    # Its only script drew it and removed itself between the read and the look for scripts.
    assert asyncio.run(_opened(["", "Drawn"], none))[0] == "Drawn"
    said, took = asyncio.run(_opened([""], seconds=0.5))
    assert said == browser_reply.EMPTY and took < 1


def test_a_page_on_its_way_elsewhere_or_frozen_is_not_an_error():
    async def redirected():
        raise PlaywrightError("Page.evaluate: Execution context was destroyed")

    async def frozen():
        await asyncio.Event().wait()

    assert asyncio.run(_opened(["", "Welcome"], redirected))[0] == "Welcome"
    said, took = asyncio.run(_opened([""], frozen, seconds=0.5))
    assert said == browser_reply.EMPTY and took < 1


def test_only_keys_that_type_nothing_are_shown():
    for key in ("Enter", "Shift+Tab", "Control+a", "ControlOrMeta+Shift+k", "Alt+ArrowLeft", "F5"):
        assert browser_reply.named_key(key) == key
    typed = (
        "a 7 + Shift+P KeyH Shift+KeyH Digit1 Numpad4 Alt+s Control+Alt+q hunter2 pass+Enter Space"
    )
    for key in ["", *typed.split()]:
        assert browser_reply.named_key(key) == ""
    assert browser_reply.site("https://me:pw@example.com/a?t=1") == "example.com"
    assert browser_reply.site("http://[") == ""
