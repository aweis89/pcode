"""What an action did to the control it was aimed at: a box ticked, a field filled in.

A page's text says nothing of either, so without this a reply to ticking a checkbox read as
if nothing had happened, and the agent checked each one with a script.
"""

from __future__ import annotations

import asyncio
from contextlib import contextmanager
from contextvars import ContextVar
from dataclasses import dataclass

ACTIONS = frozenset({"click", "type_text", "press_key", "select_option"})
# The page gets this long to say; a reply without it is better than a late one.
READ_SECONDS = 1.0
_VALUE_CHARS = 120


@dataclass(frozen=True)
class Aim:
    """What an action's tool was called with, for the page work it leads to."""

    selector: str | None = None
    text: str | None = None  # What it types.


AIM: ContextVar[Aim | None] = ContextVar("pcode_browser_aim", default=None)


@contextmanager
def aimed(selector: str | None, text: str | None = None):
    token = AIM.set(Aim(selector, text))
    try:
        yield
    finally:
        AIM.reset(token)


# The control at or around an element, and what it holds. Never a password's value, nor a
# card's or a one-time code's: the reply says only that there is one.
_READ = """(el) => {
  if (!el || el.nodeType !== 1) return null;
  const known = 'input, textarea, select, [contenteditable=""], [contenteditable=true], '
    + '[role=checkbox], [role=radio], [role=switch], [role=menuitemcheckbox], '
    + '[role=menuitemradio], [aria-checked], [aria-pressed], [aria-expanded], [aria-selected]';
  let e = el.closest(known);
  const label = el.closest('label');
  if (label && label.control && (!e || !label.contains(e))) e = label.control;
  if (!e) return null;
  const tag = e.localName, type = tag === 'input' ? e.type : '';
  if (type === 'hidden' || type === 'file') return null;
  const aria = (name) => e.getAttribute('aria-' + name);
  const checkable = type === 'checkbox' || type === 'radio';
  const button = ['button', 'submit', 'reset', 'image'].includes(type);
  const editable = e.isContentEditable;
  const field = tag === 'textarea' || editable || (tag === 'input' && !checkable && !button);
  const kind = e.getAttribute('role') || (checkable ? type : tag === 'select' ? 'dropdown'
    : field ? 'field' : button ? 'button' : tag);
  const clean = (text) => (text || '').replace(/\\s+/g, ' ').trim().slice(0, 60);
  const root = e.getRootNode();
  const labelled = (aria('labelledby') || '').split(/\\s+/).filter(Boolean)
    .map((id) => root.getElementById && root.getElementById(id))
    .filter(Boolean).map((n) => n.innerText).join(' ');
  const name = clean(labelled) || clean(aria('label'))
    || clean([...(e.labels || [])].map((n) => n.innerText).join(' '))
    || clean(e.getAttribute('placeholder')) || clean(e.getAttribute('title'))
    || clean(field || checkable || tag === 'select' ? e.getAttribute('name') : e.innerText);
  const out = { kind, name, states: {} };
  if (checkable) out.states.checked = e.indeterminate ? 'mixed' : String(e.checked);
  else if (aria('checked')) out.states.checked = aria('checked');
  for (const state of ['pressed', 'expanded', 'selected']) {
    if (aria(state)) out.states[state] = aria(state);
  }
  if (tag === 'select') {
    out.value = [...e.selectedOptions].map((o) => clean(o.label)).join(', ');
  } else if (field) {
    const value = editable ? e.innerText.trim() : e.value;
    const seen = window[Symbol.for('pcode.credentialInputs')];
    const purpose = (e.getAttribute('autocomplete') || '').toLowerCase();
    if (type === 'password' || (seen && seen.has(e))
        || /password|one-time-code|cc-/.test(purpose)) {
      out.secret = value ? 'filled in' : 'empty';
    } else out.value = value;
  }
  if (e.validity && !e.validity.valid && !out.secret) out.problem = clean(e.validationMessage);
  return out;
}"""
_FOCUSED = """() => {
  let e = document.activeElement;
  while (e && e.shadowRoot && e.shadowRoot.activeElement) e = e.shadowRoot.activeElement;
  return e;
}"""
_AT_POINT = """([x, y]) => {
  let e = document.elementFromPoint(x, y), inner;
  while (e && e.shadowRoot) {
    if (!(inner = e.shadowRoot.elementFromPoint(x, y)) || inner === e) break;
    e = inner;
  }
  return e;
}"""


