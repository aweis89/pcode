"""Create or clone a project directory, for Conductor's `create_project` and Pcode.app.

Pcode never stores or manages git credentials here: clones run the machine's own
`git` (or `gh` for `owner/repo` shorthand) with prompts disabled, so whatever
credential helper, SSH agent, or `gh auth` login already works in a terminal is
what gets used, and a missing login fails fast with a clear error instead of
hanging on a password prompt nobody can answer.
"""

from __future__ import annotations

import json
import os
import re
import shutil
import signal
import subprocess
import sys
from dataclasses import asdict, dataclass
from pathlib import Path

from pcode.worktree import WORKTREES_DIR, can_branch, head_commit

DEFAULT_PROJECTS_DIR = "~/Projects"
CLONE_TIMEOUT_SECONDS = 300.0

# `owner/repo`: no scheme, host, or `user@host:` prefix, so it is a GitHub shorthand.
_GH_SHORTHAND = re.compile(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+")
# Up to the last `@` before the path, so `u:p@ss@host` hides all of `u:p@ss`.
_CREDENTIALS_IN_URL = re.compile(r"(://)[^/\s]*@")
_PASSWORD_IN_URL = re.compile(r"^[a-z][a-z0-9+.-]*://[^/@]*:[^/]*@", re.IGNORECASE)
# Network remotes only: no `ext::` (runs commands), `file://`, or bare local paths.
# A user's own `url.<base>.insteadOf` rewrites still apply when git fetches.
_GIT_URL = re.compile(r"(?:https://|ssh://|[\w.-]+@[\w.-]+:)[\w.@:/~%+-]+")
_GIT_REF = re.compile(r"\w[\w./+-]*")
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
# Never a project: system roots, plus (below) `~/Library` and dot-directories in home.
_SYSTEM_DIRS = tuple(Path(p) for p in ("/bin", "/etc", "/sbin", "/System", "/usr", "/Library"))

# What an otherwise empty project folder may hold.
_NOT_CONTENT = {".git", ".DS_Store", WORKTREES_DIR}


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
    ref: str = ""
    note: str = ""

    def as_dict(self) -> dict:
        data = asdict(self)
        if not self.note:
            del data["note"]
        return data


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


def _expand(raw: str) -> Path:
    try:
        return Path(raw).expanduser()
    except RuntimeError:  # `~someone` for a user that does not exist
        raise ProjectError(f"Cannot expand {raw!r}; pass an absolute path.") from None


def resolve_target(path: str, name: str, git_url: str, projects_dir: str) -> tuple[Path, str]:
    """Return `(target_directory, name)` for the request.

    `path` is the exact project directory; without it the project lands in
    `projects_dir/<name>`, where `name` defaults to the repository's name.
    """
    raw_path = path.strip()
    if raw_path:
        if not raw_path.startswith(("/", "~")):
            raise ProjectError(
                f"Relative project path {raw_path!r} is not supported; pass an absolute path."
            )
        target = _expand(raw_path)
        display = _check_name(name) if name.strip() else target.name
        return Path(os.path.abspath(target)), display
    if name.strip():
        display = _check_name(name)
    elif git_url:
        display = _check_name(repo_name(git_url))
    else:
        raise ProjectError("Provide a git_url, a name, or a path for the new project.")
    base = _expand(projects_dir or DEFAULT_PROJECTS_DIR)
    if not base.is_absolute():
        raise ProjectError(f"default_projects_dir must be an absolute path, not {projects_dir!r}.")
    return Path(os.path.abspath(base / display)), display


def _check_location(target: Path, forbidden: tuple[Path, ...]) -> None:
    resolved = target.resolve()
    home = Path.home().resolve()
    if resolved in (Path("/"), home) or resolved in home.parents:
        raise ProjectError(
            f"Refusing to use {target} (the home or root directory, or a parent of home) "
            "as a project; choose a dedicated directory."
        )
    if home in resolved.parents:
        top = resolved.relative_to(home).parts[0]
        if top.startswith(".") or top == "Library":
            raise ProjectError(f"Refusing to create a project under ~/{top}.")
    for root in (*_SYSTEM_DIRS, *forbidden):
        root = root.resolve()
        if resolved == root or root in resolved.parents:
            raise ProjectError(
                f"Cannot create a project inside {root} (a system or Pcode state directory)."
            )


# Git evaluates gitdir-based includes only after it initializes the destination.
# Resolve core.sshCommand there at SSH startup, not in Pcode's working tree.
# Git appends its arguments to this shell command. Keep them positional, and
# treat GIT_SSH as one executable path rather than a shell command.
_CLONE_SSH = r"""if cmd=$(git -C "$PCODE_CLONE_TARGET" config --get core.sshCommand); then
    exec sh -c "$cmd"' -o BatchMode=yes "$@"' ssh "$@"
fi
exec "${GIT_SSH:-ssh}" -o BatchMode=yes"""


def _git_env(clone_target: Path | None = None) -> dict[str, str]:
    # Never block on a credential prompt: fail and report instead.
    env = {
        **os.environ,
        "GIT_TERMINAL_PROMPT": "0",
        "GCM_INTERACTIVE": "never",
        "GH_PROMPT_DISABLED": "1",
    }
    env.setdefault("SSH_ASKPASS_REQUIRE", "never")
    # SSH can still prompt on /dev/tty for host keys. Preserve custom keys and options.
    command = env.get("GIT_SSH_COMMAND")
    if (
        not command
        and clone_target
        and (env.get("GIT_CONFIG_COUNT") or env.get("GIT_CONFIG_PARAMETERS"))
    ):
        # Git strips command-scope config before invoking SSH. Carry only the
        # SSH override, not unrelated config (which may contain credentials).
        result = subprocess.run(
            ["git", "config", "--show-scope", "--get", "core.sshCommand"],
            cwd="/",
            env=env,
            capture_output=True,
            text=True,
            timeout=5,
        )
        scope, _, value = result.stdout.rstrip("\n").partition("\t")
        if scope == "command":
            command = value
    if command:
        env["GIT_SSH_COMMAND"] = f"{command} -o BatchMode=yes"
    elif clone_target is not None:
        env["PCODE_CLONE_TARGET"] = str(clone_target)
        env["GIT_SSH_COMMAND"] = _CLONE_SSH
    else:
        env["GIT_SSH_COMMAND"] = "ssh -o BatchMode=yes"
    return env


def _run(
    argv: list[str], *, cwd: Path | None = None, timeout: float, clone_target: Path | None = None
) -> subprocess.CompletedProcess:
    # A new session has no controlling terminal, so ssh cannot open /dev/tty to ask
    # for a passphrase, and on timeout the whole group (git-remote-https, ssh,
    # index-pack, gh's git) can be killed rather than just the top process.
    process = subprocess.Popen(
        argv,
        cwd=cwd,
        env=_git_env(clone_target),
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        start_new_session=True,
    )
    try:
        stdout, stderr = process.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(process.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        process.communicate()
        raise
    return subprocess.CompletedProcess(argv, process.returncode, stdout, stderr)


def _is_git_repo(path: Path) -> bool:
    try:
        result = _run(["git", "-C", str(path), "rev-parse", "--show-toplevel"], timeout=15)
    except OSError, subprocess.TimeoutExpired:
        return False
    return result.returncode == 0 and Path(result.stdout.strip()).resolve() == path.resolve()


def _origin(path: Path) -> str:
    try:
        # The URL as configured, not `remote get-url`, which applies insteadOf rewrites.
        result = _run(["git", "-C", str(path), "config", "--get", "remote.origin.url"], timeout=15)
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
        requested = f"github.com/{requested}"
    return _remote_key(existing) == _remote_key(requested)


def _clone_argv(git_url: str, target: Path, ref: str, shallow: bool) -> list[str]:
    options = [*(["--branch", ref] if ref else []), *(["--depth", "1"] if shallow else [])]
    if is_gh_shorthand(git_url):
        if shutil.which("gh") is None:
            raise CloneError(
                f"{git_url!r} looks like GitHub `owner/repo` shorthand, which needs the gh CLI; "
                "install gh or pass a full git URL."
            )
        argv = ["gh", "repo", "clone", git_url, str(target)]
        return [*argv, "--", *options] if options else argv
    return [
        "git",
        "-c",
        "protocol.ext.allow=never",
        "clone",
        *options,
        "--",
        git_url,
        str(target),
    ]


def _topmost_missing(path: Path) -> Path | None:
    """The highest ancestor of `path` (or `path` itself) that does not exist yet."""
    missing = None
    for candidate in (path, *path.parents):
        if candidate.exists():
            break
        missing = candidate
    return missing


def _clone(
    git_url: str, target: Path, ref: str, shallow: bool, timeout: float, *, existed: bool
) -> None:
    argv = _clone_argv(git_url, target, ref, shallow)
    command = "gh repo clone" if argv[0] == "gh" else "git clone"
    created_root = _topmost_missing(target.parent)
    if not existed:
        # Claim the target before git runs so cleanup cannot delete a competing creator's work.
        try:
            target.mkdir(parents=True)
        except FileExistsError:
            raise ProjectError(f"{target} was just created by something else; retry.") from None
    try:
        result = _run(argv, timeout=timeout, clone_target=target)
    except FileNotFoundError:
        _cleanup(target, existed, created_root)
        raise CloneError(f"`{argv[0]}` is not installed or not on PATH.") from None
    except subprocess.TimeoutExpired:
        _cleanup(target, existed, created_root)
        raise CloneError(f"{command} of {redact(git_url)} timed out after {timeout:g}s.") from None
    if result.returncode == 0:
        return
    _cleanup(target, existed, created_root)
    output = redact((result.stderr or result.stdout or "").strip())
    detail = "\n".join(output.splitlines()[-6:]) or f"exit status {result.returncode}"
    if any(marker in output.lower() for marker in _AUTH_MARKERS):
        raise CloneAuthError(
            f"{command} failed for {redact(git_url)}: authentication failed or the repository is "
            "not accessible with this machine's credentials. Pcode uses your existing git/gh "
            "setup and never stores credentials; sign in (for example `gh auth login`, an SSH "
            "key in your agent, or a git credential helper) and retry.\n"
            f"{argv[0]} said:\n{detail}"
        )
    raise CloneError(f"{command} failed for {redact(git_url)}:\n{detail}")


def _cleanup(target: Path, existed: bool, created_root: Path | None) -> None:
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
    if created_root is None:
        return
    # Remove the now-empty parents this clone created, deepest first.
    for parent in target.parents:
        try:
            parent.rmdir()
        except OSError:
            return
        if parent == created_root:
            return


def _start_git(target: Path) -> str:
    """Give `target` a git repository with a commit, or a note on why it has no commit.

    Without a commit there is nothing to start a session's worktree from. It is
    pcode's own and empty, so the user's commit hooks and signing prompts are skipped.
    Files already there are the user's to commit: worktrees made from an empty
    commit would lack them.
    """
    if not _is_git_repo(target):
        try:
            result = _run(["git", "init", "-q", str(target)], timeout=30)
        except FileNotFoundError:
            raise ProjectError("`git` is not installed or not on PATH.") from None
        if result.returncode != 0:
            raise ProjectError(f"git init failed: {(result.stderr or result.stdout).strip()}")
    if head_commit(target) is not None:
        return ""
    # Staged files count even once deleted from disk: `git commit` would take them.
    staged = _run(["git", "-C", str(target), "ls-files", "--cached"], timeout=30).stdout.strip()
    if staged or any(child.name not in _NOT_CONTENT for child in target.iterdir()):
        return "Git is ready. New sessions can use worktrees once you commit the files here."
    reason = _first_commit(target)
    if not reason:
        return ""
    return (
        "The first commit failed, so sessions share the project folder until there is one: "
        f"{reason}"
    )


def _first_commit(target: Path) -> str:
    """Make an empty commit in `target` as its own direnv says who the author is; why not, or ""."""
    from pcode.remote import workspace_env

    env, problem = workspace_env(target)
    if problem:
        # The caller's environment can name another project's author.
        return problem
    commit = ["commit", "-q", "--allow-empty", "--no-verify", "--no-gpg-sign"]
    try:
        result = subprocess.run(
            ["git", "-C", str(target), *commit, "-m", "Initial commit"],
            env=env,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=30,
        )
    except (OSError, subprocess.TimeoutExpired) as error:
        return str(error)
    return (result.stderr or result.stdout).strip() if result.returncode else ""


def init_project(path: str) -> ProjectResult:
    """Set up `path` for sessions, creating the folder if needed; its files are left alone."""
    target, display = resolve_target(path, "", "", "")
    _check_location(target, ())
    if target.exists() and not target.is_dir():
        raise ProjectError(f"{target} exists and is not a directory.")
    already_existed = target.is_dir()
    target.mkdir(parents=True, exist_ok=True)
    if repository := _enclosing_repository(target):
        note = "" if can_branch(target) else f"{repository} has no commits yet; make one there."
    else:
        note = _start_git(target)
    return ProjectResult(
        display,
        str(target),
        git_initialized=repository is None,
        already_existed=already_existed,
        note=note,
    )


def _enclosing_repository(target: Path) -> Path | None:
    """The repository `target` is a subfolder of, which a nested `git init` would split.

    A home directory kept in git (dotfiles) doesn't own the projects under it.
    """
    result = _run(["git", "-C", str(target), "rev-parse", "--show-toplevel"], timeout=15)
    if result.returncode != 0:
        return None
    top = Path(result.stdout.strip()).resolve()
    return None if top in (target.resolve(), Path.home().resolve()) else top


def main(arguments: list[str]) -> int:
    """`pcode --project-init PATH`, which Pcode.app runs: one JSON line, or why it failed."""
    if len(arguments) != 1:
        print("usage: pcode --project-init PATH", file=sys.stderr)
        return 2
    try:
        result = init_project(arguments[0])
    except (ProjectError, OSError, subprocess.TimeoutExpired) as error:
        print(error, file=sys.stderr)
        return 1
    print(json.dumps(result.as_dict()))
    return 0


def create_project(
    *,
    git_url: str = "",
    ref: str = "",
    path: str = "",
    name: str = "",
    init_git: bool = True,
    shallow: bool = False,
    projects_dir: str = DEFAULT_PROJECTS_DIR,
    forbidden: tuple[Path, ...] = (),
    timeout: float = CLONE_TIMEOUT_SECONDS,
) -> ProjectResult:
    """Clone `git_url` or create a new local directory, returning what happened.

    An existing target is reused, never overwritten: a non-empty directory must
    already be a clone of `git_url` when one is given. Targets equal to or under
    any `forbidden` directory (or system and home dot-directories) are refused.
    """
    git_url = git_url.strip()
    ref = ref.strip()
    if ref and not git_url:
        raise ProjectError("ref only applies when cloning; pass git_url too.")
    if ref and not _GIT_REF.fullmatch(ref):
        raise ProjectError(f"Invalid git ref {ref!r}; pass a branch or tag name.")
    if _PASSWORD_IN_URL.match(git_url):
        raise ProjectError(
            "git_url must not embed a password or token (it would be saved in .git/config); "
            "pass the plain URL and rely on a credential helper, SSH key, or `gh auth login`."
        )
    if git_url and not (_GIT_URL.fullmatch(git_url) or is_gh_shorthand(git_url)):
        raise ProjectError(
            f"Invalid git_url {git_url!r}; use an https://, ssh://, or git@host:owner/repo "
            "URL, or GitHub owner/repo shorthand."
        )
    target, display = resolve_target(path, name, git_url, projects_dir)
    _check_location(target, forbidden)

    existed = target.exists()
    if existed and not target.is_dir():
        raise ProjectError(f"{target} exists and is not a directory.")
    nonempty = existed and any(target.iterdir())

    if nonempty:
        note = ""
        if git_url:
            existing = _origin(target) if _is_git_repo(target) else ""
            if not existing:
                raise ProjectError(
                    f"{target} is not empty and is not a git clone of {redact(git_url)}; "
                    "pass a different path or name."
                )
            if not _same_remote(existing, git_url):
                raise ProjectError(
                    f"{target} already exists as a clone of {redact(existing)}, "
                    f"not {redact(git_url)}; pass a different path or name."
                )
            if ref:
                note = f"Reused the existing clone; ref {ref!r} was not checked out."
        return ProjectResult(display, str(target), already_existed=True, note=note)

    if git_url:
        _clone(git_url, target, ref, shallow, timeout, existed=existed)
        return ProjectResult(display, str(target), cloned=True, ref=ref)

    already_existed = target.is_dir()
    target.mkdir(parents=True, exist_ok=True)
    initialized, note = False, ""
    if init_git and not _is_git_repo(target):
        note = _start_git(target)
        initialized = True
    return ProjectResult(
        display,
        str(target),
        git_initialized=initialized,
        already_existed=already_existed,
        note=note,
    )
