"""A real Chrome the model can drive, with the user logging in by hand.

Off by default and per conversation. `/browser` opens a window here; Pcode.app takes that
one itself and shows a browser beside the conversation (`pcode.live_browser_button`). Until
then the tools are deferred, and `browser_request` has Pcode.app ask the user for a browser.
Once they pick one, the tools work in that same turn. Either way the agent gets Harness's
eighteen Playwright tools plus `browser_open`, `browser_tabs`, `save_file` and `upload_file`,
and a `browser` sub-agent (from the next turn, if asked for) that runs multi-step flows without
the page text landing in the parent's context. `/browser off` closes it and
removes the tools.

The browser is the user's own Chrome, started with a debugging port and a
profile of its own that keeps logins between pcode sessions; `/browser attach`
joins the Chrome the user already has open instead (see `pcode.browser`).
The window is visible on purpose: a sign-in page is left to the user, who logs
in there and says so in the next message, and the user sees what the model
does with that session afterwards. There is no sandbox around it beyond the address bar: a
page the model reads can tell it to do things with the user's login, which is
the trade-off of turning this on.

The state itself lives in `pcode.browser`, since `/reload` re-imports this file.
Copy this file to `~/.config/pcode/extensions/browser.py` to change defaults;
an empty `setup` removes the feature.
"""

import asyncio
from functools import cached_property
from pathlib import Path
from uuid import uuid4

from pydantic_ai import RunContext
from pydantic_ai.toolsets import AbstractToolset

from pcode import notifications as notif
from pcode import remote_profile, sandbox
from pcode.bridged_shell import CALL_ARRIVED, MAX_WAIT_SECONDS
from pcode.browser import STATE, TAB_MARK, declared_toolset, show_remote_debugging_toggle
from pcode.conversation_ids import base_conversation
from pcode.models import runs_own_loop
from pcode.sessions import session_title
from pcode.steering import WaitEnded, steering_mark, wait_unless_steered
from pcode.worker_channel import current_worker

DELEGATE_INSTRUCTIONS = (
    "A `browser` sub-agent shares the same browser window and login. Delegate to it "
    "when a browsing task takes several steps and you only need the outcome (find a "
    "value, verify a flow works, reproduce a bug), so page text stays out of this "
    "conversation. Drive the browser yourself for a single check or a screenshot, "
    "and whenever a page needs the user to sign in."
)

LOGIN_INSTRUCTIONS = {
    "attach": (
        "This is the user's own Chrome: every site they are signed in to is already "
        "signed in here, so just `navigate`."
    ),
    "own": (
        "The browser profile persists between conversations, so a site the user logged "
        "in to before is still logged in; just `navigate`."
    ),
}

SIGN_IN_INSTRUCTIONS = (
    "When a page turns out to be a sign-in page, never type credentials. Call "
    "`browser_open` so the window is in front, then end your turn asking the user to "
    "log in there and tell you when they are done; continue from the same page when "
    "they do."
)

LIVE_INSTRUCTIONS = (
    "The browser is hidden and shown live inside Pcode, where the user can watch, click and "
    "type. Only one of you drives at a time: while they do, your browser tools wait. Its "
    "profile is deleted when the browser closes, and starts signed in only to sites whose "
    "logins the user saved for this project; saving is theirs to do. When a page needs the "
    "user (sign-in, a CAPTCHA, a choice only they can make), never type credentials: call "
    "`browser_request_human` and continue from the page they leave you on. You start on the "
    'tab they were looking at when they wrote to you, so "this page" is that one: take a '
    "snapshot before navigating away. A confirm or prompt your action opens is dismissed and "
    "reported with the result; when accepting is what the user wants, call "
    "`handle_next_dialog(accept=True)` first and then repeat the action."
)

TAB_MARK_INSTRUCTIONS = (
    f"pcode prefixes the title of every tab you drive with {TAB_MARK!r} so the user can "
    "spot it; that prefix is not part of the page. Leave it out when you report or "
    "check a page's title."
)

