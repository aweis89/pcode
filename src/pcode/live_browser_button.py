"""Opening, quitting and leaving the live browser from Pcode.app.

`/browser` in a terminal waits for a turn to end. This opens the browser at once, even mid-turn
or before the session has a model; the agent gets its tools when it can next be reloaded.
"""

import asyncio
import logging

from pcode.live_browser import LiveBrowser

_log = logging.getLogger(__name__)


async def switch(controller, enabled: bool, window: str | None = None) -> dict[str, object]:
    try:
        if enabled:
            await _open(controller)
        elif window is None:
            await _quit(controller)
        else:
            await _move_to_window(controller, window)
    except Exception as exc:  # noqa: BLE001 - shown where the browser would be.
        return {"ok": False, "error": str(exc) or type(exc).__name__}
    finally:
        controller.view.session_changed()
    return {"ok": True}


async def _open(controller) -> None:
    from pcode import remote_profile
    from pcode.browser import STATE

    if STATE.live is None:
        if remote_profile.active() is not None:
            raise ValueError("The live browser is unavailable on remote hosts.")
        if "browser" in getattr(controller.extensions, "disabled", ()):
            raise ValueError("The browser extension is disabled in this session.")
        if STATE.enabled or STATE.session is not None:
            which = "your own browser" if STATE.attached else "a browser window of its own"
            raise ValueError(f"The agent is using {which}. Type /browser off first.")
    action = getattr(controller.view, "browser_action", None)
    if action is None:
        raise ValueError("The live browser requires an attached Pcode.app window.")
    if not STATE.enabled:
        STATE.live = STATE.live or LiveBrowser(controller.workspace)
        STATE.enabled = True
        _reload(controller)
    live = STATE.live
    try:
        STATE.open()
        await STATE.arm()
        await STATE.ensure_chrome()
        shown = await action("live_open", live.for_app(reveal=True))
        if not (isinstance(shown, dict) and shown.get("ok")):
            raise RuntimeError(str((shown or {}).get("error") or "Could not show the browser."))
    except Exception:
        if not live.running:  # Nothing to show: leave the button ready to try again.
            STATE.enabled = False
            _reload(controller)  # The agent may hold its tools from before it crashed.
            await STATE.close()
        raise
    finally:
        await _apply_reload(controller)


async def _quit(controller) -> None:
    from pcode.browser import STATE

    if STATE.live is None or not STATE.enabled:
        return
    STATE.enabled = False
    # An agent waiting for the user to hand it back would wait for ever.
    await STATE.live.cancel_request()
    _reload(controller)
    await _apply_reload(controller)  # Its setup closes Chrome: no agent holds the tools.
    if not _has_agent(controller):
        await STATE.close()


async def _move_to_window(controller, url: str) -> None:
    """Put the agent on a window like a terminal's `/browser` opens, for what a hidden browser
    can't do. Its logins are its own: the live browser's go when that closes."""
    from pcode.browser import STATE, BrowserState

    live = STATE.live

    def check() -> None:
        if STATE.live is None or STATE.live is not live or not STATE.enabled:
            raise ValueError("The browser isn't open.")
        # A side question drives the browser too, on tools a reload doesn't change.
        if (
            controller.turns.running
            or controller.turns.starting
            or controller.side_questions.asides.running
        ):
            raise ValueError("The agent is working. Try again when it's done.")
        if live.saving_logins:
            raise ValueError("The browser is still saving logins. Try again in a moment.")

    check()
    # Ready before the live one goes, so a window that won't open loses nothing.
    window = BrowserState()
    window.enabled = True
    try:
        window.open()
        await window.arm()
        await window.ensure_chrome()
        page = url if url.startswith(("http://", "https://")) else "about:blank"
        said = await window.toolset.navigate(page)
        if window.session.page is None:  # It says so rather than raise.
            raise RuntimeError(said)
        check()  # That took a while: they may have quit it, or Ctrl+C let a message through.
    except BaseException:
        await window.close()
        raise
    # All at once, so that one of them always owns each browser.
    old = BrowserState()
    vars(old).update(vars(STATE))
    vars(STATE).update(vars(window))
    _reload(controller)
    try:
        # Finished even if the app that asked goes away meanwhile.
        await asyncio.shield(asyncio.create_task(old.close()))
    except Exception as error:  # noqa: BLE001 - the window is open, which is what they asked for.
        _log.warning("Could not close the live browser cleanly: %s", error)
    finally:
        await _apply_reload(controller)


async def _apply_reload(controller) -> None:
    if not controller.reload_requested:
        return
    try:
        await controller.reload_extensions()
    except Exception:
        controller.reload_pending = True  # The next turn tries again.
        raise


def _has_agent(controller) -> bool:
    return bool(controller.model) and hasattr(controller.runtime, "replace_agent")


def _reload(controller) -> None:
    """Give the agent the browser's tools, or take them: now, or once it can be reloaded."""
    if _has_agent(controller):
        controller.request_extension_reload()
    else:
        controller.reload_pending = True  # Still starting, or no model chosen yet.
