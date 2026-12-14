"""The conversation's browser: one real Chrome the bundled `browser` extension drives.

Lives outside the extension because `/reload` re-imports extension modules,
and the browser (with whatever the user logged in to) has to outlive that.
Never persisted: a fresh pcode starts with the browser off, and the cookies of
a session that was logged in leave with the process.

Two decisions differ from Harness's own `PlaywrightBrowser` capability:

- The session is owned here, not by the capability. That capability opens a
  browser per agent run and closes it when the run ends; pcode runs one agent
  run per turn, so under it the user would log in and lose the session at the
  end of the turn. One `PlaywrightBrowserSession` is handed to every run,
  parent or sub-agent, until `/browser off` or exit.
- The browser is the user's installed Chrome, attached over CDP, not
  Playwright's Chromium. Playwright launches its build with `--enable-automation`
  (`navigator.webdriver` is true) and no Google API keys, and Google refuses to
  sign in to that browser ("controlled through software automation"). Chrome
  started by us with only a debugging port and its own profile carries neither
  mark. When no Chrome is installed the session falls back to Playwright's
  Chromium, which works everywhere except such sign-in pages.
- The page opens in the browser's own default context rather than a fresh one
  (`SharedContextSession`). Harness isolates every run in a new context so a
  run never inherits a login; here inheriting is the point. On the Chrome we
  launch, the default context is the pcode profile on disk, so a login made
  once holds across pcode sessions. `/browser attach` (or
  `PCODE_BROWSER_CDP_URL`) joins the user's everyday Chrome instead, where the
  default context holds every account they are signed in to; that is the
  higher-risk choice and is never the default.
"""

from __future__ import annotations

import asyncio
import contextvars
import json
import os
import re
import shutil
import socket
import subprocess
import sys
from pathlib import Path
from typing import Annotated, Any, Literal
from urllib.parse import parse_qsl, unquote, urlencode, urljoin, urlsplit, urlunsplit

from pydantic import Field
from typing_extensions import TypedDict

# A coding agent's usual target is its own dev server on localhost, which the
# Harness default (an SSRF guard for untrusted deployments) would refuse.
BLOCK_PRIVATE_ADDRESSES = False
# Every action returns page text; below the Harness default because a browsing
# turn is many actions and each lands in the conversation.
MAX_CONTENT_TOKENS = 2500
CHROME_START_SECONDS = 20
CHROME_CANDIDATES = (
    "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
    "google-chrome",
    "google-chrome-stable",
    "chromium",
    "chromium-browser",
    "/Applications/Chromium.app/Contents/MacOS/Chromium",
)


def chrome_executable() -> str | None:
    """The Chrome to launch: `PCODE_BROWSER_CHROME`, else the first installed candidate."""
    configured = os.environ.get("PCODE_BROWSER_CHROME", "").strip()
    candidates = (configured,) if configured else CHROME_CANDIDATES
    for candidate in candidates:
        if "/" in candidate:
            if Path(candidate).is_file():
                return candidate
        elif shutil.which(candidate):
            return candidate
    return None


def profile_dir() -> Path:
    """Chrome's profile for the agent, apart from the user's own so no login leaks in."""
    state = Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local" / "state")
    return state / "pcode" / "chrome"


def _chrome_profile_dirs() -> list[Path]:
    """Where Chrome, Chromium, and Edge keep their debugging port files."""
    home = Path.home()
    return [
        home / "Library" / "Application Support" / "Google" / "Chrome",
        home / "Library" / "Application Support" / "Chromium",
        home / ".config" / "google-chrome",
        home / ".config" / "chromium",
        home / "Library" / "Application Support" / "Microsoft Edge",
        home / ".config" / "microsoft-edge",
    ]


def _listening(port: int) -> bool:
    """Whether something accepts connections on the loopback `port`."""
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=0.3):
            return True
    except OSError:
        return False


def _read_port_file(file: Path) -> tuple[int, str] | None:
    try:
        port, path = file.read_text().split()[:2]
        return int(port), path
    except OSError, ValueError:
        return None


def running_chrome_url() -> str | None:
    """The CDP endpoint of a user's Chromium-based browser with remote debugging on.

    `PCODE_BROWSER_CDP_URL` wins. Otherwise Chrome writes `DevToolsActivePort`
    (port, then the browser websocket path) into its profile when started with
    `--remote-debugging-port` or when `chrome://inspect/#remote-debugging` is
    toggled on; `PCODE_BROWSER_PORT_FILE` names that file elsewhere and is
    trusted as given.

    A browser that crashed or was killed leaves its file behind, so discovered
    files only count while their port is listening; otherwise a dead Chrome
    file shadows a live Edge one forever. Of several live browsers, the one
    whose file is newest (most recently started or toggled) wins.
    """
    configured = os.environ.get("PCODE_BROWSER_CDP_URL", "").strip()
    if configured:
        return configured
    named = os.environ.get("PCODE_BROWSER_PORT_FILE", "").strip()
    if named:
        found = _read_port_file(Path(named))
        return f"ws://127.0.0.1:{found[0]}{found[1]}" if found else None
    live: list[tuple[float, int, str]] = []
    for file in (d / "DevToolsActivePort" for d in _chrome_profile_dirs()):
        found = _read_port_file(file)
        if found is None or not _listening(found[0]):
            continue
        try:
            mtime = file.stat().st_mtime
        except OSError:
            mtime = 0.0
        live.append((mtime, *found))
    if not live:
        return None
    _, port, path = max(live, key=lambda entry: entry[0])
    return f"ws://127.0.0.1:{port}{path}"


REMOTE_DEBUGGING_PAGE = "chrome://inspect/#remote-debugging"
EDGE_REMOTE_DEBUGGING_PAGE = "edge://inspect/#remote-debugging"
# (name, executable, its remote-debugging page) for the browsers attach can join.
DEBUGGING_BROWSERS = (
    (
        "Microsoft Edge",
        "/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge",
        EDGE_REMOTE_DEBUGGING_PAGE,
    ),
    (
        "Google Chrome",
        "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
        REMOTE_DEBUGGING_PAGE,
    ),
    ("Chromium", "/Applications/Chromium.app/Contents/MacOS/Chromium", REMOTE_DEBUGGING_PAGE),
    ("Microsoft Edge", "microsoft-edge", EDGE_REMOTE_DEBUGGING_PAGE),
    ("Microsoft Edge", "microsoft-edge-stable", EDGE_REMOTE_DEBUGGING_PAGE),
    ("Google Chrome", "google-chrome", REMOTE_DEBUGGING_PAGE),
    ("Google Chrome", "google-chrome-stable", REMOTE_DEBUGGING_PAGE),
    ("Chromium", "chromium", REMOTE_DEBUGGING_PAGE),
    ("Chromium", "chromium-browser", REMOTE_DEBUGGING_PAGE),
)


