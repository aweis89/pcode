"""What the agent is told after acting on a page: what changed, or why it couldn't act.

Harness reads the page the moment an action returns, before a web app has redrawn it, and
sends the whole text cut to a limit. On an app like Gmail that is mostly the menus, and as
they were before the click.
"""

import asyncio
import contextlib
import re
import time
from difflib import SequenceMatcher

# Actions whose reply carries the page's text, which the agent had a chance to read before.
ACTIONS = frozenset({"click", "type_text", "press_key", "select_option", "hover", "scroll"})

# A page is settled once nothing it asked for since the action has been pending this long.
QUIET_SECONDS = 0.2
# Some requests are held open for good, waiting for news.
SETTLE_SECONDS = 2.0
_READ_MS = 1000
# Fewer unchanged lines than this in a row are kept, so what changed keeps its context.
_RUN = 8
_CONTEXT = 2
# Comparing takes time by the product of the two; a longer page is sent whole.
_MAX_LINES = 4000


class Watch:
    """One action on one page: how its text read before, and what it has loaded since."""

    def __init__(self, page, *, compare: bool) -> None:
        self.page = page
        self.compare = compare
        self.before: str | None = None
        self._pending: set = set()
        self._last = 0.0

    async def __aenter__(self):
        from playwright.async_api import Error

        if self.compare:
            # Without it the whole page is sent, as after any action before.
            with contextlib.suppress(Error):
                self.before = await self.page.inner_text("body", timeout=_READ_MS)
        self.page.on("request", self._began)
        self.page.on("requestfinished", self._ended)
        self.page.on("requestfailed", self._ended)
        return self

    async def __aexit__(self, *exc) -> None:
        self.page.remove_listener("request", self._began)
        self.page.remove_listener("requestfinished", self._ended)
        self.page.remove_listener("requestfailed", self._ended)

    def _began(self, request) -> None:
        if request.resource_type in ("fetch", "xhr", "document", "script"):
            self._pending.add(request)
            self._last = time.monotonic()

    def _ended(self, request) -> None:
        if request in self._pending:
            self._pending.discard(request)
            self._last = time.monotonic()

    async def settled(self) -> None:
        """Wait for what the action set off to load and be drawn."""
        start = self._last = time.monotonic()
        while (now := time.monotonic()) - start < SETTLE_SECONDS:
            if not self._pending and now - self._last >= QUIET_SECONDS:
                return
            await asyncio.sleep(0.05)

    def changes(self, after: str) -> str:
        """`after` without the long stretches that read the same before the action."""
        if self.before is None:
            return after
        return changes(self.before, after)


def changes(before: str, after: str) -> str:
    old, new = ([line.strip() for line in text.splitlines()] for text in (before, after))
    old, new = ([line for line in lines if line] for lines in (old, new))
    if len(old) > _MAX_LINES or len(new) > _MAX_LINES:
        return after
    if old == new:
        return "[The page's text did not change. Use `get_text` or `snapshot` to read it.]"
    kept: list[str] = []
    left_out = 0
    blocks = SequenceMatcher(None, old, new, autojunk=False).get_opcodes()
    for tag, _, _, start, end in blocks:
        lines = new[start:end]
        if tag != "equal" or len(lines) < _RUN:
            kept += lines
            continue
        head = lines[:_CONTEXT] if start else []
        tail = lines[-_CONTEXT:] if end < len(new) else []
        gone = len(lines) - len(head) - len(tail)
        left_out += gone
        kept += [*head, f"[… {gone} unchanged lines]", *tail]
    if not left_out:
        return after
    note = "[Only what changed on the page. Use `get_text` for all of it.]"
    return "\n".join([note, *kept])


def timeout_reason(log: str) -> str | None:
    """Why Playwright gave up on an element, from its call log; None if it wasn't about one."""
    if "waiting for locator(" not in log:
        return None
    if "locator resolved to" not in log:
        return (
            "Nothing on the page matches that selector. Take a `snapshot` for the elements it "
            "has; one inside an iframe needs its `aria-ref=` handle."
        )
    # The last attempt's reason: the page may have changed while it was retrying.
    reasons = [
        *(
            (m.start(), f"it is covered by {_name(m)}. Close or move that first")
            for m in _COVERED.finditer(log)
        ),
        *((log.rfind(said), why) for said, why in _REASONS.items() if said in log),
    ]
    if not reasons:
        return None
    return f"The selector matches an element, but {max(reasons)[1]}."


_REASONS = {
    "element is not visible": (
        "it is hidden. It may be a hidden copy of the one you want: take a `snapshot` and use "
        "that one's `aria-ref=` handle"
    ),
    "element is not enabled": "it is disabled",
    "element is not stable": "it keeps moving",
    "element is not editable": "it can't be typed in",
    "element is outside of the viewport": "it can't be scrolled into view",
}
_COVERED = re.compile(r"<(\w[\w-]*)([^>]*)>.* intercepts pointer events")


def _name(match: re.Match) -> str:
    """The covering element by tag, id and class. Its other attributes and text can be private."""
    tag, attributes = match.groups()
    known = re.findall(r'\b(id|class)="([^"]{1,60})', attributes)
    return "<" + " ".join([tag, *(f'{name}="{value}"' for name, value in known)]) + ">"
