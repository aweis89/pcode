"""Bringing back a session worktree that was deleted, and saying what may be lost.

A worktree pcode removes itself leaves a receipt in the repository's shared git
directory: its last commit, and whether it was checked clean with nobody working
in it. With one, recreating the worktree is routine and only logged. Without one
(someone ran `rm -rf` or `git worktree remove`), files that were never committed
may have gone with it, and there is no telling: `restore` then leaves a notice in
the new worktree, which the session's next turn tells the model (`take_notice`).
The user is warned only of what is known to need them, not of what merely can't
be ruled out.
"""

import contextlib
import json
import logging
import time
from collections.abc import Iterator
from dataclasses import asdict, dataclass, field
from pathlib import Path

from pcode import worktree as wt
from pcode.session_paths import admin_dir, is_session_path, workspace_present

log = logging.getLogger(__name__)

RECEIPTS_DIR = "pcode-removed"
RECEIPT_DAYS = 180
# In git's admin directory for the worktree: a line of JSON per notice.
NOTICE_FILE = "pcode-notice"
# Deleting a big checkout can take most of a minute. Below Pcode.app's 60 s spawn limit.
REMOVAL_WAIT = 45.0


@dataclass
class Notice:
    """What to say about a recreated worktree: all of it to the model, less to the user."""

    text: str = ""
    # The part that needs the user, if any: work left elsewhere, or a failure.
    warning: str = ""


@dataclass
class Receipt:
    """What is known about a checkout that is gone, or about to be."""

    tip: str = ""
    branch: str = ""
    # Clean, and checked under the lifecycle lock that no session was using it.
    verified: bool = False
    # Top-level ignored paths that went with it. Never restored, so worth logging.
    ignored: list[str] = field(default_factory=list)
    # The tree that was staged, when that differs from `tip`.
    staged: str = ""
    # The index had unresolved conflicts, which make no tree.
    conflicted: bool = False
    # Where files found in a half-removed folder were moved.
    leftovers: list[str] = field(default_factory=list)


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


def write_receipt(main: Path, name: str, receipt: Receipt) -> None:
    """Best effort: without one the next restore warns, which is the safe way to be wrong."""
    with contextlib.suppress(OSError, wt.WorktreeError):
        path = _receipt_path(main, name)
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
            # Relative to itself with `worktree.useRelativePaths`.
            target = backref.parent / backref.read_text().strip()
            if target.resolve() == path.resolve() / ".git":
                return backref.parent
    return None


def _last_head(admin: Path) -> str:
    """The commit last checked out, from the reflog: `HEAD` names a branch that is gone."""
    try:
        fields = (admin / "logs" / "HEAD").read_text(errors="replace").splitlines()[-1].split()
        return fields[1]
    except OSError, IndexError:
        return ""


def _evidence(main: Path, path: Path) -> Receipt:
    # A registration means the checkout outlived any receipt of an earlier one.
    if (admin := _registration(main, path)) is None:
        return _read_receipt(main, path.name) or Receipt()
    at = f"--git-dir={admin}"
    tip = wt._git(main, at, "rev-parse", "--verify", "--quiet", "HEAD^{commit}", check=False)
    branch = wt._git(main, at, "symbolic-ref", "--quiet", "--short", "HEAD", check=False)
    found = Receipt(tip.stdout.strip() or _last_head(admin), branch.stdout.strip())
    # A missing index would write an empty tree: every file staged for deletion.
    if found.tip and (admin / "index").is_file():
        tree = wt._git(main, at, "write-tree", check=False)
        committed = wt._git(main, "rev-parse", f"{found.tip}^{{tree}}", check=False)
        found.conflicted = bool(tree.returncode)
        if tree.stdout.strip() != committed.stdout.strip():
            found.staged = tree.stdout.strip()
    return found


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


def _check_out(main: Path, name: str, base: str | None = None, branch: str | None = None):
    """`worktree.create`, and what git complained of if it left a checkout all the same.

    A failing `post-checkout` hook does that.
    """
    try:
        return wt.create(main, name, base, branch=branch), ""
    except wt.WorktreeError as error:
        path = main / wt.WORKTREES_DIR / name
        tree = wt.describe(path) if workspace_present(path) else None
        if tree is None or tree.path != path.resolve():
            raise
        drop_receipt(main, name)
        return tree, str(error)


def _recreate(main: Path, path: Path, at_tip: bool) -> tuple[wt.Worktree, list[str], list[str]]:
    """Check the worktree out again; what may be lost, one sentence each, if anything.

    Last, the sentences among those that need the user (`Notice.warning`).
    """
    found = _evidence(main, path)
    if (aside := _set_aside(path)) is not None:
        found.leftovers.append(str(aside))
        found.verified = False
    # Kept until there is a checkout again: git is about to forget, and that may fail.
    write_receipt(main, path.name, found)
    if _registration(main, path) is not None:
        # Only this one: `git worktree prune` would destroy what is known of others.
        wt._git(main, "worktree", "remove", "--force", str(path))
    lost, serious = [], []

    def tell_user(sentence: str) -> None:
        lost.append(sentence)
        serious.append(sentence)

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
        created, problem = _check_out(main, path.name, branch=branch)
        held = [f"refs/heads/{branch}", *mainline]
        if not found.tip:
            lost.append(
                f"Its last commit is unknown: any made on a branch other than {branch} "
                "are not in it."
            )
        elif wt._commits_past(main, found.tip, held) != 0:
            tell_user(f"Its last commit was {found.tip[:12]}, which {branch} does not contain.")
    else:
        start = found.tip if known and (at_tip or not merged) else None
        created, problem = _check_out(main, path.name, start)
        if found.tip and not known:
            tell_user(f"Its branch and its last commit, {found.tip[:12]}, are gone.")
        elif not known:
            # Most likely a branch someone tidied.
            lost.append(
                "Its branch was gone too: any commits not merged into the main branch "
                "are not in it."
            )
    if problem:
        tell_user(f"Git reported a problem checking it out ({problem}).")
    if not found.verified:
        lost.append(
            "Files that were not committed (edits and new files) may be lost; "
            "pcode cannot tell whether there were any."
        )
    if found.staged:
        same = wt.head_commit(created.path) == found.tip
        if (
            same
            and not wt._git(
                created.path, "read-tree", "--reset", "-u", found.staged, check=False
            ).returncode
        ):
            lost.append("What had been staged with `git add` was restored.")
        else:
            tell_user(f"What had been staged with `git add` is in git tree {found.staged}.")
    if found.conflicted:
        tell_user("A merge with unresolved conflicts was under way, and was not restored.")
    for leftover in found.leftovers:
        tell_user(f"Files still in the old folder were moved to {leftover}.")
    if found.ignored:
        log.warning("%s: ignored paths not restored: %s", path, ", ".join(found.ignored))
    return created, lost, serious


