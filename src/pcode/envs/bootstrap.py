"""Getting a session host running in any environment, and a terminal onto it.

Everything here uses only `EnvironmentProvider.run`/`command`, so it is the
same for every kind:

1. `ensure_pcode`: the same pcode this terminal runs, installed there from
   this checkout's source with `uv sync --frozen` (the lock file pins every
   dependency). Installs are keyed by a digest of the source, so a terminal
   and its host always speak one protocol, and an unchanged checkout installs
   once.
2. `push_workspace`: the repository as a git checkout there, plus this
   checkout's uncommitted and untracked files. A push never overwrites work
   done there: it refuses when that checkout has uncommitted changes or
   commits this one lacks (`pull_workspace` brings those back as
   `refs/remotes/pcode-env/NAME/*`).
3. `push_auth`: the model logins the session needs (`pcode.envs.auth`).
4. `spawn_host`: `pcode --host --spawn-only` there.
5. `open_channel`: `pcode env-agent bridge` over the transport, whose stdin
   and stdout are the terminal's connection to the host.
"""

from __future__ import annotations

import hashlib
import io
import tarfile
import tempfile
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path

from pcode.envs.agent import ROOT
from pcode.envs.base import EnvError, EnvironmentProvider, EnvRefused, run_local

Progress = Callable[[str], None]

# Files of a pcode checkout an install needs (the sdist's list, docs as text).
_SOURCE_FILES = ("pyproject.toml", "uv.lock", "README.md", "LICENSE")
_SOURCE_TREES = (("src", None), ("docs", ".md"))

# Run with the source archive on stdin: unpack, sync, mark done. Built in place
# (a virtualenv cannot be moved), so the marker says it finished.
INSTALL_SCRIPT = r"""
set -e
target="$1"; version="$2"; extras="$3"
export PATH="$HOME/.local/bin:$PATH"
# One install at a time per source: a second attach waits, then finds it done.
# mkdir is the lock (flock is not everywhere); a lock older than 30 minutes is
# left by an install that died.
mkdir -p "$(dirname "$target")"
chmod 700 "${target%%/*}"  # Its sources, checkouts and logins are this user's alone.
lock="$PWD/$target.lock"  # Absolute: the build below changes directory.
until mkdir "$lock" 2>/dev/null; do
  if [ -n "$(find "$lock" -maxdepth 0 -mmin +30 2>/dev/null)" ]; then rmdir "$lock"; fi
  sleep 2
done
trap 'rmdir "$lock" 2>/dev/null || true' EXIT
if [ -e "$target/.installed" ]; then cat >/dev/null; exit 0; fi
if ! command -v uv >/dev/null 2>&1; then
  curl -LsSf https://astral.sh/uv/install.sh | env UV_NO_MODIFY_PATH=1 sh >&2
fi
rm -rf "$target"
mkdir -p "$target"
tar -xzf - -C "$target"
cd "$target"
set --
for extra in $(printf '%s' "$extras" | tr ',' ' '); do set -- "$@" --extra "$extra"; done
# The oldest Python pcode supports, not the checkout's default: every dependency has
# a wheel for it, and a bare machine has no compiler to build the ones that don't.
SETUPTOOLS_SCM_PRETEND_VERSION_FOR_PCODE="$version" \
  uv sync --python 3.14 --frozen --no-dev "$@" >&2
touch .installed
"""


# The environment checkout's uncommitted diff, as a hash, against the one the
# last push left there.
_DIFF_HASH = 'git -C "$1" diff --binary HEAD | git hash-object --stdin'
_RECORD_PUSHED = f'{_DIFF_HASH} > "$1/.git/pcode-env-pushed"'
_SAME_AS_PUSHED = f'test "$({_DIFF_HASH})" = "$(cat "$1/.git/pcode-env-pushed" 2>/dev/null)"'
# The untracked files a push wrote there, `HASH PATH` per line, so the next
# push can tell them from files made or edited there.
_UNTRACKED_MANIFEST = ".git/pcode-env-untracked"
_RECORD_UNTRACKED = (
    'cd "$1" && list="$(mktemp)" && cat > "$list" && '
    f'git hash-object --stdin-paths < "$list" | paste -d " " - "$list" > {_UNTRACKED_MANIFEST}; '
    'rc=$?; rm -f "$list"; exit $rc'
)
# Reads `HASH PATH` lines for the files about to be written; prints each one
# that exists there with other content than both that and what the last push wrote.
_UNTRACKED_CONFLICTS = (
    r"""
cd "$1" || exit 0
while IFS= read -r line; do
  want=${line%% *}; path=${line#* }
  [ -f "$path" ] || continue
  have=$(git hash-object -- "$path")
  [ "$have" = "$want" ] && continue
  grep -qxF "$have $path" """
    + _UNTRACKED_MANIFEST
    + r""" 2>/dev/null && continue
  printf '%s
' "$path"
done
"""
)