def _installed(executable: str) -> bool:
    return Path(executable).is_file() if "/" in executable else shutil.which(executable) is not None


def _running(executable: str) -> bool:
    """Whether a process named like `executable` runs (`pgrep -x`; 15-char name limit)."""
    try:
        result = subprocess.run(
            ["pgrep", "-x", Path(executable).name[:15]],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=2,
        )
    except OSError, subprocess.SubprocessError:
        return False
    return result.returncode == 0


def debugging_browser() -> tuple[str, str, str] | None:
    """The user's browser whose remote-debugging switch to show: (name, executable, page).

    `PCODE_BROWSER_CHROME` wins. Otherwise a browser that is already running
    (the one the user is in), else the first installed one.
    """
    configured = os.environ.get("PCODE_BROWSER_CHROME", "").strip()
    if configured:
        if not _installed(configured):
            return None
        if "edge" in Path(configured).name.lower():
            return ("Microsoft Edge", configured, EDGE_REMOTE_DEBUGGING_PAGE)
        return ("Chrome", configured, REMOTE_DEBUGGING_PAGE)
    installed = [entry for entry in DEBUGGING_BROWSERS if _installed(entry[1])]
    for entry in installed:
        if _running(entry[1]):
            return entry
    return installed[0] if installed else None


def show_remote_debugging_toggle() -> str | None:
    """Open the remote-debugging switch in the user's own browser; its name, or None if none.

    Chromium browsers forward a URL given to a second invocation to the running
    instance, or start one on the default profile, so this lands in the
    everyday browser either way. On macOS that goes through `open -a`: a cold
    start from the binary itself drops a `chrome://` URL on the floor.
    Detached: the process is not ours to wait on.
    """
    found = debugging_browser()
    if found is None:
        return None
    name, executable, page = found
    command = [executable, page]
    if sys.platform == "darwin" and ".app/Contents/MacOS/" in executable:
        bundle = Path(executable)
        while bundle.suffix != ".app":
            bundle = bundle.parent
        command = ["open", "-a", str(bundle), page]
    _detach(command)
    return name


def _detach(command: list[str]) -> None:
    subprocess.Popen(
        command,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        start_new_session=True,
    )


def _free_port() -> int:
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


# Marks the agent's tabs in the user's tab strip: the title gets a prefix, put
# back whenever the site changes its title. Per page, never on the context,
# which in attach mode holds the user's own tabs. Top frame only; idempotent,
# since it is both injected for future documents and run on the current one.
#
# It only rewrites a <title> that exists. Setting `document.title` before the
# parser reaches the site's own <title> (a script ahead of it in <head> gives
# the observer that moment) would create a second one ahead of it and hide the
# real title. A page without a title stays unmarked: Chrome shows its URL. The
# rewrite budget stops a tug of war with a site that enforces its own title.
TAB_MARK = "\N{ROBOT FACE} "
_MARK_TAB = """(mark) => {
  if (window.top !== window || window.__pcodeTabMark) return;
  window.__pcodeTabMark = true;
  let budget = 50, since = Date.now();
  const observer = new MutationObserver(() => fix());
  const fix = () => {
    const element = document.getElementsByTagNameNS('http://www.w3.org/1999/xhtml', 'title')[0];
    const title = document.title;
    if (!element || !title || title.startsWith(mark)) return;
    if (Date.now() - since > 1000) { budget = 50; since = Date.now(); }
    if (--budget < 0) { observer.disconnect(); return; }
    element.textContent = mark + title;
  };
  observer.observe(document, {childList: true, subtree: true, characterData: true});
  fix();
}"""


def _session_class():
    from pydantic_ai_harness.playwright import PlaywrightBrowserSession

    class SharedContextSession(PlaywrightBrowserSession):
        """A session whose page lives in the browser's default context.

        Overrides the private `_launch` of the pinned Harness revision: the
        only difference is `browser.contexts[0]` in place of `new_context()`
        when the browser has one, so the page shares that context's cookies.
        The guards Harness installs (route, websocket, page wiring) are kept.
        A browser reached over CDP is left running by Harness's own teardown,
        which only disconnects; the page opened here is closed first so no
        stray tab is left in the user's window.
        """

        async def _launch(self) -> None:
            assert self._driver_cm is not None
            if self._driver is None:
                self._driver = await self._driver_cm.__aenter__()
                self._driver_entered = True
            if self._browser is not None:
                stale = self._browser
                await self._bounded(stale.close())
                self._browser = None
            browser = await self._connect(self._driver)
            if browser is None:
                return
            self._browser = browser
            if browser.contexts:
                context = browser.contexts[0]
            else:  # pragma: no cover - a launched Chromium has none until asked
                context = await self._bounded(
                    browser.new_context(service_workers="block", accept_downloads=True)
                )
            self._context = context
            page = await self._bounded(context.new_page())
            if self.policy.enforced():
                await self._bounded(context.route("**/*", self._route_guard))
                await self._bounded(context.route_web_socket("**/*", self._websocket_guard))
            self._wire_page(page)
            self.pages.append(page)
            self.page = page
            await self._mark(page)
            # Show the new tab once, so in the user's own Chrome they watch the
            # agent's tab rather than whichever they had open. Never again
            # per action: switching away afterwards is the user's choice.
            try:
                await self._bounded(page.bring_to_front())
            except Exception:  # noqa: BLE001 - cosmetic; the page works without it.
                pass

        async def open_tab(self):
            page = await super().open_tab()
            await self._mark(page)
            return page

        def _on_popup(self, popup) -> None:
            super()._on_popup(popup)
            if popup in self.pages:  # Kept, not closed over the tab limit.
                self._spawn(self._mark(popup))

        async def _mark(self, page) -> None:
            """Prefix the tab's title, before the next navigation can outrun it.

            Injected for later documents, then run on the one already loaded
            (a popup arrives mid-load). Cosmetic, so errors are dropped.
            """
            try:
                await self._bounded(page.add_init_script(f"({_MARK_TAB})({json.dumps(TAB_MARK)})"))
                await self._bounded(page.evaluate(_MARK_TAB, TAB_MARK))
            except Exception:  # noqa: BLE001 - the page may be gone or a fake.
                pass

        async def list_tabs(self) -> list[tuple[str, str]]:
            """Read browser targets over CDP, without evaluating possibly hung pages.

            A browser's debugging switch can expose only a WebSocket, with no
            HTTP `/json/list` endpoint. Reuse Playwright's connection instead.
            """
            await self.ensure_page()
            assert self._browser is not None
            cdp = await self._bounded(self._browser.new_browser_cdp_session())
            try:
                result = await self._bounded(cdp.send("Target.getTargets"))
            finally:
                await self._bounded(cdp.detach())
            return [
                (target.get("title", ""), target.get("url", ""))
                for target in result["targetInfos"]
                if target.get("type") == "page"
            ]

        async def __aexit__(self, exc_type, *rest) -> None:
            for page in list(self.pages):
                try:
                    await page.close()
                except Exception:  # noqa: BLE001 - the tab may already be gone.
                    pass
            await super().__aexit__(exc_type, *rest)

    return SharedContextSession


