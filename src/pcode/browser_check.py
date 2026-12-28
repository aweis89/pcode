"""`pcode browser-check`: whether a browser works as the one the user and agent share.

    pcode browser-check                                   the browser pcode would use
    pcode browser-check "/Applications/Microsoft Edge.app"
    pcode browser-check --quick --json APP                what Settings asks before taking one

Runs the real live browser (`pcode.live_browser`) on throwaway profiles, so it finds what a
browser update breaks as well as what a change here does. CI runs it on a pinned Chrome for
Testing and, on a schedule, on current Chrome and Edge.
"""

from __future__ import annotations

import argparse
import asyncio
import base64
import contextlib
import json
import os
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import threading
import time
from collections.abc import Awaitable, Callable
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

STEP_SECONDS = 30
START_SECONDS = 60  # It says its version first, then starts: up to 20 s each when cold.
LOGINS_SECONDS = 120  # These start several browsers, which take their time on a busy Mac.
SETTLE_SECONDS = 5  # For a picture of the page as it was asked for.
# Settings gives up on a quick check after 60 s, which must have cleaned up before then.
QUICK_SECONDS = 40
WIDTH, HEIGHT = 800, 600
SCALE = 2  # `live_chrome.start` runs every browser at it.

# A red block to find in the picture, a button where it says, and a field to type in.
_PAGE = """<!doctype html><title>Check</title><body style="margin:0;background:#fff">
<div style="position:absolute;left:0;top:0;width:400px;height:300px;background:#f00"></div>
<button id=press style="position:absolute;left:500px;top:100px;width:100px;height:40px"
  onclick="document.title = 'Pressed'">Press</button>
<input id=field style="position:absolute;left:500px;top:200px">"""

# Read the picture back in the page: which pixels are red says at what size it was drawn.
_PIXELS = """async ([data, points]) => {
  const image = new Image();
  image.src = 'data:image/png;base64,' + data;
  await image.decode();
  const canvas = document.createElement('canvas');
  [canvas.width, canvas.height] = [image.width, image.height];
  const drawing = canvas.getContext('2d');
  drawing.drawImage(image, 0, 0);
  return points.map(([x, y]) => [...drawing.getImageData(x, y, 1, 1).data.slice(0, 3)]);
}"""


class Failed(Exception):
    """What is wrong with the browser, for the user."""


class _Site(BaseHTTPRequestHandler):
    """Signs in whoever asks to."""

    def do_GET(self) -> None:
        self.send_response(200)
        self.send_header("Content-Type", "text/html")
        if self.path == "/sign-in":
            self.send_header("Set-Cookie", "signed=in; Max-Age=86400; Path=/; HttpOnly")
        if self.path == "/switch":
            self.send_header("Set-Cookie", "signed=other; Max-Age=86400; Path=/; HttpOnly")
        self.end_headers()
        cookies = self.headers.get("Cookie", "")
        said = {"signed=in": "Signed in", "signed=other": "Switched"}
        title = " and ".join(text for cookie, text in said.items() if cookie in cookies)
        self.wfile.write(f"<title>{title or 'Signed out'}</title>".encode())

    def log_message(self, *args) -> None:
        pass


@contextlib.contextmanager
def _site():
    server = ThreadingHTTPServer(("127.0.0.1", 0), _Site)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        yield f"http://127.0.0.1:{server.server_port}"
    finally:
        server.shutdown()
        server.server_close()


class _Session:
    """A live browser with the agent's connection to it."""

    def __init__(self, app: str, workspace: Path) -> None:
        self.app, self.workspace = app, workspace

    async def __aenter__(self):
        from playwright.async_api import async_playwright

        from pcode.live_browser import LiveBrowser

        self.live = LiveBrowser(self.workspace, self.app)
        self._stack = contextlib.AsyncExitStack()
        try:
            self._stack.push_async_callback(self.live.close)
            await self.live.ensure()
            playwright = await self._stack.enter_async_context(async_playwright())
            browser = await playwright.chromium.connect_over_cdp(self.live.agent_url)
            self.page = await browser.contexts[0].new_page()
        except BaseException:
            await self._stack.aclose()
            raise
        return self

    async def __aexit__(self, *exc) -> None:
        await self._stack.aclose()


async def _draws(session: _Session) -> None:
    page = session.page
    cdp = await page.context.new_cdp_session(page)
    # As the app sizes it.
    size = {"width": WIDTH, "height": HEIGHT, "deviceScaleFactor": SCALE, "mobile": False}
    await cdp.send("Emulation.setDeviceMetricsOverride", size)
    await page.set_content(_PAGE)
    if (said := await page.evaluate("[innerWidth, innerHeight]")) != [WIDTH, HEIGHT]:
        raise Failed(f"It makes an {WIDTH}x{HEIGHT} page {said[0]}x{said[1]}.")
    frames: asyncio.Queue = asyncio.Queue()
    cdp.on("Page.screencastFrame", frames.put_nowait)
    await cdp.send("Page.startScreencast", {"format": "png", "maxWidth": 8192, "maxHeight": 8192})
    problem = "It draws no pages."
    # The first frames can be from before the page took its size.
    with contextlib.suppress(TimeoutError):
        async with asyncio.timeout(SETTLE_SECONDS):
            while problem:
                frame = await frames.get()
                await cdp.send("Page.screencastFrameAck", {"sessionId": frame["sessionId"]})
                problem = await _misdrawn(page, frame["data"])
    await cdp.send("Page.stopScreencast")
    if problem:
        raise Failed(problem)


