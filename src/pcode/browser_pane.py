"""The side-pane browser's tools: Pcode.app's embedded `WKWebView`, driven over RPC.

Two backends drive the pane, and both get their page tools from `page_tools`
here, so a tool's signature, description and reply wording live in one place:

- `pane_browser_capability`: the conversation's browser when `/browser` uses
  the pane. Requests go to the app over the host connection, and the tools act
  on the agent's own tab (pinned on first use), so they take no `tab_id`.
- `pcode.browser_assistant.scoped_browser_capability`: the app's Browser
  assistant. Every page tool names one of the tabs the user shared.

The other browser, the user's Chrome over CDP, lives in `pcode.browser`.
"""

from __future__ import annotations

import base64
from collections.abc import Awaitable, Callable
from functools import partial
from typing import Annotated, Any, Literal

from pydantic import Field
from typing_extensions import TypedDict

import pcode.browser as browser
from pcode.browser import _head
from pcode.browser_redact import sanitize_agent_text, sanitize_agent_url
from pcode.images import unsendable

PANE_BROWSER_INSTRUCTIONS = (
    "You have access to Pcode.app's embedded side-pane browser (`WKWebView`), visible "
    "next to the conversation. Use `browser_navigate` to load a URL, `browser_snapshot` "
    "to inspect interactive elements with stable `@eN` refs (`@f2:e5` for elements in "
    "cross-origin frames; supported by `browser_snapshot`/`browser_find` and element "
    "actions `browser_click`, `browser_type`, `browser_press`, `browser_select`, "
    "`browser_check`, `browser_hover`, `browser_drag`, `browser_scroll_to`, and "
    "`browser_fill_form` within one frame, while `browser_wait_for`, `browser_upload`, "
    "`browser_workflow`, and `browser_request_human(ref=...)` only accept main-frame "
    "`@eN` refs), `browser_click` and "
    "`browser_type` to act by ref, `browser_scroll` to move through the page, "
    "`browser_screenshot` to see the rendered page, and `browser_console_logs` to "
    "inspect console output, JS errors, and failed network requests. To test responsive "
    "breakpoints, `browser_resize_viewport(preset='mobile'|'tablet')` or `width`/`height` "
    "lays the tab out at that CSS size (`preset='reset'` fills the pane again), and "
    "`browser_screenshot(viewport=...)` resizes before capturing; either way the size "
    "stays until reset. Use `browser_find` "
    "or a scoped snapshot to narrow results, `changes_only` for updates, and "
    "`browser_screenshot(annotate=True)` to locate refs visually. Prefer refs over "
    "`browser_click_at`. Use `browser_wait_for` or a click's `wait_for` instead of "
    "sleeping. A timeout after a click doesn't undo it: inspect before retrying. "
    "Use `browser_network` and `browser_timeline` to diagnose failures. "
    "For `browser_upload`, the user chooses the files. Only record nonsensitive, "
    "reversible actions with `browser_workflow`.\n"
    "Password, OTP, and sensitive fields are redacted from snapshots and masked in "
    "screenshots. Never ask the user to paste credentials in chat or attempt to type "
    "into password fields: call `browser_request_human(reason, kind='login')` so the user "
    "can sign in directly in the side pane and click Resume Agent.\n"
    "When an action lands on a new sign-in page, the pane pauses on its own and "
    "hands the page to the user, who signs in (often with their password manager) "
    "and resumes you. Fields they filled stay `[REDACTED]`; that is expected, so "
    "don't try to read or re-enter them. In page-approval mode use only the reviewed "
    "refs and scroll. Scrolling never reveals unreviewed content. Each click or edit "
    "needs user confirmation. Type only on [text] refs without submit. Wait for a new "
    "review after a click or edit; never retry automatically.\n"
    "The pane has tabs. The tools stay on your tab: the one your first browser tool used "
    "(the active tab then), or the one you last opened with `browser_new_tab` or picked "
    "with `browser_switch_tab`, even if the user switches tabs in the pane meanwhile. "
    "`browser_tabs` lists the tabs and marks yours; `browser_close_tab` closes one. If "
    "your tab is closed, the next tool says so: call `browser_tabs` and pick a tab before "
    "going on. Open a new tab rather than navigating away from a page the user is working "
    "in. Use `background=True` when opening or switching tabs to leave the user's "
    "view alone. Switch to the foreground for screenshots and uploads.\n"
    "Each tab belongs to a browser profile, and a profile can turn off agent control; "
    "`browser_tabs` marks those tabs and every tool refuses them. Opening a site the user "
    "hasn't trusted asks them first. If a profile refuses you or the user blocks a site, "
    "don't retry or work around it: tell the user what you needed and let them decide."
)