@dataclass
class RemoteHost:
    """A session host started in an environment, as `--spawn-only` reported it."""

    id: str
    socket: str
    log: str
    pid: int
    existing: bool


# 1. pcode


def source_root() -> Path:
    """This pcode's checkout, which is what gets installed remotely."""
    import pcode

    root = Path(pcode.__file__).resolve().parents[2]
    if not (root / "pyproject.toml").is_file() or not (root / "uv.lock").is_file():
        raise EnvError(
            "Installing pcode in an environment needs pcode run from a source checkout. "
            "Otherwise install it there yourself and set pcode_command=/path/to/pcode."
        )
    return root


def source_files(root: Path) -> list[tuple[str, Path]]:
    files = [(name, root / name) for name in _SOURCE_FILES if (root / name).is_file()]
    for tree, suffix in _SOURCE_TREES:
        for path in sorted((root / tree).rglob("*")):
            relative = path.relative_to(root)
            if (
                not path.is_file()
                or "__pycache__" in relative.parts
                or path.suffix == ".pyc"
                or "assets" in relative.parts
                or (suffix and path.suffix != suffix)
            ):
                continue
            files.append((relative.as_posix(), path))
    return files


def source_archive(root: Path, extras: list[str]) -> tuple[str, bytes]:
    """The install's digest, and a reproducible gzipped tar of its files."""
    digest = hashlib.sha256(",".join(sorted(extras)).encode())
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode="w:gz", compresslevel=6) as archive:
        for name, path in source_files(root):
            data = path.read_bytes()
            digest.update(name.encode() + b"\0" + hashlib.sha256(data).digest())
            info = tarfile.TarInfo(name)
            info.size = len(data)
            info.mode = 0o644
            archive.addfile(info, io.BytesIO(data))
    return digest.hexdigest()[:16], buffer.getvalue()


def local_version() -> str:
    from importlib.metadata import PackageNotFoundError, version

    try:
        return version("pcode")
    except PackageNotFoundError:
        return "0.0.0"


async def ensure_pcode(env: EnvironmentProvider, progress: Progress = print) -> list[str]:
    """The argv that runs this terminal's pcode in `env`, installing it there if needed."""
    if command := env.setting("pcode_command"):
        return list(command)
    extras = list(env.setting("extras") or [])
    digest, archive = source_archive(source_root(), extras)
    target = f"{ROOT}/pcode/{digest}"
    check = await env.run(["test", "-e", f"{target}/.installed"], check=False, timeout=120)
    if check.returncode != 0:
        progress(f"Installing pcode {local_version()} in {env.name} (first time for this source)…")
        await env.run(
            ["sh", "-c", INSTALL_SCRIPT, "sh", target, local_version(), ",".join(extras)],
            input=archive,
            timeout=1800,
        )
    return [f"{target}/.venv/bin/pcode"]


# 2. The workspace


async def _git(directory: Path, *args: str, input: bytes | None = None, check: bool = True):
    return await run_local(["git", "-C", str(directory), *args], input=input, check=check)


async def _git_text(directory: Path, *args: str) -> str:
    return (await _git(directory, *args)).stdout.decode().strip()


async def repository(workspace: Path) -> Path:
    result = await _git(workspace, "rev-parse", "--show-toplevel", check=False)
    if result.returncode != 0:
        raise EnvError(f"{workspace} is not in a git repository; environments work on one.")
    return Path(result.stdout.decode().strip())


def remote_workspace(local_root: Path) -> str:
    """Where a repository lives in an environment: by name, told apart by its local path."""
    tag = hashlib.sha256(str(local_root).encode()).hexdigest()[:6]
    name = "".join(c if c.isalnum() or c in "-_." else "-" for c in local_root.name)
    return f"{ROOT}/workspaces/{name}-{tag}"


