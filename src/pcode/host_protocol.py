"""Wire format and rendezvous for session hosts.

A session host is a headless pcode process that owns one conversation: the
agent, its tools, and the journal. Terminals attach to it over a Unix socket,
send prompts, and render the same `pcode.runtime` events a local turn yields.
Closing a terminal only detaches it; the host keeps working.

Messages are one JSON object per line. Every running host leaves
`<id>.sock` and `<id>.json` in `host_dir()`; the JSON is what `/attach` lists
without connecting to anything. A host that stopped itself for being idle with
a turn nobody has seen leaves its entry in `stopped/<session id>.json`, so
`/attach` still lists the session and resumes it.
"""

import asyncio
import contextlib
import json
import os
import re
import stat
import time
from dataclasses import asdict, dataclass, field, fields
from pathlib import Path
from uuid import uuid4

from pcode.runtime import (
    CacheBust,
    ChildPlan,
    ChildText,
    CommandOutput,
    EditCompleted,
    EditPreview,
    JobFinished,
    Message,
    PlanPreview,
    PlanUpdated,
    RunStatus,
    RunWarning,
    TextDelta,
    Thinking,
    ThinkingDelta,
    ToolStarted,
    ToolSummary,
    WorkerStatus,
)

# Bumped on any incompatible message change. An editable install lets a host
# outlive the code that started it, so a mismatch is refused, not guessed at.
PROTOCOL = 2

# asyncio's default line limit is 64 KiB, and one tool result or an attach
# snapshot of a long conversation is far larger than that.
LINE_LIMIT = 256 * 1024 * 1024

# macOS caps a Unix socket path (sun_path) at 104 bytes including the NUL.
SOCKET_PATH_MAX = 103

EVENT_TYPES = {
    cls.__name__: cls
    for cls in (
        Message,
        ToolStarted,
        ToolSummary,
        JobFinished,
        TextDelta,
        ThinkingDelta,
        Thinking,
        RunStatus,
        CacheBust,
        RunWarning,
        PlanUpdated,
        PlanPreview,
        ChildPlan,
        ChildText,
        WorkerStatus,
        CommandOutput,
        EditCompleted,
        EditPreview,
    )
}


def encode_event(event) -> dict:
    name = type(event).__name__
    if name not in EVENT_TYPES:
        raise TypeError(f"{name} is not a pcode runtime event")
    # Nested, not spread beside "kind" the way the journal writes events:
    # EditPreview has a `kind` field of its own that would overwrite it.
    return {"kind": name, "fields": asdict(event)}


def decode_event(data: dict):
    cls = EVENT_TYPES[data["kind"]]
    values = data["fields"]
    # Fields a newer host added are dropped rather than rejected.
    return cls(**{f.name: values[f.name] for f in fields(cls) if f.name in values})


def dumps(message: dict) -> bytes:
    return (json.dumps(message, ensure_ascii=False) + "\n").encode("utf-8")


async def read_message(reader: asyncio.StreamReader) -> dict | None:
    """The next message, or None once the peer has gone."""
    try:
        line = await reader.readline()
    except ConnectionError, asyncio.IncompleteReadError:
        return None
    if not line:
        return None
    try:
        message = json.loads(line)
    except ValueError:
        if line.endswith(b"\n"):
            raise
        return None  # Cut off part way: the peer went while sending it.
    if not isinstance(message, dict):
        raise ValueError("Session host message is not an object.")
    return message


def host_dir() -> Path:
    if value := os.environ.get("PCODE_HOST_DIR"):
        return Path(value).expanduser()
    state = Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local" / "state")
    return state / "pcode" / "hosts"


HOST_LOG_KEEP_SECONDS = 7 * 24 * 3600
_PRUNE_EVERY_SECONDS = 3600
_HOST_LOG_NAME = re.compile(r"[0-9a-f]{8}\.log")


def host_log_path(identity: str, directory: Path | None = None) -> Path:
    """Where a host's stdout and stderr go: `logs/`, not beside the status files.

    Pcode.app lists the host directory on every status write, so a log per host
    ever started made each listing scale with history instead of live hosts.
    """
    return (directory or host_dir()) / "logs" / f"{identity}.log"