# In-page JavaScript for the two transfers Playwright has no API for.
_READ_IN_PAGE = """async ([url, limit]) => {
  const response = await fetch(url, {credentials: 'include'});
  if (!response.ok) throw new Error(`HTTP ${response.status}`);
  const bytes = new Uint8Array(await response.arrayBuffer());
  if (bytes.length > limit) throw new Error(`${bytes.length} bytes is over the save limit`);
  let binary = '';
  for (let i = 0; i < bytes.length; i += 0x8000) {
    binary += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
  }
  return btoa(binary);
}"""
_DROP_FILES = """(target, files) => {
  const transfer = new DataTransfer();
  for (const file of files) {
    const bytes = Uint8Array.from(atob(file.data), (c) => c.charCodeAt(0));
    transfer.items.add(new File([bytes], file.name, {type: file.type}));
  }
  const box = target.getBoundingClientRect();
  const at = {clientX: box.left + box.width / 2, clientY: box.top + box.height / 2};
  for (const type of ['dragenter', 'dragover', 'drop', 'dragleave']) {
    target.dispatchEvent(new DragEvent(type, {
      bubbles: true, cancelable: true, dataTransfer: transfer, ...at,
    }));
  }
}"""
# Whether an <iframe> shows anything. Its client box excludes the default
# border, which gives even a width=0 height=0 frame a 4x4 bounding box.
_RENDERED_FRAME = """(e) => e.clientWidth > 0 && e.clientHeight > 0
  && getComputedStyle(e).visibility !== 'hidden'"""
# Set inside `get_text` and `execute_js`. A ContextVar, so another tool waiting
# on the operation lock in a different task still gets its result capped.
_WHOLE_OUTPUT = contextvars.ContextVar("pcode_browser_whole_output", default=False)
# A backstop for those whole results where no output limit spills them (an
# agent built without pcode's limits, or `tool_output_mode off`).
_MAX_WHOLE_CHARS = 1_000_000
# Files cross the CDP connection whole, and in-page as base64 strings.
_MAX_TRANSFER_BYTES = 100 * 1024 * 1024
_MAX_REDIRECTS = 10


