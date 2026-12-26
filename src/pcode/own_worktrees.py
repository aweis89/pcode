"""Worktrees a session makes for itself with `git worktree add`, and their HEAD logs.

`session_changes` records what was done in them. Git deletes a worktree's log with it, and
one command often commits, merges and removes, so a look before or after that command
would miss what it did. The log is instead kept open here from when the worktree is first
seen: an open file can still be read once it has been deleted.
"""

import os
import re
import shlex
import threading
from contextlib import suppress
from dataclasses import dataclass
from pathlib import Path
from typing import TYPE_CHECKING, BinaryIO

from pcode import session_prs, worktree

if TYPE_CHECKING:
    from pcode.jobs import Job

# Cheap, and only to leave most commands alone: what Git registered decides.
_COULD_ADD = re.compile(r"\bworktree\b.*\b(?:add|new)\b", re.S)
_ELSEWHERE = re.compile(r"""(?:\bcd|\s-C)\s+["']?([^\s"';&|]+)""")
_ERRORS = (OSError, ValueError, worktree.WorktreeError)


@dataclass(frozen=True)
class Registered:
    """One worktree as Git registered it. Its path can be used again by a later one."""

    admin: Path
    made: int

    def path(self) -> Path | None:
        """Where it is, or None once it is gone."""
        try:
            if (self.admin / "commondir").stat().st_mtime_ns != self.made:
                return None
            raw = Path((self.admin / "gitdir").read_text().strip())
        except OSError:
            return None
        path = raw if raw.is_absolute() else (self.admin / raw).resolve()
        # Without this file Git would answer for the checkout around it.
        return path.parent if path.is_file() else None

    @property
    def log(self) -> Path:
        return self.admin / "logs" / "HEAD"

    @property
    def is_being_made(self) -> bool:
        return (self.admin / "locked").exists()  # Git's own lock, until it is checked out.


@dataclass(eq=False)
class _Adding:
    """A command that may add worktrees, and those that were there before it."""

    directory: Path
    command: str
    before: dict[Path, set[Registered]]
    job: Job | None = None

    @property
    def is_over(self) -> bool:
        return self.job is not None and not self.job.running

    def names(self, each: Registered, path: Path) -> bool:
        """Whether the command says this one, rather than another session making it just now."""
        try:
            head = (each.admin / "HEAD").read_text().strip()
        except OSError:
            return False
        branch = (
            head.removeprefix("ref: refs/heads/") if head.startswith("ref: refs/heads/") else ""
        )
        prev = ""
        for token in _tokens(self.command):
            candidates = [token]
            if "=" in token:
                candidates.append(token.partition("=")[2])
            if branch and (
                any(c == branch for c in candidates)
                or (token.startswith(("-b", "-B")) and token[2:] == branch)
            ):
                return True
            if prev not in ("-b", "-B", "--orphan") and any(
                _matches_path(c, path) for c in candidates
            ):
                return True
            prev = token
        return False


_lock = threading.RLock()
_adding: list[_Adding] = []
_logs: dict[Registered, tuple[Path, BinaryIO]] = {}


def prepare(command: str, cwd: Path) -> _Adding | None:
    """Snapshot existing worktrees before a command that may add one, without registering yet."""
    directory = session_prs.session_directory()
    if directory is None or not _COULD_ADD.search(command):
        return None
    before = {}
    for place in dict.fromkeys([".", *_ELSEWHERE.findall(command)]):
        with suppress(*_ERRORS, RuntimeError):
            if (common := _common_dir(cwd / Path(place).expanduser())) and common not in before:
                before[common] = _registered(common)
    return _Adding(directory, command, before) if before else None


def watch(adding: _Adding | None) -> _Adding | None:
    """Register a prepared command so `found` follows the worktrees it adds."""
    if adding is not None:
        with _lock:
            _adding.append(adding)
    return adding


def expect(command: str, cwd: Path) -> _Adding | None:
    """Note what is there before a command of the current session that may add worktrees."""
    return watch(prepare(command, cwd))