async def push_workspace(
    env: EnvironmentProvider, workspace: Path, *, force: bool = False, progress: Progress = print
) -> str:
    """Bring the environment's checkout of `workspace`'s repository up to this one."""
    local = await repository(workspace)
    remote = remote_workspace(local)
    head = await _git_text(local, "rev-parse", "HEAD")
    branch = await _git_text(local, "rev-parse", "--abbrev-ref", "HEAD")
    if branch == "HEAD":
        branch = "pcode-env"
    known = await env.run(
        ["git", "-C", remote, "for-each-ref", "--format=%(objectname)", "refs/remotes/local"],
        check=False,
    )
    exists = known.returncode == 0
    if exists and not force:
        await _refuse_to_clobber(env, local, remote, branch, await _untracked(local))
    progress(f"Pushing {local.name} ({branch} at {head[:8]}) to {env.name}…")
    # Only what the environment lacks: commits it has from earlier pushes are excluded.
    exclusions = []
    for sha in dict.fromkeys(known.stdout.decode().split()) if exists else ():
        if (await _git(local, "cat-file", "-e", f"{sha}^{{commit}}", check=False)).returncode == 0:
            exclusions.append(f"^{sha}")
    bundle = await _bundle(local, ["HEAD"], exclusions)
    bundle_path = f"{remote}.bundle"
    if not exists:
        await env.run(
            ["sh", "-c", 'mkdir -p "$1" && chmod 700 "${1%%/*}" && git init -q "$1"', "sh", remote]
        )
    if bundle:
        await env.run(["sh", "-c", 'cat > "$1"', "sh", bundle_path], input=bundle)
        await env.run(
            [
                "sh",
                "-c",
                'git -C "$1" fetch -q "$PWD/$2" HEAD; rc=$?; rm -f "$2"; exit $rc',
                "sh",
                remote,
                bundle_path,
            ],
            timeout=600,
        )
    # What was pushed, so later pushes send less and know what came from here.
    await env.run(["git", "-C", remote, "update-ref", f"refs/remotes/local/{branch}", head])
    await env.run(["git", "-C", remote, "checkout", "-q", "-f", "-B", branch, head])
    await _overlay_changes(env, local, remote)
    await _copy_git_identity(env, local, remote)
    return remote


async def _untracked(local: Path) -> list[str]:
    listed = (await _git(local, "ls-files", "-o", "--exclude-standard", "-z")).stdout
    names = [name for name in listed.decode().split("\0") if name]
    # Plain files only, and no names a line-based manifest would split.
    return [
        name
        for name in names
        if "\n" not in name and (local / name).is_file() and not (local / name).is_symlink()
    ]


async def _refuse_to_clobber(
    env: EnvironmentProvider, local: Path, remote: str, branch: str, untracked: list[str]
) -> None:
    """Stop a push that would lose work done in the environment.

    Untracked files there (a session's worktrees, build output) are left alone
    and do not block; uncommitted edits to tracked files do, and so do commits
    on HEAD or on the pushed branch that this checkout's HEAD does not contain.
    """
    dirty = await env.run(
        ["git", "-C", remote, "status", "--porcelain", "--untracked-files=no"], check=False
    )
    ours = await env.run(["sh", "-c", _SAME_AS_PUSHED, "sh", remote], check=False)
    if dirty.stdout.strip() and ours.returncode != 0:
        raise EnvError(
            f"The checkout in {env.name} has uncommitted changes (`pcode env ssh {env.name}` "
            f"to look; --force overwrites them)."
        )
    for ref in ("HEAD", f"refs/heads/{branch}"):
        found = await env.run(
            ["git", "-C", remote, "rev-parse", "-q", "--verify", f"{ref}^{{commit}}"], check=False
        )
        sha = found.stdout.decode().strip()
        if not sha:
            continue
        # Pulled and merged here, or pushed from here earlier: nothing is lost.
        merged = await _git(local, "merge-base", "--is-ancestor", sha, "HEAD", check=False)
        if merged.returncode != 0:
            raise EnvError(
                f"The checkout in {env.name} has commits this one lacks ({ref}); "
                f"`pcode env pull {env.name}` first (--force overwrites them)."
            )
    if untracked:
        hashes = await _git(
            local, "hash-object", "--stdin-paths", input="\n".join(untracked).encode()
        )
        lines = [
            f"{sha} {name}"
            for sha, name in zip(hashes.stdout.decode().split(), untracked, strict=True)
        ]
        found = await env.run(
            ["sh", "-c", _UNTRACKED_CONFLICTS, "sh", remote],
            input=("\n".join(lines) + "\n").encode(),
            check=False,
        )
        conflicts = [name for name in found.stdout.decode().split("\n") if name]
        if conflicts:
            raise EnvError(
                f"Pushing would overwrite files changed in {env.name}: "
                f"{', '.join(conflicts[:5])} (--force overwrites them)."
            )