def _toolset_class():
    """Harness's toolset, adjusted where its defaults lose data or mislead the model.

    - `get_text` and `execute_js` return their whole result. Harness caps every
      result at `MAX_CONTENT_TOKENS`, which is pcode's spill threshold too, so a
      large read was cut first and then spilled: the stored copy held only the
      cut text, and data pulled out of a page (JSON, base64) was lost. These two
      are deliberate reads; pcode's own output limits spill them whole. Page text
      returned beside an action stays capped.
    - The child-frame sweep skips frames that are not rendered. `innerText` of a
      document with no layout falls back to its raw text, scripts included, so
      every hidden helper frame (Google apps carry several) added kilobytes of
      inline JavaScript to each result.
    - Screenshots are taken in CSS pixels. On a HiDPI display the device-pixel
      image is twice the size of the coordinates `click('x,y')` takes, so a
      point read off the picture missed.
    - `download` and `upload` move files between disk and the logged-in page.
    """
    import base64
    import mimetypes

    from playwright.async_api import Error as PlaywrightError
    from pydantic_ai import BinaryContent, ToolReturn
    from pydantic_ai_harness.playwright import EgressRequest, PlaywrightBrowserToolset

    # Private: frame URLs are redacted exactly as Harness redacts its own.
    from pydantic_ai_harness.playwright._toolset import _without_credentials

    whole = _WHOLE_OUTPUT

    class PcodeBrowserToolset(PlaywrightBrowserToolset):
        def _truncate_output(self, text: str) -> str:
            if whole.get():
                return _head(text, _MAX_WHOLE_CHARS)
            return super()._truncate_output(text)

        async def _frame_text(self, page, budget_ms: int) -> list[str]:
            texts: list[str] = []

            async def rendered(frame) -> bool:
                # A frame inside a hidden frame has no layout either, so every
                # ancestor up to the page must be showing.
                while frame.parent_frame is not None:
                    element = await frame.frame_element()
                    try:
                        if not await element.evaluate(_RENDERED_FRAME):
                            return False
                    finally:
                        await element.dispose()
                    frame = frame.parent_frame
                return True

            async def sweep() -> None:
                for frame in page.frames[1:]:
                    try:
                        if not await rendered(frame):
                            continue
                        text = await frame.inner_text("body", timeout=budget_ms)
                    except PlaywrightError:
                        continue
                    if text.strip():
                        texts.append(f"[frame {_without_credentials(frame.url)}]\n{text}")

            try:
                await asyncio.wait_for(sweep(), budget_ms / 1000)
            except TimeoutError:
                pass
            return texts

        async def get_text(self, selector: str | None = None, timeout_ms: int | None = None) -> str:
            """Extract text from the page or a specific element.

            The whole text comes back, not a page-sized excerpt; a large one is
            handled by the output limits like any other large result.

            Args:
                selector: CSS selector to read, or an `aria-ref=` handle from
                    `snapshot`. A CSS selector matches the main frame only; reading
                    inside an iframe needs the `aria-ref=` handle. Omit for the whole
                    page's visible text, which includes embedded frames.
                timeout_ms: Override the default timeout for this call, in milliseconds.
                    Must be greater than 0.

            Returns:
                The element's text, or the full page's visible text when no selector
                is given.
            """
            token = whole.set(True)
            try:
                return await super().get_text(selector, timeout_ms)
            finally:
                whole.reset(token)

        async def execute_js(self, script: str, timeout_ms: int | None = None) -> str:
            """Evaluate a JavaScript expression and return its result.

            The whole result comes back, not a page-sized excerpt; a large one
            is handled by the output limits like any other large result. To
            move a file, use `save_file` / `upload_file` instead of passing its
            bytes here.

            Args:
                script: JavaScript expression to evaluate, e.g. `document.title`.
                timeout_ms: Override the default timeout for this call, in milliseconds.
                    Must be greater than 0.

            Returns:
                A string result as-is, objects/arrays as JSON, `null`/`undefined` as
                `'undefined'`, or `JS error: ...` when evaluation raises.
            """
            token = whole.set(True)
            try:
                return await super().execute_js(script, timeout_ms)
            finally:
                whole.reset(token)

        async def screenshot(
            self, full_page: bool = False, timeout_ms: int | None = None
        ) -> Any:  # str | ToolReturn; the import is local, so not resolvable here.
            """Capture a screenshot of the current page.

            The image is in CSS pixels, so a point read off it is the `'x,y'`
            that `click` takes.

            Args:
                full_page: Capture the full scrollable page when `True`, else the
                    current viewport.
                timeout_ms: Override the default timeout for this call, in milliseconds.
                    Must be greater than 0.

            Returns:
                A short note with the page URL, and the PNG as image content so
                vision models can see it.
            """

            async def _screenshot(page, deadlines):
                png = await page.screenshot(
                    full_page=full_page, scale="css", timeout=deadlines.action
                )
                if (oversized := self._oversized_screenshot_error(png)) is not None:
                    return self._error(oversized)
                return ToolReturn(
                    f"Screenshot captured (CSS pixels). URL: {_without_credentials(page.url)}",
                    content=[BinaryContent(data=png, media_type="image/png")],
                )

            return await self._in_operation("screenshot", timeout_ms, _screenshot)

        async def download(
            self,
            destination: Path,
            url: str | None = None,
            selector: str | None = None,
            timeout_ms: int | None = None,
        ) -> str:
            """Write a file the browser can reach to `destination`; see `save_file`."""

            async def fetch(page, source: str, deadlines) -> bytes | str | None:
                """The body at `source` with the login's cookies, or why it was refused.

                Redirects are followed here, one hop at a time, so each one passes
                the egress policy: this client is not behind the page's route guard.
                None means the request could not be completed, not a refusal.
                """
                for _ in range(_MAX_REDIRECTS + 1):
                    reason = await self._session.decide(EgressRequest(url=source, kind="data"))
                    if reason is not None:
                        return f"Error: {reason}: {_without_credentials(source)}"
                    try:
                        response = await page.context.request.get(
                            source, max_redirects=0, timeout=deadlines.navigation
                        )
                    except PlaywrightError:
                        return None
                    try:
                        location = response.headers.get("location")
                        if 300 <= response.status < 400 and location:
                            source = urljoin(source, location)
                            continue
                        return await response.body() if response.ok else None
                    finally:
                        await response.dispose()
                return f"Error: more than {_MAX_REDIRECTS} redirects from {url}"

            async def _download(page, deadlines):
                source = urljoin(page.url, url) if url else page.url
                if selector is not None:
                    async with page.expect_download(timeout=deadlines.action) as started:
                        await page.click(selector, timeout=deadlines.action)
                    download = await started.value
                    destination.parent.mkdir(parents=True, exist_ok=True)
                    try:
                        await download.save_as(destination)
                    except PlaywrightError:
                        # Chrome's default context, reached over CDP, keeps
                        # downloads out of Playwright's hands; fetch the same URL.
                        source = download.url
                    else:
                        size = destination.stat().st_size
                        how = f"the download {selector} started"
                        return f"Saved {size:,} bytes to {destination} from {how}."
                data = None
                if not source.startswith(("blob:", "data:")):
                    data = await fetch(page, source, deadlines)
                    if isinstance(data, str):
                        return self._error(data)
                if data is None:
                    # A blob: URL, or a link only the page can still read (an
                    # expired signed URL the tab already loaded).
                    encoded = await self._await_with_timeout(
                        page.evaluate(_READ_IN_PAGE, [source, _MAX_TRANSFER_BYTES]),
                        deadlines.navigation,
                    )
                    data = base64.b64decode(encoded)
                if len(data) > _MAX_TRANSFER_BYTES:
                    return self._error(f"Error: {len(data):,} bytes is over the save limit.")
                destination.parent.mkdir(parents=True, exist_ok=True)
                destination.write_bytes(data)
                how = _without_credentials(source)
                return f"Saved {len(data):,} bytes to {destination} from {how}."

            try:
                return await self._in_operation(
                    "save_file", timeout_ms, _download, governed_by_navigation=True
                )
            except OSError as error:
                return self._error(f"Error: could not write {destination}: {error}")

        async def upload(
            self,
            selector: str,
            files: list[Path],
            drop: bool = False,
            timeout_ms: int | None = None,
        ) -> str:
            """Give local files to the page; see `upload_file`."""
            missing = [str(path) for path in files if not path.is_file()]
            if missing:
                return await self._refuse(
                    "upload_file", timeout_ms, f"Error: no such file: {', '.join(missing)}"
                )
            if sum(path.stat().st_size for path in files) > _MAX_TRANSFER_BYTES:
                return await self._refuse(
                    "upload_file", timeout_ms, "Error: the files are over the upload limit."
                )

            async def _upload(page, deadlines):
                target = page.locator(selector).first
                names = ", ".join(path.name for path in files)
                if drop:
                    payload = [
                        {
                            "name": path.name,
                            "type": mimetypes.guess_type(path.name)[0]
                            or "application/octet-stream",
                            "data": base64.b64encode(path.read_bytes()).decode(),
                        }
                        for path in files
                    ]
                    await target.evaluate(_DROP_FILES, payload, timeout=deadlines.action)
                    return f"Dropped {names} on {selector}; check the page for the upload."
                is_input = await target.evaluate(
                    "e => e.tagName === 'INPUT' && e.type === 'file'", timeout=deadlines.action
                )
                if is_input:
                    await target.set_input_files(files, timeout=deadlines.action)
                else:
                    async with page.expect_file_chooser(timeout=deadlines.action) as chooser:
                        await target.click(timeout=deadlines.action)
                    await (await chooser.value).set_files(files, timeout=deadlines.action)
                return f"Gave {names} to {selector}; check the page for the upload."

            try:
                return await self._in_operation("upload_file", timeout_ms, _upload)
            except OSError as error:
                return self._error(f"Error: could not read a file to upload: {error}")

    return PcodeBrowserToolset