FILE_INSTRUCTIONS = (
    "Move files with `save_file` (a URL, the current tab, or a download button, saved "
    "with the login's cookies) and `upload_file` (a file input, a button that opens "
    "a file picker, or `drop=True` for a drag-and-drop zone) rather than passing "
    "bytes through `execute_js` or a local server. `get_text` and `execute_js` return "
    "their whole result, which the output limits store or trim like any large one. "
    "Screenshots are in CSS pixels, the coordinates `click('x,y')` takes. Clicking, typing, "
    "pressing a key, choosing, hovering and scrolling reply with what changed on the page, "
    "not all of it, and with what became of the box or field you used, which needs no "
    "second check unless the reply is unsure."
)

SUBAGENT_INSTRUCTIONS = (
    "You drive a real browser through the tools available to you and report back "
    "concisely: what you found, what worked, what failed, and the final URL. Do not "
    "narrate each step. If a page needs a login that is not present, stop and say so "
    "rather than guessing credentials; the parent will ask the user."
)


OFFER_DESCRIPTION = (
    "Drive a real browser the user picks: Pcode's own, or the one they have open, signed in "
    "as them."
)

OFFER_INSTRUCTIONS = (
    "No browser is open yet. `browser_request` asks the user for one, and the other browser "
    "tools work as soon as they pick. They choose between the Live Browser, which opens beside "
    "the conversation and is signed in only to sites whose logins they saved for this project, "
    "and their own Chrome or Edge, signed in to everything they are. The reply says which one "
    "you have and how it works."
)

_USER_QUIT = "The user closed the browser. Carry on without it, or ask them to open it again."
_NOT_OPEN = "No browser is open. `browser_request` asks the user for one."
_CLOSING = (
    "The user closed the browser during this turn. Another can't be requested until the turn ends."
)
_DECLINED = "The user was asked, and chose not to give you a browser."
_UNANSWERED = (
    "The user has not answered, and the question is gone from their screen. `browser_request` "
    "asks again."
)
_MESSAGED = (
    "A message arrived before the user picked a browser, so the question was taken down. "
    "`browser_request` asks again if a browser is still needed."
)


def _spawn(coroutine) -> None:
    """Run a coroutine on the terminal's loop, or inline when there is none (tests)."""
    try:
        asyncio.get_running_loop().create_task(coroutine)
    except RuntimeError:
        asyncio.run(coroutine)


async def _start(pcode, *, acting: bool = False) -> None:
    """Have Chrome up and the session armed, reporting a launch to the user.

    `acting` when the agent is about to use it. A live browser that was open but out of
    sight is then shown, once: if they put it away after that, it stays away.
    """
    await STATE.arm()
    if note := await STATE.ensure_chrome():
        pcode.ui.flash(note)
    if (live := STATE.live) is None or not STATE.enabled:  # They may have just quit it.
        return
    introduce = acting and not live.introduced
    if introduce or not live.viewers:
        live.introduced = live.introduced or introduce  # Before the wait: calls can overlap.
        if await _show_live(pcode, reveal=bool(note) or introduce) and introduce:
            live.introduced = False  # No app to show it in; try at the next action.


async def _show_live(pcode, *, reveal: bool) -> str | None:
    """Point Pcode.app at the live browser; why it couldn't, or None."""
    live = STATE.live
    result = await pcode.ui.browser_action("live_open", live.for_app(reveal=reveal))
    return _refusal(result)


def _flag_hand_over(pcode, ctx, reason: str) -> notif.SessionNotification | None:
    """Mark the session as needing the user, wherever Pcode.app lists it; None if it can't be."""
    session_id = base_conversation(getattr(ctx, "conversation_id", None)) or ""
    session_dir = pcode.session_dir
    # A question they haven't answered keeps its card; the browser's own banner still asks.
    if not session_id or notif.has_open_question(session_dir, session_id):
        return None
    try:
        return notif.publish(
            session_dir=session_dir,
            session_id=session_id,
            kind="handover",
            message=reason.strip() or "The agent needs you in the browser.",
            workspace=str(pcode.workspace),
            title=session_title(session_dir, session_id),
        )
    except OSError, ValueError:
        return None