class Watched:
    """The control an action is aimed at, read before it and again after."""

    def __init__(self, page, action: str, aim: Aim) -> None:
        self.page, self.action, self.aim = page, action, aim
        self._element = None
        self._before: dict | None = None

    async def begin(self) -> None:
        self._element, self._before = await self._bounded(self._aimed_at(), (None, None))

    async def _aimed_at(self) -> tuple:
        if (element := await self._find()) is None:
            return None, None
        return element, await element.evaluate(_READ)

    async def _find(self):
        selector = self.aim.selector
        if selector is None:
            return (await self.page.evaluate_handle(_FOCUSED)).as_element()
        if self.action == "click" and (point := _point(selector)):
            return (await self.page.evaluate_handle(_AT_POINT, point)).as_element()
        return await self.page.query_selector(selector)

    async def end(self) -> str:
        """What to tell the agent, or "" when there is nothing to say."""
        now = await self._bounded(self._read_again(), None)
        element, self._element = self._element, None
        if element is not None:
            await self._bounded(element.dispose(), None)
        return describe(self.action, self._before, now, typed=self.aim.text)

    async def _read_again(self) -> dict | None:
        if self._element is not None:
            if await self._element.evaluate("e => e.isConnected"):
                return await self._element.evaluate(_READ)
        # Drawn anew, as frameworks do, or only there since the action waited for it.
        if self.aim.selector is None or _point(self.aim.selector):
            return None
        again = await self.page.query_selector(self.aim.selector)
        found = None if again is None else await again.evaluate(_READ)
        # The selector can match another one by now, such as the next row of a list.
        return found if self._before is None or _same(found, self._before) else None

    async def _bounded(self, work, otherwise):
        from playwright.async_api import Error as PlaywrightError

        try:
            return await asyncio.wait_for(work, READ_SECONDS)
        except PlaywrightError, TimeoutError:
            return otherwise  # It went to another page, or is too busy to say.


def _point(selector: str) -> list[int] | None:
    x, comma, y = selector.partition(",")
    try:
        return [int(x), int(y)] if comma else None
    except ValueError:
        return None


def _same(one: dict | None, other: dict) -> bool:
    return one is not None and (one["kind"], one["name"]) == (other["kind"], other["name"])


_STATES = {
    ("checked", "true"): "checked",
    ("checked", "false"): "not checked",
    ("checked", "mixed"): "partly checked",
    ("pressed", "true"): "pressed",
    ("pressed", "false"): "not pressed",
    ("pressed", "mixed"): "partly pressed",
    ("expanded", "true"): "expanded",
    ("expanded", "false"): "collapsed",
    ("selected", "true"): "selected",
    ("selected", "false"): "not selected",
}


def describe(action: str, before: dict | None, now: dict | None, *, typed: str | None) -> str:
    """One line on what the control is like now, where that says how the action went."""
    if now is None:
        return ""
    said = []
    for state, value in now["states"].items():
        changed = before is not None and before["states"].get(state) != value
        # A click meant to tick a box that didn't is the news; a closed menu isn't.
        if (changed or (state == "checked" and action == "click")) and (
            words := _STATES.get((state, value))
        ):
            said.append(f"is {'now' if changed or before is None else 'still'} {words}")
    if action in ("type_text", "select_option") or _content(before) != _content(now):
        if held := _holds(now, typed):
            said.append(held)
    if not said:
        return ""
    if problem := now.get("problem"):
        said.append(f"the browser calls it invalid ({_quoted(problem)})")
    name = f" {_quoted(now['name'])}" if now["name"] else ""
    return f"[The {now['kind']}{name} {', '.join(said)}.]"


def _content(state: dict | None) -> tuple | None:
    return None if state is None else (state.get("value"), state.get("secret"))


def _holds(now: dict, typed: str | None) -> str:
    if secret := now.get("secret"):
        return f"is {secret}"
    value = now.get("value")
    if value is None:
        return ""
    if typed and value == typed:
        return "holds what you typed"
    if not value:
        return "is empty"
    return f"now holds {_quoted(value)}"


def _quoted(text: str) -> str:
    """On one line, and unescaped: a password in it has to be found and scrubbed later."""
    text = " ".join(text.split())
    return f'"{text if len(text) <= _VALUE_CHARS else text[:_VALUE_CHARS] + "…"}"'
