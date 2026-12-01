"""Persistent folder trust store and metadata-only asset discovery.

Untrusted Folder Mode runs workspaces at Pydantic AI `authority='none'` so
repository instruction files, skills, and project extensions are not elevated
into operator-trusted instructions until the user explicitly trusts the folder.

Trust decisions live in the user's config directory (`~/.config/pcode/trust.json`,
honoring `PCODE_CONFIG_DIR` and `XDG_CONFIG_HOME`) — never inside a repository.
"""

from __future__ import annotations

import json
import os
import subprocess
from dataclasses import dataclass
from pathlib import Path
from typing import Literal

from filelock import FileLock

from pcode.preferences import SETTINGS, config_dir, preferences_path, write_json

Authority = Literal["operator", "user", "none"]

# Mirrors `pcode.repo_context.INSTRUCTION_FILENAMES` and `pcode.skills.ASSET_ROOTS`
# without importing Harness on the startup path.
INSTRUCTION_FILENAMES = ("CLAUDE.md", "AGENTS.md", "CLAUDE.local.md", "AGENTS.local.md")
ASSET_ROOTS = (".claude", ".agents", ".codex", ".grok")
EXTENSIONS_DIR = Path(".pcode") / "extensions"

_ASK_GIT = object()
_GIT_LOCATION_ENV = ("GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_CEILING_DIRECTORIES")

# Session-only decisions for non-persistable scopes ($HOME and /). Never written
# to `trust.json` and never inherited by subdirectories.
_session_decisions: dict[Path, bool] = {}

# Stat-keyed cache of `trust.json` so footer redraws cost a single `stat()`.
_store_cache: tuple[tuple[Path, int, int, int], dict[Path, bool]] | None = None

# Stat-keyed cache of the user's `folder_trust` setting (`"on"`, `"off"`, or None).
_pref_cache: tuple[tuple[Path, int, int, int], str | None] | None = None

# Cache of resolved `TrustScope` keyed by `(resolved_path, home_env, git_env)` so
# toolbar redraws never re-walk parents or spawn `git rev-parse` every frame.
_scope_cache: dict[tuple[Path, str | None, tuple[str | None, ...]], TrustScope] = {}
_MAX_SCOPE_CACHE = 256


@dataclass(frozen=True)
class TrustScope:
    """The directory a trust decision is keyed on."""

    path: Path
    is_git_repo: bool
    persistable: bool


@dataclass(frozen=True)
class TrustStatus:
    """Resolved trust state for a workspace."""

    scope: TrustScope
    decision: bool | None
    matched_path: Path | None
    session_only: bool
    trusted: bool
    enforced: bool

    @property
    def authority(self) -> Authority:
        return "operator" if self.trusted else "none"


@dataclass(frozen=True)
class DiscoveredAssets:
    """Metadata-only summary of trust-relevant assets in a folder."""

    instruction_files: tuple[str, ...] = ()
    skill_folders: tuple[str, ...] = ()
    extensions: tuple[str, ...] = ()

    @property
    def empty(self) -> bool:
        return not (self.instruction_files or self.skill_folders or self.extensions)


def trust_path() -> Path:
    """User-level trust store path, never inside any repository."""
    return config_dir() / "trust.json"


def clear_session_trust() -> None:
    """Clear in-memory session-only trust decisions and all trust caches."""
    global _pref_cache, _store_cache
    _session_decisions.clear()
    _store_cache = None
    _pref_cache = None
    _scope_cache.clear()


def is_non_persistable(path: Path) -> bool:
    """True for `$HOME` and filesystem root (`/`), which are never persisted or inherited."""
    resolved = path.resolve()
    try:
        home = Path.home().resolve()
    except RuntimeError:
        home = None
    return resolved == Path(resolved.anchor) or (home is not None and resolved == home)


def _read_git_main_root(path: Path) -> Path | None | object:
    """Fast filesystem lookup for plain `.git` dirs and linked worktrees.

    Returns the main repository root, `None` when clearly outside any git repo,
    or `_ASK_GIT` for layouts that need `git rev-parse` (submodules, separate
    git dirs, bare repos, filesystem boundaries, or `GIT_*` env overrides).
    """
    if any(name in os.environ for name in _GIT_LOCATION_ENV):
        return _ASK_GIT
    try:
        device = path.stat().st_dev
    except OSError:
        return None
    if not path.is_dir():
        return None
    for directory in (path, *path.parents):
        dot_git = directory / ".git"
        try:
            if directory.stat().st_dev != device:
                return _ASK_GIT
            if (directory / "HEAD").is_file() and (directory / "objects").is_dir():
                return _ASK_GIT
            if dot_git.is_dir():
                return directory.resolve()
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
                # repo cannot spoof a `.git` file pointing at a trusted repo.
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
                return common.parent.resolve()
        except OSError:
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


