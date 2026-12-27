"""The variables direnv gives a directory, for the commands an agent runs there.

pcode itself starts with one directory's direnv (see `pcode.launch`). Commands
may run elsewhere: in a worktree with its own `.envrc`, or in the shell tool's
`cwd`. direnv's shell hook never fires for them, so `environment` asks direnv
what to change, and direnv unloads the old directory as it loads the new one.

Approval stays direnv's: a blocked `.envrc` is reported, never allowed. That
approval covers the `.envrc` alone, though, not the files it runs, and direnv
runs outside the sandbox. Nor does direnv know all of those files. So with the
sandbox on the user is asked before every load, whatever seems to have changed.
The exception is the folder a session opens in: opening it loads its direnv, as
opening a terminal there does.
What direnv or an `.envrc` prints is never shown: it can hold values.
"""

from __future__ import annotations

import asyncio
import base64
import binascii
import contextlib
import json
import os
import shutil
import signal
import subprocess
import sys
import threading
import time
import zlib
from collections.abc import Awaitable, Callable, Mapping
from contextvars import ContextVar
from dataclasses import dataclass, field
from pathlib import Path

from pcode import inherited_secrets

TIMEOUT = 30.0
# Before a failed load is tried again, doubling each time.
RETRY_SECONDS = 60.0

# A file as last seen: whether it exists, when it changed and its size.
Stamp = tuple[bool, int, int]
Confirm = Callable[..., Awaitable[bool]]

# How to ask the user, set around a tool call by the sandbox extension.
CONFIRM: ContextVar[Confirm | None] = ContextVar("pcode_direnv_confirm", default=None)


@dataclass(frozen=True)
class Ask:
    """An `.envrc` whose loading could run something the agent wrote."""

    rc: Path
    # What is known to have changed. It may not be all.
    files: tuple[str, ...]
    stamps: Mapping[str, Stamp]


@dataclass(frozen=True)
class Loaded:
    # Variables to set, or to unset where None, on top of this process's own.
    changes: Mapping[str, str | None] = field(default_factory=dict)
    # Something the agent should know, said once.
    note: str = ""
    ask: Ask | None = None

    def apply(self, env: Mapping[str, str]) -> dict[str, str]:
        """`env` with the changes, and without direnv's own variables."""
        merged = {**env, **self.changes}
        return {
            name: value
            for name, value in merged.items()
            if value is not None and not name.startswith("DIRENV_")
        }


@dataclass
class _State:
    changes: dict[str, str | None] = field(default_factory=dict)
    # The `.envrc` last evaluated here, and every file that evaluation depended on.
    rc: Path | None = None
    stamps: dict[str, Stamp] = field(default_factory=dict)
    # Whether that evaluation worked, so `changes` are `rc`'s variables.
    loaded: bool = False
    # What the files looked like when the user said no.
    declined: Mapping[str, Stamp] | None = None
    # And when the agent was last told about them.
    noted: Mapping[str, Stamp] | None = None
    # Failures in a row for a reason that may pass, and when to try again.
    # Said by a load no command was waiting for; the next one passes it on.
    pending: str = ""
    failures: int = 0
    retry_at: float = 0.0


def enabled() -> bool:
    from pcode import remote_profile
    from pcode.preferences import SETTINGS, load_preferences

    # A remote host's environment is an allowlist; an `.envrc` would widen it.
    return (
        remote_profile.active() is None
        and load_preferences().get("direnv", SETTINGS["direnv"].default) == "on"
    )


def nearest_envrc(directory: Path) -> Path | None:
    return next(
        (rc for parent in (directory, *directory.parents) if (rc := parent / ".envrc").is_file()),
        None,
    )


def _stamp(path: str) -> Stamp:
    try:
        # As direnv does, so replacing a link counts like editing its target.
        found = (os.stat(path), os.lstat(path))
    except OSError:
        return (False, 0, 0)
    return (True, max(s.st_mtime_ns for s in found), found[0].st_size)


