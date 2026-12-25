"""What the agent is told after acting on a page."""

import asyncio
import time
from types import SimpleNamespace
from unittest.mock import Mock

import pytest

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


def test_a_page_that_did_not_change_says_so():
    assert "did not change" in changes(page("a"), page("  a", ""))


def test_a_new_page_comes_whole():
    assert changes(page("a"), "Welcome\n\nSigned in") == "Welcome\n\nSigned in"


def test_rows_that_repeat_elsewhere_are_not_dropped():
    said = changes(page("Amazon", "Shipped", "Dec 20"), page("Amazon", "Delivered", "Dec 20"))
    assert "Amazon\nDelivered\nDec 20" in said


def test_a_reply_waits_for_what_the_action_loads(monkeypatch):
    listeners = {}
    texts = ["before"]

    async def inner_text(*_, **__):
        return texts[-1]

    fake = SimpleNamespace(
        inner_text=inner_text,
        on=lambda event, call: listeners.update({event: call}),
        remove_listener=lambda event, call: listeners.pop(event),
    )

    async def act(finishes):
        request = Mock(resource_type="xhr")
        start = time.monotonic()
        async with Watch(fake, compare=True) as watch:
            listeners["request"](request)

            async def load():
                await asyncio.sleep(0.4)
                texts.append("after")
                if finishes:
                    listeners["requestfinished"](request)

            loading = asyncio.create_task(load())
            await watch.settled()
            said = watch.changes(await inner_text())
            await loading
        assert not listeners
        return said, time.monotonic() - start

    said, took = asyncio.run(act(finishes=True))
    assert said == "after" and took < 1.5
    monkeypatch.setattr(browser_reply, "SETTLE_SECONDS", 0.6)
    assert asyncio.run(act(finishes=False))[1] < 1.5  # Held open for news: don't wait for it.


FOUND = """Page.click: Timeout 700ms exceeded.
Call log:
  - waiting for locator("#a")
    - locator resolved to <button id="a">Buy</button>
  - attempting click action
"""


@pytest.mark.parametrize(
    ("log", "why"),
    [
        ('Timeout.\nCall log:\n  - waiting for locator("#a")\n', "Nothing on the page matches"),
        (FOUND + "      - element is not visible\n", "hidden"),
        (FOUND + "      - element is not enabled\n", "disabled"),
        (
            FOUND
            + "      - element is not visible\n"
            + '      - <div id="o" data-token="secret">code 123</div> intercepts pointer events\n',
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