def legacy_host_log_path(identity: str, directory: Path | None = None) -> Path:
    """Where hosts started by older code still write their log."""
    return (directory or host_dir()) / f"{identity}.log"


def prune_host_logs(directory: Path | None = None, *, now: float | None = None) -> None:
    """Move logs left beside the status files into `logs/`, and drop old ones.

    Runs at most hourly (a marker file's mtime). A log whose host still has a
    status file is kept whatever its age.
    """
    directory = directory or host_dir()
    logs = directory / "logs"
    now = time.time() if now is None else now
    marker = logs / ".pruned"
    try:
        if now - marker.stat().st_mtime < _PRUNE_EVERY_SECONDS:
            return
    except OSError:
        pass
    try:
        logs.mkdir(mode=0o700, parents=True, exist_ok=True)
        marker.touch()
        os.utime(marker, (now, now))
    except OSError:
        return
    with contextlib.suppress(OSError):
        for entry in os.scandir(directory):
            if not _HOST_LOG_NAME.fullmatch(entry.name) or not entry.is_file(follow_symlinks=False):
                continue
            # A running host's entry names this path; it moves once the host is gone.
            if (directory / f"{entry.name[:-4]}.json").exists():
                continue
            with contextlib.suppress(OSError):
                os.replace(entry.path, logs / entry.name)
    with contextlib.suppress(OSError):
        for entry in os.scandir(logs):
            if not _HOST_LOG_NAME.fullmatch(entry.name):
                continue
            with contextlib.suppress(OSError):
                if now - entry.stat(follow_symlinks=False).st_mtime < HOST_LOG_KEEP_SECONDS:
                    continue
                if (directory / f"{entry.name[:-4]}.json").exists():
                    continue
                os.unlink(entry.path)


# What `restart` answers for a host with no saved conversation for a successor to resume.
NOTHING_TO_RESUME = "it has no saved conversation to resume"


def new_host_id() -> str:
    return uuid4().hex[:8]


def socket_path(identity: str, directory: Path | None = None) -> Path:
    path = (directory or host_dir()) / f"{identity}.sock"
    if len(os.fsencode(path)) > SOCKET_PATH_MAX:
        raise OSError(
            f"Socket path {path} is longer than a Unix socket allows; "
            "set PCODE_HOST_DIR to a shorter directory."
        )
    return path


@dataclass
class HostEntry:
    """What a running host says about itself, read without connecting to it."""

    id: str
    pid: int
    model: str
    workspace: str
    protocol: int = PROTOCOL
    session_id: str = ""
    # The session it was copied from (`/fork`), so /attach nests it there.
    forked_from: str = ""
    # "starting", "idle", or "working"; "stopped" for one `list_stopped` remembers.
    state: str = "starting"
    # The first prompt names the conversation; the last one says what it is doing.
    title: str = ""
    last_prompt: str = ""
    started: float = field(default_factory=time.time)
    updated: float = field(default_factory=time.time)
    log: str = ""
    # Finished turns, so a watcher polling every few seconds cannot miss a
    # short one; and how the last of them ended.
    turns: int = 0
    outcome: str = ""
    # Terminals showing it now, and whether a turn finished with none watching.
    attached: int = 0
    unseen: bool = False
    # Parked waiting on user input (approval, secret prompt, picker, browser handoff).
    waiting_for_user: bool = False
    # Commands of this session still running, which can outlast its turn: an idle
    # host with one is waiting on it, not finished.
    running_commands: int = 0
    # When the running turn last showed anything new, once it has been silent for
    # a while (`pcode.quiet_watch`); 0 while updates arrive and between turns.
    quiet_since: float = 0.0
    # What keeps it running with no terminal attached ("" for nothing), so a
    # host that should have stopped itself says why it has not.
    held: str = ""
    # `code_fingerprint()` when the host started, to spot hosts on older code.
    code: str = ""
    # The interpreter it runs on, so a drawer in the terminal app can start
    # `pcode.btw_tail` on the same pcode (`pcode.drawer`).
    python: str = ""
    # The host's current `show_thinking` mode ("off", "activity-panel", "scrollback"),
    # so Pcode.app preloads transcripts with the right visibility before connecting.
    show_thinking: str = ""
    # True for Pcode.app's global Conductor host (hidden from project folders & list_hosts).
    conductor: bool = False
    # Effective account profile for host reuse and profile-local coordination notices.
    profile_id: str = ""

    @property
    def socket(self) -> Path:
        return socket_path(self.id)

    def label(self) -> str:
        return self.title or "(no prompt yet)"

    def stale(self, current: str | None = None) -> bool:
        """Running code older than what is installed now (an editable install moves).

        A host with no fingerprint predates fingerprints, so it is older too.
        """
        return self.code != (current or code_fingerprint())