def _watches(env: Mapping[str, str | None]) -> list[dict]:
    """The files direnv based a loaded environment on, from its own record."""
    raw = env.get("DIRENV_WATCHES") or ""
    try:
        data = zlib.decompress(base64.urlsafe_b64decode(raw + "=" * (-len(raw) % 4)))
        return [entry for entry in json.loads(data) if isinstance(entry.get("path"), str)]
    except binascii.Error, zlib.error, ValueError, TypeError, AttributeError:
        return []


def _recorded(entry: dict) -> Stamp:
    """The stamp of a file in direnv's record, or one it can't have if it changed since."""
    now = _stamp(entry["path"])
    # direnv records whole seconds.
    same = now[0] == entry.get("exists") and now[1] // 10**9 == entry.get("modtime")
    return now if same else (not now[0], -1, -1)


def _inherited_state() -> _State:
    """What this process was started with, as if it had been loaded here."""
    rc = os.environ.get("DIRENV_FILE")
    if not rc:
        return _State()
    stamps = {entry["path"]: _recorded(entry) for entry in _watches(os.environ)}
    # The folder's real path but not the file's: direnv approves a linked `.envrc` by the link.
    return _State(rc=Path(rc).parent.resolve() / ".envrc", stamps=stamps, loaded=bool(stamps))


def _run(direnv: str, args: list[str], directory: Path, env: Mapping[str, str]):
    """direnv's exit status and output, or `(None, b"")` if it couldn't run or took too long."""
    try:
        process = subprocess.Popen(
            [direnv, *args],
            cwd=directory,
            env=dict(env),
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
        )
    except OSError:
        return None, b""
    try:
        output = process.communicate(timeout=TIMEOUT)[0]
        return process.returncode, output
    except subprocess.TimeoutExpired:
        # The `.envrc`'s own children too: one could hold the pipe open.
        with contextlib.suppress(OSError):
            os.killpg(process.pid, signal.SIGKILL)
        process.communicate()
        return None, b""


def _changes(output: bytes) -> dict[str, str | None]:
    try:
        found = json.loads(output or b"{}")
    except ValueError:
        return {}
    if not isinstance(found, dict):
        return {}
    return {name: value for name, value in found.items() if value is None or isinstance(value, str)}


