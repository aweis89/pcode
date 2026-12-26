"""The logins a user saved for the live browsers of one project.

A Chrome profile kept per project, shared by its worktrees. Chrome won't open one profile
twice, so each live browser starts on a copy, and only **Save Logins** writes one back:
sessions can't disturb each other, and nothing is kept that the user didn't ask to keep.
"""

import asyncio
import contextlib
import fcntl
import hashlib
import json
import logging
import os
import secrets
import shutil
import subprocess
import threading
import time
from collections.abc import Callable, Iterator
from pathlib import Path
from typing import TextIO

from pcode import live_chrome
from pcode.worktree import project_checkout

_log = logging.getLogger(__name__)

# Not worth copying, or wrong in a copy. Cookies are put in by hand: Chrome writes them out
# up to half a minute late, and their file can't be copied safely while it is open.
_LEFT_OUT = shutil.ignore_patterns(
    "*Cache",
    "*Cache2",
    "CacheStorage",
    "Cookies*",
    "Crashpad",
    "DevToolsActivePort",
    live_chrome.LOG,
    "Sessions",
    "Singleton*",
    "component_crx_cache",
    "owner.json",
)
# Chrome writes a page's localStorage 5 s late, and some sites keep the login there.
SETTLE_SECONDS = 6.0
LOCK_SECONDS = 30.0
# What `Storage.setCookies` takes of what `Storage.getCookies` gives.
COOKIE_FIELDS = (
    "name",
    "value",
    "domain",
    "path",
    "secure",
    "httpOnly",
    "sameSite",
    "expires",
    "priority",
    "sourceScheme",
    "sourcePort",
    "partitionKey",
)


def logins_root() -> Path:
    state = Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local" / "state")
    return state / "pcode" / "live-browser-logins"


class ProjectLogins:
    """One project's saved profile, and beside it:

    - `<name>.lock`: held while the profile is read or replaced. It contains a token that
      changes when the logins are forgotten, so a save already under way can't undo that.
    - `<name>.*.old`: the profile being replaced, put back if the replacement never came.
    - `<name>.*.gone`: one being deleted.
    """

    def __init__(self, workspace: Path, app: str = "") -> None:
        self.project = project_checkout(workspace) or workspace.resolve()
        # Another browser can't read these: each encrypts them with a key of its own.
        self.path = self._path_for(app)

    def _path_for(self, app: str) -> Path:
        kept_for = f"{self.project}\0{app}" if app else self.project
        return logins_root() / hashlib.sha256(str(kept_for).encode()).hexdigest()[:16]

    def take_over(self, app: str) -> None:
        """Use what was saved for `app`, from when it was thought another browser, if alone."""
        if app and not self.saved:
            with contextlib.suppress(OSError):
                self._path_for(app).rename(self.path)

    @property
    def saved(self) -> bool:
        return self.path.is_dir()

    async def copy_to(self, profile: Path) -> None:
        """Start `profile`, which doesn't exist yet, from the saved one, if there is one."""
        await _in_thread(self._copy_to, profile)

    def _copy_to(self, profile: Path, stop: threading.Event) -> None:
        try:
            if self._beside("old") or self._beside("gone"):
                with self._locked(stop), contextlib.suppress(OSError):
                    self._tidy()
            with self._locked(stop, shared=True):
                if self.saved:
                    _claim(profile)
                    _copy_tree(self.path, profile, stop)
        except BaseException as error:
            shutil.rmtree(profile, ignore_errors=True)
            if not isinstance(error, (OSError, RuntimeError)):
                raise
            # Signed out is better than no browser.
            _log.warning("Could not use the saved logins: %s", error)

    async def forget(self) -> None:
        await _in_thread(self._forget)

    def _forget(self, stop: threading.Event) -> None:
        with self._locked(stop) as lock:
            lock.seek(0)
            lock.truncate()
            lock.write(secrets.token_hex(8))
            lock.flush()
            for profile in (*self._beside("old"), *([self.path] if self.saved else [])):
                profile.rename(self._aside("gone"))
            self._tidy()

    async def save(self, profile: Path, chrome_url: str, executable: str) -> None:
        """Keep what the Chrome running on `profile` is signed in to, in place of the last.

        A second Chrome is run on a copy to write the cookies, so what is kept is a profile
        that Chrome itself closed cleanly. Beside the live ones, where a dead host's are swept.
        """
        draft = profile.with_name(f"{os.getpid()}-{secrets.token_hex(4)}")
        agent = await asyncio.to_thread(live_chrome.user_agent, executable)
        process = None
        try:
            token = await _in_thread(self._token)
            await asyncio.sleep(SETTLE_SECONDS)
            cookies = (await ask(chrome_url, ("Storage.getCookies", {})))[0]["cookies"]
            await _in_thread(_copy_open_profile, profile, draft)
            process = live_chrome.start(executable, draft, agent)
            url = await live_chrome.ready(process, draft)
            await _write_cookies(url, cookies)
            try:
                await asyncio.to_thread(process.wait, 5)
            except subprocess.TimeoutExpired:
                # Edge writes them but stays up on a Mac where it was never opened. This is an
                # ordinary quit too.
                process.terminate()
                try:
                    await asyncio.to_thread(process.wait, 5)
                except subprocess.TimeoutExpired:
                    raise RuntimeError("The browser didn't finish writing them.") from None
            await _in_thread(self._keep, draft, token)
        finally:
            if process is not None and process.poll() is None:
                process.kill()
                process.wait()
            shutil.rmtree(draft, ignore_errors=True)

    def _token(self, stop: threading.Event) -> str:
        with self._locked(stop, shared=True) as lock:
            return lock.read()

    def _keep(self, draft: Path, token: str, stop: threading.Event) -> None:
        for name in ("owner.json", "DevToolsActivePort", live_chrome.LOG):
            (draft / name).unlink(missing_ok=True)
        with self._locked(stop) as lock:
            if lock.read() != token:
                raise RuntimeError("They were forgotten in another session meanwhile.")
            self._tidy()
            old = self._aside("old")
            if self.saved:
                self.path.rename(old)
            try:
                draft.rename(self.path)
            except OSError:
                if old.exists():
                    old.rename(self.path)
                raise
            with contextlib.suppress(OSError):  # Saved all the same; tried again next time.
                self._tidy()

    def _aside(self, kind: str) -> Path:
        return self.path.with_name(f"{self.path.name}.{secrets.token_hex(4)}.{kind}")

    def _beside(self, kind: str) -> list[Path]:
        return list(self.path.parent.glob(f"{self.path.name}.*.{kind}"))

    def _tidy(self) -> None:
        """Finish what a host that died half way began: put the old one back, or delete it."""
        for old in self._beside("old"):
            old.rename(self._aside("gone") if self.saved else self.path)
        for gone in self._beside("gone"):
            shutil.rmtree(gone)

    @contextlib.contextmanager
    def _locked(self, stop: threading.Event, *, shared: bool = False) -> Iterator[TextIO]:
        self.path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        deadline = time.monotonic() + LOCK_SECONDS
        with open(self.path.with_suffix(".lock"), "a+") as lock:
            while True:
                try:
                    fcntl.flock(lock, (fcntl.LOCK_SH if shared else fcntl.LOCK_EX) | fcntl.LOCK_NB)
                    break
                except BlockingIOError:
                    if time.monotonic() > deadline:
                        raise RuntimeError("Another session is still using them.") from None
                    if stop.wait(0.05):
                        raise _Stopped from None
            lock.seek(0)
            yield lock


