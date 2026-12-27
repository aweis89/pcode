"""Bringing back a session worktree that was deleted, and saying what may be lost.

A worktree pcode removes itself leaves a receipt in the repository's shared git
directory: its last commit, and whether it was checked clean with nobody working
in it. With one, recreating the worktree is routine and only logged. Without one
(someone ran `rm -rf` or `git worktree remove`), files that were never committed
may have gone with it, and there is no telling: `restore` then leaves a notice in
the new worktree, which the session's next turn shows the user and tells the model
(`take_notice`).
"""

import contextlib
import json
import logging
import time
from collections.abc import Iterator
from dataclasses import asdict, dataclass
from pathlib import Path

from pcode import worktree as wt
from pcode.session_paths import is_session_path, workspace_present

log = logging.getLogger(__name__)

RECEIPTS_DIR = "pcode-removed"
RECEIPT_DAYS = 180
# In git's admin directory for the worktree, until a turn delivers it.
NOTICE_FILE = "pcode-notice"
# Deleting a big checkout can take most of a minute. Below Pcode.app's 60 s spawn limit.
REMOVAL_WAIT = 45.0


@dataclass(frozen=True)
class Receipt:
    """What a removed worktree held, written once it was gone."""

    tip: str
    branch: str
    # Clean, and checked under the lifecycle lock that no session was using it.
    verified: bool
    # Top-level ignored paths that went with it. Never restored, so worth logging.
    ignored: list[str]


def _common_dir(main: Path) -> Path:
    found = wt._git(main, "rev-parse", "--path-format=absolute", "--git-common-dir")
    return Path(found.stdout.strip())


def _receipt_path(main: Path, name: str) -> Path:
    return _common_dir(main) / RECEIPTS_DIR / f"{name}.json"


def describe_removal(tree: wt.Worktree, verified: bool) -> Receipt | None:
    """The receipt for a worktree about to be removed; None for any but a session's."""
    if not is_session_path(tree.path):
        return None
    ignored = wt._git(
        tree.path,
        *("ls-files", "--others", "--ignored", "--exclude-standard", "--directory", "-z"),
        check=False,
    ).stdout
    tops = sorted({entry.split("/")[0] for entry in ignored.split("\0") if entry})
    return Receipt(wt.head_commit(tree.path) or "", tree.branch, verified, tops)


def write_receipt(tree: wt.Worktree, receipt: Receipt) -> None:
    """Best effort: without one the next restore warns, which is the safe way to be wrong."""
    with contextlib.suppress(OSError, wt.WorktreeError):
        path = _receipt_path(tree.main, tree.path.name)
        path.parent.mkdir(exist_ok=True)
        expired = time.time() - RECEIPT_DAYS * 86400
        for old in path.parent.glob("*.json"):
            if old.stat().st_mtime < expired:
                old.unlink(missing_ok=True)
        path.write_text(json.dumps(asdict(receipt)))


def drop_receipt(main: Path, name: str) -> None:
    """A new checkout at that path makes the receipt of the last one a lie."""
    _receipt_path(main, name).unlink(missing_ok=True)


def _read_receipt(main: Path, name: str) -> Receipt | None:
    try:
        receipt = Receipt(**json.loads(_receipt_path(main, name).read_text()))
    except OSError, ValueError, TypeError:
        return None
    return receipt


def _registration(main: Path, path: Path) -> Path | None:
    """Git's admin directory for a checkout deleted behind its back, if it still has one."""
    for backref in (_common_dir(main) / "worktrees").glob("*/gitdir"):
        with contextlib.suppress(OSError):
            if Path(backref.read_text().strip()) == path / ".git":
                return backref.parent
    return None


def _last_head(admin: Path) -> str:
    """The commit last checked out, from the reflog: `HEAD` names a branch that is gone."""
    try:
        fields = (admin / "logs" / "HEAD").read_text(errors="replace").splitlines()[-1].split()
        return fields[1]
    except OSError, IndexError:
        return ""


