"""Throwaway git worktrees, one per session, so concurrent sessions never share a tree.

The workspace *is* the worktree: file tools, the shell, repo context, and the
saved session all point at it, so the model needs no instructions and relative
paths cannot land in the mainline checkout by mistake.

Setup that git cannot do (installing dependencies, copying untracked config,
symlinking shared caches) lives in two optional scripts run after checkout:
`~/.config/pcode/worktree-setup` for every repo, then `<repo>/.pcode/worktree-setup`
for this one. The project script is arbitrary code shipped with the repo, so it
only runs for a trusted repository, like `.pcode/extensions`.
"""

import contextlib
import json
import os
import subprocess
import sys
import time
from collections.abc import Callable
from dataclasses import dataclass, field
from pathlib import Path

from pcode.preferences import preferences_path
from pcode.session_paths import SESSION_WORKTREE_PREFIX, WORKTREES_DIR, workspace_present

DETACHED = "(detached)"
# Isolated worker checkouts (`pcode.task_worktrees`), named `task-<id>`.
TASK_WORKTREE_PREFIX = "task-"
SETUP_SCRIPT = "worktree-setup"
PROJECT_SETUP = Path(".pcode") / SETUP_SCRIPT
# In git's admin directory for the worktree: the branch its work is meant for.
BASE_FILE = "pcode-base"
# A new session waits this long for its mainline to be fetched, then starts without.
FETCH_TIMEOUT = 5


class WorktreeError(ValueError):
    """A ValueError so slash-command dispatch reports it as a plain message."""


class WorktreeBusy(WorktreeError):
    """Another process holds the worktree's lifecycle lock."""


class WorktreeInUse(WorktreeError):
    """Not removed: a session turned out to be using it."""


@dataclass(frozen=True)
class Worktree:
    path: Path
    branch: str
    main: Path
    # What the user should know about where it started, e.g. origin was unreachable.
    note: str = field(default="", compare=False)


def _git(
    cwd: Path, *args: str, check: bool = True, pass_fds: tuple[int, ...] = ()
) -> subprocess.CompletedProcess:
    result = subprocess.run(
        ["git", "-C", str(cwd), *args],
        capture_output=True,
        text=True,
        check=False,
        pass_fds=pass_fds,
    )
    if check and result.returncode:
        detail = (result.stderr or result.stdout).strip() or f"exit {result.returncode}"
        raise WorktreeError(f"git {args[0]} failed: {detail}")
    return result


_ASK_GIT = object()
"""`_read_main_checkout` found a layout it won't vouch for."""

_GIT_LOCATION_ENV = ("GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_CEILING_DIRECTORIES")


def _read_main_checkout(path: Path) -> Path | None | object:
    """`main_checkout` from the `.git` files alone, or `_ASK_GIT` when unsure.

    Starting git costs ~20ms, and grouping a few hundred saved sessions by
    repository asked it once per workspace, so `/resume` took over a second to
    open. The two layouts nearly every checkout uses can be read instead: a
    `.git` directory (the main checkout itself), or a linked worktree's `.git`
    file naming `<main>/.git/worktrees/<name>`, whose `commondir` leads back to
    `<main>/.git`. Anything else (submodules, bare repos, separate git dirs,
    another filesystem, git's location variables) goes to git.

    Only for grouping: unlike git it vouches for a repository git would refuse
    (another user's, "dubious ownership"), so it can't say git will work here.
    """
    if any(name in os.environ for name in _GIT_LOCATION_ENV):
        return _ASK_GIT
    try:
        device = path.stat().st_dev
    except OSError:
        return None  # As git -C fails on a missing directory.
    if not path.is_dir():
        return None
    for directory in (path, *path.parents):
        dot_git = directory / ".git"
        try:
            if directory.stat().st_dev != device:
                return _ASK_GIT  # Git stops searching at a filesystem boundary.
            if (directory / "HEAD").is_file() and (directory / "objects").is_dir():
                return _ASK_GIT  # A bare repository, or inside a .git directory.
            if dot_git.is_dir():
                return directory
            if dot_git.is_file():
                dir_resolved = directory.resolve()
                if dot_git.is_symlink() and not dot_git.resolve().is_relative_to(dir_resolved):
                    return _ASK_GIT
                line = dot_git.read_text(errors="replace").strip()
                if not line.startswith("gitdir:"):
                    return _ASK_GIT
                gitdir = (directory / line.removeprefix("gitdir:").strip()).resolve()
                commondir_file = gitdir / "commondir"
                if not commondir_file.is_file():
                    return _ASK_GIT
                common = (gitdir / commondir_file.read_text(errors="replace").strip()).resolve()
                if common.name != ".git" or not common.is_dir():
                    return _ASK_GIT
                # Require bidirectional worktree registration so an untrusted
                # repo cannot spoof a `.git` file pointing at another repo.
                if gitdir.parent != (common / "worktrees").resolve():
                    return _ASK_GIT
                backref_file = gitdir / "gitdir"
                if not backref_file.is_file():
                    return _ASK_GIT
                backref_raw = backref_file.read_text(errors="replace").strip()
                if not backref_raw:
                    return _ASK_GIT
                backref = Path(backref_raw)
                if not backref.is_absolute():
                    backref = gitdir / backref
                if backref.resolve() != dot_git.resolve():
                    return _ASK_GIT
                return common.parent
        except OSError:
            # No commondir (a submodule) or an unreadable file.
            return _ASK_GIT
    return None


def _is_registered_worktree(main_root: Path, toplevel: Path) -> bool:
    """Whether `main_root`'s own git metadata registers `toplevel` as a worktree."""
    env = {key: value for key, value in os.environ.items() if key not in _GIT_LOCATION_ENV}
    try:
        result = subprocess.run(
            ["git", "-C", str(main_root), "worktree", "list", "--porcelain"],
            capture_output=True,
            text=True,
            check=False,
            timeout=2,
            env=env,
        )
    except OSError, subprocess.TimeoutExpired:
        return False
    if result.returncode != 0:
        return False
    target = toplevel.resolve()
    for line in result.stdout.splitlines():
        if line.startswith("worktree "):
            entry = Path(line.removeprefix("worktree ").strip()).resolve()
            if entry == target:
                return True
    return False


def main_checkout(path: Path) -> Path | None:
    """The repository's primary worktree, or None when `path` is not in a git repo."""
    result = _git(path, "worktree", "list", "--porcelain", check=False)
    if result.returncode or not result.stdout.strip():
        return None
    first = result.stdout.splitlines()[0]
    if not first.startswith("worktree "):
        return None
    main_root = Path(first.removeprefix("worktree ")).resolve()
    resolved_path = path.resolve()
    top = _git(path, "rev-parse", "--show-toplevel", check=False)
    if top.returncode != 0 or not top.stdout.strip():
        # Bare repositories and `.git` directories have no work tree; only
        # accept `main_root` when `path` actually lives at or inside it.
        return main_root if resolved_path.is_relative_to(main_root) else None
    toplevel = Path(top.stdout.strip()).resolve()
    if not resolved_path.is_relative_to(toplevel):
        return None
    if toplevel == main_root:
        return main_root
    return main_root if _is_registered_worktree(main_root, toplevel) else None