class BrowserState:
    """Whether the browser tools are offered, and the live session behind them."""

    def __init__(self) -> None:
        self.enabled = False
        self.attach = False
        self.pane = False
        self.session: Any = None
        self.toolset: Any = None
        self.cdp_url: str | None = None
        self.process: subprocess.Popen | None = None
        self._armed = False
        self._launch_lock: asyncio.Lock | None = None

    @property
    def attached(self) -> bool:
        """Joined a Chrome someone else started, which is theirs to close."""
        return self.attach

    def open(self):
        """Build (not launch) the session and toolset; idempotent.

        Raises `ValueError` in attach mode when no running Chrome is found.
        """
        if self.session is None:
            from pydantic_ai_harness.playwright import EgressPolicy

            if self.attach:
                self.cdp_url = running_chrome_url()
                if self.cdp_url is None:
                    raise ValueError(
                        "No running Chrome, Chromium, or Edge with remote debugging found. "
                        "Enable remote debugging in your browser "
                        "(chrome://inspect/#remote-debugging in Chrome, "
                        "edge://inspect/#remote-debugging in Edge), "
                        "or set PCODE_BROWSER_CDP_URL."
                    )
            elif chrome_executable():
                # The port is chosen now so the session can be built before the
                # browser exists; Chrome starts on the first tool call.
                self.cdp_url = f"http://127.0.0.1:{_free_port()}"
            else:
                self.cdp_url = None
            self.session = _session_class()(
                policy=EgressPolicy(block_private_addresses=BLOCK_PRIVATE_ADDRESSES),
                headless=False,
                cdp_url=self.cdp_url,
                auto_install_chromium=True,
            )
            self.toolset = _toolset_class()(
                session=self.session, max_content_tokens=MAX_CONTENT_TOKENS
            )
        return self.toolset

    async def arm(self) -> None:
        """Enter the session once, on the loop the tools run on.

        Entering is cheap and launches nothing. Entering twice would discard the
        driver handle, so it is guarded.
        """
        if self.session is not None and not self._armed:
            await self.session.__aenter__()
            self._armed = True

    async def ensure_chrome(self) -> str:
        """Start Chrome on the debugging port unless one is already answering there.

        Returns a line describing what happened, for a notice. Nothing to do
        when attaching to a foreign endpoint or falling back to Chromium.
        """
        if self.cdp_url is None or self.attached:
            return ""
        if self._launch_lock is None:
            self._launch_lock = asyncio.Lock()
        async with self._launch_lock:
            if self.process is not None and self.process.poll() is None:
                return ""
            if await self._answering():
                return ""
            executable = chrome_executable()
            if executable is None:  # pragma: no cover - open() would have chosen Chromium
                return ""
            port = self.cdp_url.rsplit(":", 1)[1]
            profile = profile_dir()
            profile.mkdir(parents=True, exist_ok=True)
            self.process = subprocess.Popen(
                [
                    executable,
                    f"--remote-debugging-port={port}",
                    f"--user-data-dir={profile}",
                    "--no-first-run",
                    "--no-default-browser-check",
                    "about:blank",
                ],
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                start_new_session=True,
            )
            deadline = asyncio.get_running_loop().time() + CHROME_START_SECONDS
            while asyncio.get_running_loop().time() < deadline:
                if self.process.poll() is not None:
                    raise RuntimeError(
                        f"Chrome exited at startup (code {self.process.returncode})."
                    )
                if await self._answering():
                    return f"Started Chrome ({executable}) with profile {profile}."
                await asyncio.sleep(0.2)
            raise RuntimeError(
                f"Chrome did not open its debugging port within {CHROME_START_SECONDS}s."
            )

    async def _answering(self) -> bool:
        assert self.cdp_url is not None
        import httpx

        try:
            async with httpx.AsyncClient(timeout=1.0) as client:
                response = await client.get(self.cdp_url.rstrip("/") + "/json/version")
            return response.status_code == 200
        except httpx.HTTPError:
            return False

    async def close(self) -> None:
        """Disconnect, then quit the Chrome we started; safe when nothing was."""
        session, self.session, self.toolset = self.session, None, None
        armed, self._armed = self._armed, False
        process, self.process = self.process, None
        self.cdp_url = None
        self.attach = False
        self.pane = False
        try:
            if session is not None and armed:
                await session.__aexit__(None, None, None)
        finally:
            if process is not None and process.poll() is None:
                process.terminate()
                try:
                    await asyncio.to_thread(process.wait, 5)
                except subprocess.TimeoutExpired:
                    process.kill()

    async def list_tabs(self) -> list[tuple[str, str]]:
        """Every tab as (title, url), the user's included, without evaluating pages."""
        if self.session is None:
            return []
        return await self.session.list_tabs()

    @property
    def launched(self) -> bool:
        return self.session is not None and self.session.page is not None

    def describe(self) -> str:
        """One line for `/browser status`."""
        if not self.enabled:
            return "off"
        if self.pane:
            return "on, Pcode.app side-pane browser"
        if self.cdp_url is None:
            how = "Playwright's Chromium (no Chrome found; Google sign-in will refuse it)"
        elif self.attached:
            how = f"attached to your browser at {self.cdp_url}"
        else:
            how = f"own Chrome on {self.cdp_url}, profile {profile_dir()}" + (
                "" if self.process is not None and self.process.poll() is None else " (not started)"
            )
        page = self.session.page if self.launched else None
        return f"on, {how}" + (f", at {page.url}" if page is not None else "")


STATE = BrowserState()


def _head(text: str, max_chars: int) -> str:
    """`text` capped at `max_chars`, keeping the head and marking the cut as Harness does."""
    if len(text) <= max_chars:
        return text
    marker = f"\n[... tool output truncated at {max_chars} characters]"
    if len(marker) >= max_chars:
        return text[:max_chars]
    return f"{text[: max_chars - len(marker)]}{marker}"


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
    "inspect console output, JS errors, and failed network requests. Use `browser_find` "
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
    "don't try to read or re-enter them.\n"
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


