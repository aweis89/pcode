"""One write/read policy for the file tools and the model's shell commands.

The bundled `sandbox` extension enforces it twice: a tool hook refuses file-tool
writes (and reads of credential files) the policy rejects, and every `shell`
command's job supervisor runs under an OS sandbox generated from the same
policy (Seatbelt on macOS, bubblewrap on Linux), so the two cannot drift.

Writes are allowed under the write roots: the workspace, its repository's main
checkout (which holds every `.worktrees/` sibling), temp, cache and package
directories, entries in `sandbox.json`, and session grants from `/allow-writes`.
pcode's config directory, any `.pcode/` directory and any `.git/hooks/` stay
read-only even inside a root, because writing there would let the model
disable the extension or run code outside the sandbox later. Only a root
granted at or below one of those paths reopens it. Reads are open except a deny
list of credential files.
"""

from __future__ import annotations

import contextlib
import glob
import json
import os
import posixpath
import re
import shutil
import subprocess
import sys
import tempfile
from collections.abc import Iterable, Sequence
from dataclasses import dataclass, field
from pathlib import Path

from pcode.preferences import config_dir, load_preferences, update_preferences

# Process-wide so grants and the session toggle survive `/reload`, which
# re-imports the extension.
SESSION_GRANTS: list[Path] = []
SESSION_ENABLED: bool | None = None
# Set for a comparison session (`SessionInfo.comparison`): several models answer the
# same prompt in one checkout, so none of them may change it.
READ_ONLY = False
READ_ONLY_REASON = (
    "This session compares models, so it can't change files. "
    "To build on an answer, fork the session."
)
# The only tools a read-only session may call. A list of what is allowed, not of what
# isn't: many tools write from this process, where neither the file guard nor the OS
# sandbox sees them, and a new one must not slip through. Left out on purpose: MCP
# servers and unsandboxed commands (no write policy), other sessions (which can edit),
# and saved sessions (a sibling's answer to the same prompt would be the best match).
READ_ONLY_TOOLS = frozenset(
    {
        # Files. Writes are still checked by path, for scratch files in temp.
        *("read_file", "list_files", "grep", "write_file", "edit_file", "create_directory"),
        *("find_files", "search_files", "list_directory", "file_info"),
        *("read_tool_result", "grep_tool_result"),
        # Commands, inside the OS sandbox.
        *("shell", "list_jobs", "job_output", "wait_for_job", "stop_job"),
        *("start_command", "check_command", "stop_command"),
        # Research.
        *("web_search", "get_page", "web_fetch", "fetch_url", "run_code"),
        *("load_capability", "search_tools", "skill", "inventory_agent_context"),
        *("search_pcode_docs", "read_pcode_docs"),
        # The plan, workers (which run under the same policy) and the user.
        *("write_plan", "read_plan", "add_task", "add_subtask", "remove_task"),
        *("update_task_status", "update_task_statuses", "set_dependency", "get_available_tasks"),
        *(
            "delegate_task",
            "manage_worker",
            "review_worker",
            "ask_parent",
            "advisor",
            "exit_plan_mode",
        ),
        *("message_user", "ask_user", "notify_user", "request_secret", "compact_context"),
    }
)
_BASE_ROOTS_CACHE: dict[tuple[str, bool], list[Path]] = {}


def is_locked() -> bool:
    """True under a remote profile, where the sandbox may not be turned off."""
    from pcode import remote_profile

    return remote_profile.active() is not None


def set_read_only(read_only: bool) -> None:
    """Whether this process's session may change files at all."""
    global READ_ONLY
    READ_ONLY = bool(read_only)


def read_only_refusal(tool: str) -> str | None:
    """Why a read-only session may not call `tool`; None when it may."""
    if READ_ONLY and tool not in READ_ONLY_TOOLS:
        return f"`{tool}` isn't available here. {READ_ONLY_REASON}"
    return None


def shell_sandboxed(config: dict) -> bool:
    """Whether shell commands run under the OS sandbox; `shell_sandbox: false` opts out."""
    return READ_ONLY or is_locked() or config.get("shell_sandbox", True) is not False


def default_enabled(workspace: Path | None = None) -> bool:
    """Whether new sessions start sandboxed, from preferences (or legacy extensions_on)."""
    prefs = load_preferences(workspace=workspace)
    configured = prefs.get("sandbox")
    if configured == "on":
        return True
    if configured == "off":
        return False
    # Backwards compatibility for users who opted in via `/extensions on sandbox`.
    raw_on = prefs.get("extensions_on") or ""
    return "sandbox" in {entry.strip() for entry in str(raw_on).split(",") if entry.strip()}