def project_checkout(path: Path) -> Path | None:
    """`main_checkout`, but None when git is missing rather than an error.

    What a caller labelling or grouping a workspace wants: saving a session or
    listing history must keep working on a machine without git.
    """
    try:
        return main_checkout(path)
    except OSError:
        return None


def head_commit(path: Path) -> str | None:
    """The full hash `HEAD` names at `path`; None outside git or before the first commit."""
    try:
        result = _git(path, "rev-parse", "--verify", "--quiet", "HEAD^{commit}", check=False)
    except OSError:
        return None
    if result.returncode:
        return None
    return result.stdout.strip() or None


def can_branch(path: Path) -> bool:
    """Whether `path` is in a repository a worktree can start from.

    False outside git, and in a fresh `git init`, whose branch names no commit yet.
    """
    main = project_checkout(path)
    return main is not None and _has_start(main)


def _has_start(main: Path) -> bool:
    """Whether the mainline has a commit, here or as its remote was last fetched."""
    if head_commit(main) is not None:
        return True
    try:
        return tracking_ref(main, mainline_branch(main)) is not None
    except WorktreeError, OSError:
        return False


def repo_scope(path: Path) -> Path:
    """The identity to group a workspace by: its main checkout, or itself.

    Linked worktrees and the mainline checkout share a main checkout, so
    comparing this value (rather than the raw workspace) groups sessions from
    the same repository regardless of which worktree created them. Read from
    the `.git` files when they are plain, since grouping hundreds of saved
    sessions by asking git took over a second.
    """
    path = path.resolve()
    found = _read_main_checkout(path)
    if found is _ASK_GIT:
        found = project_checkout(path)
    return found.resolve() if isinstance(found, Path) else path


def is_linked(path: Path) -> bool:
    """True inside a secondary worktree (created by `git worktree add`)."""
    main = main_checkout(path)
    if main is None:
        return False
    toplevel = _git(path, "rev-parse", "--show-toplevel").stdout.strip()
    return Path(toplevel).resolve() != main


def mainline_branch(main: Path) -> str:
    result = _git(main, "symbolic-ref", "--quiet", "--short", "HEAD", check=False)
    if result.returncode:
        raise WorktreeError(f"mainline checkout {main} is not on a branch")
    return result.stdout.strip()


def tracking_ref(main: Path, branch: str) -> tuple[str, str] | None:
    """The remote and the local copy of `branch` as that remote has it, if there is one.

    The branch's own upstream when it is the same branch elsewhere (a fork's
    `upstream/main`), else `origin`'s. No network.
    """
    configured = _git(
        main,
        "for-each-ref",
        "--format=%(upstream:remotename) %(upstream:remoteref) %(upstream)",
        f"refs/heads/{branch}",
        check=False,
    ).stdout.split()
    if len(configured) == 3 and configured[1] == f"refs/heads/{branch}" and configured[0] != ".":
        remote, _, ref = configured
    else:
        remote, ref = "origin", f"refs/remotes/origin/{branch}"
    known = _git(main, "show-ref", "--quiet", "--verify", ref, check=False)
    return (remote, ref) if known.returncode == 0 else None


def mainline_refs(main: Path) -> list[str]:
    """The mainline branch, and its remote's last fetched copy.

    Work can land on either first: a local merge before it is pushed, or a
    merged pull request before anyone pulls it.
    """
    branch = mainline_branch(main)
    tracked = tracking_ref(main, branch)
    return [f"refs/heads/{branch}", *([tracked[1]] if tracked else [])]


def _fetch(main: Path, remote: str, branch: str) -> bool:
    """Update the remote-tracking copy of one branch, never asking for credentials."""
    env = os.environ | {
        "GIT_TERMINAL_PROMPT": "0",
        "GIT_ASKPASS": "true",
        "SSH_ASKPASS_REQUIRE": "never",
        "GCM_INTERACTIVE": "never",
    }
    command = ["git", "-C", str(main), "-c", "gc.auto=0", "-c", "maintenance.auto=false"]
    command += ["fetch", "--quiet", "--no-tags", "--no-write-fetch-head"]
    command += ["--no-recurse-submodules", remote, f"refs/heads/{branch}"]
    try:
        result = subprocess.run(
            command,
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=FETCH_TIMEOUT,
            start_new_session=True,  # No terminal, so ssh cannot prompt on it either.
        )
    except subprocess.TimeoutExpired:
        return False
    return result.returncode == 0


def _start_point(main: Path, branch: str) -> tuple[str, str]:
    """Where new work on `branch` should start, and a note when that needs explaining.

    The mainline checkout is only as recent as its last pull, so ask the remote
    and start from there. The checkout itself is left alone: moving it would
    change files under whoever is using it. Local commits the remote lacks win,
    since new work may build on them.
    """
    tracked = tracking_ref(main, branch)
    if tracked is None:
        return branch, ""
    remote, ref = tracked
    shown = ref.removeprefix("refs/remotes/")
    fetched = _fetch(main, remote, branch)
    stale = "" if fetched else f"could not fetch {shown}, so it may be out of date"
    if not _commits_past(main, f"refs/heads/{branch}", [ref]):
        return ref, stale
    behind = _commits_past(main, ref, [f"refs/heads/{branch}"])
    if behind:
        diverged = (
            f"started from local {branch}, which has unpushed commits and is "
            f"{behind} commit{'s' if behind != 1 else ''} behind {shown}"
        )
        return branch, f"{diverged}; {stale}" if stale else diverged
    return branch, stale


def _commits_past(cwd: Path, rev: str, bases: list[str]) -> int | None:
    """How many commits `rev` has that none of `bases` do; None when git can't say."""
    excluded = [f"^{base}" for base in bases]
    result = _git(cwd, "rev-list", "--count", rev, *excluded, "--", check=False)
    return int(result.stdout) if result.returncode == 0 else None


def validate_name(name: str) -> str:
    if not name or "/" in name or name.startswith(".") or any(c.isspace() for c in name):
        raise WorktreeError(f"worktree name must be a plain name, got {name!r}")
    return name


