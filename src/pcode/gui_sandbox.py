"""The GUI Sandbox's agent tools: apps on Pcode.app's virtual display, driven over RPC.

Every tool sends one `gui_action` to the attached Pcode.app, which owns the
display, the per-session allowlist and the user's approval of each app. The protocol
(actions, params, replies, error codes) is `dev/gui-sandbox.md`.
"""

import asyncio
import base64
from typing import Annotated, Any, Literal

from pydantic import Field

from pcode import tool_pictures
from pcode.agent_redact import sanitize_agent_text
from pcode.app_control import CONTROL
from pcode.bridged_shell import ACT_SECONDS, CALL_ARRIVED, MAX_WAIT_SECONDS
from pcode.images import unsendable
from pcode.models import runs_own_loop
from pcode.steering import WaitEnded, steering_mark, wait_unless_steered

DESCRIPTION = (
    "Open and drive macOS apps on a private virtual display (screenshots, clicks, typing, video)."
)

INSTRUCTIONS = """\
The GUI Sandbox runs macOS apps you open on a private virtual display owned by \
Pcode.app, so you can use them without touching the user's screen. Open an app \
with `gui_launch`, then loop: `gui_screenshot` to see it, `gui_tree` to get \
element refs (`@gN`), and act with `gui_click`, `gui_type`, `gui_press`, `gui_paste` or \
`gui_scroll`. Prefer refs over coordinates, and fetch a fresh tree after the UI \
changes. Where the tree lists `actions=` for an element, `gui_click` with its ref and \
`action` does that to exactly that element: surer than a menu or a shortcut. Attach files \
with `gui_paste`, never by changing the clipboard yourself: it is the user's. \
The user can use the apps too, or take them over: your actions then wait \
until they hand them back. Taking over also ends a recording. For a changed look, take \
`gui_screenshot` with `close_up` before and after, with the app in the same state. For a \
user flow, record it: `gui_record` with `start`, act it out, then `stop`. \
For an animation or transition, record with `smooth`, the same steps before and after \
the change, and show the two in a `compare` block, each with what to notice. Every \
capture says where it is saved: look at it before you put it in your final answer. \
Coordinates and tree bounds are pixels in the 1440x810 screenshot. Only \
apps you opened in this session can be targeted, and Pcode asks the user about each; never \
try to reach other apps. An app the user already has open may allow no second copy: \
`gui_launch` then gives you theirs and says so. It holds their real accounts and unfinished \
work, so change nothing they didn't ask for. Close your apps with `gui_close` when you are \
done; theirs goes back to their screen and stays open."""

GUI_SANDBOX_NEEDS_APP = "The GUI Sandbox requires an attached Pcode.app window."

Button = Literal["left", "right", "middle"]
Modifier = Literal["cmd", "shift", "option", "control", "fn"]
MaxNodes = Annotated[int, Field(ge=1, le=400)]
Clicks = Annotated[int, Field(ge=1, le=3)]

# What acts on the app as the agent last saw it, so never after the user has had it.
_INPUT = frozenset({"click", "perform", "type", "paste", "press", "scroll"})
_LOOKS = frozenset({"tree", "screenshot"})
_POLL_SECONDS = 0.5
# How long an attached app has to say whether it runs the session's sandbox apps.
_STATUS_SECONDS = 3.0

_STILL_THEIRS = (
    "Nothing was done: the user has taken over the app, and sent a message before handing it back. "
    "Do what the message says. If you need the app for it, tell them you are waiting for "
    "**Hand Back** and end your turn; you are told when they press it."
)
_STILL_THEIRS_LATER = (
    "Nothing was done: the user has taken over the app and still has it. Do what you can without "
    "it, then tell them you are waiting for **Hand Back** and end your turn; you are told when "
    "they press it."
)
_STILL_USING = (
    "Nothing was done: the user is still using the app. Call again to keep waiting, or carry on "
    "with something else first."
)
_MESSAGED = (
    "Nothing was done: the user was using the app and sent a message. Do what it says. The app is "
    "yours again; take a fresh look before you act there."
)
_HANDED_BACK = (
    "Nothing was done: the user was using the app, and has just let you have it back. Take a "
    "fresh look with `gui_tree` or `gui_screenshot`, then act on what you see."
)