def _refusal(result: dict) -> str | None:
    """Why Pcode.app couldn't do it, or None."""
    return None if result.get("ok") else str(result.get("error") or "Pcode.app did not answer.")


def _guidance() -> str:
    """How to use the browser the session has."""
    from pydantic_ai_harness.playwright import PlaywrightBrowser

    harness = PlaywrightBrowser(
        headless=False, block_private_addresses=False, max_content_tokens=2500
    ).get_instructions()(None)
    if STATE.live is not None:
        mode = (LIVE_INSTRUCTIONS,)
    else:
        mode = (LOGIN_INSTRUCTIONS["attach" if STATE.attach else "own"], SIGN_IN_INSTRUCTIONS)
    return "\n".join((harness, FILE_INSTRUCTIONS, *mode, TAB_MARK_INSTRUCTIONS))


class _OfferedToolset(AbstractToolset):
    """The browser tools before there is a browser; calls go to the one open by then.

    Made when the capability is loaded, not at setup: importing Playwright would add about
    0.4 s to the start of every session.
    """

    @property
    def id(self) -> str | None:
        return None

    @cached_property
    def _declared(self):
        return declared_toolset()

    @property
    def tools(self) -> dict:
        return self._declared.tools

    async def get_tools(self, ctx):
        if "_declared" not in self.__dict__:
            await asyncio.to_thread(lambda: self._declared)  # The import, off the loop.
        return await self._declared.get_tools(ctx)

    async def call_tool(self, name, tool_args, ctx, tool):
        toolset = STATE.toolset
        return await toolset.call_tool(name, tool_args, ctx, (await toolset.get_tools(ctx))[name])


def _message_watch():
    """Whether a message has come since, when a sub-agent is the one waiting.

    To the session, whose own agent is the one to read it, or to the sub-agent itself. The
    session's own waits learn of theirs by steering.
    """
    sent, worker = notif.messages_sent(), current_worker()
    return lambda: worker is not None and (notif.messages_sent() != sent or bool(worker.inbox))


async def _ask_for_browser(pcode, ctx, reason: str) -> str:
    """The user's pick, "live" or "own"; otherwise raises `_NoBrowser` with why not."""
    token = uuid4().hex
    since = steering_mark(ctx)
    deadline = None
    if runs_own_loop(getattr(ctx, "model", None)):  # It drops a call that takes too long.
        arrived = CALL_ARRIVED.get()
        now = asyncio.get_running_loop().time()
        deadline = (now if arrived is None else arrived) + MAX_WAIT_SECONDS
    answered = False
    try:
        async with asyncio.timeout_at(deadline):
            asking = pcode.ui.browser_action("ask", {"id": token, "reason": reason.strip()})
            result = await wait_unless_steered(ctx, asking, since=since, messaged=_message_watch())
        answered = True
    except TimeoutError:
        raise _NoBrowser(_UNANSWERED) from None
    except WaitEnded:
        raise _NoBrowser(_MESSAGED) from None
    finally:
        if not answered:  # Also when the turn was stopped.
            _spawn(pcode.ui.browser_action("ask_end", {"id": token}))
    if error := _refusal(result):
        raise _NoBrowser(
            f"The user could not be asked: {error} They can open a browser for you with "
            "`/browser`, or `/browser attach` for their own."
        )
    if result.get("choice") not in ("live", "own"):
        raise _NoBrowser(_DECLINED)
    return result["choice"]


class _NoBrowser(Exception):
    """Why the agent didn't get a browser, in words for it."""