async def _bundle(local: Path, refs: list[str], exclusions: list[str]) -> bytes:
    with tempfile.TemporaryDirectory() as directory:
        path = Path(directory) / "push.bundle"
        result = await _git(local, "bundle", "create", str(path), *refs, *exclusions, check=False)
        if result.returncode != 0:
            if b"empty bundle" in result.stderr:
                return b""  # The environment has every commit already.
            raise EnvError(f"git bundle failed: {result.stderr.decode(errors='replace').strip()}")
        return path.read_bytes()


async def _overlay_changes(env: EnvironmentProvider, local: Path, remote: str) -> None:
    """This checkout's uncommitted edits and untracked files, on top of its HEAD."""
    diff = (await _git(local, "diff", "--binary", "HEAD")).stdout
    if diff.strip():
        await env.run(["git", "-C", remote, "apply", "--whitespace=nowarn", "-"], input=diff)
    # Remembered, so the next push tells these edits from ones made there.
    await env.run(["sh", "-c", _RECORD_PUSHED, "sh", remote])
    untracked = await _untracked(local)
    if not untracked:
        await env.run(["rm", "-f", f"{remote}/{_UNTRACKED_MANIFEST}"])
        return
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode="w:gz") as archive:
        for name in untracked:
            archive.add(local / name, arcname=name)
    await env.run(["tar", "-xzf", "-", "-C", remote], input=buffer.getvalue())
    names = ("\n".join(untracked) + "\n").encode()
    await env.run(["sh", "-c", _RECORD_UNTRACKED, "sh", remote], input=names)


async def _copy_git_identity(env: EnvironmentProvider, local: Path, remote: str) -> None:
    for key in ("user.name", "user.email"):
        value = (await _git(local, "config", key, check=False)).stdout.decode().strip()
        if value:
            await env.run(["git", "-C", remote, "config", key, value])
    origin = (await _git(local, "remote", "get-url", "origin", check=False)).stdout.decode().strip()
    origin = _without_credentials(origin)
    if origin:
        await env.run(
            [
                "sh",
                "-c",
                'git -C "$1" remote set-url origin "$2" 2>/dev/null || '
                'git -C "$1" remote add origin "$2"',
                "sh",
                remote,
                origin,
            ]
        )


def _without_credentials(url: str) -> str:
    """`https://user:token@host/x` as `https://host/x`: a token stays on this machine."""
    from urllib.parse import urlsplit, urlunsplit

    parts = urlsplit(url)
    if parts.scheme in ("http", "https") and "@" in parts.netloc:
        return urlunsplit(parts._replace(netloc=parts.netloc.rsplit("@", 1)[1]))
    return url


async def pull_workspace(
    env: EnvironmentProvider, workspace: Path, progress: Progress = print
) -> list[str]:
    """Fetch the branches made or moved in the environment as `refs/remotes/pcode-env/NAME/*`."""
    local = await repository(workspace)
    remote = remote_workspace(local)
    dirty = await env.run(["git", "-C", remote, "status", "--porcelain"], check=False)
    if dirty.returncode != 0:
        raise EnvError(f"{env.name} has no checkout of {local.name}; push or attach first.")
    if dirty.stdout.strip():
        progress(f"Note: the checkout in {env.name} has uncommitted changes; they stay there.")
    created = await env.run(
        [
            "sh",
            "-c",
            'cd "$1" && git bundle create - --branches --not --remotes=local',
            "sh",
            remote,
        ],
        check=False,
    )
    if created.returncode != 0:
        error = created.stderr.decode(errors="replace").strip()
        if "empty bundle" in error:
            return []
        raise EnvError(f"Reading branches in {env.name} failed: {error[-1000:]}")
    if not created.stdout:
        return []
    prefix = f"refs/remotes/pcode-env/{env.name}"
    with tempfile.TemporaryDirectory() as directory:
        path = Path(directory) / "pull.bundle"
        path.write_bytes(created.stdout)
        await _git(local, "fetch", "-q", str(path), f"+refs/heads/*:{prefix}/*")
        heads = await _git_text(local, "bundle", "list-heads", str(path))
    return [
        f"pcode-env/{env.name}/{line.split()[-1].removeprefix('refs/heads/')}"
        for line in heads.splitlines()
        if line.strip()
    ]


