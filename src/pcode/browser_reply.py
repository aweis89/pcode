"""What the agent is told after acting on a page: what changed, or why it couldn't act.

Harness reads the page the moment an action returns, before a web app has redrawn it, and
sends the whole text cut to a limit. On an app like Gmail that is mostly the menus, and as
they were before the click. What changed is told against the text the agent last read, not
the text just before the action: the page may have changed by itself in between.
"""

import asyncio
import re
import time
from difflib import SequenceMatcher
from urllib.parse import urlsplit

# Actions whose reply carries the page's text.
ACTIONS = frozenset({"click", "type_text", "press_key", "select_option", "hover", "scroll"})

# Those that open a page, and send all of its text.
LOADS = frozenset({"navigate", "go_back", "go_forward"})

# A page is settled once nothing it asked for since the action has been pending this long.
QUIET_SECONDS = 0.2
# Some requests are held open for good, waiting for news.
SETTLE_SECONDS = 2.0
# An app that draws itself starts out with no text at all.
EMPTY_SECONDS = 5.0
# Fewer unchanged lines than this in a row are kept, so what changed keeps its context.
_RUN = 8
_CONTEXT = 2
_MAX_LINES = 4000  # A longer page is sent whole.
_REMOVED_LINES = 6
_REMOVED_CHARS = 300

STILL_LOADING = "[The page is still waiting for something it asked for, so more may change.]"
EMPTY = "[The page shows no text yet. It may still be loading, or be an image: try `screenshot`.]"
NEW_TAB = "[A new tab opened. `tabs` lists it and switches to it.]"


class Watch:
    """What a page has asked for since an action began."""

    def __init__(self, page, opening: bool = False) -> None:
        self.page = page
        self.opening = opening  # The action opens a page, rather than acts on one.
        self._pending: set = set()
        self._last = 0.0

    def __enter__(self):
        self.page.on("request", self._began)
        self.page.on("requestfinished", self._ended)
        self.page.on("requestfailed", self._ended)
        return self

    def __exit__(self, *exc) -> None:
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

    async def settled(self, seconds: float | None = None) -> bool:
        """Wait for what the action set off to load and be drawn; False if some never did."""
        seconds = SETTLE_SECONDS if seconds is None else seconds
        start = self._last = time.monotonic()
        while (now := time.monotonic()) - start < seconds:
            if not self._pending and now - self._last >= QUIET_SECONDS:
                return True
            await asyncio.sleep(0.05)
        return not self._pending


async def drawn(page, read, watch: Watch, seconds: float = EMPTY_SECONDS) -> tuple[str, bool]:
    """The text of a page just opened, by `read`, once it has any, and whether it settled.

    Waits `seconds` at most, or what is left of them, besides the reads themselves.
    """
    from playwright.async_api import Error as PlaywrightError

    end = time.monotonic() + min(seconds, EMPTY_SECONDS)

    def left(most: float) -> float:
        return max(0.0, min(most, end - time.monotonic()))

    settled = await watch.settled(left(SETTLE_SECONDS))
    if (text := await read()).strip():
        return text, settled
    try:
        scripts = page.evaluate("document.scripts.length > 0")
        scripted = await asyncio.wait_for(scripts, left(EMPTY_SECONDS))
    except PlaywrightError, TimeoutError:
        scripted = True  # On its way to another page, or too busy to say.
    # Without a script nothing is going to draw it, unless one just did and removed itself.
    while not (text := await read()).strip():
        if not scripted or not left(1):
            return EMPTY, settled
        await asyncio.sleep(0.2)
    settled = await watch.settled(left(SETTLE_SECONDS))  # That was only the first of it.
    return await read(), settled


def site(url: str) -> str:
    try:
        return urlsplit(url).hostname or ""
    except ValueError:
        return ""


# Keys that type nothing. Any other could spell out a PIN or password pressed key by key.
_NAMED_KEYS = frozenset(
    "Enter Escape Tab Backspace Delete Insert Home End PageUp PageDown "
    "ArrowUp ArrowDown ArrowLeft ArrowRight".split()
) | {f"F{number}" for number in range(1, 13)}
_COMMAND_KEYS = frozenset({"Control", "Meta", "ControlOrMeta"})
_HELD_KEYS = _COMMAND_KEYS | {"Shift", "Alt"}


