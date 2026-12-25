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
from collections.abc import Iterator
from pathlib import Path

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
    "Sessions",
    "Singleton*",
    "component_crx_cache",
    "owner.json",
)
# Chrome writes a page's localStorage 5 s late, and some sites keep the login there.
SETTLE_SECONDS = 6.0
# What `Storage.setCookies` takes of what `Storage.getCookies` gives.
_COOKIE_FIELDS = (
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
    """One project's saved profile."""

    def __init__(self, workspace: Path) -> None:
        self.project = project_checkout(workspace) or workspace.resolve()
        digest = hashlib.sha256(str(self.project).encode()).hexdigest()[:16]
        self.path = logins_root() / digest

    @property
    def saved(self) -> bool:
        return self.path.is_dir()

    def copy_to(self, profile: Path) -> None:
        """Start `profile`, which doesn't exist yet, from the saved one, if there is one."""
        with self._locked():
            if not self.saved:
                return
            _claim(profile)
            try:
                shutil.copytree(self.path, profile, dirs_exist_ok=True)
            except OSError as error:  # Signed out is better than no browser.
                _log.warning("Could not use the saved logins: %s", error)
                shutil.rmtree(profile, ignore_errors=True)

    def forget(self) -> None:
        with self._locked():
            self._remove()

    async def save(self, profile: Path, chrome_url: str, executable: str) -> None:
        """Keep what the Chrome running on `profile` is signed in to, in place of the last.

        A second Chrome is run on a copy to write the cookies, so what is kept is a profile
        that Chrome itself closed cleanly. Beside the live ones, where a dead host's are swept.
        """
        draft = profile.with_name(f"{os.getpid()}-{secrets.token_hex(4)}")
        agent = await asyncio.to_thread(live_chrome.user_agent, executable)
        process = None
        try:
            await asyncio.sleep(SETTLE_SECONDS)
            cookies = (await _ask(chrome_url, ("Storage.getCookies", {})))[0]["cookies"]
            await asyncio.to_thread(_copy_open_profile, profile, draft)
            process = live_chrome.start(executable, draft, agent)
            url = await live_chrome.ready(process, draft)
            await _write_cookies(url, cookies)
            try:
                await asyncio.to_thread(process.wait, 10)
            except subprocess.TimeoutExpired:
                raise RuntimeError("Chrome didn't finish writing them.") from None
            await asyncio.to_thread(self._keep, draft)
        finally:
            if process is not None and process.poll() is None:
                process.kill()
                process.wait()
            shutil.rmtree(draft, ignore_errors=True)

    def _keep(self, draft: Path) -> None:
        for name in ("owner.json", "DevToolsActivePort"):
            (draft / name).unlink(missing_ok=True)
        with self._locked():
            self._remove()
            draft.rename(self.path)

    def _remove(self) -> None:
        """Out of the way at once, so being cut short can't leave half a profile."""
        if self.saved:
            gone = self.path.with_name(f"{self.path.name}.{secrets.token_hex(4)}.gone")
            self.path.rename(gone)
        for leftover in self.path.parent.glob(f"{self.path.name}.*.gone"):
            shutil.rmtree(leftover, ignore_errors=True)

    @contextlib.contextmanager
    def _locked(self) -> Iterator[None]:
        self.path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        with open(self.path.with_suffix(".lock"), "w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            yield


def _claim(profile: Path) -> None:
    """Make a profile that is swept if this host dies before Chrome runs on it."""
    profile.mkdir(mode=0o700)
    owner = {"host": os.getpid(), "chrome": os.getpid()}
    (profile / "owner.json").write_text(json.dumps(owner))


def _copy_open_profile(profile: Path, draft: Path) -> None:
    def copy(source: str, target: str) -> None:
        with contextlib.suppress(FileNotFoundError):  # Chrome is still using it.
            shutil.copyfile(source, target)

    _claim(draft)
    shutil.copytree(profile, draft, ignore=_LEFT_OUT, copy_function=copy, dirs_exist_ok=True)


async def _write_cookies(chrome_url: str, cookies: list[dict]) -> None:
    kept = [{f: c[f] for f in _COOKIE_FIELDS if f in c} for c in cookies if not c.get("session")]
    commands = [("Storage.setCookies", {"cookies": [cookie]}) for cookie in kept]
    # One Chrome won't take back is one site to sign in to again, not a reason to save none.
    await _ask(chrome_url, *commands, ("Browser.close", {}), strict=False)


async def _ask(chrome_url: str, *commands: tuple[str, dict], strict: bool = True) -> list[dict]:
    """Send commands to Chrome's own debugging socket, for what each returned."""
    from websockets.asyncio.client import connect
    from websockets.exceptions import ConnectionClosed

    results = []
    async with asyncio.timeout(20), connect(chrome_url, max_size=None) as socket:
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
            results.append(reply.get("result", {}))
    return results
