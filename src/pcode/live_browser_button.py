"""Opening and quitting the live browser from Pcode.app's title bar.

`/browser live` waits for a turn to end. The button opens the browser at once, even mid-turn
or before the session has a model; the agent gets its tools when it can next be reloaded.
"""

from pcode.live_browser import LiveBrowser


async def switch(controller, enabled: bool) -> dict[str, object]:
    try:
        await (_open(controller) if enabled else _quit(controller))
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
            raise ValueError("The agent is using another browser. Type /browser off first.")
    action = getattr(controller.view, "browser_action", None)
    if action is None:
        raise ValueError("The live browser requires an attached Pcode.app window.")
    if not STATE.enabled:
        STATE.live = STATE.live or LiveBrowser()
        STATE.enabled = True
        _reload(controller)
    live = STATE.live
    try:
        STATE.open()
        await STATE.arm()
        await STATE.ensure_chrome()
        params = {"chrome": live.chrome_url, "control": live.control_url, "reveal": True}
        shown = await action("live_open", params)
        if not (isinstance(shown, dict) and shown.get("ok")):
            raise RuntimeError(str((shown or {}).get("error") or "Could not show the browser."))
    except Exception:
        if not live.running:  # Nothing to show: leave the button ready to try again.
            STATE.enabled = False
            await STATE.close()
        raise
    finally:
        if controller.reload_requested:
            await controller.reload_extensions()


async def _quit(controller) -> None:
    from pcode.browser import STATE

    if STATE.live is None or not STATE.enabled:
        return
    STATE.enabled = False
    _reload(controller)
    if controller.reload_requested:
        await controller.reload_extensions()  # Its setup closes Chrome: no agent holds the tools.
    elif not _has_agent(controller):
        await STATE.close()


def _has_agent(controller) -> bool:
    return bool(controller.model) and hasattr(controller.runtime, "replace_agent")


def _reload(controller) -> None:
    """Give the agent the browser's tools, or take them: now, or once it can be reloaded."""
    if _has_agent(controller):
        controller.request_extension_reload()
    else:
        controller.reload_pending = True  # Still starting, or no model chosen yet.