_SENSITIVE_QUERY_NAMES = frozenset(
    {
        "code",
        "token",
        "access_token",
        "id_token",
        "refresh_token",
        "auth",
        "key",
        "sig",
        "signature",
        "password",
        "passwd",
        "pwd",
        "pass",
        "passcode",
        "secret",
        "reset",
        "reset_token",
        "otp",
        "totp",
        "mfa",
        "2fa",
        "pin",
        "jwt",
        "session",
        "sessionid",
        "sid",
        "jsessionid",
        "phpsessid",
        "code_verifier",
        "magic",
        "magic_link",
        "credential",
        "credentials",
        "apikey",
        "bearer",
        "cookie",
        "nonce",
        "assertion",
        "saml",
        "ticket",
        "grant",
        "cvv",
        "cvc",
    }
)
_SENSITIVE_QUERY_WORDS = frozenset(
    {
        "token",
        "secret",
        "password",
        "passwd",
        "pwd",
        "passcode",
        "otp",
        "totp",
        "mfa",
        "2fa",
        "apikey",
        "jwt",
        "bearer",
        "credential",
        "credentials",
        "signature",
        "cookie",
        "magic",
        "reset",
        "saml",
        "jsessionid",
        "phpsessid",
        "verifier",
    }
)
_SENSITIVE_CODE_PREFIXES = frozenset(
    {
        "auth",
        "authorization",
        "verify",
        "verification",
        "security",
        "otp",
        "totp",
        "mfa",
        "2fa",
        "pass",
        "login",
        "confirm",
        "confirmation",
        "reset",
        "access",
        "secret",
        "recovery",
        "backup",
        "challenge",
        "invite",
        "device",
        "user",
        "one",
        "time",
        "pin",
        "email",
        "sms",
    }
)
_SENSITIVE_KEY_PREFIXES = frozenset(
    {
        "api",
        "access",
        "auth",
        "secret",
        "private",
        "session",
        "client",
        "signing",
        "master",
        "encryption",
    }
)
_ACRONYM_BOUNDARY_RE = re.compile(r"([A-Z]+)([A-Z][a-z])")
_CAMEL_BOUNDARY_RE = re.compile(r"([a-z0-9])([A-Z])")
_EMBEDDED_URL_RE = re.compile(r"https?://[^\s\"'<>)\]]+", re.IGNORECASE)
_SECRET_TOKEN_RE = re.compile(
    r"\b(?:Bearer\s+[A-Za-z0-9._\-~+/]+=*|Basic\s+[A-Za-z0-9+/]+=*"
    r"|sk-[A-Za-z0-9_-]{20,}|gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}"
    r"|AIza[0-9A-Za-z_-]{30,}|xox[baprs]-[A-Za-z0-9-]+)",
    re.IGNORECASE,
)
_QUERY_PAIR_RE = re.compile(r"([?&])([A-Za-z0-9_.\-%]+)=([^&#\s\"'<>)\]]*)")
_SENSITIVE_JSON_RE = re.compile(
    r'("(?:password|passwd|pwd|passcode|token|access_token|id_token|refresh_token|reset_token'
    r"|auth_token|api_token|api_key|apikey|secret|client_secret|session_id|totp|otp|auth_code"
    r'|verification_code|security_code)"\s*:\s*)(?:"([^"]*)"|(-?\d+(?:\.\d+)?))',
    re.IGNORECASE,
)
_SENSITIVE_PAIR_RE = re.compile(
    r"(\b(?:password|passwd|pwd|passcode|access_token|id_token|refresh_token|reset_token"
    r"|auth_token|api_token|api_key|apikey|client_secret|session_id|totp|otp|auth_code"
    r'|verification_code|security_code)\b)(\s*[=:]\s*)(?:"([^"]*)"|\'([^\']*)\'|([^\s,;\'"&)}\]]+))',
    re.IGNORECASE,
)


def _is_sensitive_query_name(name: str) -> bool:
    decoded = unquote(name)
    lower = decoded.lower()
    if lower in _SENSITIVE_QUERY_NAMES or lower.endswith("_token"):
        return True
    split = _CAMEL_BOUNDARY_RE.sub(r"\1_\2", _ACRONYM_BOUNDARY_RE.sub(r"\1_\2", decoded))
    words = [w for w in re.split(r"[_\-.\[\]]+", split.lower()) if w]
    if not words:
        return False
    if any(w in _SENSITIVE_QUERY_WORDS for w in words):
        return True
    if words[-1] == "code" and any(w in _SENSITIVE_CODE_PREFIXES for w in words[:-1]):
        return True
    if words[-1] == "key" and any(w in _SENSITIVE_KEY_PREFIXES for w in words[:-1]):
        return True
    return words[-1] == "id" and "session" in words[:-1]


def _strip_url_fallback(raw: str) -> str:
    base = raw.split("?", 1)[0].split("#", 1)[0]
    if "://" in base:
        scheme, rest = base.split("://", 1)
        head, sep, tail = rest.partition("/")
        if "@" in head:
            head = head.rsplit("@", 1)[1]
        return f"{scheme}://{head}{sep}{tail}"
    head, sep, tail = base.partition("/")
    if "@" in head:
        head = head.rsplit("@", 1)[1]
    return f"{head}{sep}{tail}"


def _sanitize_agent_url(raw: str, _depth: int = 0) -> str:
    """Strip userinfo, fragments, and sensitive query params from a URL shown to an agent."""
    if not raw:
        return ""
    if _depth > 2:
        return _strip_url_fallback(raw)
    try:
        parts = urlsplit(raw)
    except ValueError:
        return _strip_url_fallback(raw)
    scheme = parts.scheme
    netloc = parts.netloc
    path = parts.path
    if "@" in netloc:
        netloc = netloc.rsplit("@", 1)[1]
    elif not netloc and "@" in path.split("/", 1)[0]:
        # Bare hostname with userinfo (e.g. `user:pw@example.com/cb` — urlsplit parses `user`
        # as `scheme` and `pw@example.com/cb` as `path`).
        head, sep, rest = path.partition("/")
        scheme = ""
        path = head.rsplit("@", 1)[1] + sep + rest
    query = ""
    if parts.query:
        kept: list[tuple[str, str]] = []
        for k, v in parse_qsl(parts.query, keep_blank_values=True):
            if _is_sensitive_query_name(k):
                continue
            if v.lower().startswith(("http://", "https://")):
                v = _sanitize_agent_url(v, _depth + 1)
            kept.append((k, v))
        query = urlencode(kept, doseq=True)
    return urlunsplit((scheme, netloc, path, query, ""))


def _sanitize_agent_text(raw: str) -> str:
    """Redact secret tokens and sensitive URL/query/credential values from agent-facing text."""
    if not raw:
        return ""

    def _replace_url(match: re.Match[str]) -> str:
        candidate = match.group(0)
        suffix = ""
        while candidate and candidate[-1] in ".,;:!?":
            suffix = candidate[-1] + suffix
            candidate = candidate[:-1]
        return _sanitize_agent_url(candidate) + suffix

    def _replace_pair(match: re.Match[str]) -> str:
        key, sep = match.group(1), match.group(2)
        if match.group(3) is not None:
            return f'{key}{sep}"[REDACTED]"'
        if match.group(4) is not None:
            return f"{key}{sep}'[REDACTED]'"
        return f"{key}{sep}[REDACTED]"

    text = _EMBEDDED_URL_RE.sub(_replace_url, raw)
    text = _SECRET_TOKEN_RE.sub("[REDACTED_TOKEN]", text)
    text = _QUERY_PAIR_RE.sub(
        lambda m: (
            f"{m.group(1)}{m.group(2)}=[REDACTED]"
            if _is_sensitive_query_name(m.group(2))
            else m.group(0)
        ),
        text,
    )
    text = _SENSITIVE_JSON_RE.sub(r'\1"[REDACTED]"', text)
    text = _SENSITIVE_PAIR_RE.sub(_replace_pair, text)
    return text


def _auth_wall_note(result: dict[str, Any]) -> str:
    """Explain an automatic sign-in pause reported by the side pane, if any."""
    auth_wall = result.get("auth_wall")
    if not isinstance(auth_wall, dict):
        return ""
    host = auth_wall.get("host") or "the site"
    url = _sanitize_agent_url(str(result.get("url") or ""))
    title = _sanitize_agent_text(str(result.get("title") or "")) or "(untitled)"
    return (
        f"\nA sign-in page on {host} paused the browser for the user, who has resumed you. "
        f"Current page: {url} — {title}. Take a fresh `browser_snapshot` before acting"
        " (check whether sign-in actually succeeded)."
    )