def _auth_wall_note(result: dict[str, Any]) -> str:
    """Explain an automatic sign-in pause reported by the side pane, if any."""
    auth_wall = result.get("auth_wall")
    if not isinstance(auth_wall, dict):
        return ""
    host = auth_wall.get("host") or "the site"
    url = sanitize_agent_url(str(result.get("url") or ""))
    title = sanitize_agent_text(str(result.get("title") or "")) or "(untitled)"
    return (
        f"\nA sign-in page on {host} paused the browser for the user, who has resumed you. "
        f"Current page: {url} — {title}. Take a fresh `browser_snapshot` before acting"
        " (check whether sign-in actually succeeded)."
    )


def format_tab(tab: dict[str, Any], pinned: str | None = None) -> str:
    """One line per side-pane tab: id, active/yours markers, title, URL, and its profile."""
    marker = " (active)" if tab.get("active") else ""
    if pinned is not None and tab.get("id") == pinned:
        marker += " (your tab)"
    profile = tab.get("profile")
    if tab.get("agent_allowed") is False:
        # The app withholds the page of a tab the agent may not use.
        tab_id = tab.get("id", "?")
        return f"{tab_id}{marker}: (hidden) [profile: {profile or '?'}; agent control off]"
    if "id" in tab and tab.keys() <= {"id", "active", "agent_allowed"}:
        # Protected sign-in profiles withhold what the tab shows; it isn't at about:blank.
        return f"{tab['id']}{marker}: (page details withheld; snapshot it to see the page)"
    if tab.get("status") in {"waiting_for_human", "paused"}:
        kind = tab.get("handoff_kind")
        marker += f" ({tab['status']}{': ' + kind if kind else ''})"
    title = sanitize_agent_text(str(tab.get("title") or "")) or "(untitled)"
    url = sanitize_agent_url(str(tab.get("url") or "")) or "about:blank"
    line = f"{tab.get('id', '?')}{marker}: {title} — {url}"
    if profile and profile != "Default":
        line += f" [profile: {profile}]"
    return line


def _pane_error(result: dict[str, Any]) -> str:
    err = sanitize_agent_text(str(result.get("error") or ""))
    if result.get("tab_closed"):
        return (
            f"Error: {err or 'The browser tab you were using was closed.'} "
            "Call `browser_tabs` to see the open tabs, then `browser_switch_tab` to one "
            "or `browser_new_tab`."
        )
    return f"Error: {err or 'Side-pane browser action failed.'}"


def _pane_result(result: dict[str, Any], message: str) -> str:
    """Format a side-pane action result, including auth-wall pauses."""
    if not result.get("ok"):
        return _pane_error(result)
    return message + _auth_wall_note(result)


_PASSWORD_FIELD_NOTE = (
    "\nNote: this page contains a password/sign-in field. "
    "Call `browser_request_human` if sign-in is required."
)


def _page_title(result: dict[str, Any]) -> str:
    return sanitize_agent_text(str(result.get("title") or "")) or "(untitled)"


