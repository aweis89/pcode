"""The variables direnv gives a directory, for the commands an agent runs there.

pcode itself starts with one directory's direnv (see `pcode.launch`). Commands
may run elsewhere: in a worktree with its own `.envrc`, or in the shell tool's
`cwd`. direnv's shell hook never fires for them, so `environment` asks direnv
what to change, and direnv unloads the old directory as it loads the new one.

Approval stays direnv's: a blocked `.envrc` is reported, never allowed. That
approval covers the `.envrc` alone, though, not the files it sources, and direnv
runs outside the sandbox. A sandboxed agent could edit such a file and have it
run unsandboxed, so when one it can write changed, the user is asked first.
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
import zlib
from collections.abc import Awaitable, Callable, Mapping
from contextvars import ContextVar
from dataclasses import dataclass, field
from pathlib import Path

from pcode import inherited_secrets

TIMEOUT = 30.0

# A file as last seen: whether it exists, when it changed and its size.
Stamp = tuple[bool, int, int]
Confirm = Callable[..., Awaitable[bool]]

# How to ask the user, set around a tool call by the sandbox extension.
CONFIRM: ContextVar[Confirm | None] = ContextVar("pcode_direnv_confirm", default=None)


@dataclass(frozen=True)
class Ask:
    """Files the agent could have edited, which loading `rc` would run."""

    rc: Path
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
    """What direnv last said about each directory commands ran in."""

    def __init__(self) -> None:
        self._states: dict[Path, _State] = {}
        self._lock = threading.Lock()
        self._priming: dict[Path, threading.Thread] = {}
        self._asking: dict[int, asyncio.Lock] = {}

    def prime(self, directory: Path) -> None:
        """Load a session's own directory ahead of its first command.

        It hasn't run anything yet, so nothing there is the agent's doing and
        nobody is asked. Later calls for the same directory do nothing.
        """
        directory = directory.resolve()
        if directory in self._states or directory in self._priming:
            return
        if nearest_envrc(directory) is None and not os.environ.get("DIRENV_DIR"):
            return
        thread = threading.Thread(
            target=self._resolve, args=(directory,), kwargs={"trusted": True}, daemon=True
        )
        self._priming[directory] = thread
        thread.start()

    async def environment(self, directory: Path, confirm: Confirm | None = None) -> Loaded:
        """The changes for a command in `directory`, asking the user first if it must."""
        directory = directory.resolve()
        # Commands started together would otherwise each ask.
        lock = self._asking.setdefault(id(asyncio.get_running_loop()), asyncio.Lock())
        async with lock:
            loaded = await asyncio.to_thread(self.resolve, directory)
            if loaded.ask is None or confirm is None:
                return loaded
            allowed = await confirm(
                title="Reload direnv?",
                message=(
                    "Files this project's .envrc loads may have been edited by the agent. direnv "
                    "runs them outside the sandbox."
                ),
                code="\n".join(loaded.ask.files),
                detail=f"For {loaded.ask.rc}",
                allow_label="Reload",
                deny_label="Not now",
            )
            return await asyncio.to_thread(
                self.resolve, directory, answer=bool(allowed), asked=loaded.ask
            )

    def resolve(
        self, directory: Path, *, answer: bool | None = None, asked: Ask | None = None
    ) -> Loaded:
        """The changes for `directory`, evaluated again only if something changed.

        With `ask` set in the reply nothing new was run; `answer` is the user's reply to it.
        """
        directory = directory.resolve()
        if (thread := self._priming.pop(directory, None)) is not None:
            thread.join()
        return self._resolve(directory, answer=answer, asked=asked)

    def _resolve(
        self,
        directory: Path,
        *,
        answer: bool | None = None,
        asked: Ask | None = None,
        trusted: bool = False,
    ) -> Loaded:
        with self._lock:
            direnv = shutil.which("direnv")
            rc = nearest_envrc(directory)
            state = self._states.get(directory)
            if state is None:
                state = _inherited_state()
            if direnv is None or (rc is None and state.rc is None):
                return Loaded(state.changes)
            stamps = {path: _stamp(path) for path in state.stamps}
            changed = [path for path, stamp in stamps.items() if stamp != state.stamps[path]]
            if rc == state.rc and stamps and not changed:
                self._states[directory] = state
                return Loaded(state.changes)

            if rc is not None:
                stamps[str(rc)] = _stamp(str(rc))
                files = self._agent_files(directory, rc, state, changed)
                if files and not trusted and self._allowed(direnv, directory) is not False:
                    approved = answer is True and asked is not None and asked.stamps == stamps
                    if not approved:
                        if answer is False:
                            state.declined = stamps
                        if rc != state.rc:
                            # Another directory's variables don't belong here meanwhile.
                            state.changes = self._unloaded(direnv, state)
                            state.loaded = False
                        self._states[directory] = state
                        note = (
                            f"[direnv: files that {rc} loads changed, and the user hasn't agreed "
                            "to reload it. This command ran with "
                            + ("the variables from before.]" if state.loaded else "none of it.]")
                        )
                        if answer is None and state.noted == stamps:
                            note = ""
                        state.noted = stamps
                        if state.declined == stamps:
                            return Loaded(state.changes, note)
                        return Loaded(state.changes, note, Ask(rc, tuple(files), stamps))
            return self._evaluate(direnv, directory, rc, state)

    def _evaluate(self, direnv: str, directory: Path, rc: Path | None, state: _State) -> Loaded:
        if rc is None:
            self._states[directory] = _State(self._unloaded(direnv, state))
            return Loaded(self._states[directory].changes)
        env = {n: v for n, v in {**os.environ, **state.changes}.items() if v is not None}
        # Without its record direnv always evaluates: it would miss a second edit
        # within the second its timestamps are kept to.
        env.pop("DIRENV_WATCHES", None)
        code, output = _run(direnv, ["export", "json"], directory, env)
        found = _changes(output)
        stamps = {entry["path"]: _recorded(entry) for entry in _watches(found)}
        stamps.setdefault(str(rc), _stamp(str(rc)))
        note = ""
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
        self._states[directory] = _State(changes, rc, stamps, loaded)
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

    @staticmethod
    def _agent_files(directory: Path, rc: Path, state: _State, changed: list[str]) -> list[str]:
        """The files whose content the user hasn't approved and a sandboxed agent could write.

        Not the `.envrc` itself: direnv checks its content against what was allowed.
        """
        from pcode import sandbox

        try:
            if not (sandbox.is_enabled() and sandbox.shell_sandboxed(sandbox.load_config())):
                return []
            policy = sandbox.current_policy(directory)
        except ValueError:
            return [str(rc)]  # An invalid policy: assume the worst.
        if rc != state.rc or not state.stamps:
            # What it loads is only known once it has run.
            return [str(rc)] if policy.can_write(rc.parent) else []
        return [path for path in changed if path != str(rc) and policy.can_write(Path(path))]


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
    directory: Path, env: Mapping[str, str], *, confirm: Confirm | None = None
) -> tuple[dict[str, str], str]:
    """`env` as commands in `directory` should have it, with a note for the agent."""
    if not enabled():
        return dict(env), ""
    loaded = await DIRENV.environment(directory, confirm or CONFIRM.get())
    changed = loaded.apply(env)
    # Before the command can print them.
    await asyncio.to_thread(inherited_secrets.observe, changed)
    return changed, loaded.note
