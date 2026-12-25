"""The live browser: a hidden real Chrome that Pcode.app shows and the user can drive.

`/browser live` starts Chrome headless with a throwaway profile. Two parties use it:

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
import os
import re
import secrets
import shlex
import shutil
import signal
import subprocess
import threading
import time
from pathlib import Path
from typing import Any

from pcode.browser import CHROME_START_SECONDS, _free_port, _read_port_file, chrome_executable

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


class Control:
    """Who drives. Every method runs on the relay's loop; reads are safe anywhere."""

    def __init__(self) -> None:
        self.held = False  # Taken with the button or by request: until handed back.
        self.brief_until = 0.0  # Taken by clicking or typing.
        self.reason = ""  # Why the agent asked for the user.
        self.agent_active = False
        self.target = ""
        self.user_drove = False  # Since the agent last acted.
        self.offered = ""  # The tab the user was looking at when they last sent a message.
        # The action the user cut into is still unwinding, and must stay refused even
        # if they hand back first: Playwright would otherwise retry its click.
        self.interrupted = False

    @property
    def user_driving(self) -> bool:
        return self.held or time.monotonic() < self.brief_until

    @property
    def fenced(self) -> bool:
        return self.user_driving or self.interrupted

    def set_agent_active(self, active: bool) -> None:
        self.agent_active = active
        self.interrupted = active and self.user_driving  # They got in just before it began.

    def take(self, *, held: bool) -> None:
        self.interrupted = self.agent_active
        self.user_drove = True
        if held:
            self.held = True
        else:
            self.brief_until = time.monotonic() + BRIEF_HOLD_SECONDS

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
            "target": self.target,
        }


class LiveBrowser:
    """One hidden Chrome, the relay in front of it, and who is driving."""

    def __init__(self) -> None:
        self.control = Control()
        self.process: subprocess.Popen | None = None
        self.profile = live_root() / f"{os.getpid()}-{secrets.token_hex(4)}"
        self.port = _free_port()
        self.turn = asyncio.Lock()  # One agent action at a time, sub-agents' included.
        self.unwinding: asyncio.Task | None = None  # A cancelled action, not yet dead.
        self._starting = asyncio.Lock()
        self._closed = False
        self._path = secrets.token_urlsafe(16)
        self.chrome_url = ""
        self.viewers: set[Any] = set()
        self._agent_chrome: Any = None
        self._agent_down: dict[tuple, dict] = {}
        self._barrier: asyncio.Future | None = None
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
            try:
                return await self._ensure()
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
        executable = chrome_executable()
        if executable is None:
            raise RuntimeError("The live browser needs Google Chrome installed.")
        self.profile.mkdir(parents=True, exist_ok=True, mode=0o700)
        port_file = self.profile / "DevToolsActivePort"
        port_file.unlink(missing_ok=True)
        self.chrome_url = ""
        self.process = subprocess.Popen(
            [
                executable,
                "--headless=new",
                "--remote-debugging-port=0",
                f"--user-data-dir={self.profile}",
                "--no-first-run",
                "--no-default-browser-check",
                "--window-size=1280,900",
                # Frames stream at the scale Chrome starts with, not a page's own setting.
                "--force-device-scale-factor=2",
                *shlex.split(os.environ.get("PCODE_LIVE_BROWSER_ARGS", "")),
                "about:blank",
            ],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
        )
        (self.profile / "owner.json").write_text(
            json.dumps({"host": os.getpid(), "chrome": self.process.pid})
        )
        deadline = time.monotonic() + CHROME_START_SECONDS
        while time.monotonic() < deadline and not self._closed:
            if self.process.poll() is not None:
                raise RuntimeError(f"Chrome exited at startup (code {self.process.returncode}).")
            if found := _read_port_file(port_file):
                self.chrome_url = f"ws://127.0.0.1:{found[0]}{found[1]}"
                return True
            await asyncio.sleep(0.05)
        raise RuntimeError(
            "The live browser was closed."
            if self._closed
            else f"Chrome did not start within {CHROME_START_SECONDS}s."
        )

    async def wait_for_agent_turn(self) -> bool:
        """Return once the user isn't driving; True if they were since the last action."""
        if self.unwinding is not None:
            await asyncio.wait({self.unwinding})
        while self.control.user_driving:
            await asyncio.sleep(0.05)
        drove, self.control.user_drove = self.control.user_drove, False
        return drove

    async def begin_action(self) -> None:
        await self._change(lambda: self.control.set_agent_active(True))

    async def end_action(self) -> bool:
        """Whether the user cut in while it ran, so its result can't be trusted."""
        cut_in = False

        def end() -> None:
            nonlocal cut_in
            cut_in = self.control.interrupted
            self.control.set_agent_active(False)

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
        await self._change(lambda: setattr(self.control, "target", target))

    async def request_user(self, reason: str) -> None:
        def ask() -> None:
            self.control.reason = reason
            self.control.take(held=True)

        await self._change(ask, settle=True)

    async def cancel_request(self) -> None:
        await self._change(self.control.release)

    async def close(self) -> None:
        self._closed = True  # Also ends a start in progress, which holds the lock.
        async with self._starting:
            await self._close()

    async def _close(self) -> None:
        if self._loop is not None and self._stop is not None:
            self._loop.call_soon_threadsafe(self._stop.set)
        if self._thread is not None:
            await asyncio.to_thread(self._thread.join, 3)
            self._thread = None
        process, self.process = self.process, None
        if process is not None and process.poll() is None:
            process.terminate()
            try:
                await asyncio.to_thread(process.wait, 5)
            except subprocess.TimeoutExpired:
                process.kill()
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
        from websockets.asyncio.server import broadcast

        broadcast(self.viewers, json.dumps(self.control.snapshot()))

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
            await socket.send(json.dumps(self.control.snapshot()))
            async for raw in socket:
                message = json.loads(raw)
                if message.get("type") == "take":
                    was_driving = self.control.user_driving
                    self.control.take(held=bool(message.get("held")))
                    if not was_driving:
                        await self._settle_agent_input()
                    await socket.send(json.dumps({"type": "taken", "id": message.get("id")}))
                    if not was_driving or message.get("held"):
                        self._broadcast()
                elif message.get("type") == "release":
                    self.control.release()
                    self._broadcast()
                elif message.get("type") == "offer":
                    self.control.offered = str(message.get("target") or "")
        except ConnectionClosed:
            pass  # The app quit or crashed.
        finally:
            self.viewers.discard(socket)
            # Nobody is left to press Hand Back, unless the agent is waiting to be answered.
            if not self.viewers and not self.control.reason:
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

    def _show_pointer(self, message: dict) -> None:
        """Tell the app where the agent's mouse went, so the user can see what it does."""
        if message.get("method") != "Input.dispatchMouseEvent" or not self.viewers:
            return
        from websockets.asyncio.server import broadcast

        params = message.get("params") or {}
        pointer = {"type": "pointer", "x": params.get("x"), "y": params.get("y")}
        pointer["pressed"] = params.get("type") == "mousePressed"
        broadcast(self.viewers, json.dumps(pointer))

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