_PERMISSION_NAMES = {"accessibility": "Accessibility", "screen_recording": "Screen Recording"}


def gui_unavailable(error: str = GUI_SANDBOX_NEEDS_APP) -> dict[str, Any]:
    """The reply when no Pcode.app can take the action (a Python-only `code`)."""
    return {"ok": False, "code": "unavailable", "error": error}


def _gui_slow(starts_recording: bool) -> dict[str, Any]:
    """The reply when a call must end before the app's does (a Python-only `code`)."""
    check = (
        "it may be recording: end that with `gui_record` and `stop` before you start another."
        if starts_recording
        else "take a fresh look with `gui_tree` before you act or repeat it."
    )
    return {
        "ok": False,
        "code": "slow",
        "error": (
            "Pcode.app has not answered yet; it may be asking the user something. The action can "
            f"still happen, so {check}"
        ),
    }


async def gui_app_first(clients: list) -> list:
    """The host's `clients`, with the one running this session's sandbox apps in front.

    An old Pcode.app can stay attached beside a new one, and only the one that launched an
    app can see or close it. Asked each time, since a reconnect makes a new client; one too
    busy to answer is as it last said.
    """
    from pcode.rpc import RemoteError

    async def has_apps(client) -> bool:
        try:
            async with asyncio.timeout(_STATUS_SECONDS):
                status = await client.peer.request("gui_action", "status", {})
        except TimeoutError:
            return client.has_gui_apps
        except ConnectionError, RemoteError:
            return False
        # A recording outlives its app until the agent collects it.
        client.has_gui_apps = isinstance(status, dict) and bool(
            status.get("apps") or status.get("uncollected")
        )
        return client.has_gui_apps

    owners = await asyncio.gather(*map(has_apps, clients))
    ranked = sorted(zip(owners, clients, strict=True), key=lambda pair: not pair[0])
    return [client for _, client in ranked]


def format_gui_error(result: dict[str, Any]) -> str:
    """Word a failed reply for the model: the app's sentence plus what to do next."""
    err = sanitize_agent_text(str(result.get("error") or "")) or "GUI Sandbox action failed."
    code = result.get("code")
    if code == "permission":
        name = _PERMISSION_NAMES.get(
            str(result.get("permission")), "Accessibility and Screen Recording"
        )
        # macOS renames these lists, so the app says where to look on this version.
        pane = f" > {result['pane']}" if result.get("pane") else ""
        steps = f" ({result['steps']})" if result.get("steps") else ""
        hint = (
            f"Pcode is missing the {name} permission. Ask the user to grant it to Pcode in "
            f"System Settings > Privacy & Security{pane}{steps}, then retry."
        )
    else:
        hint = {
            "disabled": (
                "The user can allow it in Pcode.app under Settings > Agents > GUI Sandbox."
            ),
            "declined": "Don't retry, and don't reach the app another way.",
            "denied": (
                "Don't reach it another way. The user can change it in Pcode.app under "
                "Settings > Agents > GUI Sandbox."
            ),
            "in_use": "Carry on without it, or try again later.",
            "not_allowed": "Only apps launched with `gui_launch` in this session can be targeted.",
            "stale_ref": "Call `gui_tree` again for fresh refs.",
            "paused": "The user paused you or took over the app; stop and wait for them.",
            "secure_field": (
                "Never type into password fields; ask the user to enter it themselves."
            ),
            "no_app": "Call `gui_launch` first.",
            "locked": (
                "Don't retry now: do what you can without the app, then ask the user to unlock "
                "the Mac and end your turn."
            ),
            "unanswered": (
                "Ask the user to answer the GUI Sandbox prompt in Pcode.app, then retry."
            ),
        }.get(str(code), "")
    return f"Error: {err} {hint}".rstrip()