def _loaded_note(result: dict[str, Any], url: str) -> str:
    """A successful navigation without an auth wall: final URL, title, password hint."""
    final_url = sanitize_agent_url(str(result.get("url") or url))
    note = f"Loaded {final_url} — {_page_title(result)}"
    if result.get("has_password_field"):
        note += _PASSWORD_FIELD_NOTE
    return note


def _snapshot_params(
    scope: str, ref: str | None, query: str | None, changes_only: bool, offset: int
) -> dict[str, Any]:
    """`snapshot` RPC params, leaving out every default."""
    params: dict[str, Any] = {}
    if scope != "page":
        params["scope"] = scope
    if ref:
        params["ref"] = ref
    if query:
        params["query"] = query
    if changes_only:
        params["changes_only"] = True
    if offset:
        params["offset"] = offset
    return params


def _format_snapshot(result: dict[str, Any]) -> str:
    """A successful `snapshot` reply as URL, title, elements and visible text."""
    url = sanitize_agent_url(str(result.get("url") or ""))
    parts = [f"URL: {url}", f"Title: {_page_title(result)}"]
    if elements := result.get("elements"):
        parts.append(f"Interactive elements:\n{elements}")
    if text := result.get("text"):
        parts.append(f"Visible text:\n{text}")
    return _head("\n\n".join(parts), 16_000)


def _format_console_logs(result: dict[str, Any]) -> str:
    """A successful `console_logs` reply, one sanitized `[LEVEL] message` per entry."""
    entries = result.get("entries") or []
    if not entries:
        return "No console messages or errors recorded."
    lines = []
    for entry in entries:
        if isinstance(entry, dict):
            level = str(entry.get("level") or "log").upper()
            msg = sanitize_agent_text(str(entry.get("message") or ""))
            lines.append(f"[{level}] {msg}")
        else:
            lines.append(sanitize_agent_text(str(entry)))
    return _head("\n".join(lines), 12_000)


def _handoff_note(result: dict[str, Any]) -> str:
    """A successful `request_human` reply: how the handoff ended and where the tab is."""
    url = sanitize_agent_url(str(result.get("url") or ""))
    status = result.get("status") or "resumed"
    return f"Human handoff {status}. Current page: {url} — {_page_title(result)}"


_SnapshotScope = Literal["page", "dialog", "viewport"]
_WaitState = Literal["visible", "enabled", "hidden"]
_WaitTimeout = Annotated[int, Field(ge=0, le=20_000)]


class _WaitConditions(TypedDict, total=False, closed=True):
    text: str
    gone: str
    ref: str
    state: _WaitState
    url_contains: str
    dialog: bool
    download: bool
    timeout_ms: _WaitTimeout


class _FormField(TypedDict, closed=True):
    ref: str
    value: str | bool


_ViewportPreset = Literal["mobile", "tablet", "desktop", "reset"]
# The app refuses sizes outside this range too.
_ViewportSide = Annotated[int, Field(ge=200, le=4000)]


class _ViewportSize(TypedDict, closed=True):
    width: _ViewportSide
    height: _ViewportSide


def _viewport_note(result: dict[str, Any]) -> str:
    """The app's account of a viewport change, sanitized."""
    return sanitize_agent_text(str(result.get("message") or ""))


# A page action: `(action, tab_id, params)` to the app's reply, or an error string when
# the backend refuses before asking. Params arrive without None values.
PageCall = Callable[[str, str, dict[str, Any]], Awaitable[dict[str, Any] | str]]


def _reviewed_text(result: dict[str, Any]) -> str:
    text = sanitize_agent_text(str(result.get("elements") or ""))
    if result.get("reviewed_page"):
        return (
            "User-reviewed page. Scrolling keeps this preview fixed. Request a confirmed click "
            "or type without submit on a [text] ref. Ask for review to see changes:\n" + text
        )
    return f"User-reviewed page text only (no interactive access):\n{text}"