def create(
    repo: Path, name: str, base: str | None = None, *, branch: str | None = None
) -> Worktree:
    """Add `.worktrees/<name>` on `branch` (else `<name>`), reusing the branch if it exists.

    A new branch starts at `base`, else at the mainline as its remote has it now.
    """
    from pcode.worktree_recovery import drop_receipt

    validate_name(name)
    main = main_checkout(repo)
    if main is None:
        raise WorktreeError(f"{repo} is not inside a git repository")
    path = main / WORKTREES_DIR / name
    if path.exists():
        raise WorktreeError(f"{path} already exists")
    branch = branch or name
    exists = _git(main, "show-ref", "--quiet", "--verify", f"refs/heads/{branch}", check=False)
    if exists.returncode and not base and not _has_start(main):
        raise WorktreeError(
            f"{main} has no commits yet, so a worktree has nothing to start from. "
            "Make a first commit, or work in the folder itself."
        )
    path.parent.mkdir(exist_ok=True)
    _exclude_worktrees_dir(main)
    if exists.returncode == 0:
        note = ""
        _git(main, "worktree", "add", str(path), branch)
    else:
        start, note = (base, "") if base else _start_point(main, mainline_branch(main))
        # Untracked: its upstream would be the mainline, and a plain push would aim there.
        _git(main, "worktree", "add", "--no-track", "-b", branch, str(path), start)
    drop_receipt(main, name)
    created = Worktree(path=path, branch=branch, main=main, note=note)
    _record_base(created, base)
    return created


def _named_by_a_session(path: Path, root: Path | None) -> bool:
    """Whether any saved session might work in `path`, without the agent stack.

    `pcode.sessions` pulls in Harness (most of a second), which a bare quit
    must not pay; a text scan of `session.json` rules almost every exit out.
    """
    if root is None:  # As `pcode.sessions.session_root`, which this must not import.
        if value := os.environ.get("PCODE_SESSION_DIR"):
            root = Path(value)
        else:
            state = Path(os.environ.get("XDG_STATE_HOME", Path.home() / ".local" / "state"))
            root = state / "pcode" / "sessions"
    needle = json.dumps(str(path.resolve()), ensure_ascii=False)
    try:
        directories = list(Path(root).expanduser().iterdir())
    except OSError:
        return False
    for directory in directories:
        try:
            if needle in (directory / "session.json").read_text(encoding="utf-8"):
                return True
        except OSError, ValueError:
            continue
    return False


# Beside git's own bookkeeping for the worktree (`.git/worktrees/<name>/`),
# so it goes when the worktree does and never shows in `git status`.
OWNER_FILE = "pcode-owner"


def _owner_path(worktree: Worktree) -> Path | None:
    result = _git(worktree.path, "rev-parse", "--path-format=absolute", "--git-dir", check=False)
    return Path(result.stdout.strip()) / OWNER_FILE if result.returncode == 0 else None


def _record_base(worktree: Worktree, base: str | None) -> None:
    """Save the branch this worktree's work is meant for, which Pcode.app compares it with.

    `origin/HEAD` is no substitute: a repository can default to `master` and
    land its work on `dev`. A commit given as `base` is no branch to land on.
    """
    ref = f"refs/heads/{base}"
    known = (
        base
        and not _git(worktree.main, "show-ref", "--quiet", "--verify", ref, check=False).returncode
    )
    # A detached mainline (a rebase, a bisect) has no branch to record.
    with contextlib.suppress(WorktreeError, OSError):
        target = base if known else mainline_branch(worktree.main)
        if path := _owner_path(worktree):
            path.with_name(BASE_FILE).write_text(f"{target}\n")


def recorded_base(worktree: Worktree) -> str:
    """The branch `_record_base` saved for this worktree, or ""."""
    path = _owner_path(worktree)
    try:
        return path.with_name(BASE_FILE).read_text().strip() if path else ""
    except OSError:
        return ""


def claim(worktree: Worktree, owner: str) -> None:
    """Record a session that owns `worktree`; only owners tidy it on exit.

    Appends, so `/new` can hand the worktree on to its session (`adopt`).
    """
    if path := _owner_path(worktree):
        with path.open("a") as file:
            file.write(owner + "\n")


def owners_of(worktree: Worktree) -> set[str]:
    """The sessions that own `worktree`; empty for one made before owners were recorded."""
    path = _owner_path(worktree)
    try:
        return set(path.read_text().split()) if path else set()
    except OSError:
        return set()


def adopt(workspace: Path, owner: str, session_id: str) -> None:
    """Let `session_id` (started by `/new`) own the worktree `owner` made, best effort.

    Otherwise a session that replaced the creator before its first turn was
    saved could never tidy the worktree from another process (`pcode -c`, a host).
    """
    try:
        if (linked := describe(workspace)) and owner in owners_of(linked):
            claim(linked, session_id)
    except WorktreeError, OSError:
        pass


def _exclude_worktrees_dir(main: Path) -> None:
    """Keep `.worktrees/` out of `git status` without touching the tracked .gitignore."""
    common = _git(main, "rev-parse", "--path-format=absolute", "--git-common-dir").stdout
    exclude = Path(common.strip()) / "info" / "exclude"
    entry = f"/{WORKTREES_DIR}/"
    try:
        lines = exclude.read_text().splitlines() if exclude.exists() else []
        if entry not in lines and f"{WORKTREES_DIR}/" not in lines:
            exclude.parent.mkdir(exist_ok=True)
            with exclude.open("a") as file:
                file.write(f"{entry}\n")
    except OSError:
        pass  # cosmetic; git status noise is not worth failing creation


def describe(path: Path) -> Worktree | None:
    """The worktree `path` lives in, or None when it is the mainline or not a repo."""
    main = main_checkout(path)
    if main is None:
        return None
    toplevel = Path(_git(path, "rev-parse", "--show-toplevel").stdout.strip()).resolve()
    if toplevel == main:
        return None
    branch = _git(toplevel, "symbolic-ref", "--quiet", "--short", "HEAD", check=False)
    return Worktree(path=toplevel, branch=branch.stdout.strip() or DETACHED, main=main)


def location(path: Path) -> tuple[str, bool]:
    """The branch checked out at `path` and whether `path` is in a linked worktree.

    `("", False)` outside a repository or without git; the branch is `""` on a
    detached head.
    """
    try:
        linked = describe(path)
        if linked is not None:
            return ("" if linked.branch == DETACHED else linked.branch), True
        branch = _git(path, "symbolic-ref", "--quiet", "--short", "HEAD", check=False)
    except OSError, WorktreeError:
        return "", False
    return (branch.stdout.strip() if branch.returncode == 0 else ""), False


def setup_scripts(worktree: Worktree, project: bool | None = None) -> list[Path]:
    """Existing setup scripts in run order: user-level first, then the project's.

    The project script is taken from the new checkout when its branch has one
    (so it matches the code being set up), else from the mainline, where an
    untracked local copy may live. `project` None defers to whether the
    repository is trusted; True runs it regardless, for an explicit invocation
    inside that repo.
    """
    from pcode.project_trust import is_trusted
    from pcode.trust import is_folder_trusted

    scripts = [preferences_path().parent / SETUP_SCRIPT]
    if project is None:
        project = is_trusted(worktree.main) and is_folder_trusted(worktree.main)
    if project:
        scripts.append(
            next(
                (
                    p
                    for p in (worktree.path / PROJECT_SETUP, worktree.main / PROJECT_SETUP)
                    if p.is_file()
                ),
                worktree.main / PROJECT_SETUP,
            )
        )
    return [script for script in scripts if script.is_file()]