def is_enabled() -> bool:
    """Whether the sandbox is active for this session right now."""
    global SESSION_ENABLED
    if is_locked() or READ_ONLY:
        return True
    if SESSION_ENABLED is None:
        # Freeze the session's initial mode once, so changing the default for
        # future sessions never flips an already-running session (and avoids
        # re-reading preferences.json on every frame or tool call).
        SESSION_ENABLED = default_enabled()
    return SESSION_ENABLED


def set_session_enabled(enabled: bool) -> bool:
    """Toggle the sandbox for this session without changing the saved default."""
    global SESSION_ENABLED
    if is_locked() and not enabled:
        raise PermissionError("Sandbox is locked on in a remote session.")
    if READ_ONLY and not enabled:
        raise PermissionError(READ_ONLY_REASON)
    SESSION_ENABLED = bool(enabled)
    return is_enabled()


def set_default_enabled(enabled: bool) -> None:
    """Persist the default sandbox mode for future sessions."""
    global SESSION_ENABLED
    if SESSION_ENABLED is None and not is_locked():
        # Preserve this session's current state before mutating the global default.
        SESSION_ENABLED = default_enabled()
    update_preferences({"sandbox": "on" if enabled else "off"})


def _cached_base_roots(workspace: Path, locked: bool) -> list[Path]:
    key = (str(workspace), locked)
    cached = _BASE_ROOTS_CACHE.get(key)
    if cached is None:
        cached = base_roots(workspace)
        _BASE_ROOTS_CACHE[key] = cached
    return cached


def project_key(workspace: Path) -> str:
    """Stable key for per-project sandbox grants (shared across all worktrees of a repo)."""
    from pcode.worktree import repo_scope

    return str(real(repo_scope(workspace)))


def project_grants(workspace: Path, config: dict | None = None) -> list[Path]:
    """Persistent write grants saved for `workspace`'s project in user `sandbox.json`."""
    data = load_config() if config is None else config
    projects = data.get("projects") or {}
    key = project_key(workspace)
    matched: list[Path] = []
    for raw_key, entries in projects.items():
        if str(real(raw_key)) == key:
            matched.extend(real(entry) for entry in (entries or []))
    return _unique(matched)


WRITE_TOOLS = frozenset({"write_file", "edit_file", "create_directory", "save_file"})
READ_TOOLS = frozenset({"read_file", "list_files", "grep", "upload_file"})


def current_policy(workspace: Path, *, base: Iterable[Path] | None = None) -> Policy:
    """Build the active policy for `workspace` from `sandbox.json` and current grants."""
    config = load_config()
    roots = _cached_base_roots(workspace, is_locked()) if base is None else base
    grants = [*project_grants(workspace, config=config), *SESSION_GRANTS]
    return Policy.build(roots, config=config, grants=grants)


def unsandboxed_mcp_note(servers: Sequence[str]) -> str:
    """One-line notice when enabled stdio MCP servers run outside the sandbox."""
    if not servers:
        return ""
    count = len(servers)
    verb = "server runs" if count == 1 else "servers run"
    return (
        f"Note: {count} stdio MCP {verb} outside the sandbox "
        f'({", ".join(servers)}); set "sandbox": true in mcp.json to confine.'
    )


def _unsandboxed_mcp_servers(mcp_state=None) -> list[str]:
    from pcode import remote_profile
    from pcode.mcp import unsandboxed_stdio_servers

    if mcp_state is None:
        profile = remote_profile.active()
        if profile is not None and not profile.mcp:
            return []
    return unsandboxed_stdio_servers(mcp_state)


def status_dict(workspace: Path, *, mcp_state=None) -> dict:
    """Serializable snapshot of the session's sandbox state for hosts and UI."""
    locked = is_locked()
    enabled = is_enabled()
    default_on = default_enabled()
    shell_backend = backend() or ""
    config_error = ""
    shell_sandbox = True
    writable: list[str] = []
    global_list: list[str] = []
    project_list: list[str] = []
    try:
        config = load_config()
        shell_sandbox = shell_sandboxed(config)
        global_list = [str(real(entry)) for entry in (config.get("write") or [])]
        p_grants = project_grants(workspace, config=config)
        project_list = [str(path) for path in p_grants]
        current = Policy.build(
            _cached_base_roots(workspace, locked),
            config=config,
            grants=[*p_grants, *SESSION_GRANTS],
        )
        writable = [str(root) for root in current.write]
    except (ValueError, subprocess.SubprocessError, OSError) as error:
        config_error = str(error)
    return {
        "enabled": enabled,
        "default_enabled": default_on,
        "locked": locked or READ_ONLY,
        "read_only": READ_ONLY,
        "backend": shell_backend,
        "shell_sandbox": shell_sandbox,
        "writable": writable,
        "session_grants": [str(path) for path in SESSION_GRANTS],
        "project_grants": project_list,
        "global_grants": global_list,
        "unsandboxed_mcp_servers": _unsandboxed_mcp_servers(mcp_state),
        "config_path": str(config_path()),
        "config_error": config_error,
    }