def named_key(key: str) -> str:
    """The key as shown to someone watching, or nothing when it may type a character."""
    *held, last = key.split("+")
    if not _HELD_KEYS.issuperset(held):
        return ""
    shortcut = len(last) == 1 and "Alt" not in held and not _COMMAND_KEYS.isdisjoint(held)
    return key if last in _NAMED_KEYS or shortcut else ""


def changes(read: str, now: str) -> str:
    """What differs in `now` from what the agent last `read` of the same page."""
    old, new = ([line.strip() for line in text.splitlines()] for text in (read, now))
    old, new = ([line for line in lines if line] for lines in (old, new))
    if old == new:
        return "[The page's text is as you last read it. Use `get_text` or `snapshot` to read it.]"
    if max(len(old), len(new)) > _MAX_LINES:
        return now
    kept: list[str] = []
    shortened = False
    for tag, was, was_end, start, end in _blocks(old, new):
        lines = new[start:end]
        if tag != "equal":
            if was_end > was:
                kept.append(_removed(old[was:was_end], replaced=bool(lines)))
            kept += lines
        elif len(lines) < _RUN:
            kept += lines
        else:
            head = lines[:_CONTEXT] if start or was else []
            tail = lines[-_CONTEXT:] if end < len(new) or was_end < len(old) else []
            kept += [*head, f"[… {len(lines) - len(head) - len(tail)} unchanged lines]", *tail]
            shortened = True
    if not shortened:
        return now
    note = "[Only what changed since you last read the page. Use `get_text` for all of it.]"
    return "\n".join([note, *kept])


def _blocks(old: list[str], new: list[str]) -> list[tuple[str, int, int, int, int]]:
    """`SequenceMatcher`'s opcodes, in time that stays short for thousands of lines.

    `autojunk` keeps lines that repeat all over a page, such as a dash in each row, from
    being compared with one another; without it 4000 lines took a minute.
    """
    same = 0
    while same < min(len(old), len(new)) and old[same] == new[same]:
        same += 1
    matcher = SequenceMatcher(None, old[same:], new[same:], autojunk=True)
    blocks = [
        (tag, a + same, b + same, c + same, d + same) for tag, a, b, c, d in matcher.get_opcodes()
    ]
    if not same:
        return blocks
    if blocks and blocks[0][0] == "equal":
        _, _, a, _, c = blocks.pop(0)
        return [("equal", 0, a, 0, c), *blocks]
    return [("equal", 0, same, 0, same), *blocks]


def _removed(lines: list[str], *, replaced: bool) -> str:
    said = " | ".join(lines[:_REMOVED_LINES])
    if len(said) > _REMOVED_CHARS:
        said = said[:_REMOVED_CHARS] + "…"
    if (more := len(lines) - _REMOVED_LINES) > 0:
        said += f" | … {more} more"
    return f"[{'replaced' if replaced else 'removed'}: {said}]"


# What the reply itself waits for, once the action is done.
_AFTERWARDS = ("Page.inner_text:", "Page.wait_for_load_state:", "Page.title:", "Frame.inner_text:")


def done_but_unread(message: str) -> bool:
    """Whether Playwright timed out on reading the page after the action, not on the action."""
    return message.startswith(_AFTERWARDS)


def timeout_reason(log: str) -> str | None:
    """Why Playwright gave up on an element, from its call log; None if it wasn't about one."""
    if "waiting for locator(" not in log:
        return None
    if "locator resolved to" not in log:
        return (
            "Nothing matching that selector appeared on the page. Take a `snapshot` for the "
            "elements it has; one inside an iframe needs its `aria-ref=` handle. If the "
            "snapshot fails too, the page is busy rather than the selector wrong."
        )
    # The last attempt's reason: the page may have changed while it was retrying.
    reasons = [
        *(
            (m.start(), f"it is covered by {_name(m)}. Close or move that first")
            for m in _COVERED.finditer(log)
        ),
        *((log.rfind(said), why) for said, why in _REASONS.items() if said in log),
    ]
    # Nothing stood in the way, or no longer did: the page went busy with the action itself.
    if not reasons or log.rfind("performing click action") > max(reasons)[0]:
        return (
            "The element was there and it may have been done before the page stopped answering. "
            "Do not repeat it; take a `snapshot` to see."
        )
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
    known = re.findall(r'(?<![\w-])(id|class)="([^"]{1,60})', attributes)
    return "<" + " ".join([tag, *(f'{name}="{value}"' for name, value in known)]) + ">"