def run_setup(worktree: Worktree, stream=None, project: bool | None = None) -> None:
    """Run each setup script inside the worktree, echoing its output to `stream`.

    Executable scripts run directly (so they need a shebang, like git hooks);
    anything else goes through `sh`. A failing script aborts creation.
    """
    env = {
        **os.environ,
        "PCODE_MAIN": str(worktree.main),
        "PCODE_WORKTREE": str(worktree.path),
        "PCODE_BRANCH": worktree.branch,
    }
    for script in setup_scripts(worktree, project):
        if stream is not None:
            print(f"worktree: running {script}", file=stream)
        command = [str(script)] if os.access(script, os.X_OK) else ["sh", str(script)]
        result = subprocess.run(
            command,
            cwd=worktree.path,
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
        )
        if stream is not None and result.stdout:
            stream.write(result.stdout)
        if result.returncode:
            raise WorktreeError(f"{script} exited {result.returncode}")


def is_dirty(path: Path) -> bool:
    return bool(_git(path, "status", "--porcelain", "--untracked-files=no").stdout.strip())


def unmerged_commits(worktree: Worktree) -> int:
    """Commits on the worktree's branch whose work the mainline does not have.

    Neither locally nor on its remote as last fetched. A squash-merged branch
    has none, although its own commits are nowhere on the mainline. Without a
    branch to keep those they still count. Raises when git can't compare.
    """
    refs = mainline_refs(worktree.main)
    count = _commits_past(worktree.path, "HEAD", refs)
    if count is None:
        raise WorktreeError(f"could not compare {worktree.path} with the mainline")
    if (
        count
        and worktree.branch != DETACHED
        and any(_squashed_into(worktree.path, ref) for ref in refs)
    ):
        return 0
    return count


def _squashed_into(path: Path, ref: str, head: str = "HEAD") -> bool:
    """Whether merging `head` into `ref` would change nothing, though it has changes.

    A branch that undid its own work changes nothing either, but its commits
    were never merged, so that does not count. Anything unclear says no.
    """
    base = _git(path, "merge-base", ref, head, check=False).stdout.strip()
    if not base or _git(path, "diff", "--quiet", base, head, check=False).returncode != 1:
        return False
    merged = _git(path, "merge-tree", "--write-tree", "--no-messages", ref, head, check=False)
    tree = _git(path, "rev-parse", "--verify", f"{ref}^{{tree}}", check=False)
    return merged.returncode == tree.returncode == 0 and merged.stdout == tree.stdout


def conflicted_files(path: Path) -> list[str]:
    """Paths still holding conflict markers from an in-progress merge, or empty."""
    if _git(path, "rev-parse", "-q", "--verify", "MERGE_HEAD", check=False).returncode:
        return []
    out = _git(path, "diff", "--name-only", "--diff-filter=U").stdout
    return [line for line in out.splitlines() if line]


def resolve_prompt(worktree: Worktree, files: list[str]) -> str:
    """What to ask the model once a merge has stopped on conflicts."""
    mainline = mainline_branch(worktree.main)
    listed = "\n".join(f"- {name}" for name in files)
    return (
        f"Merging `{mainline}` into `{worktree.branch}` in {worktree.path} stopped on "
        f"conflicts in:\n{listed}\n\n"
        "Resolve each file so the intent of both sides survives: read the conflict "
        "markers, check `git log -p` on both branches for a hunk when its purpose is "
        "unclear, and remove every marker. Run the relevant tests. Then `git add` the "
        "resolved files and `git commit` (no message needed; the merge message is "
        "prepared) to complete the merge. Do not run `git merge --abort`, and do not "
        "discard either side's change without saying so."
    )


def merge(worktree: Worktree) -> str:
    """Merge the mainline branch into the worktree, then fast-forward the mainline.

    Conflicts are resolved inside the worktree so the mainline checkout is
    never left mid-merge; it only ever moves by fast-forward.
    """
    from pcode.task_worktrees import parent_operation

    with parent_operation(worktree.path, worktree.main):
        return _merge(worktree)


def _merge(worktree: Worktree) -> str:
    """Merge with the source parent operation lock already held."""
    from pcode.task_worktrees import children_reason, moved_reason, task_for

    if reason := children_reason(worktree.path):
        raise WorktreeError(f"not merging {worktree.path}: {reason}")
    if record := task_for(worktree):
        if reason := moved_reason(worktree, record):
            raise WorktreeError(reason)
        raise WorktreeError(
            f"task {record.task_id} belongs to parent {record.parent}; "
            "use task integration, not a mainline merge"
        )
    if conflicted := conflicted_files(worktree.path):
        raise WorktreeError(
            f"a merge is already in progress with conflicts in {', '.join(conflicted)}; "
            "/worktree resolve has the model finish it"
        )
    if is_dirty(worktree.path):
        raise WorktreeError(f"{worktree.path} has uncommitted changes; commit them first")
    mainline = mainline_branch(worktree.main)
    result = _git(worktree.path, "merge", "--no-edit", mainline, check=False)
    if result.returncode:
        conflicted = conflicted_files(worktree.path)
        raise WorktreeError(
            f"conflicts merging {mainline} into {worktree.branch} in "
            f"{', '.join(conflicted) or worktree.path}; /worktree resolve has the model fix "
            "them, then run this again"
        )
    if (now := mainline_branch(worktree.main)) != mainline:
        # Switched meanwhile, from the app's title bar or a terminal: it would move instead.
        raise WorktreeError(f"{worktree.main} switched from {mainline} to {now}; run this again")
    result = _git(worktree.main, "merge", "--ff-only", worktree.branch, check=False)
    if result.returncode:
        detail = (result.stderr or result.stdout).strip()
        raise WorktreeError(
            f"could not fast-forward {mainline} in {worktree.main}: {detail}\n"
            "Commit or stash those mainline changes, or re-run if the branch moved."
        )
    return f"merged {worktree.branch} into {mainline}"