def _git_main_root(path: Path) -> Path | None:
    """Resolve the main repository root via `git rev-parse --git-common-dir`."""
    try:
        result = subprocess.run(
            ["git", "-C", str(path), "rev-parse", "--git-common-dir", "--show-toplevel"],
            capture_output=True,
            text=True,
            check=False,
            timeout=2,
        )
    except OSError, subprocess.TimeoutExpired:
        return None
    if result.returncode != 0:
        return None
    lines = [line.strip() for line in result.stdout.splitlines() if line.strip()]
    if len(lines) < 2:
        return None
    common = (path / lines[0]).resolve()
    toplevel = (path / lines[1]).resolve()
    if common.name == ".git" and common.is_dir():
        main_root = common.parent.resolve()
        if toplevel == main_root or _is_registered_worktree(main_root, toplevel):
            return main_root
    return toplevel


def resolve_scope(path: Path) -> TrustScope:
    """Resolve the trust scope for `path`.

    Inside a Git repo, resolves to the main repository root via git common dir
    so all subfolders and linked worktrees share one decision (while nested git
    repos keep their own scope). Outside a Git repo, resolves to the folder
    itself.
    """
    resolved = path.resolve()
    cache_key = (
        resolved,
        os.environ.get("HOME"),
        tuple(os.environ.get(name) for name in _GIT_LOCATION_ENV),
    )
    if (cached := _scope_cache.get(cache_key)) is not None:
        return cached
    found = _read_git_main_root(resolved)
    if found is _ASK_GIT:
        found = _git_main_root(resolved)
    if isinstance(found, Path):
        scope_path = found.resolve()
        scope = TrustScope(
            path=scope_path,
            is_git_repo=True,
            persistable=not is_non_persistable(scope_path),
        )
    else:
        scope = TrustScope(
            path=resolved,
            is_git_repo=False,
            persistable=not is_non_persistable(resolved),
        )
    if len(_scope_cache) >= _MAX_SCOPE_CACHE:
        _scope_cache.clear()
    _scope_cache[cache_key] = scope
    return scope


def _normalize_entry_key(raw: str) -> Path | None:
    try:
        return Path(raw).expanduser().resolve()
    except OSError:
        return None


def load_trust_store() -> dict[Path, bool]:
    """Read persisted folder decisions from `trust.json`, ignoring non-persistable keys."""
    global _store_cache
    path = trust_path()
    try:
        info = path.stat()
    except OSError:
        _store_cache = None
        return {}
    key = (path, info.st_ino, info.st_mtime_ns, info.st_size)
    cached = _store_cache
    if cached is not None and cached[0] == key:
        return dict(cached[1])
    try:
        raw = json.loads(path.read_text())
    except OSError, ValueError:
        return {}
    if not isinstance(raw, dict):
        return {}
    decisions: dict[Path, bool] = {}
    for entry, value in raw.items():
        if not isinstance(entry, str) or not isinstance(value, bool):
            continue
        resolved = _normalize_entry_key(entry)
        if resolved is None or is_non_persistable(resolved):
            continue
        decisions[resolved] = value
    _store_cache = (key, decisions)
    return dict(decisions)


def folder_trust_enforced() -> bool:
    """Whether undecided folders default to untrusted (`folder_trust=on`).

    Stat-caches the user's `preferences.json` (`folder_trust` is user-only) so
    toolbar redraws cost a single `stat()` instead of re-parsing JSON every frame.
    """
    global _pref_cache
    path = preferences_path()
    try:
        info = path.stat()
    except OSError:
        _pref_cache = None
        return SETTINGS["folder_trust"].default == "on"
    key = (path, info.st_ino, info.st_mtime_ns, info.st_size)
    cached = _pref_cache
    if cached is not None and cached[0] == key:
        value = cached[1]
    else:
        try:
            raw = json.loads(path.read_text())
        except OSError, ValueError:
            raw = {}
        raw_value = raw.get("folder_trust") if isinstance(raw, dict) else None
        value = raw_value if raw_value in SETTINGS["folder_trust"].choices else None
        _pref_cache = (key, value)
    return (value if value is not None else SETTINGS["folder_trust"].default) == "on"