def _format_tab(tab: dict[str, Any], pinned: str | None = None) -> str:
    """One line per side-pane tab: id, active/yours markers, title, URL, and its profile."""
    marker = " (active)" if tab.get("active") else ""
    if pinned is not None and tab.get("id") == pinned:
        marker += " (your tab)"
    profile = tab.get("profile")
    if tab.get("agent_allowed") is False:
        # The app withholds the page of a tab the agent may not use.
        tab_id = tab.get("id", "?")
        return f"{tab_id}{marker}: (hidden) [profile: {profile or '?'}; agent control off]"
    if tab.get("status") in {"waiting_for_human", "paused"}:
        kind = tab.get("handoff_kind")
        marker += f" ({tab['status']}{': ' + kind if kind else ''})"
    title = _sanitize_agent_text(str(tab.get("title") or "")) or "(untitled)"
    url = _sanitize_agent_url(str(tab.get("url") or "")) or "about:blank"
    line = f"{tab.get('id', '?')}{marker}: {title} — {url}"
    if profile and profile != "Default":
        line += f" [profile: {profile}]"
    return line


def _pane_error(result: dict[str, Any]) -> str:
    err = _sanitize_agent_text(str(result.get("error") or ""))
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


# Shared by both side-pane backends: this module's `pane_browser_capability` and
# `browser_assistant.scoped_browser_capability`. They differ in tab targeting, error
# wording and tool descriptions, but read the app's replies the same way.

_PASSWORD_FIELD_NOTE = (
    "\nNote: this page contains a password/sign-in field. "
    "Call `browser_request_human` if sign-in is required."
)


def _page_title(result: dict[str, Any]) -> str:
    return _sanitize_agent_text(str(result.get("title") or "")) or "(untitled)"


def _loaded_note(result: dict[str, Any], url: str) -> str:
    """A successful navigation without an auth wall: final URL, title, password hint."""
    final_url = _sanitize_agent_url(str(result.get("url") or url))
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
    url = _sanitize_agent_url(str(result.get("url") or ""))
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
            msg = _sanitize_agent_text(str(entry.get("message") or ""))
            lines.append(f"[{level}] {msg}")
        else:
            lines.append(_sanitize_agent_text(str(entry)))
    return _head("\n".join(lines), 12_000)


def _handoff_note(result: dict[str, Any]) -> str:
    """A successful `request_human` reply: how the handoff ended and where the tab is."""
    url = _sanitize_agent_url(str(result.get("url") or ""))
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