def remove(
    worktree: Worktree,
    force: bool = False,
    *,
    in_use: Callable[[], str] | None = None,
    drop_branch: bool = False,
    force_branch: bool = False,
) -> str:
    """Delete the worktree directory, keeping its branch unless `drop_branch`.

    `force` is for a worktree pcode itself just created and abandoned; user
    work is never forced because another session may still be in there.

    `in_use` says why it must stay after all, or "", and is asked with the
    lifecycle lock held: a session opening here takes its own lock first and
    then waits for this one (`worktree_recovery.wait_for_removal`), so one of
    the two always notices the other. Raises `WorktreeInUse`. The branch goes
    (`delete_branch`) under the same lock, before anyone can restore onto it.
    """
    from pcode.task_worktrees import discard_integrated, moved_reason, parent_operation, task_for

    if record := task_for(worktree):
        if reason := moved_reason(worktree, record):
            raise WorktreeError(reason)
        # Task discard locks its owner and then its own potential children.
        # Do not hold the child lock here: flock is not reentrant.
        if record.status != "integrated":
            raise WorktreeError(
                f"not removing {worktree.path}: task {record.task_id} ({record.status}), "
                "awaiting integration or explicit discard"
            )
        discard_integrated(worktree, record)
        if drop_branch:
            delete_branch(worktree, force=force_branch)
        return f"removed {worktree.path}"
    with parent_operation(worktree.path, worktree.main) as lock:
        _check_unused(in_use)
        result = _remove(worktree, lock, force, verified=in_use is not None)
        if drop_branch:
            delete_branch(worktree, force=force_branch)
        return result


def _check_unused(in_use: Callable[[], str] | None) -> None:
    if in_use is not None and (reason := in_use()):
        raise WorktreeInUse(reason)


def _remove(worktree: Worktree, lock: int, force: bool = False, verified: bool = False) -> str:
    """Remove an ordinary checkout with its parent operation lock held.

    `lock` is that lock's descriptor. Git keeps it while it deletes, or killing
    this process would let a session into a checkout still being emptied.
    `verified`: no session was using it, so a clean removal loses nothing.
    """
    from pcode.task_worktrees import keep_reason as task_keep_reason
    from pcode.worktree_recovery import describe_removal, write_receipt

    if reason := task_keep_reason(worktree):
        raise WorktreeError(f"not removing {worktree.path}: {reason}")
    if half_removed(worktree.path):
        # Put the deleted files back rather than force: git then checks the
        # tree itself at removal time, so anything written since still counts.
        _git(worktree.path, "checkout", "--", ":/", check=False)
    from pcode.session_changes import record_owners

    record_owners(worktree)
    marker = _removing_marker(worktree)
    if marker is not None:
        with contextlib.suppress(OSError):
            marker.touch()
    receipt = describe_removal(worktree, verified and not force)
    flags = ["--force"] if force else []
    command = ("worktree", "remove", *flags, str(worktree.path))
    result = _git(worktree.main, *command, check=False, pass_fds=(lock,))
    if result.returncode:
        detail = (result.stderr or result.stdout).strip()
        if not workspace_present(worktree.path):
            # Something wrote there meanwhile: git let go of the checkout and
            # left those files. `restore` sets them aside.
            raise WorktreeError(
                f"removed only part of {worktree.path}: {detail}. "
                "The files left there were not deleted"
            )
        # Refused before deleting anything: nothing here is half-removed.
        if marker is not None:
            with contextlib.suppress(OSError):
                marker.unlink()
        raise WorktreeError(
            f"not removing {worktree.path}: {detail}\n"
            f"If that work is disposable: git worktree remove --force {worktree.path}"
        )
    if receipt is not None:
        write_receipt(worktree.main, worktree.path.name, receipt)
    return f"removed {worktree.path}"


def keep_reason(worktree: Worktree) -> str:
    """Why this worktree must not be deleted, or "" when there is nothing to lose.

    Ignored files (a `.venv`, the shared `tmp` symlink) do not count, matching
    what a non-forced `git worktree remove` tolerates.
    """
    from pcode.task_worktrees import keep_reason as task_keep_reason

    task_reason = task_keep_reason(worktree)
    if task_reason is not None:
        return task_reason
    status = _git(worktree.path, "status", "--porcelain", check=False)
    if status.returncode:
        return "git status failed"
    if status.stdout.strip() and not half_removed(worktree, status.stdout):
        return "uncommitted or untracked files"
    try:
        count = unmerged_commits(worktree)
    except WorktreeError as error:
        return str(error)
    return f"{count} unmerged commit{'s' if count != 1 else ''}" if count else ""


# In git's admin directory for the worktree, written just before pcode asks
# git to remove it: proof that missing files are a removal cut short.
REMOVING_MARKER = "pcode-removing"


def _removing_marker(worktree: Worktree) -> Path | None:
    owner = _owner_path(worktree)
    return owner.parent / REMOVING_MARKER if owner else None


def half_removed(worktree: Worktree | Path, status: str | None = None) -> bool:
    """A checkout whose removal by pcode stopped partway: only deleted files remain.

    Killing a process mid-removal leaves tracked files missing (often the
    `.gitignore` too, so a leftover `.venv` shows as untracked) and git then
    refuses a plain `git worktree remove`. Only a checkout pcode marked as
    being removed qualifies: a session's own uncommitted `rm` looks the same
    and is work. Deleted tracked files are all still in HEAD, so nothing is
    lost as long as whatever is untracked would be ignored by HEAD's own
    `.gitignore`.
    """
    import tempfile

    if isinstance(worktree, Path):
        worktree = describe(worktree)
        if worktree is None:
            return False
    marker = _removing_marker(worktree)
    if marker is None or not marker.exists():
        return False
    path = worktree.path
    if status is None:
        result = _git(path, "status", "--porcelain", check=False)
        if result.returncode:
            return False
        status = result.stdout
    lines = [line for line in status.splitlines() if not line.startswith("?? ")]
    if not lines or any(not line.startswith(" D ") for line in lines):
        return False
    ignore = _git(path, "show", "HEAD:.gitignore", check=False)
    with tempfile.NamedTemporaryFile("w", suffix=".gitignore") as rules:
        rules.write(ignore.stdout if ignore.returncode == 0 else "")
        rules.flush()
        others = _git(
            path,
            "ls-files",
            "--others",
            "--directory",
            "--no-empty-directory",
            "--exclude-standard",
            f"--exclude-from={rules.name}",
            check=False,
        )
    return others.returncode == 0 and not others.stdout.strip()


def is_untouched(worktree: Worktree) -> bool:
    """Nothing to lose: no tracked changes, no untracked files, nothing unmerged."""
    return not keep_reason(worktree)


def fork_untouched(worktree: Worktree, base: str) -> bool:
    """A forked session's worktree with nothing of its own to lose.

    It starts at its original's commit (`base`), so `unmerged_commits` counts
    the original's work too, and a fork that did nothing would never look
    untouched. Here it is when the checkout is clean, has no commit past
    `base`, and another branch still holds `base`, so deleting it loses nothing.
    """
    status = _git(worktree.path, "status", "--porcelain", check=False)
    if status.returncode or status.stdout.strip():
        return False
    ahead = _git(worktree.path, "rev-list", "--count", f"{base}..HEAD", check=False)
    if ahead.returncode or ahead.stdout.strip() != "0":
        return False
    holders = _git(
        worktree.main,
        "for-each-ref",
        "--contains",
        base,
        "--format=%(refname:short)",
        "refs/heads",
        check=False,
    )
    return any(name != worktree.branch for name in holders.stdout.split())


