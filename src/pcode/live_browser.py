"""The live browser: a hidden real Chrome that Pcode.app shows and the user can drive.

Pcode.app's `/browser` starts Chrome headless with a throwaway profile, signed in to what the user
saved for the project (`pcode.live_browser_logins`). Two parties use it:

- **The user**, through Pcode.app, which connects straight to Chrome's debugging
  socket for frames and input, so nothing here adds latency to what they see.
- **The agent**, through Playwright, which connects to the relay in this module.

The relay is what makes control exclusive. Playwright cannot recall a click it is
still waiting to make, so cancelling the tool would not stop it. The relay refuses
the agent's page commands from the moment the user takes over, and only then tells
the app it may send input. See `dev/live-browser.md`.
"""

from __future__ import annotations

import asyncio
import contextlib
import json
import logging
import os
import re
import secrets
import shutil
import signal
import subprocess
import threading
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from pcode import live_browser_rest, live_chrome, live_downloads, live_passkeys
from pcode.browser import _free_port
from pcode.live_browser_logins import FORGOTTEN, ProjectLogins

_log = logging.getLogger(__name__)

# The user's own clicks and keys hold control this long past the last one.
BRIEF_HOLD_SECONDS = 2.5
# In every refused command, so a failed tool can be told from a failed page.
FENCED = "pcode: the user is driving the browser"
# What the agent may not do while the user drives. Reads are here too: a script can
# click, and Playwright's own clicks begin with scripts. Bookkeeping still passes:
# - Target.*Attach and Page.enable, or popups the user opens never reach the agent.
# - Runtime.evaluate, which Playwright uses only to install its helpers in a document.
#   It remembers a failed install, and every later action there would fail.
# - Page.handleJavaScriptDialog, or an alert the user's click opened freezes the page.
_FENCED_METHODS = {
    "DOM.setFileInputFiles",
    "Page.captureScreenshot",
    "Page.close",
    "Page.navigate",
    "Page.navigateToHistoryEntry",
    "Page.reload",
    "Runtime.callFunctionOn",
    "Target.closeTarget",
    "Target.createTarget",
}
# Ids of commands the relay sends itself; Playwright counts up from 1.
_RELAY_ID = 1_900_000_000
_RELAY_REPLY = re.compile(r'\{"id":\s*19\d{8}\b')
_DIALOG_ANSWER_ID = _RELAY_ID + 1_000_000  # Clear of the releases, which count up from it.
_WATCHED_EVENT = re.compile(
    r'\{"method":\s*"(Target\.(?:attachedTo|detachedFrom)Target|Page\.javascriptDialog(?:Opening|Closed))"'
)
_DIALOG_MESSAGE_CHARS = 300
_DIALOGS_REPORTED = 5
# How long the app has to say it is showing a dialog left to it; it takes 0.15 s.
DIALOG_SHOWN_SECONDS = 3.0


def live_root() -> Path:
    state = Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local" / "state")
    return state / "pcode" / "live-browser"


def _alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


def sweep_stale(root: Path) -> None:
    """Quit browsers whose host died without closing them; nobody can see them.

    Each profile names its host and Chrome. The Chrome is only signalled while
    its command line still names that profile, since pids are reused.
    """
    for profile in root.glob("*/"):
        try:
            owner = json.loads((profile / "owner.json").read_text())
            host, chrome = int(owner["host"]), int(owner["chrome"])
        except OSError, ValueError, KeyError, TypeError:
            continue  # Being created, or not ours.
        if _alive(host):
            continue
        command = subprocess.run(
            ["ps", "-o", "command=", "-p", str(chrome)], capture_output=True, text=True
        ).stdout
        if f"--user-data-dir={profile}" in command:
            with contextlib.suppress(ProcessLookupError):
                os.kill(chrome, signal.SIGKILL)
        shutil.rmtree(profile, ignore_errors=True)