class _Stopped(Exception):
    """Told to stop part way; whoever began it is being cancelled."""


async def _in_thread[T](function: Callable[..., T], *args) -> T:
    """`asyncio.to_thread`, but cancelling it stops `function` and waits until it has.

    A cancelled `to_thread` leaves its thread running, still writing the files that whoever
    was cancelled goes on to delete.
    """
    stop = threading.Event()
    # A plain future: a task would be cancelled too when the relay's loop ends.
    work = asyncio.get_running_loop().run_in_executor(None, lambda: function(*args, stop))
    try:
        return await asyncio.shield(work)
    except asyncio.CancelledError:
        stop.set()
        while not work.done():
            with contextlib.suppress(asyncio.CancelledError):
                await asyncio.wait({work})
        work.exception()  # Seen: the cancellation is what is reported.
        raise


def _claim(profile: Path) -> None:
    """Make a profile that is swept if this host dies before Chrome runs on it."""
    profile.mkdir(mode=0o700)
    owner = {"host": os.getpid(), "chrome": os.getpid()}
    (profile / "owner.json").write_text(json.dumps(owner))


def _copy_tree(source: Path, target: Path, stop: threading.Event, ignore=None) -> None:
    def copy(file: str, to: str) -> None:
        if stop.is_set():
            raise _Stopped
        with contextlib.suppress(FileNotFoundError):  # A Chrome using it deletes files.
            shutil.copyfile(file, to)

    shutil.copytree(source, target, ignore=ignore, copy_function=copy, dirs_exist_ok=True)


def _copy_open_profile(profile: Path, draft: Path, stop: threading.Event) -> None:
    _claim(draft)
    _copy_tree(profile, draft, stop, _LEFT_OUT)


async def _write_cookies(chrome_url: str, cookies: list[dict]) -> None:
    kept = [{f: c[f] for f in COOKIE_FIELDS if f in c} for c in cookies if not c.get("session")]
    commands = [("Storage.setCookies", {"cookies": [cookie]}) for cookie in kept]
    replies = await ask(chrome_url, *commands, ("Browser.close", {}), strict=False)
    # One Chrome won't take back is one site to sign in to again. All of them is a failure.
    if refused := sum(reply is None for reply in replies[: len(kept)]):
        _log.warning("Chrome refused %d of %d cookies to save", refused, len(kept))
        if refused == len(kept):
            raise RuntimeError("Chrome didn't accept any of them.")


async def ask(
    chrome_url: str, *commands: tuple[str, dict], strict: bool = True, seconds: float = 20
) -> list[dict | None]:
    """Send commands to Chrome's own debugging socket, for what each returned.

    A refused one raises, or is None when not `strict`.
    """
    from websockets.asyncio.client import connect
    from websockets.exceptions import ConnectionClosed

    results = []
    async with asyncio.timeout(seconds), connect(chrome_url, max_size=None) as socket:
        for number, (method, params) in enumerate(commands, 1):
            await socket.send(json.dumps({"id": number, "method": method, "params": params}))
            try:
                while (reply := json.loads(await socket.recv())).get("id") != number:
                    pass
            except ConnectionClosed:
                if method == "Browser.close":
                    break
                raise
            if strict and "error" in reply:
                raise RuntimeError(f"Chrome refused {method}: {reply['error'].get('message')}")
            results.append(reply.get("result"))
    return results