def delete_branch(worktree: Worktree, *, force: bool = False) -> None:
    """Drop a branch whose every commit the mainline has, locally or on its remote.

    `force` is for a branch whose commits another branch is known to hold. A
    squash-merged branch stays: nothing else has its own commits. Not left to
    `git branch -d`, which is content with the branch's own pushed copy, and
    that goes away once its pull request is merged.
    """
    from pcode.task_worktrees import records

    # Integrated children still need their parent's ref as the cleanup safety anchor,
    # even when the parent checkout has already gone away.
    if any(
        record.parent == str(worktree.path.resolve()) and record.status != "discarded"
        for record in records(worktree.main)
    ):
        return
    if worktree.branch != DETACHED:
        branch = f"refs/heads/{worktree.branch}"
        with contextlib.suppress(WorktreeError):  # The mainline is on no branch.
            force = force or _commits_past(worktree.main, branch, mainline_refs(worktree.main)) == 0
        if force:
            _git(worktree.main, "branch", "-D", worktree.branch, check=False)


def finish(worktree: Worktree, *, in_use: Callable[[], str] | None = None) -> str:
    """Merge into the mainline, then remove the worktree and its branch.

    Any refusal (dirty tree, conflicts, blocked fast-forward, untracked files)
    raises before anything is deleted, leaving the worktree resumable.
    `in_use` is as for `remove`.
    """
    from pcode.task_worktrees import children_reason, parent_operation, task_for

    if task_for(worktree):
        return remove(worktree)  # refuses pending tasks; never merges one into mainline
    with parent_operation(worktree.path, worktree.main) as lock:
        _check_unused(in_use)
        if reason := children_reason(worktree.path):
            raise WorktreeError(f"not finishing {worktree.path}: {reason}")
        if conflicted_files(worktree.path) or is_dirty(worktree.path):
            _merge(worktree)  # raises with the precise reason
        merged = _merge(worktree) if unmerged_commits(worktree) else None
        _remove(worktree, lock, verified=in_use is not None)
        delete_branch(worktree)
        if merged:
            return f"{merged} and removed its worktree"
        return f"removed worktree {worktree.branch} (nothing to merge)"


def listing(repo: Path) -> str:
    from pcode.task_worktrees import records

    output = _git(repo, "worktree", "list").stdout.rstrip()
    tasks = {record.worktree: record for record in records(repo) if record.status != "discarded"}
    lines = []
    for line in output.splitlines():
        record = next(
            (record for path, record in tasks.items() if line.startswith(path + " ")), None
        )
        if record:
            pending = "" if record.status == "integrated" else ", awaiting integration"
            line += f"  (task, parent={record.parent}, {record.status}{pending})"
        lines.append(line)
    return "\n".join(lines)


def linked_worktrees(repo: Path) -> list[Worktree]:
    """Every secondary worktree of this repository, mainline first entry excluded.

    Locked worktrees are left out: a lock is someone saying "this one is in
    use", and `git worktree remove` refuses them anyway.
    """
    result = _git(repo, "worktree", "list", "--porcelain", check=False)
    if result.returncode:
        return []
    blocks = [
        dict(line.partition(" ")[::2] for line in block.splitlines())
        for block in result.stdout.strip().split("\n\n")
    ]
    if not blocks:
        return []
    main = Path(blocks[0]["worktree"]).resolve()
    return [
        Worktree(
            path=Path(block["worktree"]).resolve(),
            branch=block.get("branch", "").removeprefix("refs/heads/") or DETACHED,
            main=main,
        )
        for block in blocks[1:]
        if "worktree" in block and "locked" not in block
    ]


def clean(repo: Path, keep: Path | None = None) -> list[str]:
    """Remove every worktree of this repository that has nothing to lose.

    "Nothing to lose" is `keep_reason`: no uncommitted or untracked files and
    nothing the mainline branch does not already have. Everything else is left
    alone and reported with the reason, so this is never a destructive command.
    `keep` defaults to the worktree `repo` itself sits in, so cleaning from
    inside one never deletes the caller's own directory out from under it.

    An idle session sitting in one of the others loses its working directory,
    not its work; stale registrations whose directory is already gone are
    pruned first.
    """
    main = main_checkout(repo)
    if main is None:
        raise WorktreeError(f"{repo} is not inside a git repository")
    own = describe(repo)
    keep = keep or (own.path if own else None)
    keep = keep.resolve() if keep else None
    report = []
    for tree in _cleanable(main):
        if tree.path == keep:
            continue
        reason = keep_reason(tree) or _removal_failure(tree)
        report.append(f"kept {tree.path} ({reason})" if reason else f"removed {tree.path}")
    return report or ["nothing to clean"]


def _cleanable(main: Path, *, prune: str = "now") -> list[Worktree]:
    """Prune and settle, then list the worktrees to consider, task checkouts first.

    A parent's branch is kept while an integrated child of it remains
    (`delete_branch`), so children go first to let the parent take its
    branch along in the same pass. `prune` is how long ago a checkout must
    have disappeared for git to forget it, and with it what `restore` would
    know of its last commit and staged files.
    """
    from pcode.task_worktrees import settle

    _git(main, "worktree", "prune", f"--expire={prune}", check=False)
    try:
        settle(main)
    except WorktreeError:
        pass  # An unreadable task record keeps every guard conservative.
    trees = [tree for tree in linked_worktrees(main) if tree.path.is_dir()]
    return sorted(trees, key=lambda tree: not tree.branch.startswith(TASK_WORKTREE_PREFIX))


# `sweep` leaves a worktree this young alone: its session may not be saved yet.
SWEEP_MIN_AGE = 60 * 60
# At most one sweep per repository this often, started from a new session worktree.
SWEEP_INTERVAL = 60 * 60
SWEEP_STAMP = "pcode-sweep"