def _settle_present(main: Path, path: Path) -> None:
    """Put right a checkout found in place, with its lifecycle lock held.

    A removal killed partway leaves tracked files missing, all of them still in
    git: it began only once the checkout was clean. And a receipt would be of
    an earlier checkout, so it must not vouch for this one.
    """
    drop_receipt(main, path.name)
    marker = admin_dir(path)
    marker = marker and marker / wt.REMOVING_MARKER
    if marker is None or not marker.exists():
        return
    if wt.half_removed(path):
        wt._git(path, "checkout", "--", ":/", check=False)
        log.warning("put back the files of %s, whose removal was cut short", path)
    marker.unlink(missing_ok=True)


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
        with (
            contextlib.suppress(wt.WorktreeError, OSError),
            _removal_finished(path, main),
        ):
            if workspace_present(path):
                _settle_present(main, path)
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
    long. Returns what the model should know, or None: nothing was recreated
    (see `workspace_present`), or it was and nothing was lost. The same text
    waits in the worktree for `take_notice`.
    """
    path = Path(path)
    if (main := _main_of(path)) is None:
        return None
    try:
        with _removal_finished(path, main):
            if workspace_present(path):
                with contextlib.suppress(wt.WorktreeError, OSError):
                    _settle_present(main, path)
                return None
            try:
                created, lost, serious = _recreate(main, path, at_tip)
                for owner in dict.fromkeys(filter(None, owners)):
                    wt.claim(created, owner)
                head = (wt.head_commit(path) or "")[:12]
                notice = " ".join(
                    [
                        f"The session worktree {path} was deleted and has been recreated "
                        f"on branch {created.branch}, at commit {head}.",
                        *lost,
                    ]
                )
                log.warning("%s", notice)
                if lost:
                    # Before the setup, which can take minutes and be cut short.
                    _leave_notice(path, notice, _warning(serious))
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
        failure = f"The setup of the recreated worktree {path} failed ({error})."
        _leave_notice(path, failure, f"Worktree setup failed ({error}).")
        return f"{notice} {failure}" if lost else failure
    return notice if lost else None


def _warning(serious: list[str]) -> str:
    return " ".join(["Worktree recreated.", *serious]) if serious else ""


def _leave_notice(path: Path, text: str, warning: str) -> None:
    if admin := admin_dir(path):
        with (admin / NOTICE_FILE).open("a") as file:
            file.write(json.dumps({"time": time.time(), "text": text, "warning": warning}) + "\n")


def take_notice(path: Path, session: str = "", since: float = 0) -> Notice | None:
    """What `restore` left at `path` (perhaps in another process) for `session`, once.

    Sessions can share a worktree, a fork with its original, and each may have
    lost files, so each hears it. Notices older than `since`, when the
    session was created, are not about its files.
    """
    if not is_session_path(path) or (admin := admin_dir(path)) is None:
        return None
    try:
        lines = (admin / NOTICE_FILE).read_text().splitlines()
    except OSError:
        return None
    told = admin / f"{NOTICE_FILE}-told-{session}"
    try:
        heard = int(told.read_text())
    except OSError, ValueError:
        heard = 0
    if heard >= len(lines):
        return None
    with contextlib.suppress(OSError):
        told.write_text(str(len(lines)))
    notices = [json.loads(line) for line in lines[heard:]]
    notices = [notice for notice in notices if notice["time"] >= since]
    if not notices:
        return None
    # Left by an older pcode, a notice has no `warning`.
    warnings = [notice["warning"] for notice in notices if notice.get("warning")]
    return Notice(" ".join(notice["text"] for notice in notices), " ".join(warnings))


def fork_worktree(saved, workspace: Path) -> Path:
    """A forked session's own worktree, started from the commit its original is on.

    Named after the copy's ID, as any session worktree is, so `pcode -c PREFIX`
    finds it. Outside git there is nothing to branch, so the copy shares the
    original's directory as `--fork` always has.
    """
    from pcode import worktree
    from pcode.app import _enter_worktree

    base = worktree.head_commit(workspace)
    if base is None:
        return workspace
    created, _ = _enter_worktree(
        workspace, saved.info.id[:8], always=True, base=base, owner=saved.info.id
    )
    created = created.resolve()
    saved.info.workspace = str(created)
    # Its own work starts here: /diffs and tidying on exit measure from it.
    saved.info.start_commit = base
    try:
        saved.save_info(touch=False)
    except BaseException:
        linked = worktree.describe(created)
        if linked is not None:
            worktree.remove(linked, force=True)
            worktree.delete_branch(linked, force=True)
        raise
    return created