async def _replace_lost_page(session, page) -> bool:
    """Give the session a live tab after the user closed `page` or the browser.

    Harness keeps pointing at the last page it had once that page closes, so a
    later call would fail on it forever. Returns False when `page` is still
    open, so an unrelated failure is reported rather than abandoning a live tab.
    """
    from playwright.async_api import Error as PlaywrightError

    browser = session._browser
    connected = browser is not None and browser.is_connected()
    if connected and not page.is_closed():
        return False
    if connected and session._context is not None:
        try:
            # Same context, so the login survives; the Chromium fallback would
            # lose its cookies to a reconnect.
            await session.open_tab()
            return True
        except PlaywrightError:
            pass  # The context went with the window; reconnect below.
    # The connection is gone: forget its pages so the next navigate reconnects.
    session.page = None
    session.pages = []
    return True


def _capability(pcode, toolset, request=None):
    """The browser tools, the open and login tools, and their guidance, sharing one session.

    With `request` there is no browser yet: everything is deferred, and it asks for one.
    """
    from pydantic_ai.capabilities import Capability
    from pydantic_ai.exceptions import SkipToolExecution

    workspace = Path(pcode.workspace)

    def local(path: str) -> Path:
        # Resolved as the file tools and the sandbox resolve it, so the sandbox
        # judges the file these tools touch.
        return sandbox.tool_target(path, workspace)

    def refusal(targets: list[Path], *, write: bool) -> str | None:
        """Why a target is off limits under the active sandbox policy, or None.

        Even with the sandbox off, a page can ask for dangerous paths: a
        download written into `.git/hooks` or pcode's config runs as code, and
        an upload of a credential file hands it to the page. When the sandbox
        is enabled, writes are also confined to the active writable roots.
        """
        try:
            policy = sandbox.current_policy(workspace)
        except ValueError as error:
            return f"Error: the sandbox policy is invalid ({error})."
        enforced = sandbox.is_enabled()
        for target in targets:
            if write:
                if enforced:
                    if not policy.can_write(target):
                        if policy.guards(target):
                            return f"Error: {target} is in a protected location."
                        return (
                            f"Error: {target} is outside the writable sandbox roots. "
                            f"{policy.explain()} Ask the user to run `/allow-writes <dir>` "
                            "if this write is intended."
                        )
                elif policy.guards(target):
                    return f"Error: {target} is in a protected location."
            elif not policy.can_read(target):
                return f"Error: {target} holds credentials and cannot be uploaded."
        return None

    async def save_file(
        path: str,
        url: str | None = None,
        selector: str | None = None,
        timeout_ms: int | None = None,
    ) -> str:
        """Save a file from the browser to disk, using the browser's logins.

        With neither `url` nor `selector`, saves what the active tab shows (a
        PDF, an image, a JSON response). With `url`, fetches it with the
        browser's cookies; a `blob:` URL is read inside the page. With
        `selector`, clicks it and saves the download it starts. The saved file
        is then on disk for the file and shell tools, or for `upload_file`.

        Args:
            path: Where to write the file, absolute or relative to the workspace
                (`~` is not expanded). Parent directories are created.
            url: The file's URL. Omit to save the active tab.
            selector: A link or button that starts a download, as a CSS selector
                or an `aria-ref=` handle. Takes the place of `url`.
            timeout_ms: Override the default timeout for this call, in milliseconds.
        """
        url = url or None
        if url and selector:
            return "Error: pass `url` or `selector`, not both."
        target = local(path)
        if reason := refusal([target], write=True):
            return reason
        return await STATE.toolset.download(target, url, selector, timeout_ms)

    async def upload_file(
        selector: str,
        paths: list[str],
        drop: bool = False,
        timeout_ms: int | None = None,
    ) -> str:
        """Give local files to the page, as a user picking them would.

        `selector` may be an `<input type=file>` (hidden ones work), or a button
        or menu item that opens the file picker (Google Drive's "File upload").
        With `drop=True` the files are dropped onto the element instead, for
        drag-and-drop zones with no picker. Check the page afterwards.

        Args:
            selector: CSS selector or `aria-ref=` handle of the input, the button
                that opens the picker, or the drop zone.
            paths: Files to give, absolute or relative to the workspace
                (`~` is not expanded).
            drop: Drop the files on the element rather than pick them.
            timeout_ms: Override the default timeout for this call, in milliseconds.
        """
        targets = [local(p) for p in paths]
        if reason := refusal(targets, write=False):
            return reason
        return await STATE.toolset.upload(selector, targets, drop, timeout_ms)

    async def browser_tabs() -> str:
        """List every tab open in the browser, including the user's own, as title and URL.

        The `tabs` tool covers only tabs this session opened; this one also shows
        what the user already has open, which tells you which sites and
        accounts they use (their mail, their issue tracker) so you can open the
        right URL in your own tab. Read only: act through `navigate`.
        """
        from playwright.async_api import Error as PlaywrightError
        from pydantic_ai_harness.playwright import BrowserUnavailableError

        await _start(pcode)
        try:
            tabs = await STATE.list_tabs()
        except PlaywrightError, BrowserUnavailableError:
            STATE.session.launch_error = None  # Allow another attempt after a failed launch.
            return (
                "Could not list browser tabs: the browser is unavailable or did not respond. "
                "Ask the user to check remote debugging if it is their own; if needed, they can "
                "use /browser off, then open it again."
            )
        mine = {page.url for page in STATE.session.pages}
        lines = []
        for title, url in tabs:
            ours = " (yours)" if url in mine else ""
            lines.append(f"- {title or '(untitled)'}{ours}: {url}")
        return "\n".join(lines) or "No tabs are open."

    async def browser_open() -> str:
        """Bring the browser window to the front, opening it first if needed.

        The current page stays as it is. Use it to show the user a page that
        needs them, such as a sign-in page, before asking them to act there.
        """
        from playwright.async_api import Error as PlaywrightError

        if STATE.live is not None:
            return "This browser is inside Pcode. `browser_request_human` shows it to the user."
        await _start(pcode)
        session = STATE.session
        for _ in range(2):
            if session.page is None:
                result = await STATE.toolset.navigate("about:blank")
                if session.page is None:
                    return f"The browser could not be opened: {result}"
            page = session.page
            try:
                await page.bring_to_front()
            except PlaywrightError as error:
                if not await _replace_lost_page(session, page):
                    return f"Could not bring the browser to the front: {error}"
                continue
            return f"The browser window is in front, showing {page.url}."
        return (
            "Could not bring the browser to the front: its window keeps closing. "
            "If needed, the user can type /browser off, then open it again."
        )

    async def browser_request_human(ctx: RunContext, reason: str) -> str:
        """Hand the live browser to the user and wait until they hand it back.

        Sending you a message also ends the wait.

        Args:
            reason: What they need to do, in a short sentence shown above the page.
        """
        if STATE.live is None:  # A side question from before the agent moved to a window.
            return "The agent uses another browser now. Ask the user to do it there."
        since, messaged, worker = steering_mark(ctx), _message_watch(), current_worker()

        await _start(pcode)
        if STATE.session.page is None:  # Its own page, if Chrome was closed meanwhile.
            await STATE.toolset.adopt_offered_tab(STATE.live)
        if STATE.session.page is None:
            await STATE.toolset.navigate("about:blank")
        try:
            # Never cut short for other tools' results: they may be typing a password.
            return await wait_unless_steered(
                ctx,
                _handed_back(ctx, STATE.live, reason),
                since=since,
                for_other_results=False,
                messaged=messaged,
            )
        except WaitEnded:
            if worker is not None and not worker.inbox:
                return (
                    "The user sent your parent agent a message before handing the browser back, "
                    "so it is yours again. Take a snapshot. If what you asked for is done, carry "
                    "on; if not, stop and report what is still needed: your parent has the "
                    "message and can ask them."
                )
            return (
                "A message arrived before the user handed the browser back, so it is yours "
                "again. What you asked for may not be done: do what the message says, and call "
                "this again if you still need them there."
            )

    async def _handed_back(ctx, live, reason: str) -> str:
        shown_once = False
        # The app answers this once the user hands back, and the host counts the session as
        # waiting for them until it does. It is asked again if the app went away meanwhile.
        asking = flag = None
        try:
            flag = _flag_hand_over(pcode, ctx, reason)
            await live.request_user(reason)
            while live.control.held:
                if not STATE.enabled:
                    return _USER_QUIT
                if not live.running:
                    return (
                        "The browser stopped before the user was done. Open the page and ask again."
                    )
                if asking is None:
                    params = live.for_app(reveal=True)
                    asking = asyncio.create_task(pcode.ui.browser_action("live_request", params))
                elif asking.done():
                    if error := _refusal(asking.result()):
                        if not live.viewers and not shown_once:
                            return f"Could not show the browser to the user: {error}"
                        await asyncio.sleep(1)
                    asking = None
                shown_once = shown_once or bool(live.viewers)
                await asyncio.sleep(0.05)
        finally:
            if asking is not None:
                asking.cancel()
            if flag is not None:
                notif.settle(pcode.session_dir, flag)
            await live.cancel_request()
        if not STATE.enabled:
            return _USER_QUIT
        return "The user handed the browser back. Take a snapshot to see where they left it."

    if request is not None:
        shown = [request, browser_open, browser_request_human]
    else:
        shown = [browser_open if STATE.live is None else browser_request_human]
    own = [*shown, browser_tabs, save_file, upload_file]
    # `browser_request` opens the browser itself.
    own_names = {tool.__name__ for tool in own if tool is not request}

    class Browser(Capability):
        async def before_tool_execute(self, ctx, *, call, tool_def, args):
            # Chrome starts on the first browser tool, for the parent and the
            # sub-agent alike, on the loop the tools run on.
            if tool_def.name in own_names or tool_def.name in toolset.tools:
                if not STATE.enabled:  # At once, though it only closes when the turn ends.
                    offered = request is not None and STATE.session is None
                    raise SkipToolExecution(_NOT_OPEN if offered else _USER_QUIT)
                await _start(pcode, acting=True)
            return args

    return Browser(
        id="browser",
        description=None if request is None else OFFER_DESCRIPTION,
        toolsets=[toolset],
        tools=own,
        instructions=_guidance() if request is None else OFFER_INSTRUCTIONS,
        defer_loading=request is not None,
    )