class Direnv:
    """What direnv last said about each `.envrc`, which folders below it share."""

    def __init__(self) -> None:
        # None holds folders without one.
        self._states: dict[Path | None, _State] = {}
        # Per `.envrc`: a slow `.envrc` or an open question holds up only its own.
        self._locks: dict[Path | None, threading.Lock] = {}
        self._asking: dict[tuple[int, Path | None], asyncio.Lock] = {}
        self._priming: threading.Thread | None = None
        self._primed = False
        self._program: str | None = None

    def _find_program(self) -> str | None:
        """direnv, looked up once: later a command could have put its own on `PATH`."""
        if self._program is None:
            self._program = shutil.which("direnv")
        return self._program

    def prime(self, directory: Path, *, load: bool = True) -> None:
        """Load the directory this process's session opens in, without asking.

        Only the first call counts: a worker's or a later session's directory may
        hold what an agent here already wrote. With `load` off the chance is still used
        up, so turning direnv on later asks.
        """
        if self._primed:
            return
        self._primed = True
        if not load:
            return
        directory = directory.resolve()
        self._find_program()
        if nearest_envrc(directory) is None and not os.environ.get("DIRENV_DIR"):
            return
        self._priming = threading.Thread(target=self._open, args=(directory,), daemon=True)
        self._priming.start()

    def _open(self, directory: Path) -> None:
        loaded = self._resolve(directory, trusted=True)
        if state := self._states.get(nearest_envrc(directory)):
            state.pending = loaded.note

    async def environment(
        self, directory: Path, confirm: Confirm | None = None, *, root: Path | None = None
    ) -> Loaded:
        """The changes for a command in `directory`, asking the user first if it must.

        `root` is the session's workspace, whose sandbox policy says what the agent can write.
        """
        directory = directory.resolve()
        if confirm is None:
            return await asyncio.to_thread(self.resolve, directory, root=root)
        # Commands started together would otherwise each ask.
        key = (id(asyncio.get_running_loop()), nearest_envrc(directory))
        async with self._asking.setdefault(key, asyncio.Lock()):
            loaded = await asyncio.to_thread(self.resolve, directory, root=root)
            if loaded.ask is None:
                return loaded
            allowed = await confirm(
                title="Load direnv?",
                message=(
                    "direnv runs this .envrc and the files it loads outside the sandbox, and the "
                    "agent may have edited some of them."
                ),
                code=str(loaded.ask.rc),
                detail="Changed: " + ", ".join(loaded.ask.files) if loaded.ask.files else "",
                allow_label="Load",
                deny_label="Not now",
            )
            return await asyncio.to_thread(
                self.resolve, directory, root=root, answer=bool(allowed), asked=loaded.ask
            )

    def resolve(
        self,
        directory: Path,
        *,
        root: Path | None = None,
        answer: bool | None = None,
        asked: Ask | None = None,
    ) -> Loaded:
        """The changes for `directory`, evaluated again only if something changed.

        With `ask` set in the reply nothing new was run; `answer` is the user's reply to it.
        """
        directory = directory.resolve()
        if (opening := self._priming) is not None:
            opening.join()
            self._priming = None
        return self._resolve(directory, root=root or directory, answer=answer, asked=asked)

    def _resolve(
        self,
        directory: Path,
        *,
        root: Path | None = None,
        answer: bool | None = None,
        asked: Ask | None = None,
        trusted: bool = False,
    ) -> Loaded:
        rc = nearest_envrc(directory)
        with self._locks.setdefault(rc, threading.Lock()):
            writable = _agent_writes(root or directory)
            direnv = self._find_program()
            if direnv is not None and writable is not None and writable(direnv):
                direnv = None  # Perhaps the agent's own.
            state = self._states.get(rc)
            if state is None:
                state = _inherited_state()
            if direnv is None or (rc is None and state.rc is None):
                return Loaded(state.changes)
            stamps = {path: _stamp(path) for path in state.stamps}
            changed = [path for path, stamp in stamps.items() if stamp != state.stamps[path]]
            sandboxed = writable is not None and not trusted
            # Trying a failed load again would mean asking again, for the same thing.
            retry = state.failures and not sandboxed and time.monotonic() >= state.retry_at
            if rc == state.rc and stamps and not changed and not retry:
                self._states[rc] = state
                note, state.pending = state.pending, ""
                return Loaded(state.changes, note)

            if rc is not None:
                stamps[str(rc)] = _stamp(str(rc))
                if sandboxed and self._allowed(direnv, directory) is not False:
                    approved = answer is True and asked is not None and asked.stamps == stamps
                    if not approved:
                        if answer is False:
                            state.declined = stamps
                        if rc != state.rc:
                            # Another directory's variables don't belong here meanwhile.
                            state.changes = self._unloaded(direnv, state)
                            state.loaded = False
                        self._states[rc] = state
                        note = (
                            f"[direnv: {rc} is new or changed, and the user hasn't agreed to "
                            "load it. This command ran with "
                            + ("the variables from before.]" if state.loaded else "none of it.]")
                        )
                        if answer is None and state.noted == stamps:
                            note = ""
                        state.noted = stamps
                        if state.declined == stamps:
                            return Loaded(state.changes, note)
                        return Loaded(state.changes, note, Ask(rc, tuple(changed), stamps))
            return self._evaluate(direnv, directory, rc, state)

    def _evaluate(self, direnv: str, directory: Path, rc: Path | None, state: _State) -> Loaded:
        if rc is None:
            self._states[None] = _State(self._unloaded(direnv, state))
            return Loaded(self._states[None].changes)
        env = {n: v for n, v in {**os.environ, **state.changes}.items() if v is not None}
        # Without its record direnv always evaluates: it would miss a second edit
        # within the second its timestamps are kept to.
        env.pop("DIRENV_WATCHES", None)
        code, output = _run(direnv, ["export", "json"], directory, env)
        found = _changes(output)
        stamps = {entry["path"]: _recorded(entry) for entry in _watches(found)}
        stamps.setdefault(str(rc), _stamp(str(rc)))
        note, failures = "", 0
        if code == 0:
            changes, loaded = _kept_path({**state.changes, **found}), True
        else:
            allowed = self._allowed(direnv, directory)
            if allowed is False:
                note = (
                    f"{rc} is not allowed. Ask the user to run `direnv allow {rc.parent}`; "
                    "don't run it yourself."
                )
            else:
                failures = state.failures + 1 if rc == state.rc else 1
                note = f"{rc} could not be loaded" + (
                    f" within {TIMEOUT:g}s." if code is None else f" (direnv exited {code})."
                )
                if allowed is None:  # An older direnv doesn't say.
                    note += (
                        f" If it isn't allowed yet, the user must run `direnv allow {rc.parent}`."
                    )
            loaded = state.loaded and rc == state.rc
            if loaded:
                changes = state.changes
                note += " This command ran with the variables loaded before it changed."
            else:
                changes = self._unloaded(direnv, state)
                note += " This command ran without its variables."
            note = f"[direnv: {note}]"
        # What stopped it may pass (a slow download), but don't make every command wait.
        retry_at = time.monotonic() + RETRY_SECONDS * 2 ** (failures - 1) if failures else 0.0
        self._states[rc] = _State(changes, rc, stamps, loaded, failures=failures, retry_at=retry_at)
        return Loaded(changes, note)

    def _unloaded(self, direnv: str, state: _State) -> dict[str, str | None]:
        """The changes that take out whatever is loaded: what direnv does at `/`."""
        env = {n: v for n, v in {**os.environ, **state.changes}.items() if v is not None}
        if not env.get("DIRENV_DIFF"):
            return state.changes
        code, output = _run(direnv, ["export", "json"], Path("/"), env)
        return _kept_path({**state.changes, **_changes(output)}) if code == 0 else state.changes

    @staticmethod
    def _allowed(direnv: str, directory: Path) -> bool | None:
        """Whether direnv would run the `.envrc` that applies; None if it doesn't say."""
        _code, output = _run(direnv, ["status", "--json"], directory, os.environ)
        try:
            return json.loads(output)["state"]["foundRC"]["allowed"] == 0
        except ValueError, KeyError, TypeError:
            return None