async def _misdrawn(page, picture: str) -> str:
    """What is wrong with a picture of `_PAGE`, or ""."""
    drawn = struct.unpack(">II", base64.b64decode(picture)[16:24])
    if drawn != (WIDTH * SCALE, HEIGHT * SCALE):
        return f"It draws pages at the wrong size ({drawn[0]}x{drawn[1]})."
    # Just inside the block's far corner, and just outside it.
    corner = (400 * SCALE, 300 * SCALE)
    points = [[corner[0] - 8, corner[1] - 8], [corner[0] + 8, corner[1] + 8]]
    inside, outside = await page.evaluate(_PIXELS, [picture, points])
    red = [colour[0] > 180 and colour[1] < 90 for colour in (inside, outside)]
    return "" if red == [True, False] else "It draws pages at the wrong size, so clicks would miss."


async def _acts(session: _Session) -> None:
    page = session.page
    await page.mouse.click(550, 120)
    if await page.title() != "Pressed":
        raise Failed("A click didn't land where it was aimed.")
    await page.mouse.click(510, 210)
    await page.keyboard.type("héllo")
    if await page.input_value("#field") != "héllo":
        raise Failed("Typing didn't reach the page.")


async def _looks_ordinary(session: _Session) -> None:
    automated, agent = await session.page.evaluate("[navigator.webdriver, navigator.userAgent]")
    if automated or "Headless" in agent:
        raise Failed("It tells websites it is automated, so some will refuse sign-in.")


async def _takes_turns(session: _Session) -> None:
    from playwright.async_api import Error
    from websockets.asyncio.client import connect

    from pcode.live_browser import FENCED

    async with connect(session.live.control_url) as app:

        async def heard(kind: str, **fields) -> None:
            async for raw in app:
                message = json.loads(raw)
                if message.get("type") == kind and fields.items() <= message.items():
                    return

        await app.send(json.dumps({"type": "take", "id": 1, "held": True}))
        await heard("taken", id=1)
        try:
            await session.page.evaluate("document.title = 'Moved'")
        except Error as error:
            if FENCED not in str(error):
                raise
        else:
            raise Failed("The agent could act while the user was driving.")
        await app.send(json.dumps({"type": "release"}))
        await heard("state", driver="agent")
    if await session.page.evaluate("document.title") == "Moved":
        raise Failed("What the agent tried while the user was driving happened anyway.")


async def _keeps_logins(app: str, workspace: Path) -> None:
    with _site() as site:
        async with _Session(app, workspace) as session:
            await session.page.goto(f"{site}/sign-in")
            live = session.live
            assert live.logins is not None
            await live.logins.save(live.profile, live.chrome_url, live._executable)
        async with _Session(app, workspace) as session:
            await session.page.goto(site)
            if await session.page.title() != "Signed in":
                raise Failed("A saved login was lost in the next browser.")


async def _keeps_one_site(app: str, workspace: Path) -> None:
    """Saving one site changes only its login. Cookies ignore ports, so the hosts must differ."""
    with _site() as site:
        other = site.replace("127.0.0.1", "localhost")

        async def titles(session: _Session, *addresses: str) -> list[str]:
            said = []
            for address in addresses:
                await session.page.goto(address)
                said.append(await session.page.title())
            return said

        async def save(session: _Session, host: str, *, add: bool) -> None:
            live = session.live
            assert live.logins is not None
            await live.logins.save_site(
                host, live.profile, live.chrome_url, live._executable, add=add, update=False
            )

        async with _Session(app, workspace) as session:
            assert session.live.logins is not None
            await session.live.logins.forget()
            await titles(session, f"{site}/sign-in", f"{other}/sign-in")
            await save(session, "localhost", add=True)
        async with _Session(app, workspace) as first, _Session(app, workspace) as second:
            if await titles(first, site, other) != ["Signed out", "Signed in"]:
                raise Failed("Saving one site's login saved another's, or lost its own.")
            await titles(first, f"{site}/sign-in")
            await titles(second, f"{other}/switch")
            await save(first, "127.0.0.1", add=True)
            await save(second, "localhost", add=False)
        async with _Session(app, workspace) as session:
            if await titles(session, site, other) != ["Signed in", "Switched"]:
                raise Failed("Saving one site's login disturbed another's, or wasn't kept.")


Report = Callable[[str, str], None]