DEFAULT_DENY_READ = (
    "~/.ssh/id_*",
    "~/.aws",
    "~/.gnupg",
    "~/.netrc",
    "~/.config/gh/hosts.yml",
    "~/.docker/config.json",
    "~/.codex/auth.json",
    "~/.claude/.credentials.json",
    "~/.local/share/uv/credentials",
    "~/.local/state/pcode/sessions",
    "~/.local/state/pcode/tool-results",
    "~/.local/state/pcode/library.log*",
    "~/.local/state/pcode/resources.sqlite3*",
    "~/.local/state/pcode/conductor/coordination.sqlite3*",
    "~/.local/state/pcode/conductor/profiles/*/coordination.sqlite3*",
    "~/.local/state/pcode/jobs/*/registry*",
    "~/Library/WebKit",
    "~/Library/Cookies",
    "~/.git-credentials",
    "~/.kube/config",
    # Password managers: vault caches and CLI or desktop app state.
    "~/Library/Application Support/Bitwarden",
    "~/Library/Application Support/Bitwarden CLI",
    "~/Library/Containers/com.bitwarden.desktop",
    "~/Library/Group Containers/*.com.bitwarden.desktop",
    "~/.config/Bitwarden",
    "~/.config/Bitwarden CLI",
    "~/Library/Application Support/1Password",
    "~/Library/Containers/com.1password.1password",
    "~/Library/Group Containers/*.com.1password",
    "~/.config/op",
    # What Pcode's old built-in browser left behind (`dev/webkit-browser.md`): tabs,
    # history, bookmarks, extension storage (Bitwarden's vault view). Its website data lives
    # under ~/Library/WebKit, above.
    "~/Library/Application Support/com.pcode.terminal*/browser-*",
    "~/Library/Application Support/com.pcode.terminal*/bitwarden-*",
    # The user's own Chromium browsers: saved logins, cookies, autofill data and extension
    # storage (a password manager extension keeps its vault there).
    *(
        f"{root}/*/{name}"
        for root in (
            "~/Library/Application Support/Google/Chrome",
            "~/Library/Application Support/Chromium",
            "~/Library/Application Support/BraveSoftware/Brave-Browser",
            "~/Library/Application Support/Microsoft Edge",
            "~/Library/Application Support/Arc/User Data",
            "~/.config/google-chrome",
            "~/.config/chromium",
        )
        # `*` also covers SQLite's `-journal` siblings and `Login Data For Account`;
        # Chrome 96+ moved cookies under `Network/`.
        for name in (
            "Cookies*",
            "Network/Cookies*",
            "Login Data*",
            "Web Data*",
            "Local Extension Settings",
        )
    ),
)
# Reading or writing the clipboard. A password copied from a vault would otherwise be one
# `pbpaste` away from any shell command.
PASTEBOARD_SERVICES = ("com.apple.pasteboard.1",)
CACHE_DIRS = ("~/.cache", "~/Library/Caches", "~/.npm")
# Directory names that stay read-only wherever they appear: `.pcode` holds
# project extensions (one named `sandbox` would replace this one) and
# preferences; git hooks run later, outside any sandbox.
GUARDED = ((".pcode",), (".git", "hooks"))
_GUARDED_REGEXES = (r"/\.pcode(/|$)", r"/\.git/hooks(/|$)")
_DEVICE_WRITES = (
    '(literal "/dev/null")',
    '(literal "/dev/zero")',
    '(literal "/dev/dtracehelper")',
    # Opening a new pseudo-terminal writes /dev/ptmx; without it `script`,
    # `expect` and Python's `pty.openpty()` fail ("out of pty devices").
    '(literal "/dev/ptmx")',
    '(regex #"^/dev/tty")',
    '(regex #"^/dev/fd/")',
)
_GLOB = re.compile(r"[*?\[]")
_REGEX_SPECIAL = set(".^$+(){}|\\")