def page_tools(call: PageCall, error: Callable[[dict[str, Any]], str]) -> list[Any]:
    """The page tools both backends share, each taking the tab it acts on first.

    `error` words a failed reply; the backends differ in what a closed tab means.
    The pane hides `tab_id` from the model (`_implicit_tab`) and picks the tab itself.
    """
    from pydantic_ai import BinaryContent, ToolReturn

    async def _reply(
        action: str, tab_id: str, params: dict[str, Any], done: Callable[[dict[str, Any]], Any]
    ) -> Any:
        result = await call(action, tab_id, {k: v for k, v in params.items() if v is not None})
        if isinstance(result, str):
            return result
        if not result.get("ok"):
            return error(result)
        if result.get("read_only") or result.get("reviewed_page"):
            return _reviewed_text(result)
        return done(result)

    async def _action(action: str, tab_id: str, default: str, **params: Any) -> str:
        """An action whose reply is the app's message (or `default`) plus any sign-in pause."""
        return await _reply(
            action,
            tab_id,
            params,
            lambda result: str(result.get("message") or default) + _auth_wall_note(result),
        )

    async def browser_navigate(tab_id: str, url: str) -> str:
        """Open a URL in the browser and wait for it to load.

        Args:
            tab_id: A tab id shared with this message.
            url: Full URL (e.g. `http://localhost:3000` or `https://example.com`).
        """

        def done(result: dict[str, Any]) -> str:
            if result.get("auth_wall"):
                return f"Loaded {sanitize_agent_url(url)}." + _auth_wall_note(result)
            return _loaded_note(result, url)

        return await _reply("navigate", tab_id, {"url": url}, done)

    async def browser_snapshot(
        tab_id: str,
        scope: _SnapshotScope = "page",
        ref: str | None = None,
        query: str | None = None,
        changes_only: bool = False,
        offset: int = 0,
    ) -> str:
        """Return a compact interactive DOM snapshot (`@e1`, `@e2`, ...) and page text.

        Sensitive fields (passwords, OTPs, payment fields, human-filled inputs) are
        always returned as `[REDACTED]`. Narrow by scope, subtree ref (`@eN` or
        cross-origin `@fN:eM`), or text query. Use changes_only to compare with the
        last matching snapshot, and offset to page.
        """
        params = _snapshot_params(scope, ref, query, changes_only, offset)
        return await _reply("snapshot", tab_id, params, _format_snapshot)

    async def browser_find(
        tab_id: str,
        query: str,
        scope: _SnapshotScope = "page",
        ref: str | None = None,
        offset: int = 0,
    ) -> str:
        """Find matching interactive refs and visible text in a page, dialog or subtree."""
        return await browser_snapshot(tab_id, scope=scope, ref=ref, query=query, offset=offset)

    async def browser_screenshot(
        tab_id: str,
        annotate: bool = False,
        viewport: _ViewportPreset | _ViewportSize | None = None,
    ) -> Any:
        """Capture a PNG screenshot of the browser viewport.

        Set annotate to overlay element refs. Sensitive and password fields are masked.
        Set viewport (a preset, or `{width, height}` in CSS px) to resize the tab first,
        as `browser_resize_viewport` does; the size stays until reset.
        """

        def done(result: dict[str, Any]) -> Any:
            encoded = result.get("png_base64")
            if not isinstance(encoded, str) or not encoded:
                return "Error: the browser returned an empty screenshot."
            try:
                png = base64.b64decode(encoded, validate=True)
            except ValueError as error:
                return f"Error: invalid screenshot data ({error})."
            if why := unsendable(png):
                # A large emulated viewport can exceed what any provider accepts.
                return (
                    f"Error: the screenshot is too large to send ({why}). "
                    "Use a smaller viewport with `browser_resize_viewport`."
                )
            url = sanitize_agent_url(str(result.get("url") or ""))
            # The pane binds an empty tab id; the assistant names one of several tabs.
            of_tab = f" of tab {result.get('tab_id') or tab_id}" if tab_id else ""
            note = f"\n{_viewport_note(result)}" if viewport is not None else ""
            return ToolReturn(
                f"Screenshot captured{of_tab}. URL: {url}{note}",
                content=[BinaryContent(data=png, media_type="image/png")],
            )

        params = {"annotate": annotate or None, "viewport": viewport}
        return await _reply("screenshot", tab_id, params, done)

    async def browser_resize_viewport(
        tab_id: str,
        preset: _ViewportPreset | None = None,
        width: _ViewportSide | None = None,
        height: _ViewportSide | None = None,
    ) -> str:
        """Emulate a device viewport so CSS media queries see that size.

        Give a preset (`mobile` 390x844 with a mobile user agent, `tablet` 820x1180,
        `desktop` or `reset` to fill the pane again) or both width and height in CSS px
        (200-4000). The tab keeps the size until reset.
        """
        if preset is not None and (width is not None or height is not None):
            return "Error: give either preset or width and height, not both."
        if preset is None and (width is None or height is None):
            return "Error: give a preset, or both width and height."
        params = {"preset": preset, "width": width, "height": height}
        return await _reply(
            "resize_viewport", tab_id, params, lambda r: _viewport_note(r) or "Viewport updated."
        )

    async def browser_click(
        tab_id: str,
        ref: str,
        wait_for: _WaitConditions | None = None,
        return_snapshot: bool = False,
    ) -> str:
        """Click an element identified by its `@eN` ref from `browser_snapshot`.

        Uses real, trusted input when it can; the result says when it fell back to
        synthetic JS events.

        Args:
            tab_id: A tab id shared with this message.
            ref: Element ref such as `@e3` (or `e3`), or `@f2:e3` inside a frame.
            wait_for: Optional browser_wait_for conditions. A timeout does not undo the click.
            return_snapshot: Include the resulting interactive elements.
        """
        waits = {k: v for k, v in (wait_for or {}).items() if v is not None}
        return await _action(
            "click",
            tab_id,
            f"Clicked {ref}.",
            ref=ref,
            wait_for=waits or None,
            return_snapshot=return_snapshot or None,
        )

    async def browser_type(tab_id: str, ref: str, text: str, submit: bool = False) -> str:
        """Type text into an input or textarea identified by its `@eN` ref.

        Refuses password, OTP, and tainted fields — use `browser_request_human` for logins.
        Types with real key events when it can; the result says which input path ran.

        Args:
            tab_id: A tab id shared with this message.
            ref: Element ref such as `@e5`, or `@f2:e5` inside a frame.
            text: Text to enter into the field.
            submit: Press Enter / submit the enclosing form when True.
        """
        return await _action(
            "type", tab_id, f"Typed into {ref}.", ref=ref, text=text, submit=submit
        )

    async def browser_press(tab_id: str, ref: str, key: str) -> str:
        """Send a key (e.g. Enter, ArrowDown or Shift+Tab) to a nonsensitive control."""
        return await _action("press", tab_id, "Done.", ref=ref, key=key)

    async def browser_select(tab_id: str, ref: str, value: str) -> str:
        """Select an option by value or visible label."""
        return await _action("select", tab_id, "Done.", ref=ref, value=value)

    async def browser_check(tab_id: str, ref: str, checked: bool) -> str:
        """Set the checked state of a checkbox or radio button."""
        return await _action("check", tab_id, "Done.", ref=ref, checked=checked)

    async def browser_hover(tab_id: str, ref: str) -> str:
        """Hover over an element by snapshot ref."""
        return await _action("hover", tab_id, "Done.", ref=ref)

    async def browser_drag(tab_id: str, ref: str, target: str) -> str:
        """Drag an element from its ref to a target ref (same frame for `@fN:eM` refs)."""
        return await _action("drag", tab_id, "Done.", ref=ref, target=target)

    async def browser_scroll_to(tab_id: str, ref: str) -> str:
        """Scroll a referenced element (`@eN` or `@fN:eM`) into view."""
        return await _action("scroll_to", tab_id, "Done.", ref=ref)

    async def browser_fill_form(tab_id: str, fields: list[_FormField]) -> str:
        """Fill 1–30 nonsensitive fields by ref (same frame for `@fN:eM`). Booleans for checks."""
        return await _action("fill_form", tab_id, "Done.", fields=fields)

    async def browser_click_at(tab_id: str, x: float, y: float) -> str:
        """Click at viewport CSS pixels from the top left. Prefer browser_click by ref."""
        return await _action("click_at", tab_id, "Done.", x=x, y=y)

    async def browser_history(tab_id: str, direction: Literal["back", "forward", "reload"]) -> str:
        """Go back, go forward or reload the tab."""
        return await _action("history", tab_id, "Done.", direction=direction)

    async def browser_wait_for(
        tab_id: str,
        text: str | None = None,
        gone: str | None = None,
        ref: str | None = None,
        state: _WaitState | None = None,
        url_contains: str | None = None,
        dialog: bool | None = None,
        download: bool | None = None,
        timeout_ms: _WaitTimeout = 5000,
    ) -> str:
        """Wait for all supplied conditions (at least one, up to 20000 ms).

        Wait for text to appear, gone text to disappear, a main-frame `@eN` ref's state
        (default visible), a URL substring, dialog presence/absence, or a new completed
        download (true). Checks the main frame only; cross-origin `@fN:eM` refs are not
        supported (poll with `browser_snapshot` instead).
        """
        return await _action(
            "wait_for",
            tab_id,
            "Done.",
            text=text,
            gone=gone,
            ref=ref,
            state=state,
            url_contains=url_contains,
            dialog=dialog,
            download=download,
            timeout_ms=timeout_ms,
        )

    async def browser_network(
        tab_id: str, failed_only: bool = False, clear: bool = False, preview: bool = False
    ) -> str:
        """Inspect buffered requests; optionally filter failures, preview or clear after reading.

        On a localhost/loopback dev page, loopback requests also show the full path, redacted
        query and headers, and a short response body excerpt (failures and JSON/text).
        """
        return await _action(
            "network", tab_id, "Done.", failed_only=failed_only, clear=clear, preview=preview
        )

    async def browser_timeline(tab_id: str, clear: bool = False) -> str:
        """Read the tab's event timeline, optionally clearing it after reading."""
        return await _action("timeline", tab_id, "Done.", clear=clear)

    async def browser_scroll(
        tab_id: str, direction: Literal["down", "up", "top", "bottom"] = "down", amount: int = 500
    ) -> str:
        """Scroll the browser viewport.

        Args:
            tab_id: A tab id shared with this message.
            direction: One of `down`, `up`, `top`, `bottom`.
            amount: Pixels to scroll for `up` or `down`.
        """
        return await _action(
            "scroll", tab_id, f"Scrolled {direction}.", direction=direction, amount=amount
        )

    async def browser_console_logs(tab_id: str, clear: bool = False) -> str:
        """Read buffered console messages, JS errors, and failed fetch/XHR requests.

        Args:
            tab_id: A tab id shared with this message.
            clear: Clear the buffer after reading when True.
        """
        return await _reply("console_logs", tab_id, {"clear": clear}, _format_console_logs)

    async def browser_request_human(
        tab_id: str,
        reason: str,
        kind: Literal["manual", "login", "approval"] = "manual",
        ref: str | None = None,
        resume_on_navigation: bool = False,
        next_step: str | None = None,
    ) -> str:
        """Pause and hand control of the browser to the user.

        Use this whenever a page needs sign-in, 2FA/OTP, a passkey, a CAPTCHA,
        or manual confirmation. Blocks until resumed or cancelled.

        Args:
            tab_id: A tab id shared with this message.
            reason: Short explanation shown in the browser pane banner.
            kind: Manual help, login, or explicit approval.
            ref: Optional main-frame `@eN` control needing attention.
            resume_on_navigation: Offer user opt-in on manual handoffs only.
            next_step: What you plan to do after resuming.
        """
        params = {
            "reason": reason,
            "kind": kind if kind != "manual" else None,
            "ref": ref or None,
            # A login or approval always needs an explicit resume.
            "resume_on_navigation": (resume_on_navigation and kind == "manual") or None,
            "next_step": next_step or None,
        }
        return await _reply("request_human", tab_id, params, _handoff_note)

    return [
        browser_navigate,
        browser_snapshot,
        browser_find,
        browser_screenshot,
        browser_resize_viewport,
        browser_click,
        browser_type,
        browser_press,
        browser_select,
        browser_check,
        browser_hover,
        browser_drag,
        browser_scroll_to,
        browser_fill_form,
        browser_click_at,
        browser_history,
        browser_wait_for,
        browser_network,
        browser_timeline,
        browser_scroll,
        browser_console_logs,
        browser_request_human,
    ]