def _refusal(method: str) -> dict:
    """What Chrome would answer if `method` failed for good.

    Playwright retries a click whose script got a protocol error until the tool times
    out, but gives up at once when the script itself threw.
    """
    if method.startswith("Runtime."):
        thrown = {"type": "object", "subtype": "error", "className": "Error"}
        thrown["description"] = f"Error: {FENCED}"
        details = {"exceptionId": 1, "text": "Uncaught", "lineNumber": 0, "columnNumber": 0}
        return {"result": {"result": thrown, "exceptionDetails": {**details, "exception": thrown}}}
    return {"error": {"code": -32000, "message": FENCED}}


@dataclass
class _Accept:
    """The agent's go-ahead for the next dialog its actions open."""

    text: str | None
    used: bool = False


class Control:
    """Who drives. Every method runs on the relay's loop; reads are safe anywhere."""

    def __init__(self) -> None:
        self.held = False  # Taken with the button or by request: until handed back.
        self.brief_until = 0.0  # Taken by clicking or typing.
        self.reason = ""  # Why the agent asked for the user.
        self.agent_active = False
        self.action: dict[str, str] | None = None  # What it is doing, for the app to show.
        self.target = ""
        self.user_drove = False  # Since the agent last acted.
        self.offered = ""  # The tab the user was looking at when they last sent a message.
        # The action the user cut into is still unwinding, and must stay refused even
        # if they hand back first: Playwright would otherwise retry its click.
        self.interrupted = False
        self.shown = ""  # The tab on the user's screen.
        self.users_tab = ""  # The tab they last drove, until the agent acts there.
        # The app is showing a page's dialog or a file picker, and the user is deciding.
        self.deciding = False
        # A dialog was left to them. The page is frozen behind it: the agent would hang.
        self.dialog_open = False
        self.dialogs: list[str] = []  # What pages asked and were told, for the agent.
        self.accepting: _Accept | None = None

    @property
    def user_driving(self) -> bool:
        waiting = self.held or self.deciding or self.dialog_open
        return waiting or time.monotonic() < self.brief_until

    @property
    def fenced(self) -> bool:
        return self.user_driving or self.interrupted

    def set_agent_active(self, active: bool) -> None:
        self.agent_active = active
        self.interrupted = active and self.user_driving  # They got in just before it began.
        if active and self.users_tab == self.target:
            self.users_tab = ""
        if active and self.accepting is not None:
            # Good for one action, but until the next begins: a page may ask late.
            if self.accepting.used:
                self.accepting = None
            else:
                self.accepting.used = True

    def take(self, *, held: bool) -> None:
        self.interrupted = self.agent_active
        self.user_drove = True
        self.users_tab = self.shown
        self.accepting = None  # Never for something the user sets off.
        if held:
            self.held = True
        else:
            self.brief_until = time.monotonic() + BRIEF_HOLD_SECONDS

    def download_is_users(self, tab: str) -> bool:
        """Whether one that `tab` just started is theirs: it can begin well after the click."""
        if tab and tab == self.users_tab:
            return True
        if tab == self.target:
            return False
        return self.user_driving or bool(self.users_tab and not self.agent_active)

    def set_waiting(self, *, deciding: bool | None = None, dialog_open: bool | None = None) -> None:
        """The user has something to answer, or just did and may carry on."""
        if deciding or dialog_open:
            self.take(held=False)
        elif self.deciding or self.dialog_open:
            self.brief_until = time.monotonic() + BRIEF_HOLD_SECONDS
        self.deciding = self.deciding if deciding is None else deciding
        self.dialog_open = self.dialog_open if dialog_open is None else dialog_open

    def show(self, target: str) -> None:
        self.shown = target
        if self.user_driving:
            self.users_tab = target  # A popup they opened, or a tab they switched to.

    def dialog_is_users(self, target: str) -> bool:
        """Whether they set it off and can see it."""
        return target == self.shown != "" and (self.user_driving or target == self.users_tab)

    def release(self) -> None:
        self.held = False
        self.brief_until = 0.0
        self.reason = ""

    def snapshot(self) -> dict[str, Any]:
        return {
            "type": "state",
            "driver": "user" if self.user_driving else "agent",
            "held": self.held,
            "reason": self.reason,
            "agent_active": self.agent_active,
            "action": self.action if self.agent_active else None,
            "target": self.target,
            "users_tab": self.users_tab,
        }