def trust_status(workspace: Path) -> TrustStatus:
    """Resolve the current trust status for `workspace`."""
    scope = resolve_scope(workspace)
    enforced = folder_trust_enforced()

    if not scope.persistable:
        decision = _session_decisions.get(scope.path)
        trusted = decision if decision is not None else (not enforced)
        return TrustStatus(
            scope=scope,
            decision=decision,
            matched_path=scope.path if decision is not None else None,
            session_only=decision is not None,
            trusted=trusted,
            enforced=enforced,
        )

    store = load_trust_store()
    decision: bool | None = None
    matched: Path | None = None

    if scope.is_git_repo:
        if scope.path in store:
            decision = store[scope.path]
            matched = scope.path
    else:
        for candidate in (scope.path, *scope.path.parents):
            if is_non_persistable(candidate):
                break
            if candidate in store:
                decision = store[candidate]
                matched = candidate
                break

    trusted = decision if decision is not None else (not enforced)
    return TrustStatus(
        scope=scope,
        decision=decision,
        matched_path=matched,
        session_only=False,
        trusted=trusted,
        enforced=enforced,
    )


def is_folder_trusted(workspace: Path) -> bool:
    """Whether `workspace` currently runs with trusted (`operator`) authority."""
    return trust_status(workspace).trusted


def workspace_authority(workspace: Path) -> Authority:
    """Workspace authority for `LocalWorkspace`: `'operator'` if trusted, else `'none'`."""
    return trust_status(workspace).authority


def set_trust(workspace: Path, trusted: bool) -> TrustStatus:
    """Record a trust decision for `workspace`'s scope and return the new status.

    Decisions for `$HOME` and `/` are session-only and never written to disk.
    """
    global _pref_cache, _store_cache
    _scope_cache.clear()
    _pref_cache = None
    scope = resolve_scope(workspace)
    if not scope.persistable:
        _session_decisions[scope.path] = bool(trusted)
        return trust_status(workspace)

    _session_decisions.pop(scope.path, None)
    path = trust_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    with FileLock(str(path) + ".lock", timeout=5):
        try:
            raw = json.loads(path.read_text())
        except OSError, ValueError:
            raw = {}
        data = (
            {k: v for k, v in raw.items() if isinstance(k, str) and isinstance(v, bool)}
            if isinstance(raw, dict)
            else {}
        )
        data[str(scope.path)] = bool(trusted)
        write_json(path, data)
    _store_cache = None
    return trust_status(workspace)


def _metadata_repo_chain(workspace: Path) -> list[Path]:
    """Directories from the git worktree root (if any) down to `workspace`, metadata-only."""
    chain: list[Path] = []
    for directory in (workspace, *workspace.parents):
        chain.append(directory)
        try:
            if (directory / ".git").exists():
                return list(reversed(chain))
        except OSError:
            break
    return [workspace]


def _relative_label(path: Path, base: Path) -> str:
    if path.is_relative_to(base):
        return path.relative_to(base).as_posix()
    if base.is_relative_to(path.parent):
        depth = len(base.relative_to(path.parent).parts)
        return "../" * depth + path.name
    return path.as_posix()


def discover_assets(workspace: Path) -> DiscoveredAssets:
    """Locate instruction files, skill folders, and `.pcode/extensions` without reading contents."""
    root = workspace.resolve()
    instruction_files: list[str] = []
    for directory in _metadata_repo_chain(root):
        for filename in INSTRUCTION_FILENAMES:
            candidate = directory / filename
            try:
                if candidate.is_file():
                    instruction_files.append(_relative_label(candidate, root))
            except OSError:
                continue

    skill_folders_set: set[str] = set()
    for asset_root in ASSET_ROOTS:
        skills_dir = root / asset_root / "skills"
        try:
            if not skills_dir.is_dir():
                continue
            for skill_file in sorted(skills_dir.glob("**/SKILL.md")):
                if skill_file.is_file():
                    skill_folders_set.add(skill_file.parent.relative_to(root).as_posix())
        except OSError:
            continue

    extensions: list[str] = []
    ext_dir = root / EXTENSIONS_DIR
    try:
        if ext_dir.is_dir():
            for entry in sorted(ext_dir.iterdir()):
                if entry.name.startswith(("_", ".")):
                    continue
                extensions.append(entry.relative_to(root).as_posix())
    except OSError:
        pass

    return DiscoveredAssets(
        instruction_files=tuple(instruction_files),
        skill_folders=tuple(sorted(skill_folders_set)),
        extensions=tuple(extensions),
    )