@dataclass
class _Evidence:
    """What is known about the checkout that disappeared."""

    tip: str = ""
    branch: str = ""
    verified: bool = False
    ignored: tuple[str, ...] = ()
    # The tree that was staged, when that differs from `tip`.
    staged: str = ""


def _evidence(main: Path, path: Path) -> _Evidence:
    # A registration means the checkout outlived any receipt of an earlier one.
    if admin := _registration(main, path):
        at = f"--git-dir={admin}"
        tip = wt._git(main, at, "rev-parse", "--verify", "--quiet", "HEAD^{commit}", check=False)
        branch = wt._git(main, at, "symbolic-ref", "--quiet", "--short", "HEAD", check=False)
        found = _Evidence(tip.stdout.strip() or _last_head(admin), branch.stdout.strip())
        # A missing index would write an empty tree: every file staged for deletion.
        if found.tip and (admin / "index").is_file():
            tree = wt._git(main, at, "write-tree", check=False).stdout.strip()
            committed = wt._git(main, "rev-parse", f"{found.tip}^{{tree}}", check=False)
            if tree != committed.stdout.strip():
                found.staged = tree
        return found
    if receipt := _read_receipt(main, path.name):
        return _Evidence(receipt.tip, receipt.branch, receipt.verified, tuple(receipt.ignored))
    return _Evidence()


def _set_aside(path: Path) -> Path | None:
    """Move what is left of a half-removed checkout out of the way, never deleting files."""
    if not path.exists():
        return None
    with contextlib.suppress(OSError):
        path.rmdir()  # Nothing in it.
        return None
    number = 1
    while (aside := path.with_name(f"{path.name}.leftover-{number}")).exists():
        number += 1
    path.rename(aside)
    return aside


def _has_branch(main: Path, name: str) -> bool:
    ref = f"refs/heads/{name}"
    return not wt._git(main, "show-ref", "--quiet", "--verify", ref, check=False).returncode


def _recreate(main: Path, path: Path, at_tip: bool) -> tuple[wt.Worktree, list[str]]:
    """Check the worktree out again; what may be lost, one sentence each, if anything."""
    found = _evidence(main, path)
    aside = _set_aside(path)
    if _registration(main, path) is not None:
        # Only this one: `git worktree prune` would destroy what is known of others.
        wt._git(main, "worktree", "remove", "--force", str(path))
    lost = []
    # What the mainline has is started afresh, unless a turn is relying on what it read.
    mainline = []
    with contextlib.suppress(wt.WorktreeError):  # The mainline is on no branch.
        mainline = wt.mainline_refs(main)
    merged = bool(mainline and found.tip) and wt._commits_past(main, found.tip, mainline) == 0
    known = (
        bool(found.tip)
        and wt._git(main, "cat-file", "-e", f"{found.tip}^{{commit}}", check=False).returncode == 0
    )
    branch = next((b for b in (found.branch, path.name) if b and _has_branch(main, b)), "")
    if branch:
        created = wt.create(main, path.name, branch=branch)
        held = [f"refs/heads/{branch}", *mainline]
        if found.tip and wt._commits_past(main, found.tip, held) != 0:
            lost.append(f"Its last commit was {found.tip[:12]}, which {branch} does not contain.")
    else:
        start = found.tip if known and (at_tip or not merged) else None
        created = wt.create(main, path.name, start)
        if not known:
            lost.append(
                "Its branch was gone too, so it starts from "
                f"{wt.mainline_branch(main)}: any commits not merged there are not in it."
            )
    if not found.verified:
        lost.append(
            "Files that were not committed (edits and new files) may be lost; "
            "pcode cannot tell whether there were any."
        )
        if found.staged and wt.head_commit(created.path) == found.tip:
            staged = wt._git(created.path, "read-tree", "--reset", "-u", found.staged, check=False)
            if not staged.returncode:
                lost.append("What had been staged with `git add` was restored.")
    if aside is not None:
        lost.append(f"Files still in the old folder were moved to {aside}.")
    if found.ignored:
        log.warning("%s: ignored paths not restored: %s", path, ", ".join(found.ignored))
    return created, lost