class LiveBrowser:
    """One hidden Chrome, the relay in front of it, and who is driving."""

    def __init__(self, workspace: Path | None = None, app: str | None = None) -> None:
        self.control = Control()
        # Once: a profile must never be opened by another browser than the one that made it.
        self._app = app = live_chrome.browser_app() if app is None else app
        kept_for = live_chrome.kept_for(app)
        self.logins = ProjectLogins(workspace, kept_for) if workspace is not None else None
        if self.logins is not None and kept_for != app:  # Chrome, once kept apart when chosen.
            self.logins.take_over(app)
        self._logins_change: asyncio.Task | None = None
        self.process: subprocess.Popen | None = None
        self.profile = live_root() / f"{os.getpid()}-{secrets.token_hex(4)}"
        self.port = _free_port()
        self.turn = asyncio.Lock()  # One agent action at a time, sub-agents' included.
        self.unwinding: asyncio.Task | None = None  # A cancelled action, not yet dead.
        self._starting = asyncio.Lock()
        self._closed = False
        self._path = secrets.token_urlsafe(16)
        self.chrome_url = ""
        self._executable = ""
        self.managed: dict[str, str] | None = None  # See `live_chrome.managed`.
        self.introduced = False  # The user has been shown the agent using it.
        self.viewers: set[Any] = set()
        self._unseen: set[Any] = set()  # Viewers that said the browser isn't on screen.
        self._used_at = time.monotonic()
        self._used_tabs: set[str] = set()  # By either side; the rest are extensions'.
        self._agents_tabs: set[str] = set()
        self.front = ""  # The tab the app last showed.
        self._guarded = threading.Event()  # Pages can't open without `live_passkeys`.
        self._rested: live_browser_rest.Rested | None = None  # Chrome is closed until needed.
        self._resting: asyncio.Task | None = None
        self.reopened = False  # Since the agent last acted.
        self._downloads = live_downloads.Downloads(self._download_is_users, self._tell_viewers)
        self._agent_chrome: Any = None
        self._agent_down: dict[tuple, dict] = {}
        self._barrier: asyncio.Future | None = None
        self._agent_targets: dict[str, str] = {}  # The tab each of Playwright's sessions is in.
        self._openers: dict[str, str] = {}
        self._frame_tabs: dict[str, str] = {}  # The tab each frame from another site is in.
        self._users_dialog: str | None = None  # The session it would have been told on.
        self._busy_reports = 0
        self._dialog_checks: set[asyncio.Task] = set()
        self._loop: asyncio.AbstractEventLoop | None = None
        self._thread: threading.Thread | None = None
        self._stop: asyncio.Event | None = None

    @property
    def agent_url(self) -> str:
        return f"ws://127.0.0.1:{self.port}/{self._path}/agent"

    @property
    def control_url(self) -> str:
        return f"ws://127.0.0.1:{self.port}/{self._path}/control"

    @property
    def running(self) -> bool:
        return self.process is not None and self.process.poll() is None

    async def ensure(self) -> bool:
        """Start Chrome and the relay as needed; True when Chrome was started."""
        async with self._starting:
            if self._closed:
                raise RuntimeError("The live browser was closed.")
            self._used_at = time.monotonic()
            try:
                started = await self._ensure()
                if started and self._rested is not None:
                    await self._bring_back()
                if self._resting is None and not self._closed:
                    self._resting = asyncio.create_task(self._rest_when_idle())
                return started
            except BaseException:
                # Cancelled or failed half way: leave nothing the next try would trust.
                if not self.chrome_url and self.process is not None:
                    self.process.kill()
                    self.process = None
                raise

    async def _ensure(self) -> bool:
        if self._thread is None:
            await asyncio.to_thread(self._start_relay)
        if self.running:
            return False
        await asyncio.to_thread(sweep_stale, live_root())
        self._executable = executable = live_chrome.executable(self._app)
        self.managed = await asyncio.to_thread(live_chrome.managed, executable)
        if self.logins is not None and not self.profile.exists():
            self.profile.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
            await self.logins.copy_to(self.profile)
        self.profile.mkdir(parents=True, exist_ok=True, mode=0o700)
        self.chrome_url = ""
        agent = await asyncio.to_thread(live_chrome.user_agent, executable)
        self.process = live_chrome.start(executable, self.profile, agent)
        self.chrome_url = await live_chrome.ready(self.process, self.profile, lambda: self._closed)
        if self._loop is not None:  # On the relay's loop, which lasts as long as the browser.
            guarded = self._guarded = threading.Event()
            asyncio.run_coroutine_threadsafe(
                live_passkeys.refuse(self.chrome_url, guarded.set), self._loop
            )
            asyncio.run_coroutine_threadsafe(
                self._downloads.follow(self.chrome_url, self.profile / live_downloads.FOLDER),
                self._loop,
            )
        return True

    # Closing Chrome while nobody needs it.

    @property
    def saving_logins(self) -> bool:
        return self._logins_change is not None and not self._logins_change.done()

    def _may_rest(self) -> bool:
        control = self.control
        in_use = control.agent_active or control.user_driving or control.reason
        on_screen = bool(self.viewers - self._unseen)
        idle = time.monotonic() - self._used_at >= live_browser_rest.REST_SECONDS
        return (
            self.running
            and idle
            and not (in_use or self.saving_logins or self._downloads.running or on_screen)
        )

    async def _rest_when_idle(self) -> None:
        while True:
            await asyncio.sleep(live_browser_rest.CHECK_SECONDS)
            if self._may_rest() and not self.turn.locked():
                # Not worth a word to anyone: it stays open, and is looked at again.
                with contextlib.suppress(Exception):
                    await self._rest()

    async def _rest(self) -> None:
        async with self.turn, self._starting:
            rested = await live_browser_rest.look(self.chrome_url, self._used_tabs)
            # Looking takes a moment, in which someone may have come back to it.
            if rested is None or not self._may_rest():
                return
            self._rested = rested
            await self._stop_chrome()

    async def _bring_back(self) -> None:
        try:
            await asyncio.to_thread(self._guarded.wait, 5)
            tabs = await live_browser_rest.bring_back(self.chrome_url, self._rested)
        except Exception as error:  # noqa: BLE001 - a blank browser still works.
            _log.warning("Could not reopen the browser's pages: %s", type(error).__name__)
            tabs = {}
        except BaseException:
            # Stopped half way: without this Chrome, the next start brings everything back.
            process, self.process = self.process, None
            if process is not None:
                process.kill()
            raise
        self._rested = None
        self.reopened = True
        self._used_tabs = set(tabs.values())
        self._agents_tabs = {tabs[old] for old in self._agents_tabs if old in tabs}
        self.control.target = tabs.get(self.control.target, "")
        self.front = tabs.get(self.front) or self.control.target
        self.control.users_tab = ""

    async def _stop_chrome(self) -> None:
        process = self.process
        if process is None:
            return
        try:
            if process.poll() is None:
                process.terminate()
                with contextlib.suppress(subprocess.TimeoutExpired):
                    await asyncio.to_thread(process.wait, 5)
        finally:  # Cancelled too: nobody else would.
            if process.poll() is None:
                process.kill()
            self.process = None

    def for_app(self, *, reveal: bool) -> dict[str, Any]:
        """What Pcode.app needs to show it: a new Chrome's tabs mean nothing to it yet."""
        return {
            "chrome": self.chrome_url,
            "control": self.control_url,
            "reveal": reveal,
            "front": self.front,
            "tabs": sorted(self._used_tabs),
        }

    def is_agents(self, target: str) -> bool:
        return target in self._agents_tabs

    async def wait_for_agent_turn(self) -> bool:
        """Return once the user isn't driving; True if they were since the last action."""
        if self.unwinding is not None:
            await asyncio.wait({self.unwinding})
        while self.control.user_driving:
            await asyncio.sleep(0.05)
        drove, self.control.user_drove = self.control.user_drove, False
        return drove

    async def begin_action(self, name: str = "", detail: str = "") -> None:
        """`detail` is shown to the user and must never carry what the agent types."""

        def begin() -> None:
            self.control.action = {"name": name, "detail": detail}
            self.control.set_agent_active(True)

        await self._change(begin)

    async def end_action(self) -> bool:
        """Whether the user cut in while it ran, so its result can't be trusted."""
        cut_in = False

        def end() -> None:
            nonlocal cut_in
            cut_in = self.control.interrupted
            self.control.set_agent_active(False)
            self._used_at = time.monotonic()

        await self._change(end)
        return cut_in

    def abandon(self, work: asyncio.Task) -> None:
        """Refuse a cancelled action's commands until it has died.

        Cancelling a tool doesn't reach the click Playwright is still trying to make.
        """

        async def unwind() -> None:
            await self._change(lambda: setattr(self.control, "interrupted", True))
            await asyncio.wait({work}, timeout=3)
            work.cancel()
            await asyncio.wait({work}, timeout=3)
            await self._change(lambda: self.control.set_agent_active(False))

        self.unwinding = asyncio.create_task(unwind())

    async def set_target(self, target: str) -> None:
        self._used_tabs.add(target)
        self._agents_tabs.add(target)
        await self._change(lambda: setattr(self.control, "target", target))

    async def answer_next_dialog(self, *, accept: bool, text: str | None = None) -> None:
        accepting = _Accept(text) if accept else None  # Dismissing is what happens anyway.
        await self._change(lambda: setattr(self.control, "accepting", accepting))

    def take_dialogs(self) -> list[str]:
        """What pages asked since the last call, and the answer each got."""
        dialogs, self.control.dialogs = self.control.dialogs, []
        if (earlier := len(dialogs) - _DIALOGS_REPORTED) > 0:
            return [f"{earlier} earlier ones", *dialogs[earlier:]]
        return dialogs

    async def request_user(self, reason: str) -> None:
        def ask() -> None:
            self.control.reason = reason
            self.control.take(held=True)

        await self._change(ask, settle=True)

    async def cancel_request(self) -> None:
        await self._change(self.control.release)

    async def close(self) -> None:
        self._closed = True  # Also ends a start in progress, which holds the lock.
        if self._resting is not None:
            self._resting.cancel()
        async with self._starting:
            await self._close()

    async def _close(self) -> None:
        if self._loop is not None and self._stop is not None and not self._loop.is_closed():
            self._loop.call_soon_threadsafe(self._stop.set)
        if self._thread is not None:
            await asyncio.to_thread(self._thread.join, 3)
            self._thread = None
        self.control.deciding = self.control.dialog_open = False  # Nobody is left to end them.
        await self._stop_chrome()
        await asyncio.to_thread(shutil.rmtree, self.profile, True)

    # The relay, on a thread of its own so a busy host never delays taking over.

    async def _change(self, change, *, settle: bool = False) -> None:
        """Change who drives on the relay's loop, and return once it has taken effect."""
        if self._loop is None or self._loop.is_closed():
            change()
            return

        async def apply() -> None:
            change()
            if settle:
                await self._settle_agent_input()
            self._broadcast()

        await asyncio.wrap_future(asyncio.run_coroutine_threadsafe(apply(), self._loop))

    def _start_relay(self) -> None:
        ready = threading.Event()
        failure: list[BaseException] = []

        def run() -> None:
            try:
                asyncio.run(self._serve(ready))
            except BaseException as error:  # noqa: BLE001 - reported to the caller.
                failure.append(error)
                ready.set()

        self._thread = threading.Thread(target=run, name="pcode-live-browser", daemon=True)
        self._thread.start()
        if not ready.wait(5) or failure:
            self._thread = None
            raise RuntimeError(f"The live browser relay did not start: {failure or 'timeout'}")

    async def _serve(self, ready: threading.Event) -> None:
        from websockets.asyncio.server import serve

        self._loop = asyncio.get_running_loop()
        self._stop = asyncio.Event()
        async with serve(
            self._connected, "127.0.0.1", self.port, max_size=None, compression=None
        ) as server:
            ready.set()
            ticker = asyncio.create_task(self._announce_expiry())
            await self._stop.wait()
            ticker.cancel()
            server.close()

    async def _announce_expiry(self) -> None:
        driving = False
        while True:
            await asyncio.sleep(0.2)
            if driving != self.control.user_driving:
                driving = not driving
                self._broadcast()

    def _broadcast(self) -> None:
        self._tell_viewers(self._state())

    def _download_is_users(self, frame: str) -> bool:
        tab = self._frame_tabs.get(frame, frame)
        if tab not in (self.control.users_tab, self.control.target):
            tab = self._openers.get(tab) or tab  # A tab opened just to download.
        return self.control.download_is_users(tab)

    def _tell_viewers(self, message: dict[str, Any]) -> None:
        from websockets.asyncio.server import broadcast

        broadcast(self.viewers, json.dumps(message))

    def _state(self) -> dict[str, Any]:
        state = self.control.snapshot()
        if self.logins is not None:
            state["logins"] = {
                "project": self.logins.project.name,
                "saved": self.logins.saved,
                "sites": self.logins.sites,
            }
        if self.managed is not None:
            state["managed"] = self.managed
        return state

    def _change_logins(self, action: str, *, update: bool, site: str = "") -> None:
        """Change the project's saved logins, and tell the app how it went.

        `action` is save or forget; or for one `site`, add, refresh (it is on the list and was
        just signed in to) or drop.
        """
        if self.logins is None or self.saving_logins:
            return

        async def change(logins: ProjectLogins) -> None:
            error = ""
            try:
                if action == "forget":
                    await logins.forget()
                elif action == "drop":
                    await logins.stop_saving(site)
                elif update and not logins.saved:
                    # The user was told nothing about what a first save means.
                    error = FORGOTTEN
                elif not self.chrome_url:
                    error = "The browser isn't running."
                elif action == "save":
                    await logins.save(self.profile, self.chrome_url, self._executable)
                else:
                    await logins.save_site(
                        site,
                        self.profile,
                        self.chrome_url,
                        self._executable,
                        add=action == "add",
                        update=update,
                    )
            except Exception as failure:  # noqa: BLE001 - shown in the browser.
                error = str(failure) or type(failure).__name__
            self._broadcast()
            self._tell_viewers({"type": "logins", "action": action, "site": site, "error": error})

        self._logins_change = asyncio.create_task(change(self.logins))

    async def _connected(self, socket) -> None:
        path = socket.request.path
        # A web page can open sockets to loopback; it always sends an Origin.
        if socket.request.headers.get("Origin") or not secrets.compare_digest(
            path.rsplit("/", 1)[0], f"/{self._path}"
        ):
            await socket.close(1008, "refused")
        elif path.endswith("/control"):
            await self._viewer(socket)
        elif path.endswith("/agent"):
            await self._agent(socket)

    async def _viewer(self, socket) -> None:
        from websockets.exceptions import ConnectionClosed

        self.viewers.add(socket)
        try:
            await socket.send(json.dumps(self._state()))
            async for raw in socket:
                message = json.loads(raw)
                self._used_at = time.monotonic()
                if message.get("type") == "take":
                    was_driving = self.control.user_driving
                    self.control.take(held=bool(message.get("held")))
                    if not was_driving:
                        await self._settle_agent_input()
                    await socket.send(json.dumps({"type": "taken", "id": message.get("id")}))
                    if not was_driving or message.get("held"):
                        self._broadcast()
                elif message.get("type") == "release":
                    await self._cancel_users_dialog()  # The agent could do nothing behind it.
                    self.control.release()
                    self._broadcast()
                elif message.get("type") == "visible":
                    (self._unseen.discard if message.get("on") else self._unseen.add)(socket)
                elif message.get("type") == "offer":
                    self.control.offered = str(message.get("target") or "")
                elif message.get("type") == "shown":
                    self.control.show(str(message.get("target") or ""))
                    if self.control.shown:
                        self.front = self.control.shown
                        self._used_tabs.add(self.control.shown)
                    if self._agent_targets.get(self._users_dialog or "") != self.control.shown:
                        await self._cancel_users_dialog()
                    self._broadcast()
                elif message.get("type") == "busy":
                    self._busy_reports += 1
                    self.control.set_waiting(deciding=bool(message.get("on")))
                    self._broadcast()
                elif message.get("type") in ("save_logins", "forget_logins"):
                    action = message["type"].removesuffix("_logins")
                    self._change_logins(action, update=bool(message.get("update")))
                elif message.get("type") in ("add_site", "refresh_site", "drop_site"):
                    if site := str(message.get("site") or "").lower():
                        action = message["type"].removesuffix("_site")
                        self._change_logins(action, update=bool(message.get("update")), site=site)
        except ConnectionClosed:
            pass  # The app quit or crashed.
        finally:
            self.viewers.discard(socket)
            self._unseen.discard(socket)
            # Nobody is left to press Hand Back, unless the agent is waiting to be answered.
            if not self.viewers:
                self.control.shown = ""
                self.control.deciding = False
                await self._cancel_users_dialog()
                if not self.control.reason:
                    self.control.release()

    async def _settle_agent_input(self) -> None:
        """Finish what the agent had half done, and wait until Chrome has seen all of it."""
        chrome = self._agent_chrome
        if chrome is None:
            return
        for number, up in enumerate(self._agent_down.values(), 1):
            await chrome.send(json.dumps({"id": _RELAY_ID + number, **up}))
        self._agent_down.clear()
        self._barrier = asyncio.get_running_loop().create_future()
        await chrome.send(json.dumps({"id": _RELAY_ID, "method": "Browser.getVersion"}))
        with contextlib.suppress(TimeoutError):
            await asyncio.wait_for(self._barrier, 0.25)

    async def _cancel_users_dialog(self) -> None:
        """The user can't answer it any more, and its page stays frozen until someone does."""
        if (session := self._users_dialog) is not None:
            self._users_dialog_over()
            await self._answer_dialog(session, accept=False)

    def _users_dialog_over(self) -> None:
        self._users_dialog = None
        self.control.set_waiting(dialog_open=False)
        self._broadcast()

    async def _check_dialog_shown(self, session: str) -> None:
        """The app may have missed it, attaching to the tab or leaving it just then."""
        reports = self._busy_reports
        await asyncio.sleep(DIALOG_SHOWN_SECONDS)
        if self._users_dialog == session and self._busy_reports == reports:
            await self._cancel_users_dialog()

    async def _answer_dialog(self, session: str, *, accept: bool, text: str | None = None) -> None:
        params = {"accept": accept} | ({"promptText": text} if text is not None else {})
        command = {"id": _DIALOG_ANSWER_ID, "method": "Page.handleJavaScriptDialog"}
        if self._agent_chrome is not None:
            command |= {"params": params, "sessionId": session}
            await self._agent_chrome.send(json.dumps(command))

    async def _keep_from_agent(self, event: dict) -> bool:
        """Follow dialogs, and answer those that aren't the user's.

        True for an event to keep from Playwright: it would answer too, and dismiss the user's.
        """
        method, params = event["method"], event.get("params") or {}
        session = event.get("sessionId", "")
        if method == "Target.attachedToTarget":
            # A frame from another site has a session of its own, under its tab's.
            info = params["targetInfo"]
            tab = info["targetId"] if info["type"] == "page" else self._agent_targets.get(session)
            self._agent_targets[params["sessionId"]] = tab or ""
            self._frame_tabs[info["targetId"]] = tab or ""
            self._openers[info["targetId"]] = info.get("openerId", "")
            return False
        if method == "Target.detachedFromTarget":
            self._agent_targets.pop(params["sessionId"], None)
            if params["sessionId"] == self._users_dialog:
                self._users_dialog_over()
            return False
        if method == "Page.javascriptDialogClosed":
            if session == self._users_dialog:
                self._users_dialog_over()
            return False
        control, kind = self.control, params.get("type")
        target = self._agent_targets.get(session, "")
        if self.viewers and control.dialog_is_users(target):
            self._users_dialog = session
            control.set_waiting(dialog_open=True)
            self._broadcast()
            check = asyncio.create_task(self._check_dialog_shown(session))
            self._dialog_checks.add(check)
            check.add_done_callback(self._dialog_checks.discard)
            return True
        if kind == "beforeunload":
            await self._answer_dialog(session, accept=True)  # Leave, as the page was told to.
            return True
        # The agent's go-ahead is for its own tab, or one that tab opened. Before its first
        # action it has none yet.
        accepting = None
        if control.target in ("", target, self._openers.get(target)):
            accepting, control.accepting = control.accepting, None
            message = str(params.get("message", ""))[:_DIALOG_MESSAGE_CHARS]
            answer = "accepted" if accepting else "closed" if kind == "alert" else "dismissed"
            control.dialogs.append(f"{kind} {json.dumps(message, ensure_ascii=False)}: {answer}")
        text = accepting.text if accepting else None
        await self._answer_dialog(session, accept=accepting is not None, text=text)
        return True

    def _show_pointer(self, message: dict) -> None:
        """Tell the app where the agent's mouse went, so the user can see what it does."""
        if message.get("method") != "Input.dispatchMouseEvent" or not self.viewers:
            return
        params = message.get("params") or {}
        pointer = {"type": "pointer", "x": params.get("x"), "y": params.get("y")}
        pointer["pressed"] = params.get("type") == "mousePressed"
        self._tell_viewers(pointer)

    def _track(self, message: dict) -> None:
        """Remember what the agent is holding down, so taking over can let go of it."""
        method, params = message.get("method"), message.get("params") or {}
        kind, session = params.get("type"), message.get("sessionId")
        if method == "Input.dispatchMouseEvent":
            key = (session, "mouse", params.get("button"))
            if kind == "mousePressed":
                # Released off the page: the press ends without becoming a click.
                up = {"type": "mouseReleased", "x": -1, "y": -1, "button": params.get("button")}
                self._agent_down[key] = {"method": method, "params": up, "sessionId": session}
            elif kind == "mouseReleased":
                self._agent_down.pop(key, None)
        elif method == "Input.dispatchKeyEvent":
            key = (session, "key", params.get("code") or params.get("key"))
            if kind in ("keyDown", "rawKeyDown"):
                fields = ("key", "code", "windowsVirtualKeyCode")
                up = {"type": "keyUp"} | {f: params[f] for f in fields if f in params}
                self._agent_down[key] = {"method": method, "params": up, "sessionId": session}
            elif kind == "keyUp":
                self._agent_down.pop(key, None)

    async def _agent(self, socket) -> None:
        from websockets.asyncio.client import connect
        from websockets.exceptions import ConnectionClosed

        async with connect(self.chrome_url, max_size=None, compression=None) as chrome:
            self._agent_chrome, self._agent_down = chrome, {}
            self._agent_targets, self._openers, self._frame_tabs = {}, {}, {}
            if self._users_dialog is not None:
                self._users_dialog_over()

            async def to_chrome() -> None:
                async for raw in socket:
                    message = json.loads(raw)
                    method = message.get("method", "")
                    fenced = method in _FENCED_METHODS or method.startswith("Input.")
                    if fenced and self.control.fenced:
                        refusal = {"id": message["id"], **_refusal(method)}
                        if "sessionId" in message:
                            refusal["sessionId"] = message["sessionId"]
                        await socket.send(json.dumps(refusal))
                        continue
                    self._track(message)
                    await chrome.send(raw)
                    self._show_pointer(message)

            async def to_agent() -> None:
                async for raw in chrome:
                    # Cheap check first: most of this traffic is large and not ours.
                    if _RELAY_REPLY.match(raw) and (reply := json.loads(raw)["id"]) >= _RELAY_ID:
                        barrier = self._barrier
                        if reply == _RELAY_ID and barrier is not None and not barrier.done():
                            barrier.set_result(None)
                        continue
                    if _WATCHED_EVENT.match(raw) and await self._keep_from_agent(json.loads(raw)):
                        continue
                    await socket.send(raw)

            pumps = [asyncio.create_task(to_chrome()), asyncio.create_task(to_agent())]
            try:
                await asyncio.wait(pumps, return_when=asyncio.FIRST_COMPLETED)
            finally:
                for pump in pumps:
                    pump.cancel()
                for result in await asyncio.gather(*pumps, return_exceptions=True):
                    if isinstance(result, Exception) and not isinstance(result, ConnectionClosed):
                        raise result
                if self._agent_chrome is chrome:
                    self._agent_chrome = None