def config_path() -> Path:
    return config_dir() / "sandbox.json"


def load_config() -> dict:
    """`sandbox.json`, or {} when absent. A malformed file raises ValueError."""
    path = config_path()
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        return {}
    except (OSError, json.JSONDecodeError) as error:
        raise ValueError(f"{path}: {error}") from error
    if not isinstance(data, dict):
        raise ValueError(f"{path}: expected a JSON object")
    for field_name in ("write", "deny_read"):
        value = data.get(field_name)
        if value is not None and (
            not isinstance(value, list)
            or not all(isinstance(entry, str) and entry.strip() for entry in value)
        ):
            raise ValueError(f"{path}: '{field_name}' must be a list of non-empty strings")
    for flag in ("shell_sandbox", "allow_app_ui", "deny_keychain", "deny_clipboard"):
        value = data.get(flag)
        if value is not None and not isinstance(value, bool):
            raise ValueError(f"{path}: '{flag}' must be a boolean")
    projects = data.get("projects")
    if projects is not None:
        if not isinstance(projects, dict) or not all(
            isinstance(key, str)
            and key.strip()
            and isinstance(entries, list)
            and all(isinstance(entry, str) and entry.strip() for entry in entries)
            for key, entries in projects.items()
        ):
            raise ValueError(
                f"{path}: 'projects' must be a mapping of project paths to lists of paths"
            )
    return data