def sweep(repo: Path, session_dir: Path | None = None) -> list[str]:
    """`clean`, limited to pcode's own worktrees that no session is using.

    Catches what a crash, a kill or a quit before tidying left behind. Only
    `.worktrees/pcode-*` and `task-*` checkouts are considered; one is skipped
    while any session working in or owning it is open, or while it is younger
    than `SWEEP_MIN_AGE`. A closed session whose worktree goes is not
    repointed: its next turn recreates it (`restore`), as after hibernation.
    """
    from pcode.sessions import is_open, list_sessions, session_root

    main = main_checkout(repo)
    if main is None:
        raise WorktreeError(f"{repo} is not inside a git repository")
    root = session_dir or session_root()
    # Archived sessions too: one restored and resumed still needs its worktree.
    sessions = list_sessions(root, include_archived=True)
    now = time.time()
    report = []
    for tree in _cleanable(main, prune="2.weeks.ago"):
        if tree.path.parent != main / WORKTREES_DIR or not tree.branch.startswith(
            (SESSION_WORKTREE_PREFIX, TASK_WORKTREE_PREFIX)
        ):
            continue
        owners = owners_of(tree)
        users = [
            info.id
            for info in sessions
            if info.id in owners or Path(info.workspace).resolve().is_relative_to(tree.path)
        ]

        def in_use() -> str:
            if any(is_open(root / identity) for identity in users):
                return "open in a session"
            # A session not saved, under another session root, or any other
            # program working there.
            return "a process is working in it" if _occupied(tree.path) else ""

        if reason := in_use():
            report.append(f"kept {tree.path} ({reason})")
            continue
        created = _created(tree)
        if created is None or now - created < SWEEP_MIN_AGE:
            report.append(f"kept {tree.path} (created recently)")
            continue
        reason = keep_reason(tree) or _removal_failure(tree, in_use)
        report.append(f"kept {tree.path} ({reason})" if reason else f"removed {tree.path}")
    return report


def _occupied(path: Path) -> bool:
    """Whether any process we can see has its working directory inside `path`."""
    import psutil

    for process in psutil.process_iter(["cwd"]):
        cwd = process.info.get("cwd")
        if cwd and Path(cwd).is_relative_to(path):
            return True
    return False


def _created(tree: Worktree) -> float | None:
    """When git registered the worktree; its `commondir` file is written only then."""
    owner = _owner_path(tree)
    try:
        return (owner.parent / "commondir").stat().st_mtime if owner else None
    except OSError:
        return None


def sweep_soon(main: Path) -> None:
    """Start a detached `sweep` of this repository, at most once per `SWEEP_INTERVAL`.

    Detached so a quitting session cannot cut a removal short, which is how
    half-deleted checkouts come about. Best effort: any failure is ignored.
    """
    if os.environ.get("PCODE_WORKTREE_SWEEP") == "0":
        return
    try:
        common = _git(main, "rev-parse", "--path-format=absolute", "--git-common-dir")
        stamp = Path(common.stdout.strip()) / SWEEP_STAMP
        if stamp.exists() and time.time() - stamp.stat().st_mtime < SWEEP_INTERVAL:
            return
        stamp.touch()
        subprocess.Popen(
            [sys.executable, "-m", "pcode.worktree", "sweep"],
            cwd=main,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
        )
    except WorktreeError, OSError:
        pass


def _removal_failure(tree: Worktree, in_use: Callable[[], str] | None = None) -> str:
    """Delete the worktree and its branch, returning "" or why it was kept."""
    try:
        remove(tree, in_use=in_use, drop_branch=True)
    except WorktreeError as error:
        return str(error).splitlines()[0].removeprefix(f"not removing {tree.path}: ")
    return ""