@contextlib.contextmanager
def _removal_finished(path: Path, main: Path) -> Iterator[None]:
    """Hold `path`'s lifecycle lock, once whoever is removing it is done."""
    from pcode.task_worktrees import parent_operation

    try:
        with parent_operation(path, main, wait=REMOVAL_WAIT):
            yield
    except wt.WorktreeBusy as error:
        raise wt.WorktreeBusy(
            f"The worktree {path} is still being removed; try again shortly."
        ) from error


def _main_of(path: Path) -> Path | None:
    """The live repository a session worktree at `path` belongs to."""
    main = path.parent.parent
    if not is_session_path(path) or not main.is_dir():
        return None
    try:
        return main if wt.main_checkout(main) == main.resolve() else None
    except OSError:
        return None


def wait_for_removal(path: Path) -> bool:
    """Whether `path` is still a workspace, once any removal of it under way is done.

    A process opening a session calls this (or `restore`) after taking the
    session's lock. The one removing its worktree asks whether the session is
    open while holding the lifecycle lock, so either it sees this process and
    keeps the worktree, or this process sees the worktree gone.
    """
    path = Path(path)
    if (main := _main_of(path)) is not None:
        # Busy past its patience may be something harmless, a merge say; a turn
        # notices if it was not.
        with contextlib.suppress(wt.WorktreeBusy), _removal_finished(path, main):
            pass
    return workspace_present(path)


def restore(path: Path, owners=(), stream=None, *, at_tip: bool = False) -> str | None:
    """Recreate a session worktree that was deleted, at the same path.

    Only a `<main>/.worktrees/pcode-*` checkout of a repository that still
    exists qualifies. It gets its branch back, or its last commit when the
    branch went but holds work the mainline lacks, or else starts afresh from
    the mainline (from the same commit with `at_tip`, for a turn under way).
    Claimed for each of `owners` and set up as a new one would be; a setup
    failure keeps the checkout, which tools can still run in.

    Waits for a removal under way, and raises `WorktreeBusy` if that takes too
    long. Returns what the user should know, or None: nothing was recreated
    (see `workspace_present`), or it was and nothing was lost. The same text
    waits in the worktree for `take_notice`.
    """
    path = Path(path)
    if (main := _main_of(path)) is None:
        return None
    try:
        with _removal_finished(path, main):
            if workspace_present(path):
                return None
            try:
                created, lost = _recreate(main, path, at_tip)
                for owner in dict.fromkeys(filter(None, owners)):
                    wt.claim(created, owner)
            except (wt.WorktreeError, OSError) as error:
                log.warning("could not recreate %s: %s", path, error)
                return None
    except wt.WorktreeBusy:
        if workspace_present(path):
            return None
        raise
    try:
        wt.run_setup(created, stream=stream)
    except (wt.WorktreeError, OSError) as error:
        lost.append(f"Its setup failed ({error}).")
    head = (wt.head_commit(path) or "")[:12]
    log.warning("recreated %s on %s at %s. %s", path, created.branch, head, " ".join(lost))
    if not lost:
        return None
    notice = " ".join(
        [
            f"The session worktree {path} was deleted and has been recreated "
            f"on branch {created.branch}, at commit {head}.",
            *lost,
        ]
    )
    if admin := _admin_dir(path):
        with contextlib.suppress(OSError):
            (admin / NOTICE_FILE).write_text(notice)
    return notice


def _admin_dir(path: Path) -> Path | None:
    """The git directory a linked checkout's `.git` file names, read without git."""
    try:
        line = (path / ".git").read_text().strip()
    except OSError, UnicodeDecodeError:
        return None
    return Path(line.removeprefix("gitdir:").strip()) if line.startswith("gitdir:") else None


def take_notice(path: Path) -> str:
    """The notice `restore` left at `path` (perhaps in another process), once; else ""."""
    if not is_session_path(path) or (admin := _admin_dir(path)) is None:
        return ""
    try:
        notice = (admin / NOTICE_FILE).read_text()
        (admin / NOTICE_FILE).unlink()
    except OSError:
        return ""
    return notice