def _update_config(mutate) -> None:
    from filelock import FileLock

    target = config_path()
    target.parent.mkdir(parents=True, exist_ok=True)
    with FileLock(str(target) + ".lock", timeout=5):
        data = load_config()
        mutate(data)
        fd, temp_name = tempfile.mkstemp(dir=target.parent, prefix=".sandbox.", suffix=".tmp")
        try:
            os.fchmod(fd, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8") as handle:
                handle.write(json.dumps(data, indent=2) + "\n")
            os.replace(temp_name, target)
        except BaseException:
            with contextlib.suppress(OSError):
                os.unlink(temp_name)
            raise


def add_global_grant(path: Path) -> None:
    """Append `path` to `sandbox.json`'s write list, for every future session."""

    def _add(data: dict) -> None:
        write = [str(entry) for entry in (data.get("write") or [])]
        if str(path) not in write:
            write.append(str(path))
        data["write"] = write

    _update_config(_add)


def add_project_grant(workspace: Path, path: Path) -> None:
    """Append `path` to `sandbox.json`'s per-project write list for `workspace`'s repo."""
    key = project_key(workspace)

    def _add(data: dict) -> None:
        projects = {k: list(v) for k, v in (data.get("projects") or {}).items()}
        entries = [str(entry) for entry in projects.get(key, [])]
        if str(path) not in entries:
            entries.append(str(path))
        projects[key] = entries
        data["projects"] = projects

    _update_config(_add)


def real(path: str | Path, base: Path | None = None) -> Path:
    """Absolute, `~`-expanded, symlink-resolved; relative paths join `base`."""
    candidate = Path(path).expanduser()
    if not candidate.is_absolute() and base is not None:
        candidate = base / candidate
    return Path(os.path.realpath(candidate))


def tool_target(path: str, workspace: Path) -> Path:
    """Where a file tool's `path` leads, resolved the way Harness's file tools do.

    Harness joins and normalizes as text first (`Workspace.resolve`: `link/..`
    collapses before any symlink is followed, and `~` is not expanded), then
    follows symlinks. `real` follows `link` before applying `..`, which can name
    a different file than the tool touches.
    """
    joined = posixpath.normpath(posixpath.join(str(workspace), path))
    return Path(os.path.realpath(joined))


def within(path: Path, root: Path) -> bool:
    return path == root or path.is_relative_to(root)


def base_roots(workspace: Path) -> list[Path]:
    """The roots every session starts with. Computed once: it shells out to git.

    Under a remote profile the main checkout is not one: its `.git/config`
    would let the model choose code that git runs outside the sandbox (in the
    host, the listener, and the owner's next git command). Only what a
    commit in the session's own worktree needs is writable (`remote_git`).
    """
    from pcode import remote_profile
    from pcode.worktree import repo_scope

    workspace = real(workspace)
    if remote_profile.active() is not None:
        roots = [workspace, *remote_git(workspace)[0]]
    else:
        roots = [workspace, real(repo_scope(workspace))]
    return _unique([*roots, *scratch_roots()])


def scratch_roots() -> list[Path]:
    """Temp, cache and package directories: writable whatever the project."""
    roots = []
    temp = real(tempfile.gettempdir())
    roots += [temp, real("/tmp"), real("/var/tmp")]
    # macOS keeps a per-user cache dir (`.../C`) beside `$TMPDIR` (`.../T`).
    if temp.parent.is_relative_to("/private/var/folders"):
        roots.append(temp.parent)
    roots += [real(entry) for entry in CACHE_DIRS]
    roots += package_stores()
    return _unique(roots)


def remote_git(workspace: Path) -> tuple[list[Path], list[Path]]:
    """(writable, protected) git paths for a remote session's worktree.

    Writable: the object store, the worktree's own admin directory, and its
    branch's ref and reflog (with their lock files). Protected: what tells
    git where the repository is (the worktree's `.git` file, `commondir`,
    `gitdir`) and the per-worktree config, which could name commands to run.
    """
    from pcode.worktree import describe

    tree = describe(workspace)
    if tree is None:
        return [], []

    def git_path(*args: str) -> Path:
        result = subprocess.run(
            ["git", "-C", str(tree.path), "rev-parse", "--path-format=absolute", *args],
            capture_output=True,
            text=True,
            check=True,
        )
        return real(result.stdout.strip())

    common, admin = git_path("--git-common-dir"), git_path("--git-dir")
    writable = [common / "objects", admin]
    if tree.branch and not tree.branch.startswith("("):
        for base in (common / "refs" / "heads", common / "logs" / "refs" / "heads"):
            ref = base / tree.branch
            writable += [ref, ref.with_name(ref.name + ".lock")]
    protected = [
        real(tree.path) / ".git",
        admin / "commondir",
        admin / "gitdir",
        admin / "config.worktree",
    ]
    return writable, protected


def profile_protected(base: Iterable[Path]) -> list[Path]:
    """The git paths a remote session may not write, for the worktree among `base`."""
    for root in base:
        if (root / ".git").exists():
            return remote_git(root)[1]
    return []


def package_stores() -> list[Path]:
    """Go's and Cargo's download stores, where builds fetch dependencies.

    Directories of executables on PATH (`~/go/bin`, `~/.cargo/bin`,
    `~/.local/bin`, the Homebrew prefix) and uv's data dir (pcode's own tool
    venv, managed Pythons) stay out: code planted there runs later outside
    the sandbox.
    """
    gopath = Path(_env_dir("GOPATH", "~/go"))
    cargo = Path(_env_dir("CARGO_HOME", "~/.cargo"))
    stores = [
        _env_dir("GOMODCACHE", str(gopath / "pkg" / "mod")),
        gopath / "pkg" / "sumdb",
        cargo / "registry",
        cargo / "git",
    ]
    return [real(store) for store in stores]


def _env_dir(name: str, default: str) -> str:
    """An env var naming a directory (the first, for a list like GOPATH).

    Ignored unless absolute, as Go does: a relative path would resolve
    against pcode's directory rather than the tool's.
    """
    value = os.path.expanduser(os.environ.get(name, "").split(os.pathsep)[0])
    return value if os.path.isabs(value) else default


def glob_regex(pattern: str) -> str:
    """A path glob as an anchored regex matching it and anything beneath it.

    `*` and `?` stay within one path component. The same text is valid in
    Python and in Seatbelt's `(regex #"...")`.
    """
    out = []
    for char in pattern:
        if char == "*":
            out.append("[^/]*")
        elif char == "?":
            out.append("[^/]")
        elif char in _REGEX_SPECIAL:
            out.append("\\" + char)
        else:
            out.append(char)
    return "^" + "".join(out) + "(/|$)"


def _expand_pattern(pattern: str) -> str:
    """`~` expanded and the literal directory part symlink-resolved."""
    pattern = os.path.expanduser(pattern)
    match = _GLOB.search(pattern)
    if match is None:
        return str(real(pattern))
    head, _, tail = pattern[: match.start()].rpartition("/")
    return str(real(head or "/")).rstrip("/") + "/" + tail + pattern[match.start() :]


def _state_pcode_dirs() -> list[Path]:
    """Both active (`XDG_STATE_HOME`) and default `~/.local/state` `pcode` dirs."""
    active = Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local" / "state").expanduser()
    default = Path.home() / ".local" / "state"
    return _unique([real(active / "pcode"), real(default / "pcode")])


def _private_metadata_paths(base: Sequence[Path]) -> tuple[list[str], list[str]]:
    """Pcode state metadata that sandboxed commands must not read or tamper with.

    Covers both active (`XDG_STATE_HOME`) and default `~/.local/state/pcode`
    locations, plus ephemeral job directories (`pcode-job-*`) under temp roots.
    When Conductor itself runs with its state directory as its workspace, keep
    that directory usable as cwd while still protecting the coordination
    databases and session pointers inside it.
    """
    real_base = [real(root) for root in base]
    read_deny: list[str] = []
    write_deny: list[str] = []
    for state in _state_pcode_dirs():
        conductor = state / "conductor"
        conductor_workspace = any(within(root, conductor) for root in real_base)
        resources_db = f"{state}/resources.sqlite3*"
        coord_dbs = (
            f"{conductor}/coordination.sqlite3*",
            f"{conductor}/profiles/*/coordination.sqlite3*",
        )
        # The live browser's saved logins, and the signed-in profiles running on copies.
        # Then what the old built-in browser left: assistant conversations and saved steps.
        browsers = [
            str(state / "live-browser"),
            str(state / "live-browser-logins"),
            str(state / "browser-assistant"),
            f"{state}/browser-workflows.*",
        ]
        read_deny.extend([resources_db, f"{state}/jobs/*/registry*", *browsers])
        write_deny.extend([resources_db, str(state / "jobs"), *browsers])
        if conductor_workspace:
            pointers = (
                f"{conductor}/current-session.json",
                f"{conductor}/profiles/*/current-session.json",
            )
            read_deny.extend([*coord_dbs, *pointers])
            write_deny.extend([*coord_dbs, *pointers])
        else:
            read_deny.append(str(conductor))
            write_deny.append(str(conductor))
    for temp_dir in _unique([real(tempfile.gettempdir()), real("/tmp"), real("/var/tmp")]):
        write_deny.append(f"{temp_dir}/pcode-job-*")
    return read_deny, write_deny


@dataclass
class Policy:
    write: list[Path]
    protected: list[Path]
    deny_read: list[str]
    # Mach services a sandboxed command may not look up (macOS only).
    deny_services: list[str] = field(default_factory=list)
    # Directories (or single socket paths) whose Unix sockets a sandboxed
    # command may not connect to: session hosts take commands (shell mode among
    # them) over theirs. Linux hides directories only; the files are macOS's.
    deny_connect: list[Path] = field(default_factory=list)
    # Glob patterns (expanded like `deny_read`) that stay read-only even under
    # a writable root (private SQLite state and job directories). A non-resource
    # job's own `extra_write` directory reopens only that specific path.
    deny_write: list[str] = field(default_factory=list)

    @classmethod
    def build(
        cls,
        base: Iterable[Path],
        config: dict | None = None,
        grants: Iterable[Path] = (),
    ) -> Policy:
        from pcode import codex_login, remote_profile
        from pcode.app_ui import ghostty_socket_paths
        from pcode.app_ui import socket_paths as app_sockets
        from pcode.host_protocol import host_dir
        from pcode.library_log import library_log_path
        from pcode.mcp import credentials_path as mcp_credentials_path
        from pcode.sessions import session_root
        from pcode.tool_output_limits import tool_results_path

        config = load_config() if config is None else config
        base_list = list(base)
        private_read, private_write = _private_metadata_paths(base_list)
        home = config_dir()
        write = [*base_list, *(real(entry) for entry in (config.get("write") or [])), *grants]
        read_only: list[Path] = []
        if READ_ONLY:
            # Protected as well as left out: a checkout can sit inside a scratch directory.
            scratch = scratch_roots()
            read_only = [root for root in write if root not in scratch]
            write = scratch
        deny = config.get("deny_read")
        if deny is None:
            deny = [
                *DEFAULT_DENY_READ,
                str(home / "credentials.json"),
                str(home / "mcp-credentials.json"),
                # A profile's own file normally lives under `profiles`, but
                # the variable can point anywhere.
                str(mcp_credentials_path()),
                str(home / "profiles"),
                str(home / "accounts"),
                str(home / "codex-credentials.json"),  # legacy login
                str(home / "chatgpt-host.json"),
                str(home / "chatgpt-credentials.json"),
                str(home / "chatgpt-credentials.registration.json"),
                str(codex_login.credentials_path()),
                str(codex_login.credentials_path().with_suffix(".registration.json")),
                str(session_root()),
                str(tool_results_path()),
                f"{library_log_path()}*",
                *private_read,
            ]
        else:
            deny = list(deny)
        default_hosts = Path.home() / ".local" / "state" / "pcode" / "hosts"
        host_dirs = (str(host_dir()), str(default_hosts))
        # Session host sockets (both active `host_dir()` and the default path, in
        # case `PCODE_HOST_DIR` or `XDG_STATE_HOME` is overridden) and Ghostty's
        # debug socket are blocked in every sandbox (local and remote): connecting
        # to either escapes confinement.
        deny.extend(host_dirs)
        sockets: list[Path] = [real(path) for path in (*host_dirs, *ghostty_socket_paths())]
        services: list[str] = []
        protected = [real(home), *read_only]
        profile = remote_profile.active()
        # Pcode.app's socket, with Full Control, types into unsandboxed terminals:
        # blocked by default, with a local-only opt-in for dogfooding `pcode app-ui`.
        allow_app_ui = profile is None and config.get("allow_app_ui") is True
        if not allow_app_ui:
            sockets.extend(real(path) for path in app_sockets())
        # Keychain is always blocked in remote profiles, and opt-in locally so
        # git HTTPS (`osxkeychain`) and Keychain-backed `gh` keep working.
        if profile is not None or config.get("deny_keychain") is True:
            deny.append("~/Library/Keychains")
            services.extend(remote_profile.KEYCHAIN_SERVICES)
        # The clipboard: closed by default (a password copied from a vault is otherwise
        # one `pbpaste` away), always closed to remote profiles. `false` reopens it locally
        # for agents that need `pbcopy`.
        if profile is not None or config.get("deny_clipboard") is not False:
            services.extend(PASTEBOARD_SERVICES)
        # A remote host's additions apply whatever sandbox.json says.
        if profile is not None:
            deny.extend(
                [
                    *profile.deny_read,
                    str(home / "profiles"),
                    str(home / "accounts"),
                    *private_read,
                ]
            )
            sockets.extend(real(path) for path in profile.deny_read)
            protected += profile_protected(base_list)
        return cls(
            write=_unique(write),
            protected=_unique(protected),
            deny_read=list(dict.fromkeys(_expand_pattern(str(entry)) for entry in deny)),
            deny_services=list(dict.fromkeys(services)),
            deny_connect=_unique(sockets),
            deny_write=list(dict.fromkeys(_expand_pattern(str(entry)) for entry in private_write)),
        )

    # -- decisions -----------------------------------------------------------

    def guards(self, path: Path) -> list[Path]:
        """The read-only zones `path` falls in."""
        found = [zone for zone in self.protected if within(path, zone)]
        parts = path.parts
        for names in GUARDED:
            for index in range(len(parts) - len(names) + 1):
                if parts[index : index + len(names)] == names:
                    found.append(Path(*parts[: index + len(names)]))
        return found

    def _write_denied(self, path: Path) -> bool:
        text = str(path)
        return any(re.match(glob_regex(pattern), text) for pattern in self.deny_write)

    def can_write(self, path: Path) -> bool:
        roots = [root for root in self.write if within(path, root)]
        if not roots or self._write_denied(path):
            return False
        # A guarded zone is writable only through a root granted inside it.
        return all(any(within(root, zone) for root in roots) for zone in self.guards(path))

    def can_read(self, path: Path) -> bool:
        text = str(path)
        return not any(re.match(glob_regex(pattern), text) for pattern in self.deny_read)

    def explain(self) -> str:
        roots = ", ".join(str(root) for root in self.write)
        return f"Writable: {roots}."

    # -- OS sandboxes --------------------------------------------------------

    def seatbelt_profile(self, extra_write: Sequence[Path] = ()) -> str:
        extra = [real(path) for path in extra_write]
        roots = [*self.write, *extra]
        reopened = _unique(
            root
            for root in roots
            if self.guards(root) or (root in extra and self._write_denied(root))
        )
        lines = [
            "(version 1)",
            "(allow default)",
            "(deny file-write*)",
            _rule("allow file-write*", [*map(_filter, roots), *_DEVICE_WRITES]),
            _rule(
                "deny file-write*",
                [
                    *(f"(subpath {_quote(zone)})" for zone in self.protected),
                    *(f'(regex #"{regex}")' for regex in _GUARDED_REGEXES),
                    *(f'(regex #"{glob_regex(pattern)}")' for pattern in self.deny_write),
                ],
            ),
        ]
        if reopened:
            lines.append(_rule("allow file-write*", [_filter(root) for root in reopened]))
        if self.deny_read:
            lines.append(
                _rule(
                    "deny file-read*",
                    [f'(regex #"{glob_regex(pattern)}")' for pattern in self.deny_read],
                )
            )
        if self.deny_connect:
            lines.append(
                _rule(
                    "deny network-outbound",
                    [
                        f"(remote unix-socket (subpath {_quote(path)}))"
                        for path in self.deny_connect
                    ],
                )
            )
        if self.deny_services:
            lines.append(
                _rule(
                    "deny mach-lookup",
                    [f"(global-name {_quote(name)})" for name in self.deny_services],
                )
            )
        return "\n".join(lines)

    def bwrap_args(self, extra_write: Sequence[Path] = ()) -> list[str]:
        """Linux equivalent. Guarded names are only protected where they exist now."""
        extra = [real(path) for path in extra_write]
        roots = [path for path in (*self.write, *extra) if path.exists()]
        args = ["--ro-bind", "/", "/", "--dev-bind", "/dev", "/dev", "--proc", "/proc"]
        for root in roots:
            args += ["--bind", str(root), str(root)]
        zones = [zone for zone in self.protected if zone.exists()]
        for root in roots:
            if root.is_dir():
                zones += [zone for names in GUARDED if (zone := root.joinpath(*names)).exists()]
        for pattern in self.deny_write:
            zones += [Path(match) for match in sorted(glob.glob(pattern))]
        for zone in _unique(zones):
            args += ["--ro-bind", str(zone), str(zone)]
        for root in roots:
            if self.guards(root) or (root in extra and self._write_denied(root)):
                args += ["--bind", str(root), str(root)]
        # A tmpfs over a socket directory hides its sockets, so none can be reached;
        # an existing socket file is masked with /dev/null.
        hidden: set[str] = set()
        hidden_dirs: list[Path] = []
        for path in self.deny_connect:
            text = str(path)
            if text in hidden:
                continue
            if path.is_dir():
                args += ["--tmpfs", text]
                hidden.add(text)
                hidden_dirs.append(path)
            elif path.exists():
                args += ["--ro-bind", "/dev/null", text]
                hidden.add(text)
        matches = _unique(
            Path(match) for pattern in self.deny_read for match in sorted(glob.glob(pattern))
        )
        # Mask directories before files beneath them so a tmpfs hides the whole
        # tree without redundant child bind mounts underneath.
        for path in sorted(matches, key=lambda p: (not p.is_dir(), len(p.parts), str(p))):
            text = str(path)
            if text in hidden or any(within(path, masked) for masked in hidden_dirs):
                continue
            if path.is_dir():
                args += ["--tmpfs", text]
                hidden_dirs.append(path)
            else:
                args += ["--ro-bind", "/dev/null", text]
            hidden.add(text)
        return args


def backend() -> str | None:
    """Which OS sandbox this machine offers, or None."""
    if sys.platform == "darwin" and shutil.which("sandbox-exec"):
        return "seatbelt"
    if sys.platform.startswith("linux") and _bwrap():
        return "bwrap"
    return None


def _bwrap() -> str | None:
    """The distribution's bwrap first: Ubuntu 24.04+ lets only `/usr/bin/bwrap`
    create namespaces, and a Homebrew copy earlier on PATH would shadow it."""
    if os.access("/usr/bin/bwrap", os.X_OK):
        return "/usr/bin/bwrap"
    return shutil.which("bwrap")


def command_prefix(policy: Policy, job_directory: Path | None = None) -> list[str]:
    """The argv that runs a job supervisor (or sandboxed subprocess) inside the sandbox.

    When `job_directory` is given, it is writable so the supervisor can publish
    output and status; nothing else beyond the policy is.
    """
    extra = () if job_directory is None else (job_directory,)
    kind = backend()
    if kind == "seatbelt":
        return [
            shutil.which("sandbox-exec") or "sandbox-exec",
            "-p",
            policy.seatbelt_profile(extra),
        ]
    if kind == "bwrap":
        return [_bwrap() or "bwrap", *policy.bwrap_args(extra)]
    raise RuntimeError("No OS sandbox is available (sandbox-exec on macOS, bwrap on Linux).")


def _filter(path: Path) -> str:
    kind = "literal" if path.is_file() else "subpath"
    return f"({kind} {_quote(path)})"


def _quote(path: Path | str) -> str:
    return '"' + str(path).replace("\\", "\\\\").replace('"', '\\"') + '"'


def _rule(head: str, filters: list[str]) -> str:
    return f"({head} " + " ".join(filters) + ")"


def _unique(paths: Iterable[Path]) -> list[Path]:
    return list(dict.fromkeys(paths))