# 3. Logins


async def push_auth(env: EnvironmentProvider, pcode: list[str], bundle) -> None:
    import json

    if not bundle.env and not bundle.files:
        return
    payload = json.dumps(bundle.payload()).encode()
    await env.run([*pcode, "env-agent", "install-auth"], input=payload)


# 4. The host


async def spawn_host(
    env: EnvironmentProvider,
    pcode: list[str],
    workspace: str,
    *,
    model: str | None = None,
    resume: str | None = None,
    trust: bool = False,
    worktree: bool | None = None,
) -> RemoteHost:
    import json

    args = [f"--spawn-only={'trust' if trust else 'skip'}", "-C", workspace]
    if model:
        args += ["-m", model]
    if resume:
        args += ["--continue", resume]
    if worktree is True:
        args.append("--worktree")
    elif worktree is False:
        args.append("--no-worktree")
    result = await env.run([*pcode, "env-agent", "spawn", *args], check=False, timeout=300)
    lines = [line for line in result.stdout.decode(errors="replace").splitlines() if line.strip()]
    try:
        reply = json.loads(lines[-1])
    except IndexError, ValueError:
        detail = result.stderr.decode(errors="replace").strip()[-2000:]
        raise EnvError(f"Starting the session host in {env.name} failed: {detail}") from None
    if "error" in reply:
        raise EnvRefused(f"Starting the session host in {env.name} failed: {reply['error']}")
    if "trust" in reply:
        raise EnvError("The repository's launch-time code needs trust first.")
    return RemoteHost(
        id=str(reply["id"]),
        socket=str(reply["socket"]),
        log=str(reply.get("log") or ""),
        pid=int(reply.get("pid") or 0),
        existing=bool(reply.get("existing")),
    )


async def reopen_host(
    env: EnvironmentProvider, pcode: list[str], host: RemoteHost, workspace: str, session: str
) -> RemoteHost:
    """The host that has `session` now, started again if it stopped; `host` before a prompt."""
    if session:
        return await spawn_host(env, pcode, workspace, resume=session)
    if "/" in host.socket:
        listening = await env.run(["test", "-S", host.socket], check=False, timeout=60)
        if listening.returncode == 1:
            raise EnvRefused(f"The session in {env.name} ended; nothing had been sent to it yet.")
    return host


async def start_idle_watch(
    env: EnvironmentProvider, pcode: list[str], progress: Progress = print
) -> None:
    minutes = env.config.get("idle_stop_minutes", _default(env, "idle_stop_minutes"))
    if not (env.capabilities.idle_stop and minutes):
        return
    result = await env.run([*pcode, "env-agent", "ensure-idle-watch", str(minutes)], check=False)
    if result.returncode == 3:
        progress(
            f"Warning: {env.name} cannot stop itself when idle: its user has no passwordless "
            "sudo (on GCE, grant roles/compute.osAdminLogin). Stop it with "
            f"`pcode env stop {env.name}`."
        )
    elif result.returncode != 0:
        progress(f"Warning: the idle stop did not start in {env.name}.")


def _default(env: EnvironmentProvider, key: str):
    try:
        return env.setting(key)
    except KeyError:
        return 0


# 5. The channel


def log_path(env: EnvironmentProvider) -> Path:
    from pcode.jobs import _state_home

    directory = _state_home() / "pcode" / "env-logs"
    directory.mkdir(parents=True, exist_ok=True, mode=0o700)
    return directory / f"{env.name}.log"


async def open_channel(env: EnvironmentProvider, pcode: list[str], host: str):
    """The terminal's connection to host `host` (a socket path or host id) in `env`."""
    import asyncio

    from pcode.host_protocol import LINE_LIMIT

    await env.connect()
    log = open(log_path(env), "ab")  # noqa: SIM115 - the transport's stderr, for its lifetime.
    try:
        process = await asyncio.create_subprocess_exec(
            *env.command([*pcode, "env-agent", "bridge", host]),
            stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE,
            stderr=log,
            limit=LINE_LIMIT,
            start_new_session=True,
        )
    finally:
        log.close()
    return process.stdout, process.stdin, process
