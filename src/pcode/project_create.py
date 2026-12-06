"""Create or clone a project directory for Conductor's `create_project` tool.

Pcode never stores or manages git credentials here: clones run the machine's own
`git` (or `gh` for `owner/repo` shorthand) with prompts disabled, so whatever
credential helper, SSH agent, or `gh auth` login already works in a terminal is
what gets used, and a missing login fails fast with a clear error instead of
hanging on a password prompt nobody can answer.
"""

from __future__ import annotations

import os
import re
import shutil
import subprocess
from dataclasses import asdict, dataclass
from pathlib import Path

DEFAULT_PROJECTS_DIR = "~/Projects"
CLONE_TIMEOUT_SECONDS = 600.0

# `owner/repo`: no scheme, host, or `user@host:` prefix, so it is a GitHub shorthand.
_GH_SHORTHAND = re.compile(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+")
_CREDENTIALS_IN_URL = re.compile(r"(://)[^/@\s]+@")
_AUTH_MARKERS = (
    "authentication failed",
    "could not read username",
    "could not read password",
    "terminal prompts disabled",
    "permission denied (publickey",
    "host key verification failed",
    "access denied",
    "repository not found",
    "returned error: 401",
    "returned error: 403",
    "gh auth login",
    "http 401",
    "http 403",
)


class ProjectError(Exception):
    """A request that cannot be satisfied as given (bad arguments or a conflicting target)."""


class CloneAuthError(Exception):
    """The clone failed because the machine's git/gh credentials were missing or rejected."""


class CloneError(Exception):
    """The clone failed for a reason other than authentication."""


@dataclass(frozen=True)
class ProjectResult:
    name: str
    path: str
    cloned: bool = False
    git_initialized: bool = False
    already_existed: bool = False
    branch: str = ""

    def as_dict(self) -> dict:
        return asdict(self)


def redact(text: str) -> str:
    """Hide `user:token@` credentials someone embedded in a remote URL."""
    return _CREDENTIALS_IN_URL.sub(r"\1***@", text)


def is_gh_shorthand(git_url: str) -> bool:
    return bool(_GH_SHORTHAND.fullmatch(git_url)) and not git_url.startswith(".")


def repo_name(git_url: str) -> str:
    """Directory name a clone of `git_url` would get (`git@h:o/repo.git` -> `repo`)."""
    tail = git_url.strip().rstrip("/")
    tail = re.split(r"[/:]", tail)[-1]
    return tail[:-4] if tail.endswith(".git") else tail


def _check_name(name: str) -> str:
    cleaned = name.strip()
    if not cleaned or cleaned in (".", "..") or "/" in cleaned or "\0" in cleaned:
        raise ProjectError(f"Invalid project name {name!r}; use a single directory name.")
    return cleaned


def resolve_target(path: str, name: str, git_url: str, projects_dir: str) -> tuple[Path, str]:
    """Return `(target_directory, display_name)` for the request.

    `path` is the exact project directory; without it the project lands in
    `projects_dir/<name>`, where `name` defaults to the repository's name.
    """
    raw_path = path.strip()
    if raw_path:
        if not raw_path.startswith(("/", "~")):
            raise ProjectError(
                f"Relative project path {raw_path!r} is not supported; pass an absolute path."
            )
        target = Path(raw_path).expanduser()
        display = _check_name(name) if name.strip() else target.name
        return Path(os.path.abspath(target)), display
    if name.strip():
        display = _check_name(name)
    elif git_url:
        display = _check_name(repo_name(git_url))
    else:
        raise ProjectError("Provide a git_url, a name, or a path for the new project.")
    base = Path(projects_dir or DEFAULT_PROJECTS_DIR).expanduser()
    if not base.is_absolute():
        raise ProjectError(f"default_projects_dir must be an absolute path, not {projects_dir!r}.")
    return Path(os.path.abspath(base / display)), display


def _git_env() -> dict[str, str]:
    # Never block on a credential prompt: fail and report instead.
    return {**os.environ, "GIT_TERMINAL_PROMPT": "0", "GCM_INTERACTIVE": "never"}


def _run(
    argv: list[str], *, cwd: Path | None = None, timeout: float
) -> subprocess.CompletedProcess:
    return subprocess.run(
        argv,
        cwd=cwd,
        env=_git_env(),
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        timeout=timeout,
        # No controlling terminal, so ssh cannot open /dev/tty to ask for a passphrase.
        start_new_session=True,
        check=False,
    )


def _is_git_repo(path: Path) -> bool:
    try:
        result = _run(["git", "-C", str(path), "rev-parse", "--show-toplevel"], timeout=15)
    except OSError, subprocess.TimeoutExpired:
        return False
    return result.returncode == 0 and Path(result.stdout.strip()).resolve() == path.resolve()


def _origin(path: Path) -> str:
    try:
        result = _run(["git", "-C", str(path), "remote", "get-url", "origin"], timeout=15)
    except OSError, subprocess.TimeoutExpired:
        return ""
    return result.stdout.strip() if result.returncode == 0 else ""


def _remote_key(url: str) -> str:
    """Compare remotes loosely: `git@github.com:o/r.git` == `https://github.com/o/r`."""
    text = _CREDENTIALS_IN_URL.sub(r"\1", url.strip().lower()).rstrip("/")
    text = text.removesuffix(".git")
    text = re.sub(r"^[a-z+]+://", "", text)
    text = re.sub(r"^[^@/]+@", "", text)
    return text.replace(":", "/")


def _same_remote(existing: str, requested: str) -> bool:
    if is_gh_shorthand(requested):
        return _remote_key(existing).endswith("/" + requested.lower().removesuffix(".git"))
    return _remote_key(existing) == _remote_key(requested)


def _clone_argv(git_url: str, target: Path, branch: str) -> list[str]:
    if is_gh_shorthand(git_url):
        if shutil.which("gh") is None:
            raise CloneError(
                f"{git_url!r} looks like GitHub `owner/repo` shorthand, which needs the gh CLI; "
                "install gh or pass a full git URL."
            )
        argv = ["gh", "repo", "clone", git_url, str(target)]
        return [*argv, "--", "--branch", branch] if branch else argv
    branch_args = ["--branch", branch] if branch else []
    return ["git", "clone", *branch_args, "--", git_url, str(target)]


def _clone(git_url: str, target: Path, branch: str, timeout: float) -> None:
    argv = _clone_argv(git_url, target, branch)
    created_parent = not target.parent.exists()
    target.parent.mkdir(parents=True, exist_ok=True)
    existed = target.exists()
    try:
        result = _run(argv, timeout=timeout)
    except FileNotFoundError:
        raise CloneError(f"`{argv[0]}` is not installed or not on PATH.") from None
    except subprocess.TimeoutExpired:
        _cleanup(target, existed, created_parent)
        raise CloneError(f"Cloning {redact(git_url)} timed out after {timeout:g}s.") from None
    if result.returncode == 0:
        return
    _cleanup(target, existed, created_parent)
    output = redact((result.stderr or result.stdout or "").strip())
    detail = "\n".join(output.splitlines()[-6:]) or f"exit status {result.returncode}"
    if any(marker in output.lower() for marker in _AUTH_MARKERS):
        raise CloneAuthError(
            f"Could not clone {redact(git_url)}: authentication failed or the repository is "
            "not accessible with this machine's credentials. Pcode uses your existing git/gh "
            "setup and never stores credentials; sign in (for example `gh auth login`, an SSH "
            "key in your agent, or a git credential helper) and retry.\n"
            f"{argv[0]} said:\n{detail}"
        )
    raise CloneError(f"Could not clone {redact(git_url)}:\n{detail}")


def _cleanup(target: Path, existed: bool, created_parent: bool) -> None:
    """Remove what a failed clone left behind, but never a directory that was already there."""
    if existed:
        # An empty directory we cloned into: empty it again rather than delete it.
        if target.is_dir():
            for child in target.iterdir():
                if child.is_dir() and not child.is_symlink():
                    shutil.rmtree(child, ignore_errors=True)
                else:
                    child.unlink(missing_ok=True)
        return
    shutil.rmtree(target, ignore_errors=True)
    if created_parent:
        try:
            target.parent.rmdir()
        except OSError:
            pass


def create_project(
    *,
    git_url: str = "",
    branch: str = "",
    path: str = "",
    name: str = "",
    init_git: bool = True,
    projects_dir: str = DEFAULT_PROJECTS_DIR,
    forbidden: tuple[Path, ...] = (),
    timeout: float = CLONE_TIMEOUT_SECONDS,
) -> ProjectResult:
    """Clone `git_url` or create a new local directory, returning what happened.

    An existing target is reused, never overwritten: a non-empty directory must
    already be a clone of `git_url` when one is given. Targets equal to or under
    any `forbidden` directory are refused.
    """
    git_url = git_url.strip()
    branch = branch.strip()
    if branch and not git_url:
        raise ProjectError("branch only applies when cloning; pass git_url too.")
    if branch.startswith("-"):
        raise ProjectError(f"Invalid branch {branch!r}.")
    if git_url.startswith("-"):
        raise ProjectError(f"Invalid git_url {git_url!r}.")
    target, display = resolve_target(path, name, git_url, projects_dir)

    home = Path.home().resolve()
    resolved = target.resolve()
    if resolved in (Path("/"), home) or resolved in home.parents:
        raise ProjectError(f"Refusing to use {target} itself as a project directory.")
    for root in forbidden:
        root = root.resolve()
        if resolved == root or root in resolved.parents:
            raise ProjectError(f"Cannot create a project inside {root}.")

    if target.exists() and not target.is_dir():
        raise ProjectError(f"{target} exists and is not a directory.")
    nonempty = target.is_dir() and any(target.iterdir())

    if nonempty:
        if git_url:
            existing = _origin(target) if _is_git_repo(target) else ""
            if not existing:
                raise ProjectError(
                    f"{target} already exists and is not a git clone of {redact(git_url)}; "
                    "pass a different path or name."
                )
            if not _same_remote(existing, git_url):
                raise ProjectError(
                    f"{target} already exists as a clone of {redact(existing)}, "
                    f"not {redact(git_url)}; pass a different path or name."
                )
        return ProjectResult(display, str(target), already_existed=True)

    if git_url:
        _clone(git_url, target, branch, timeout)
        return ProjectResult(display, str(target), cloned=True, branch=branch)

    already_existed = target.is_dir()
    target.mkdir(parents=True, exist_ok=True)
    initialized = False
    if init_git and not _is_git_repo(target):
        try:
            result = _run(["git", "init", "-q", str(target)], timeout=30)
        except FileNotFoundError:
            raise ProjectError("`git` is not installed or not on PATH.") from None
        if result.returncode != 0:
            raise ProjectError(f"git init failed: {(result.stderr or result.stdout).strip()}")
        initialized = True
    return ProjectResult(
        display, str(target), git_initialized=initialized, already_existed=already_existed
    )