def code_fingerprint() -> str:
    """Changes whenever pcode's source on disk does: the newest source mtime."""
    package = Path(__file__).parent
    newest = max((path.stat().st_mtime_ns for path in package.rglob("*.py")), default=0)
    return str(newest)


def claim(name: str, directory: Path | None = None) -> bool:
    """True for exactly one caller per `name`, across processes (one notification per turn)."""
    directory = directory or host_dir()
    try:
        os.close(os.open(directory / f"{name}.claim", os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600))
    except FileExistsError:
        return False
    except OSError:
        return False
    return True


def _write(entry: HostEntry, target: Path) -> None:
    target.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    temporary = target.with_suffix(".json.tmp")
    fd = os.open(temporary, os.O_CREAT | os.O_TRUNC | os.O_WRONLY, 0o600)
    with os.fdopen(fd, "w") as file:
        json.dump(asdict(entry), file)
    os.replace(temporary, target)


type HostWatchCache = dict[Path, tuple[tuple[int, ...], HostEntry]]


def _read(path: Path, cache: HostWatchCache | None = None) -> HostEntry | None:
    try:
        if cache is None:
            data = json.loads(path.read_text())
        else:
            # Every attached terminal polls every host. Reuse only this watcher's
            # unchanged records; _write replaces even same-size updates atomically.
            info = path.lstat()
            if not stat.S_ISREG(info.st_mode):
                return None
            key = (info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns)
            cached = cache.get(path)
            if cached is not None and cached[0] == key:
                return cached[1]
            fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
            with os.fdopen(fd) as file:
                data = json.load(file)
        entry = HostEntry(**{f.name: data[f.name] for f in fields(HostEntry) if f.name in data})
        if cache is not None:
            if entry.id != path.stem:
                return None
            cache[path] = (key, entry)
        return entry
    except OSError, ValueError, TypeError:
        return None


def write_entry(entry: HostEntry, directory: Path | None = None, *, touch: bool = True) -> None:
    if touch:
        entry.updated = time.time()
    _write(entry, (directory or host_dir()) / f"{entry.id}.json")


def remove_entry(identity: str, directory: Path | None = None) -> None:
    directory = directory or host_dir()
    suffixes = (".json", ".sock", ".json.tmp", ".carry")
    paths = [directory / f"{identity}{suffix}" for suffix in suffixes]
    for path in [*paths, *directory.glob(f"{identity}-*.claim")]:
        try:
            path.unlink()
        except FileNotFoundError:
            pass


def _alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


def list_hosts(
    directory: Path | None = None,
    *,
    include_conductor: bool = False,
    watch_cache: HostWatchCache | None = None,
) -> list[HostEntry]:
    """Running hosts, most recently active first; a dead host's files are removed.

    With a watch_cache, treat returned entries as read-only between polls.
    """
    directory = directory or host_dir()
    # One directory snapshot for both the registry and orphaned handovers.
    try:
        names = os.listdir(directory)
    except OSError:
        names = []
    entries = []
    carries = []
    live_ids: set[str] = set()
    for name in names:
        if name.endswith(".carry"):
            carries.append(directory / name)
        if not name.endswith(".json"):
            continue
        if (entry := _read(directory / name, watch_cache)) is None:
            continue
        if not _alive(entry.pid):
            remove_entry(entry.id, directory)
            continue
        live_ids.add(entry.id)
        if entry.conductor and not include_conductor:
            continue
        entries.append(entry)
    if watch_cache is not None:
        for path in list(watch_cache):
            if path.parent != directory or path.stem not in live_ids:
                del watch_cache[path]
    _sweep_carries(carries, live_ids)
    return sorted(entries, key=lambda entry: entry.updated, reverse=True)