def _agent_writes(root: Path) -> Callable[[str], bool] | None:
    """Whether a sandboxed agent working in `root` could write a path; None without a sandbox."""
    from pcode import sandbox

    try:
        if not (sandbox.is_enabled() and sandbox.shell_sandboxed(sandbox.load_config())):
            return None
        policy = sandbox.current_policy(root)
    except ValueError:
        return lambda path: True  # An invalid policy: assume the worst.
    # By either name: a link may be the agent's, or point at what is.
    return lambda path: (
        policy.can_write(Path(path)) or policy.can_write(Path(os.path.realpath(path)))
    )


def _kept_path(changes: dict[str, str | None]) -> dict[str, str | None]:
    """`changes`, whose `PATH` predates pcode adding its own tools, with those put back."""
    path, own = changes.get("PATH"), str(Path(sys.executable).parent)
    if path is None or own not in os.environ.get("PATH", "").split(os.pathsep):
        return changes
    if own in path.split(os.pathsep):
        return changes
    return {**changes, "PATH": path + os.pathsep + own}


DIRENV = Direnv()


async def command_env(
    directory: Path,
    env: Mapping[str, str],
    *,
    root: Path | None = None,
    confirm: Confirm | None = None,
) -> tuple[dict[str, str], str]:
    """`env` as commands in `directory` should have it, with a note for the agent."""
    if not enabled():
        return dict(env), ""
    loaded = await DIRENV.environment(directory, confirm or CONFIRM.get(), root=root)
    changed = loaded.apply(env)
    # Before the command can print them.
    await asyncio.to_thread(inherited_secrets.observe, changed)
    return changed, loaded.note