def cancel(adding: _Adding | None) -> None:
    with _lock, suppress(ValueError):
        _adding.remove(adding)


def session_directory(adding: _Adding | None) -> Path | None:
    """The current session's directory, if a command it runs now can change its worktrees."""
    directory = session_prs.session_directory()
    with _lock:
        follows = adding or any(owner == directory for owner, _ in _logs.values())
    return directory if follows else None


def found(directory: Path, session_id: str) -> list[tuple[Registered, worktree.Worktree]]:
    """The worktrees that the commands of the session kept in `directory` have added."""
    added = []
    with _lock:
        mine = [a for a in _adding if a.directory == directory]
    for adding in mine:
        is_over = adding.is_over  # Before looking, so nothing is added after the last look.
        for common, before in adding.before.items():
            for each in _registered(common) - before:
                path = each.path()
                if path is None or not adding.names(each, path):
                    continue
                if each.is_being_made and not is_over:
                    continue
                with suppress(*_ERRORS):
                    linked = worktree.describe(path)
                    owners = worktree.owners_of(linked) if linked else set()
                    if linked and (not owners or session_id in owners):
                        added.append((each, linked))
        if is_over:
            cancel(adding)
    return list(dict(added).items())


def hold(directory: Path, each: Registered) -> None:
    """Keep the log of `each` readable whatever happens to the worktree."""
    with _lock, suppress(OSError):  # Reflogs can be turned off.
        held = _logs.get(each)
        # Git replaces the file when it expires old entries.
        if held and os.path.samestat(os.fstat(held[1].fileno()), each.log.stat()):
            return
        log = each.log.open("rb")
        release(each)
        _logs[each] = (directory, log)


def read(each: Registered) -> str | None:
    """The log of `each`, deleted or not; None when it was gone before it was held."""
    with _lock:
        if (held := _logs.get(each)) is None:
            return None
        held[1].seek(0)
        return held[1].read().decode("utf-8", "replace")


def release(each: Registered) -> None:
    with _lock:
        if held := _logs.pop(each, None):
            held[1].close()


def signs(directory: Path) -> tuple:
    """Something that differs once these worktrees may have new commits, or are gone."""
    with _lock:
        logs = [each.log for each, (owner, _) in _logs.items() if owner == directory]
        commons = [c for a in _adding if a.directory == directory for c in a.before]
    return (
        *map(_changed_at, logs),
        *(
            frozenset((e, e.is_being_made, e.path() is not None) for e in _registered(c))
            for c in commons
        ),
    )


def _tokens(command: str) -> list[str]:
    try:
        lexer = shlex.shlex(command, posix=True, punctuation_chars=True)
        lexer.whitespace_split = True
        return list(lexer)
    except ValueError:
        return re.findall(r'[^\s"\';&|()]+', command)


def _matches_path(token: str, path: Path) -> bool:
    cleaned = token.rstrip("/")
    if not cleaned:
        return False
    if "/" not in cleaned:
        return cleaned == path.name
    parent, _, leaf = cleaned.rpartition("/")
    if leaf != path.name:
        return False
    parent_name = parent.rstrip("/").rpartition("/")[2]
    return parent_name in (".", "..", path.parent.name) or "$" in parent_name


def _changed_at(path: Path) -> int:
    try:
        return path.stat().st_mtime_ns
    except OSError:
        return 0


def _common_dir(place: Path) -> Path | None:
    main = worktree.main_checkout(place) if place.is_dir() else None
    if main is None:
        return None
    result = worktree._git(main, "rev-parse", "--path-format=absolute", "--git-common-dir")
    return Path(result.stdout.strip())


def _registered(common: Path) -> set[Registered]:
    found = set()
    with suppress(OSError):
        for admin in (common / "worktrees").iterdir():
            with suppress(OSError):
                found.add(Registered(admin, (admin / "commondir").stat().st_mtime_ns))
    return found