# A hand-over (`remote.spawn_host(carry=...)`) whose host never came up is
# removed this long after it was written: by then whoever asked for the restart
# has stopped waiting, and was told what it held (`remote.undelivered`).
ORPHAN_CARRY_SECONDS = 900.0


def _sweep_carries(carries: list[Path], running: set[str]) -> None:
    cutoff = time.time() - ORPHAN_CARRY_SECONDS
    for path in carries:
        try:
            if path.stem not in running and path.stat().st_mtime < cutoff:
                path.unlink()
        except FileNotFoundError:
            pass


def _stopped_path(session_id: str, directory: Path | None) -> Path:
    return (directory or host_dir()) / "stopped" / f"{session_id}.json"


def remember_stopped(entry: HostEntry, directory: Path | None = None) -> None:
    """Keep a stopped host's unseen result listed until the session is opened again."""
    if not entry.session_id:
        return
    stopped = HostEntry(**{**asdict(entry), "state": "stopped", "attached": 0})
    stopped.updated = entry.updated  # When it finished, not when it stopped.
    _write(stopped, _stopped_path(entry.session_id, directory))


def forget_stopped(session_id: str, directory: Path | None = None) -> None:
    _stopped_path(session_id, directory).unlink(missing_ok=True)


def list_stopped(
    directory: Path | None = None, *, session_dir: Path | None = None
) -> list[HostEntry]:
    """Sessions whose host stopped before anyone saw their last turn, newest first.

    One whose session runs in a host again or has been archived is left out.
    """
    from pcode.sessions import is_archived

    directory = directory or host_dir()
    running = {entry.session_id for entry in list_hosts(directory)}
    entries = []
    for path in (directory / "stopped").glob("*.json"):
        if (
            (entry := _read(path)) is not None
            and entry.session_id not in running
            and not is_archived(entry.session_id, session_dir)
        ):
            entries.append(entry)
    return sorted(entries, key=lambda entry: entry.updated, reverse=True)


def find_host(selector: str, directory: Path | None = None) -> HostEntry:
    """A running host by ID or session ID prefix."""
    matches = [
        entry
        for entry in list_hosts(directory)
        if entry.id.startswith(selector)
        or (entry.session_id and entry.session_id.startswith(selector))
    ]
    if len(matches) != 1:
        raise LookupError(
            f"No running session host matches {selector!r}."
            if not matches
            else f"{selector!r} matches {len(matches)} session hosts; use more characters."
        )
    return matches[0]


def host_idle_minutes(preferences: dict) -> int | None:
    """`session_host_idle_minutes` as minutes; None for off. A bad value is the default."""
    from pcode.preferences import SETTINGS

    key = "session_host_idle_minutes"
    for value in (preferences.get(key), SETTINGS[key].default):
        if value == "off":
            return None
        if isinstance(value, str) and value.isascii() and value.isdecimal():
            return int(value)
    return 0


def confirm_args(
    title: str,
    message: str,
    detail: str,
    allow_label: str,
    deny_label: str,
    code: str,
    *,
    takes_code: bool,
) -> tuple[str, ...]:
    """`confirm` arguments in the shape this client reads.

    A client that predates `code` shows only `message` verbatim, so the command must
    travel there: never ask an older client to approve a command it cannot show.
    """
    if takes_code:
        return title, message, detail, allow_label, deny_label, code
    if not code:
        return title, message, detail, allow_label, deny_label
    note = "\n".join(part for part in (detail, f"Reason: {message}" if message else "") if part)
    return title, code, note, allow_label, deny_label


def client_kwargs(method: str, kwargs: dict, *, prompt_source: bool = False) -> dict:
    """Strip observer-only kwargs so older PROTOCOL=2 terminals keep working."""
    drop: set[str] = set()
    if method == "turn_started":
        drop.update(("continuation", "continue_kind"))
    if method == "after_turn":
        drop.add("run_id")
    if not prompt_source and method in ("turn_started", "user"):
        drop.add("source")
    if drop and any(key in kwargs for key in drop):
        return {k: v for k, v in kwargs.items() if k not in drop}
    return kwargs