def pane_browser_capability(pcode: Any):
    """Capability exposing Pcode.app's side-pane WKWebView browser over host RPC."""
    import base64

    from pydantic_ai import BinaryContent, ToolReturn
    from pydantic_ai.capabilities import Capability

    from pcode.browser_workflows import PaneWorkflows

    # The tab the agent works in. Every page action names it, so a user switching tabs in
    # the pane between a snapshot and a click can't send `@eN` refs to another page. Unset
    # until the first result names a tab (the active one then), or after the tab closed.
    pinned: str | None = None

    async def _rpc(action: str, params: dict[str, Any] | None = None) -> dict[str, Any]:
        """A page action on the pinned tab (the active tab while nothing is pinned)."""
        nonlocal pinned
        if not (STATE.enabled and STATE.pane):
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
        if not (STATE.enabled and STATE.pane):
            return {"ok": False, "error": "Side-pane browser control is off."}
        return await pcode.ui.browser_action(action, params or {})

    _format_error = _pane_error
    workflows = PaneWorkflows(_rpc)
    _call = workflows.call

    async def _action(action: str, **params: Any) -> str:
        result = await _call(action, {k: v for k, v in params.items() if v is not None})
        return _pane_result(result, str(result.get("message") or "Done."))

    async def browser_navigate(url: str) -> str:
        """Open a URL in Pcode.app's side-pane browser and wait for it to load.

        Args:
            url: Full URL (e.g. `http://localhost:3000` or `https://example.com`).
        """
        result = await _call("navigate", {"url": url})
        if not result.get("ok"):
            return _format_error(result)
        if result.get("auth_wall"):
            return _pane_result(result, f"Loaded {_sanitize_agent_url(url)}.")
        return _loaded_note(result, url)

    async def browser_snapshot(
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
        result = await _call("snapshot", _snapshot_params(scope, ref, query, changes_only, offset))
        if not result.get("ok"):
            return _format_error(result)
        return _format_snapshot(result)

    async def browser_find(
        query: str, scope: _SnapshotScope = "page", ref: str | None = None, offset: int = 0
    ) -> str:
        """Find matching interactive refs and visible text in a page, dialog or subtree."""
        return await browser_snapshot(scope=scope, ref=ref, query=query, offset=offset)

    async def browser_screenshot(annotate: bool = False) -> Any:
        """Capture a PNG screenshot of the side-pane browser viewport.

        Set annotate to overlay element refs. Sensitive and password fields are masked.
        """
        result = await _call("screenshot", {"annotate": True} if annotate else {})
        if not result.get("ok"):
            return _format_error(result)
        encoded = result.get("png_base64")
        if not isinstance(encoded, str) or not encoded:
            return "Error: side-pane browser returned an empty screenshot."
        try:
            png = base64.b64decode(encoded)
        except ValueError as error:
            return f"Error: invalid screenshot data ({error})."
        url = _sanitize_agent_url(str(result.get("url") or ""))
        return ToolReturn(
            f"Screenshot captured from side-pane browser. URL: {url}",
            content=[BinaryContent(data=png, media_type="image/png")],
        )

    async def browser_click(
        ref: str, wait_for: _WaitConditions | None = None, return_snapshot: bool = False
    ) -> str:
        """Click an element identified by its `@eN` ref from `browser_snapshot`.

        Uses real, trusted input when it can; the result says when it fell back to
        synthetic JS events.

        Args:
            ref: Element ref such as `@e3` (or `e3`), or `@f2:e3` inside a frame.
            wait_for: Optional browser_wait_for conditions. A timeout does not undo the click.
            return_snapshot: Include the resulting interactive elements.
        """
        params: dict[str, Any] = {"ref": ref}
        if wait_for is not None:
            params["wait_for"] = {k: v for k, v in wait_for.items() if v is not None}
        if return_snapshot:
            params["return_snapshot"] = True
        result = await _call("click", params)
        return _pane_result(result, str(result.get("message") or f"Clicked {ref}."))

    async def browser_type(ref: str, text: str, submit: bool = False) -> str:
        """Type text into an input or textarea identified by its `@eN` ref.

        Refuses password, OTP, and tainted fields — use `browser_request_human` for logins.
        Types with real key events when it can; the result says which input path ran.

        Args:
            ref: Element ref such as `@e5`, or `@f2:e5` inside a frame.
            text: Text to enter into the field.
            submit: Press Enter / submit the enclosing form when True.
        """
        result = await _call("type", {"ref": ref, "text": text, "submit": submit})
        return _pane_result(result, str(result.get("message") or f"Typed into {ref}."))

    async def browser_press(ref: str, key: str) -> str:
        """Send a key (e.g. Enter, ArrowDown or Shift+Tab) to a nonsensitive control."""
        return await _action("press", ref=ref, key=key)

    async def browser_select(ref: str, value: str) -> str:
        """Select an option by value or visible label."""
        return await _action("select", ref=ref, value=value)

    async def browser_check(ref: str, checked: bool) -> str:
        """Set the checked state of a checkbox or radio button."""
        return await _action("check", ref=ref, checked=checked)

    async def browser_hover(ref: str) -> str:
        """Hover over an element by snapshot ref."""
        return await _action("hover", ref=ref)

    async def browser_drag(ref: str, target: str) -> str:
        """Drag an element from its ref to a target ref (same frame for `@fN:eM` refs)."""
        return await _action("drag", ref=ref, target=target)

    async def browser_scroll_to(ref: str) -> str:
        """Scroll a referenced element (`@eN` or `@fN:eM`) into view."""
        return await _action("scroll_to", ref=ref)

    async def browser_fill_form(fields: list[_FormField]) -> str:
        """Fill 1–30 nonsensitive fields by ref (same frame for `@fN:eM`). Booleans for checks."""
        return await _action("fill_form", fields=fields)

    async def browser_click_at(x: float, y: float) -> str:
        """Click at viewport CSS pixels from the top left. Prefer browser_click by ref."""
        return await _action("click_at", x=x, y=y)

    async def browser_history(direction: Literal["back", "forward", "reload"]) -> str:
        """Go back, go forward or reload the current tab."""
        return await _action("history", direction=direction)

    async def browser_wait_for(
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
            text=text,
            gone=gone,
            ref=ref,
            state=state,
            url_contains=url_contains,
            dialog=dialog,
            download=download,
            timeout_ms=timeout_ms,
        )

    async def browser_downloads() -> str:
        """List download status for this tab."""
        return await _action("downloads")

    async def browser_upload(ref: str, paths: list[str]) -> str:
        """Open a main-frame `@eN` file input's picker (cross-origin `@fN:eM` refs unsupported).

        Paths are suggestions only; the user chooses files.
        """
        return await _action("upload", ref=ref, paths=paths)

    async def browser_network(
        failed_only: bool = False, clear: bool = False, preview: bool = False
    ) -> str:
        """Inspect buffered requests; optionally filter failures, preview or clear after reading.

        On a localhost/loopback dev page, loopback requests also show the full path, redacted
        query and headers, and a short response body excerpt (failures and JSON/text).
        """
        return await _action("network", failed_only=failed_only, clear=clear, preview=preview)

    async def browser_timeline(clear: bool = False) -> str:
        """Read the tab's event timeline, optionally clearing it after reading."""
        return await _action("timeline", clear=clear)

    async def browser_scroll(direction: str = "down", amount: int = 500) -> str:
        """Scroll the side-pane browser viewport.

        Args:
            direction: One of `down`, `up`, `top`, `bottom`.
            amount: Pixels to scroll for `up` or `down`.
        """
        result = await _call("scroll", {"direction": direction, "amount": amount})
        if not result.get("ok"):
            return _format_error(result)
        return str(result.get("message") or f"Scrolled {direction}.")

    async def browser_console_logs(clear: bool = False) -> str:
        """Read buffered console messages, JS errors, and failed fetch/XHR requests.

        Args:
            clear: Clear the buffer after reading when True.
        """
        result = await _call("console_logs", {"clear": clear})
        if not result.get("ok"):
            return _format_error(result)
        return _format_console_logs(result)

    async def browser_request_human(
        reason: str,
        kind: Literal["manual", "login", "approval"] = "manual",
        ref: str | None = None,
        resume_on_navigation: bool = False,
        next_step: str | None = None,
    ) -> str:
        """Pause and hand control of the side-pane browser to the user.

        Use this whenever a page needs sign-in, 2FA/OTP, a passkey, a CAPTCHA,
        or manual confirmation. Blocks until resumed or cancelled.

        Args:
            reason: Short explanation shown in the browser pane banner.
            kind: Manual help, login, or explicit approval.
            ref: Optional main-frame `@eN` control needing attention.
            resume_on_navigation: Offer user opt-in on manual handoffs only.
            next_step: What you plan to do after resuming.
        """
        params: dict[str, Any] = {"reason": reason}
        if kind != "manual":
            params["kind"] = kind
        if ref:
            params["ref"] = ref
        if resume_on_navigation and kind == "manual":
            params["resume_on_navigation"] = True
        if next_step:
            params["next_step"] = next_step
        result = await _call("request_human", params)
        if not result.get("ok"):
            return _format_error(result)
        return _handoff_note(result)

    async def browser_tabs() -> str:
        """List the side-pane browser's tabs: ids, titles, URLs, and their profiles.

        Tabs marked `agent control off` belong to a profile the user keeps from you.
        """
        result = await _tab_call("tabs")
        if not result.get("ok"):
            return _format_error(result)
        tabs = [t for t in result.get("tabs") or [] if isinstance(t, dict)]
        if not tabs:
            return "No tabs open."
        return "\n".join(_format_tab(t, pinned) for t in tabs)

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
            return _format_error(result) + opened
        if not url:
            status = "in the background" if background else "active"
            return f"Opened a blank tab ({tab_id or '?'}); it is now {status}."
        final_url = _sanitize_agent_url(str(result.get("url") or url))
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
            return _format_error(result)
        canonical = result.get("tab_id") or (result.get("tab") or {}).get("id")
        pinned = canonical if isinstance(canonical, str) else tab_id
        return f"Switched to {_format_tab(result.get('tab') or {})}"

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
            return _format_error(result)
        closed = result.get("closed")
        if pinned is not None and (pinned == closed or pinned.lower() == tab_id.strip().lower()):
            # Later tools use the active tab (and stay on it) until you pick another.
            pinned = None
        active = _format_tab(result.get("active_tab") or {}, pinned)
        return f"Closed tab {closed or tab_id}. Active tab: {active}"

    return Capability(
        id="browser",
        tools=[
            browser_navigate,
            browser_snapshot,
            browser_find,
            browser_screenshot,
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
            browser_downloads,
            browser_upload,
            browser_network,
            browser_timeline,
            workflows.browser_workflow,
            browser_scroll,
            browser_console_logs,
            browser_request_human,
            browser_tabs,
            browser_new_tab,
            browser_switch_tab,
            browser_close_tab,
        ],
        instructions=PANE_BROWSER_INSTRUCTIONS,
    )