def _subagent(pcode, toolset):
    from pydantic_ai import Agent

    return Agent(
        name="browser",
        description=(
            "Drive the shared browser window through a multi-step task and report the "
            "outcome; the login the user made is already there"
        ),
        instructions=SUBAGENT_INSTRUCTIONS,
        capabilities=[_capability(pcode, toolset)],
    )


def setup(pcode) -> None:
    def turn_on(*, quiet: bool = False) -> None:
        # Waits out a running turn; refuses with no live session.
        pcode.ui.request_reload(quiet=quiet)
        STATE.enabled = True

    def join_own_browser() -> str | None:
        """Attach to the user's browser, or the name of the one shown its switch for that."""
        STATE.attach = True
        try:
            STATE.open()
        except ValueError:
            STATE.attach = False
            if name := show_remote_debugging_toggle():
                return name
            raise
        return None

    def say_joined() -> None:
        pcode.ui.notify(
            f"Joining your browser at {STATE.cdp_url}: the model can act as every account "
            "you are signed in to there. A new tab opens on first use.",
            "warning",
        )

    async def browser_request(ctx: RunContext, reason: str) -> str:
        """Ask the user for a browser and wait for their pick, or for them to decline.

        If one is already open, says which and how to use it, without asking.

        Args:
            reason: What you need it for, in a short sentence shown to them.
        """
        try:
            if not STATE.enabled:
                if STATE.session is not None:
                    return _CLOSING
                choice = await _ask_for_browser(pcode, ctx, reason)
                # They may have opened one from the title bar meanwhile, or quit that too.
                if not STATE.enabled:
                    if STATE.session is not None:
                        return _CLOSING
                    await open_picked(choice)
                    if not STATE.enabled:  # Quit while it was starting.
                        return _CLOSING
        except _NoBrowser as why:
            return str(why)
        return f"The browser is {STATE.describe()}.\n\n{_guidance()}"

    async def open_picked(choice: str) -> None:
        try:
            if choice == "live":
                from pcode.live_browser import LiveBrowser

                STATE.live = LiveBrowser(pcode.workspace)
                STATE.open()
            elif name := join_own_browser():
                raise _NoBrowser(
                    f"The user picked their own browser, but its remote debugging is off. Pcode "
                    f"opened the page with the switch in {name}. Once they say it is on, "
                    "`browser_request` asks again and can join it."
                )
            # The tools already work; the reload after this turn only swaps in the plain ones.
            turn_on(quiet=True)
            if choice == "own":
                say_joined()
            await _start(pcode, acting=True)
        except _NoBrowser:
            raise
        except BaseException as error:
            STATE.enabled = False
            await STATE.close()
            if not isinstance(error, Exception):
                raise
            raise _NoBrowser(f"The browser could not be opened: {error}") from error

    def worth_offering() -> tuple[str, ...]:
        return ("off",) if STATE.enabled else ("attach",)

    def browser(argument: str) -> None:
        argument = argument.strip()
        if STATE.session is not None and not STATE.enabled:
            raise ValueError("The browser closes when this turn ends. Try again then.")
        if not argument and STATE.enabled and STATE.window_gone:
            _spawn(_launch())
        elif not argument and STATE.enabled:
            pcode.ui.flash(f"The agent's browser is {STATE.describe()}.")
        elif not argument:
            STATE.open()  # Refuses a setting it can't follow.
            try:
                turn_on()
            except ValueError:
                _spawn(STATE.close())
                raise
            _spawn(_launch())
        elif argument == "attach":
            if STATE.session is not None:
                raise ValueError("A browser is already open; /browser off first.")
            if name := join_own_browser():
                pcode.ui.notify(
                    f"Opened the remote debugging page in {name}. Turn the switch on, "
                    "then run /browser attach again."
                )
                return
            if not STATE.enabled:
                try:
                    turn_on()
                except ValueError:
                    # Refused (no live session): leave nothing half-open behind.
                    _spawn(STATE.close())
                    raise
            say_joined()
        elif argument == "off":
            if not STATE.enabled:
                raise ValueError("The browser is already off.")
            pcode.ui.request_reload(quiet=True)
            # Refuses the agent's calls at once; the reload's `setup` closes it.
            STATE.enabled = False
            pcode.ui.flash("Browser off.")

    async def _launch() -> None:
        try:
            await _start(pcode)
            session = STATE.session
            if session.page is None or await _replace_lost_page(session, session.page):
                await STATE.toolset.navigate("about:blank")
        except Exception as error:  # noqa: BLE001 - a failed launch is a notice, not a crash.
            pcode.ui.notify(f"Browser launch failed: {error}", "error")

    pcode.register_command(
        "/browser",
        "Open a browser the agent can drive, or say which one it has",
        browser,
        arguments=("attach", "off"),
        argument_provider=worth_offering,
        argument_descriptions={
            "attach": "Use your own Chrome or Edge instead, signed in as you",
            "off": "Close the browser and remove the tools",
        },
    )
    # Workers borrow the session browser, not ownership of its process/connection.
    if not pcode.is_worker:
        pcode.on_close(STATE.close)
    if not STATE.enabled:
        if not pcode.is_worker and STATE.session is not None:
            _spawn(STATE.close())  # `/browser off`, now that no agent holds the tools.
        if not pcode.is_worker and remote_profile.active() is None:
            pcode.add_capability(_capability(pcode, _OfferedToolset(), browser_request))
        return
    toolset = STATE.open()
    pcode.add_capability(_capability(pcode, toolset))
    pcode.instructions(DELEGATE_INSTRUCTIONS)
    pcode.subagent(_subagent(pcode, toolset), timeout=900)