def _implicit_tab(tool: Callable[..., Any]) -> Callable[..., Any]:
    """`tool` with its leading `tab_id` bound, so the model never sees the parameter.

    Pydantic AI reads a partial's remaining signature and the wrapped function's
    docstring; it names the tool by `__name__`, which a partial lacks.
    """
    bound = partial(tool, "")
    bound.__name__ = bound.__qualname__ = tool.__name__  # type: ignore[attr-defined]
    return bound


def pane_browser_capability(pcode: Any):
    """Capability exposing Pcode.app's side-pane WKWebView browser over host RPC."""
    from pydantic_ai.capabilities import Capability

    from pcode.browser_workflows import PaneWorkflows

    def _off() -> bool:
        return not (browser.STATE.enabled and browser.STATE.pane)

    # The tab the agent works in. Every page action names it, so a user switching tabs in
    # the pane between a snapshot and a click can't send `@eN` refs to another page. Unset
    # until the first result names a tab (the active one then), or after the tab closed.
    pinned: str | None = None

    async def _rpc(action: str, params: dict[str, Any] | None = None) -> dict[str, Any]:
        """A page action on the pinned tab (the active tab while nothing is pinned)."""
        nonlocal pinned
        if _off():
            return {"ok": False, "error": "Side-pane browser control is off."}
        params = dict(params or {})
        if pinned is not None:
            params.setdefault("tab_id", pinned)
        result = await pcode.ui.browser_action(action, params)
        if result.get("tab_closed"):
            pinned = None
        elif pinned is None and isinstance(result.get("tab_id"), str):
            pinned = result["tab_id"]
        return result

    async def _tab_call(action: str, params: dict[str, Any] | None = None) -> dict[str, Any]:
        """A tab-management action, which names its own tab (or none)."""
        if action != "tabs" and (workflows.busy or workflows.recording):
            return {"ok": False, "error": "Finish the workflow before changing tabs."}
        if _off():
            return {"ok": False, "error": "Side-pane browser control is off."}
        return await pcode.ui.browser_action(action, params or {})

    workflows = PaneWorkflows(_rpc)

    async def _page_call(action: str, _tab_id: str, params: dict[str, Any]) -> dict[str, Any]:
        # Page actions go through the workflow recorder; `_rpc` picks the tab.
        return await workflows.call(action, params)

    async def _action(action: str, **params: Any) -> str:
        result = await workflows.call(action, {k: v for k, v in params.items() if v is not None})
        return _pane_result(result, str(result.get("message") or "Done."))

    async def browser_downloads() -> str:
        """List download status for this tab."""
        return await _action("downloads")

    async def browser_upload(ref: str, paths: list[str]) -> str:
        """Open a main-frame `@eN` file input's picker (cross-origin `@fN:eM` refs unsupported).

        Paths are suggestions only; the user chooses files.
        """
        return await _action("upload", ref=ref, paths=paths)

    async def browser_tabs() -> str:
        """List the side-pane browser's tabs: ids, titles, URLs, and their profiles.

        Tabs marked `agent control off` belong to a profile the user keeps from you.
        """
        result = await _tab_call("tabs")
        if not result.get("ok"):
            return _pane_error(result)
        tabs = [t for t in result.get("tabs") or [] if isinstance(t, dict)]
        if not tabs:
            return "No tabs open."
        return "\n".join(format_tab(t, pinned) for t in tabs)

    async def browser_new_tab(url: str = "", background: bool = False) -> str:
        """Open a new tab and target it for later tools.

        Args:
            url: Optional URL to load in the new tab (waits for it to load).
            background: Leave the user's visible tab unchanged.
        """
        nonlocal pinned
        params: dict[str, Any] = {"url": url} if url else {}
        if background:
            params["background"] = True
        result = await _tab_call("new_tab", params)
        tab_id = result.get("tab_id") or (result.get("tab") or {}).get("id")
        if isinstance(tab_id, str):
            # The tab is open even when its page failed to load.
            pinned = tab_id
        if not result.get("ok"):
            status = "in the background" if background else "and active"
            opened = f" (tab {tab_id} is open {status})" if tab_id else ""
            return _pane_error(result) + opened
        if result.get("read_only") or result.get("reviewed_page"):
            return _reviewed_text(result)
        if not url:
            status = "in the background" if background else "active"
            return f"Opened a blank tab ({tab_id or '?'}); it is now {status}."
        final_url = sanitize_agent_url(str(result.get("url") or url))
        note = f"Opened tab {tab_id or '?'}: {final_url} — {_page_title(result)}"
        if result.get("has_password_field") and not result.get("auth_wall"):
            note += _PASSWORD_FIELD_NOTE
        return _pane_result(result, note)

    async def browser_switch_tab(tab_id: str, background: bool = False) -> str:
        """Target another tab for later browser tools.

        Args:
            tab_id: Tab id from `browser_tabs`.
            background: Leave the user's visible tab unchanged.
        """
        nonlocal pinned
        params: dict[str, Any] = {"tab_id": tab_id}
        if background:
            params["background"] = True
        result = await _tab_call("switch_tab", params)
        if not result.get("ok"):
            return _pane_error(result)
        canonical = result.get("tab_id") or (result.get("tab") or {}).get("id")
        pinned = canonical if isinstance(canonical, str) else tab_id
        return f"Switched to {format_tab(result.get('tab') or {})}"

    async def browser_close_tab(tab_id: str) -> str:
        """Close a tab. Closing the last tab leaves a blank one.

        Args:
            tab_id: Tab id from `browser_tabs`.
        """
        nonlocal pinned
        result = await _tab_call("close_tab", {"tab_id": tab_id})
        if not result.get("ok"):
            if result.get("tab_closed") and pinned is not None:
                if pinned.lower() == tab_id.strip().lower():
                    pinned = None
            return _pane_error(result)
        closed = result.get("closed")
        if pinned is not None and (pinned == closed or pinned.lower() == tab_id.strip().lower()):
            # Later tools use the active tab (and stay on it) until you pick another.
            pinned = None
        active = format_tab(result.get("active_tab") or {}, pinned)
        return f"Closed tab {closed or tab_id}. Active tab: {active}"

    return Capability(
        id="browser",
        tools=[
            *(_implicit_tab(tool) for tool in page_tools(_page_call, _pane_error)),
            browser_downloads,
            browser_upload,
            workflows.browser_workflow,
            browser_tabs,
            browser_new_tab,
            browser_switch_tab,
            browser_close_tab,
        ],
        instructions=PANE_BROWSER_INSTRUCTIONS,
    )