def _show_recording(result: dict[str, Any]) -> str:
    """How to show a saved recording, when the reply carries one."""
    path = result.get("path")
    if not isinstance(path, str) or not path:
        return ""
    return (
        " To show it by itself, put this on a line of its own in your final answer: "
        f"![what the video shows](<{path}>)"
    )


def gui_sandbox_capability(pcode: Any):
    """Capability with the `gui_*` tools, sending each action through `pcode.ui.gui_action`."""
    from pydantic_ai import BinaryContent, RunContext, Tool, ToolReturn
    from pydantic_ai.capabilities import Capability

    async def _handed_back() -> dict[str, Any]:
        # `status` answers whoever has the app, and touches nothing (a `tree` replaces refs).
        while (status := await pcode.ui.gui_action("status", {})).get("paused"):
            await asyncio.sleep(_POLL_SECONDS)
        return status

    async def _act(action: str, sent: dict[str, Any], deadline: float | None) -> dict[str, Any]:
        try:
            async with asyncio.timeout_at(deadline):
                return await pcode.ui.gui_action(action, sent)
        except TimeoutError:
            starts_recording = action == "record" and sent["on"]
            if starts_recording:  # If it did, a take-over must say that it ended.
                CONTROL.recorded(True)
            return _gui_slow(starts_recording)

    async def _call(ctx, action: str, **params: Any) -> dict[str, Any] | str:
        """Send an action with unset params dropped; a failure comes back worded."""
        sent = {k: v for k, v in params.items() if v is not None}
        since = steering_mark(ctx)
        # A CLI that runs its own loop drops a call that takes too long, so end it first and
        # say why. Nothing else limits how long the user may take.
        deadline = hand_back_by = None
        if runs_own_loop(getattr(ctx, "model", None)):
            now = asyncio.get_running_loop().time()
            arrived = CALL_ARRIVED.get()
            deadline = (now if arrived is None else arrived) + MAX_WAIT_SECONDS
            # Told once already, it gets the same answer without another long wait.
            told = CONTROL.told_to_stop(ctx.run_id)
            hand_back_by = now if told else deadline - ACT_SECONDS
        result = await _act(action, sent, deadline)
        if result.get("code") == "paused":
            try:
                async with asyncio.timeout_at(hand_back_by):
                    status = await wait_unless_steered(ctx, _handed_back(), since=since)
            except (WaitEnded, TimeoutError) as ended:
                messaged = isinstance(ended, WaitEnded)
                if not (await pcode.ui.gui_action("status", {})).get("held"):
                    return CONTROL.with_recording(_MESSAGED if messaged else _STILL_USING)
                CONTROL.gave_up_waiting(ctx.run_id)
                return CONTROL.with_recording(_STILL_THEIRS if messaged else _STILL_THEIRS_LATER)
            if not status.get("ok"):
                return format_gui_error(status)
            if "paused" not in status:  # An older app: there is no telling when they are done.
                return format_gui_error(result)
            # One the user quit themselves leaves nothing to look at, but maybe a recording.
            if action in _INPUT or (action == "close" and status.get("apps")):
                CONTROL.told()  # This says it.
                return CONTROL.with_recording(_HANDED_BACK)
            result = await _act(action, sent, deadline)
        if not result.get("ok"):
            unknown = result.get("code") in ("unavailable", "slow")
            if action == "record" and not sent["on"] and not unknown:
                CONTROL.recorded(False)  # Nothing left to collect.
            return format_gui_error(result)
        if action == "record":
            CONTROL.recorded(sent["on"])
        elif action == "close" and result.get("path"):
            CONTROL.recorded(False)
        if action in _LOOKS:
            CONTROL.looked()
        elif action != "record":  # Collecting one works even while the user has the apps.
            CONTROL.acted()
        return result

    async def _message(ctx, action: str, default: str, **params: Any) -> str:
        result = await _call(ctx, action, **params)
        if isinstance(result, str):
            return result
        return sanitize_agent_text(str(result.get("message") or "")) or default

    async def gui_launch(
        ctx: RunContext, app_path_or_bundle: str, args: list[str] | None = None
    ) -> str:
        """Open an app on the GUI Sandbox's virtual display.

        Starts a new copy. If the app is open and allows only one, you get the open one.

        Args:
            app_path_or_bundle: An `.app` path, an executable path, a bundle id, or
                `simulator` (iOS Simulator, when the user allows it).
            args: Command-line arguments for the app. For `simulator`, the UDID of a
                booted one: create your own with `xcrun simctl create`. With Xcode 27
                and later it only takes single clicks on what `gui_tree` lists, typing
                and page scrolling, and never quit Device Hub: that shuts down every
                simulator.
        """
        result = await _call(ctx, "launch", target=app_path_or_bundle, args=args or [])
        if isinstance(result, str):
            return result
        name = sanitize_agent_text(str(result.get("name") or app_path_or_bundle))
        message = sanitize_agent_text(str(result.get("message") or ""))
        if result.get("already_open"):
            return message
        line = (
            f"Launched {name} (pid {result.get('pid', '?')}, {result.get('windows', 0)} windows)."
        )
        return f"{line} {message}".rstrip()

    async def gui_screenshot(ctx: RunContext, close_up: bool = False) -> Any:
        """Capture the virtual display as a 1440x810 PNG, the space all coordinates use.

        Args:
            close_up: Only your apps' windows, sharp enough to read small text, such
                as on a phone. For looking, not for coordinates: act by ref then.
        """
        result = await _call(ctx, "screenshot", close_up=close_up or None)
        if isinstance(result, str):
            return result
        encoded = result.get("png_base64")
        if not isinstance(encoded, str) or not encoded:
            return "Error: the GUI Sandbox returned an empty screenshot."
        try:
            png = base64.b64decode(encoded, validate=True)
        except ValueError as error:
            return f"Error: invalid screenshot data ({error})."
        if why := unsendable(png):
            return f"Error: the screenshot is too large to send ({why})."
        size = f"{result.get('width', 1440)}x{result.get('height', 810)}"
        message = sanitize_agent_text(str(result.get("message") or ""))
        image = BinaryContent(data=png, media_type="image/png")
        saved = await asyncio.to_thread(tool_pictures.saved_note, image)
        return ToolReturn(
            f"Screenshot captured ({size}). {message}".rstrip() + saved, content=[image]
        )

    async def gui_record(
        ctx: RunContext, action: Literal["start", "stop"], smooth: bool = False
    ) -> str:
        """Record a video of your apps on the virtual display, to show the user.

        Clicks, keys and scrolling are marked on the video and still stretches are
        cut, so take the time you need between steps. `stop` returns the saved
        file. Only record what is worth watching: get the app ready first, then
        record the part that matters.

        Args:
            action: `start`, or `stop` to save it.
            smooth: Start at 60 frames a second instead of 15, when how something
                moves is what matters.
        """
        start = action == "start"
        result = await _call(ctx, "record", on=start, smooth=(start and smooth) or None)
        if isinstance(result, str):
            return result
        message = sanitize_agent_text(str(result.get("message") or "")) or "Done."
        return f"{message}{_show_recording(result)}"

    async def gui_tree(ctx: RunContext, query: str | None = None, max_nodes: MaxNodes = 120) -> str:
        """List the launched apps' accessibility elements with `@gN` refs.

        Bounds are `[x,y wxh]` in the 1440x810 screenshot's pixels. Refs are valid
        until the next `gui_tree` call.

        Args:
            query: Text to filter elements by.
            max_nodes: Maximum number of elements to return.
        """
        result = await _call(ctx, "tree", query=query, max_nodes=max_nodes)
        if isinstance(result, str):
            return result
        tree = sanitize_agent_text(str(result.get("tree") or "")) or "(no elements)"
        # The app says so itself, and why.
        if result.get("truncated") and "\n…" not in tree:
            tree += f"\n(truncated at {result.get('count', max_nodes)} elements; narrow with query)"
        return tree

    async def gui_click(
        ctx: RunContext,
        ref: str | None = None,
        x: int | None = None,
        y: int | None = None,
        button: Button = "left",
        clicks: Clicks = 1,
        action: str | None = None,
    ) -> str:
        """Click an element by `@gN` ref from the latest `gui_tree`, or at x, y.

        Give either ref or both x and y (pixels in the 1440x810 screenshot).

        Args:
            ref: Element ref such as `@g3`.
            x: Horizontal pixel in the screenshot.
            y: Vertical pixel in the screenshot.
            button: Mouse button.
            clicks: 1 for a click, 2 for a double click, 3 for a triple click.
            action: Instead of clicking, do one of the `actions=` that `gui_tree` lists
                for the ref.
        """
        if action is not None:
            if ref is None or x is not None or y is not None:
                return "Error: an action needs a ref, and no x and y."
            return await _message(ctx, "perform", "Done.", ref=ref, name=action)
        point = x is not None or y is not None
        if ref is not None and point:
            return "Error: give either ref or x and y, not both."
        if ref is None and (x is None or y is None):
            return "Error: give a ref from `gui_tree`, or both x and y."
        return await _message(
            ctx, "click", "Clicked.", ref=ref, x=x, y=y, button=button, clicks=clicks
        )

    async def gui_type(
        ctx: RunContext, text: str, ref: str | None = None, submit: bool = False
    ) -> str:
        """Type text into the focused element, or into the `@gN` ref given.

        Args:
            text: The text to type.
            ref: Element ref from the latest `gui_tree` to focus first. A single-line
                field's old text is replaced; a text area keeps its text.
            submit: Press Return afterwards.
        """
        return await _message(ctx, "type", "Typed.", text=text, ref=ref, submit=submit)

    async def gui_press(ctx: RunContext, key: str, modifiers: list[Modifier] | None = None) -> str:
        """Press a key, optionally with modifiers (e.g. key `s` with `["cmd"]`).

        Args:
            key: A key name such as `return`, `escape`, `tab`, `left`, `f5`, or a character.
            modifiers: Modifier keys held during the press.
        """
        return await _message(ctx, "press", "Pressed.", key=key, modifiers=modifiers or [])

    async def gui_paste(ctx: RunContext, paths: list[str], ref: str | None = None) -> str:
        """Paste files, such as pictures to attach, into the focused element or the ref given.

        The user's clipboard is put back afterwards.

        Args:
            paths: The files, pasted together.
            ref: Element ref from the latest `gui_tree` to focus first.
        """
        return await _message(ctx, "paste", "Pasted.", paths=paths, ref=ref)

    async def gui_scroll(ctx: RunContext, x: int, y: int, dx: int = 0, dy: int = 0) -> str:
        """Scroll at x, y (pixels in the 1440x810 screenshot); positive dy scrolls down.

        Args:
            x: Horizontal pixel to scroll at.
            y: Vertical pixel to scroll at.
            dx: Horizontal scroll amount in pixels.
            dy: Vertical scroll amount in pixels.
        """
        return await _message(ctx, "scroll", "Scrolled.", x=x, y=y, dx=dx, dy=dy)

    async def gui_close(ctx: RunContext, pid: int | None = None) -> str:
        """Close an app, or all of this session's apps when pid is omitted.

        One the user already had open is given back instead of quit.
        """
        result = await _call(ctx, "close", pid=pid)
        if isinstance(result, str):
            return result
        message = sanitize_agent_text(str(result.get("message") or ""))
        closed = ", ".join(str(p) for p in result.get("closed") or []) or "none"
        return f"{message or f'Closed: {closed}.'}{_show_recording(result)}"

    # Calls made together run one at a time, in the order the model wrote them: a screenshot
    # beside a launch is of the app it launched, and one beside a click shows what it did. A
    # lock can't do that: calls started together reach it in any order.
    tools = [
        gui_launch,
        gui_screenshot,
        gui_record,
        gui_tree,
        gui_click,
        gui_type,
        gui_press,
        gui_paste,
        gui_scroll,
        gui_close,
    ]
    return Capability(
        id=pcode.id,
        tools=[Tool(tool, takes_ctx=True, sequential=True) for tool in tools],
        instructions=INSTRUCTIONS,
        description=DESCRIPTION,
        defer_loading=True,
    )