def main(argv: list[str] | None = None) -> int:
    """`python -m pcode.worktree new|merge|remove|list|clean [NAME]`, for Makefiles and humans.

    Same operations as `pcode --worktree` and `/worktree`, without a session.
    The project's setup script runs unconditionally here: invoking this inside
    the repo is the consent that `project_extensions` stands in for otherwise.
    """
    import argparse
    import sys

    parser = argparse.ArgumentParser(prog="python -m pcode.worktree")
    parser.add_argument("command", choices=("new", "merge", "remove", "list", "clean", "sweep"))
    parser.add_argument("name", nargs="?")
    parser.add_argument("--base", help="branch or commit to start from (new only)")
    args = parser.parse_args(argv)
    cwd = Path.cwd()
    try:
        if args.command == "list":
            print(listing(cwd))
            return 0
        if args.command in ("clean", "sweep"):
            report = clean(cwd) if args.command == "clean" else sweep(cwd)
            print("\n".join(report or ["nothing to clean"]))
            return 0
        if not args.name:
            parser.error(f"{args.command} needs a NAME")
        if args.command == "new":
            created = create(cwd, args.name, args.base)
            try:
                run_setup(created, stream=sys.stderr, project=True)
            except WorktreeError:
                remove(created, force=True)
                raise
            print(f"worktree ready: {created.path} (branch {created.branch})")
            if created.note:
                print(created.note, file=sys.stderr)
            return 0
        main_path = main_checkout(cwd)
        if main_path is None:
            raise WorktreeError(f"{cwd} is not inside a git repository")
        target = describe(main_path / WORKTREES_DIR / args.name)
        if target is None:
            raise WorktreeError(f"no worktree named {args.name} under {main_path / WORKTREES_DIR}")
        print(merge(target) if args.command == "merge" else remove(target))
        return 0
    except WorktreeError as error:
        print(f"worktree: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())


def session_scope(info) -> Path:
    """The repository a saved session belongs to, even once its worktree is gone.

    `repo_scope` asks git inside the directory, which can answer nothing at all
    after the directory is deleted; the recorded project checkout outlives it.
    """
    workspace = Path(info.workspace)
    if workspace.is_dir():
        return repo_scope(workspace)
    return Path(info.project) if info.project else workspace


def _is_empty_session(session) -> bool:
    """Whether `session` never had a turn, title, or transcript activity.

    Only genuinely unused sessions are deleted with an untouched worktree. A
    session whose first turn was cancelled, interrupted, or failed still has
    `turns == 0` (since `turns` only counts completed turns) — including one
    that already merged its branch into mainline before its host stopped.
    """
    if session is None:
        return False
    is_empty = getattr(session, "is_empty", None)
    if callable(is_empty):
        return bool(is_empty())
    info = session.info
    has_activity = getattr(info, "has_activity", None)
    if isinstance(has_activity, bool):
        return not has_activity
    return (
        info.turns == 0
        and getattr(info, "status", "new") == "new"
        and not getattr(info, "name", None)
        and not getattr(info, "title", None)
    )


def _reopened_elsewhere(session) -> bool:
    """Whether another process holds `session` that this one has let go of."""
    if session is None:
        return False
    lock = getattr(session, "lock", None)
    if lock is not None and lock.is_locked:
        return False  # Still ours: nobody else can hold it.
    from pcode.sessions import is_open

    return is_open(session.directory)


def _still_used(linked: Worktree, session, owner: str | None, root: Path | None) -> str:
    """Why the worktree a session is leaving must stay for another one, or "".

    A copied session shares its original's worktree; never pull it out from
    under the other one, open or waiting to be resumed. Asked even without a
    session: a host stopped before its runtime loaded has none, yet its owner
    ID counts as the creator's while a fork of it works here.
    """
    others = []
    if session is not None or _named_by_a_session(linked.path, root):
        from pcode.sessions import sharing

        if session is not None:
            others = sharing(linked.path, root, exclude=session.info.id)
        else:
            # The owner's own session counts only while open elsewhere (it was
            # resumed after `/stop`); closed, it is the one leaving.
            others = [
                (other, running)
                for other, running in sharing(linked.path, root)
                if other != owner or running
            ]
    if others:
        other, running = others[0]
        state = "is still open in" if running else "still works in"
        return f"kept; session {other} {state} {linked.path}"
    # A host lets go of its session before tidying up, so a successor (a
    # Pcode.app pane reopening it, a resume) may already be working here.
    # `sharing` above skips this session's own ID, so ask directly.
    if _reopened_elsewhere(session):
        return f"kept; session {session.info.id} is open again in {linked.path}"
    return ""


def leave_worktree(
    workspace: Path,
    session,
    *,
    ask,
    notify,
    merge: bool = True,
    owner: str | None = None,
    session_dir: Path | None = None,
    hibernate: bool = False,
) -> bool:
    """Tidy a session worktree on the way out of it, never losing work.

    Untouched (clean, nothing unmerged): removed with its branch, no question;
    an unused session with no turn, title, or transcript activity is deleted
    too, and True is returned.
    Unmerged commits: per `worktree_exit`, ask (default yes), merge silently,
    or keep. Uncommitted changes, refusals, and hand-made worktrees (no
    `pcode-` prefix): kept, with a note on how to resume. `ask=None` means
    nobody is there to answer, and `merge=False` keeps unmerged commits even
    under `worktree_exit=merge`. Used at process exit and when a live session
    switches to another worktree of the same repository.

    Only the session that created the worktree tidies it: one merely started
    inside it (`-C`, a manual `--host`, another session root) leaves it
    alone, clean or not, since a live session may still be working there.
    `owner` is the session ID this process made the worktree for, which still
    counts after `/new` swaps the session or when none was saved (`--no-save`,
    or open elsewhere). A worktree made before owners were recorded keeps the
    older rules. `session_dir` is where to look for other sessions in the
    worktree when no `session` is given (the default root otherwise).

    `hibernate` is Pcode.app putting a pane to sleep that it still lists as
    open: an untouched worktree is removed but the session is neither deleted
    nor repointed, so waking it recreates the worktree at the same path, fresh
    from the mainline (`worktree_recovery.restore`). Anything else is kept, never merged.
    """
    import shutil

    try:
        linked = describe(workspace)
        if linked is None:
            return False
        from pcode.task_worktrees import settle

        # A finished worker whose result this branch already holds no longer
        # pins it (`children_reason`).
        try:
            settle(linked.main, linked.path)
        except WorktreeError:
            pass  # An unreadable record: the guards below stay conservative.
        owners = owners_of(linked)
        mine = {owner, session.info.id if session is not None else None} - {None}
        if owners and not owners & mine:
            creator = sorted(owners)[0][:8]
            notify(f"worktree: kept {linked.path}; session {creator} created it")
            return False
        ours = linked.branch.startswith(SESSION_WORKTREE_PREFIX)
        dirty = is_dirty(linked.path)
        unmerged = unmerged_commits(linked)
        untouched = ours and is_untouched(linked)
        # A fork (`/fork`) starts at its original's commit, recorded as
        # its start: what lies before that is the original's to merge.
        info = getattr(session, "info", None)
        fork_base = (
            getattr(info, "start_commit", None) if getattr(info, "forked_from", None) else None
        )
        abandoned_fork = (
            not untouched and ours and fork_base is not None and fork_untouched(linked, fork_base)
        )
        untouched = untouched or abandoned_fork
    except WorktreeError:
        return False
    root = session.directory.parent if session is not None else session_dir

    def in_use() -> str:
        return _still_used(linked, session, owner, root)

    if reason := in_use():
        notify(f"worktree: {reason}")
        return False
    resume = f"`pcode -C {linked.path} -c` resumes there"

    def repoint():
        if session is not None:
            session.info.workspace = str(linked.main)
            session.save_info()

    def forget():
        # Its review checkpoint was of the checkout just removed.
        if session is not None:
            from pcode.sessions import forget_refs

            forget_refs(session.info)

    try:
        if hibernate:
            # A fork's branch holds its original's unmerged commits, which a
            # restore from the mainline would not bring back.
            if untouched and not abandoned_fork:
                remove(linked, in_use=in_use, drop_branch=True)
                forget()
                notify(f"worktree: removed untouched {linked.path}; waking recreates it")
            else:
                notify(f"worktree: kept {linked.path} for the hibernated session")
            return False
        if untouched:
            remove(linked, in_use=in_use, drop_branch=True, force_branch=abandoned_fork)
            # `git worktree remove` takes a while; a successor may have opened
            # the session meanwhile, and its directory and session.json are its own now.
            if _reopened_elsewhere(session):
                forget()
                notify(f"worktree: removed untouched {linked.path}; session reopened meanwhile")
                return False
            deleted = _is_empty_session(session)
            if deleted:
                session.close()
                shutil.rmtree(session.directory, ignore_errors=True)
            else:
                repoint()
            forget()
            notify(f"worktree: removed untouched {linked.path}")
            return deleted
        if dirty or not ours or not unmerged:
            state = "uncommitted changes" if dirty else f"{unmerged} unmerged commit(s)"
            notify(f"worktree: {linked.path} ({linked.branch}) has {state}; {resume}")
            return False
        from pcode.preferences import load_preferences

        mode = load_preferences().get("worktree_exit", "ask")
        if mode == "merge" and merge:
            from pcode.review_policy import session_mode

            # A stopped host may have only the creator ID, not a loaded session.
            session_id = session.info.id if session is not None else owner
            if session_mode(linked.main, session_id) != "automatic":
                notify(f"worktree: kept {linked.path} for human review; {resume}")
                return False
        mainline = mainline_branch(linked.main)
        if mode == "ask" and ask is not None:
            notify(f"worktree: {linked.branch} has {unmerged} commit(s) not in {mainline}.")
            try:
                answer = ask("Merge and remove the worktree? [Y/n] ").strip().lower()
            except EOFError, OSError, KeyboardInterrupt:
                answer = "n"
            if answer not in ("", "y", "yes"):
                notify(f"worktree: kept; {resume}")
                return False
        elif mode != "merge" or not merge:
            notify(
                f"worktree: {linked.path} ({linked.branch}) has {unmerged} unmerged commit(s); "
                f"{resume}"
            )
            return False
        notify("worktree: " + finish(linked, in_use=in_use))
        if _reopened_elsewhere(session):
            return False  # Its session.json is the successor's now.
        repoint()
        forget()
    except WorktreeInUse as reason:
        notify(f"worktree: {reason}")
    except (WorktreeError, OSError) as error:
        kept = f"\nworktree: kept; {resume}" if workspace_present(linked.path) else ""
        notify(f"worktree: {error}{kept}")
    return False