async def check(app: str, *, quick: bool = False, report: Report = lambda *_: None) -> str:
    """Try `app`, reporting each step's name and problem; the first problem, or ""."""
    first = ""

    async def step(name: str, work: Awaitable[object], seconds: float = STEP_SECONDS) -> bool:
        nonlocal first
        try:
            async with asyncio.timeout(seconds):
                await work
            problem = ""
        except TimeoutError:
            problem = f"It stopped answering ({name.lower()})."
        except Exception as error:  # noqa: BLE001 - whatever it is, this browser doesn't work.
            problem = str(error).strip().split("\n")[0] or type(error).__name__
        first = first or problem
        report(name, problem)
        return not problem

    with _scratch() as folder:
        workspace = Path(folder) / "project"
        workspace.mkdir()
        with _apart(Path(folder) / "state", quick):
            session = _Session(app, workspace)
            if not await step("Starts", session.__aenter__(), START_SECONDS):
                return first
            try:
                drew = await step("Draws pages at the right size", _draws(session))
                if drew:
                    await step("Clicks and types", _acts(session))
                await step("Looks like an ordinary browser", _looks_ordinary(session))
                if not quick:
                    await step("Takes turns with the user", _takes_turns(session))
            finally:
                await session.__aexit__(None, None, None)
            if not quick:
                await step("Keeps saved logins", _keeps_logins(app, workspace), LOGINS_SECONDS)
                await step(
                    "Saves one site's login", _keeps_one_site(app, workspace), LOGINS_SECONDS
                )
    return first


@contextlib.contextmanager
def _scratch():
    """A folder that goes away even though a closed browser's helpers write on for a moment."""
    folder = tempfile.mkdtemp(prefix="pcode-check-")
    try:
        yield folder
    finally:
        deadline = time.monotonic() + 10
        gone = 0  # Looks in a row: a helper can put back a folder already removed.
        while gone < 3 and time.monotonic() < deadline:
            shutil.rmtree(folder, ignore_errors=True)
            time.sleep(0.1)
            gone = 0 if os.path.exists(folder) else gone + 1


async def _check_or_stop(app: str, quick: bool, report: Report) -> str:
    """`check`, leaving no browser behind when it is stopped or takes too long."""
    checking = asyncio.create_task(check(app, quick=quick, report=report))
    asyncio.get_running_loop().add_signal_handler(signal.SIGTERM, checking.cancel)
    try:
        async with asyncio.timeout(QUICK_SECONDS if quick else None):
            return await checking
    except TimeoutError:
        return "It took too long to answer."
    except asyncio.CancelledError:
        return "The check was stopped."


@contextlib.contextmanager
def _apart(state: Path, quick: bool):
    """Keep profiles and logins away from the user's own.

    A quick check uses no keychain either: it saves nothing, and macOS could stop to ask.
    """
    changes = {"XDG_STATE_HOME": str(state)}
    if quick:
        flags = os.environ.get("PCODE_LIVE_BROWSER_ARGS", "")
        changes["PCODE_LIVE_BROWSER_ARGS"] = f"{flags} --use-mock-keychain".strip()
    before = {name: os.environ.get(name) for name in changes}
    os.environ.update(changes)
    try:
        yield
    finally:
        for name, value in before.items():
            if value is None:
                del os.environ[name]
            else:
                os.environ[name] = value


def _version(executable: str) -> str:
    try:
        said = subprocess.run([executable, "--version"], capture_output=True, text=True, timeout=5)
    except OSError, subprocess.SubprocessError:
        return executable
    return said.stdout.strip() or executable


def main(arguments: list[str]) -> int:
    parser = argparse.ArgumentParser(
        prog="pcode browser-check",
        description="Check that a browser works as the one you and the agent share.",
    )
    parser.add_argument("app", nargs="?", help="its app or program; the one pcode uses if left out")
    parser.add_argument("--quick", action="store_true", help="skip taking turns and saved logins")
    parser.add_argument("--json", action="store_true", help='print {"ok": ..., "problem": ...}')
    options = parser.parse_args(arguments)

    from pcode import live_chrome

    def said(name: str, problem: str) -> None:
        print(f"{'✗' if problem else '✓'} {name}" + (f": {problem}" if problem else ""), flush=True)

    try:
        app = str(Path(options.app).expanduser().resolve()) if options.app else ""
        app = app or live_chrome.browser_app()
        executable = live_chrome.executable(app)
        if not options.json:
            print(_version(executable), flush=True)
        report = (lambda *_: None) if options.json else said
        # As a chosen app even when it was found, so nothing else is tried in its place.
        problem = asyncio.run(_check_or_stop(app or executable, options.quick, report))
    except (RuntimeError, ValueError) as error:
        problem = str(error)
        if not options.json:
            print(problem, file=sys.stderr)
    if options.json:
        print(json.dumps({"ok": not problem, "problem": problem}))
    return 1 if problem else 0
