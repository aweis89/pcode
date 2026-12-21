"""Project-wide resource names and FIFO leases owned by standalone job runners.

The runner enqueues itself and calls finish after its child exits, including on
cancellation. If the runner dies, the next observer reaps its ticket. Profiles
identify jobs for display, never separate the queues.
"""

from __future__ import annotations

import os
import sqlite3
import uuid
from collections.abc import Iterator
from contextlib import closing, contextmanager
from datetime import UTC, datetime
from pathlib import Path

import psutil

from pcode.profiles import active_profile_id
from pcode.trust import resolve_scope


def _database() -> Path:
    state = Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local/state")
    return state.absolute() / "pcode/resources.sqlite3"


@contextmanager
def _transaction() -> Iterator[sqlite3.Connection]:
    path = _database()
    path.parent.mkdir(parents=True, exist_ok=True)
    try:
        path.touch(mode=0o600, exist_ok=False)
    except FileExistsError:
        pass
    with closing(sqlite3.connect(path, timeout=30)) as db, db:
        db.row_factory = sqlite3.Row
        # Serialize alias resolution with enqueue, and checking the head with claiming it.
        db.execute("BEGIN IMMEDIATE")
        db.execute("""CREATE TABLE IF NOT EXISTS resource_aliases (
            workspace TEXT NOT NULL, alias TEXT NOT NULL, name TEXT NOT NULL,
            PRIMARY KEY (workspace, alias))""")
        db.execute("""CREATE TABLE IF NOT EXISTS resource_jobs (
            seq INTEGER PRIMARY KEY, id TEXT UNIQUE NOT NULL,
            workspace TEXT NOT NULL, resource TEXT NOT NULL, profile_id TEXT NOT NULL,
            session_id TEXT NOT NULL, job_id TEXT NOT NULL, purpose TEXT NOT NULL,
            status TEXT NOT NULL, created_at TEXT NOT NULL, started_at TEXT, finished_at TEXT,
            pid INTEGER NOT NULL, process_started REAL NOT NULL)""")
        db.execute("""CREATE INDEX IF NOT EXISTS resource_queue
            ON resource_jobs(workspace, resource, seq) WHERE status IN ('waiting','running')""")
        yield db


def _clean(value: str) -> str:
    cleaned = value.strip()
    if not cleaned or not value.isprintable():
        raise ValueError("Invalid resource name or alias")
    return cleaned


def _key(root: Path, target: str) -> str:
    # Resolve paths relative to the main checkout, not the runner's current directory.
    if target.startswith(("/", "./", "../", "~/")) or target.endswith((".lock", ".building")):
        return str((root / Path(target).expanduser()).resolve())
    return target


def _registry(db: sqlite3.Connection, root: Path) -> dict[str, dict]:
    entries = {}
    if (root / "app/scripts/build.sh").is_file() and (root / "app/ghostty.lock").is_file():
        entries["app-build"] = {
            "name": "app-build",
            "aliases": ["pcode/app-build", "tmp/ghosttykit.building"],
            "builtin": True,
        }
    for alias, name in db.execute(
        "SELECT alias, name FROM resource_aliases WHERE workspace=? ORDER BY alias", (str(root),)
    ):
        entry = entries.setdefault(name, {"name": name, "aliases": [], "builtin": False})
        if alias != name and alias not in entry["aliases"]:
            entry["aliases"].append(alias)
    return entries


def _canonical(entries: dict[str, dict], root: Path, target: str) -> str:
    target = _clean(target)
    if target in entries:
        return target
    key = _key(root, target)
    # A symlink used as an alias can move after registration. Names always win.
    for name in entries:
        if _key(root, name) == key:
            return name
    for name, entry in entries.items():
        if any(_key(root, alias) == key for alias in entry["aliases"]):
            return name
    return key


def canonical_target(workspace: Path, target: str) -> str:
    root = resolve_scope(workspace).path
    with _transaction() as db:
        return _canonical(_registry(db, root), root, target)


def list_resources(workspace: Path) -> list[dict]:
    root = resolve_scope(workspace).path
    with _transaction() as db:
        entries = _registry(db, root)
        return [entries[name] for name in sorted(entries)]


def register_resource(workspace: Path, name: str, aliases: list[str]) -> dict:
    """Add aliases idempotently, without redirecting another name or live queue."""
    root = resolve_scope(workspace).path
    name = _clean(name)
    with _transaction() as db:
        entries = _registry(db, root)
        for alias in [name, *map(_clean, aliases)]:
            current = _canonical(entries, root, alias)
            if current != name and (current in entries or any(_queue(db, str(root), current))):
                raise ValueError(f"{alias!r} already belongs to resource {current!r}")
            db.execute(
                "INSERT OR IGNORE INTO resource_aliases VALUES (?, ?, ?)", (str(root), alias, name)
            )
        return _registry(db, root)[name]


def _now() -> str:
    return datetime.now(UTC).isoformat()


def enqueue(workspace: Path, resource: str, session_id: str, job_id: str, purpose: str) -> str:
    root = resolve_scope(workspace).path
    ticket = uuid.uuid4().hex
    owner = psutil.Process()
    with _transaction() as db:
        resource = _canonical(_registry(db, root), root, resource)
        db.execute(
            """INSERT INTO resource_jobs
            (id, workspace, resource, profile_id, session_id, job_id, purpose, status,
             created_at, pid, process_started) VALUES (?, ?, ?, ?, ?, ?, ?, 'waiting', ?, ?, ?)""",
            (
                ticket,
                str(root),
                resource,
                active_profile_id(),
                session_id,
                job_id,
                purpose,
                _now(),
                owner.pid,
                owner.create_time(),
            ),
        )
    return ticket


# Linux computes Process.create_time() from /proc/stat btime (integer seconds),
# which can drift across processes or NTP adjustments by ~1s for the same PID.
_CREATE_TIME_TOLERANCE = 2.0


def session_pids(leader: int, *, include_leader: bool = False) -> list[int]:
    """Return live (non-zombie) PIDs in `leader`'s POSIX session or process group."""
    if os.name != "posix" or leader <= 0:
        return []
    pids: list[int] = []
    for pid in psutil.pids():
        # In POSIX, pid 0 in getsid/getpgid/kill refers to the caller, not kernel_task.
        if pid <= 0 or (not include_leader and pid == leader):
            continue
        try:
            if os.getsid(pid) != leader and os.getpgid(pid) != leader:
                continue
        except ProcessLookupError, PermissionError:
            continue
        try:
            if psutil.Process(pid).status() != psutil.STATUS_ZOMBIE:
                pids.append(pid)
        except psutil.NoSuchProcess:
            continue
        except psutil.AccessDenied:
            # Matched this session/group; never treat inconclusive status as dead.
            pids.append(pid)
    return pids


def signal_session(leader: int, signum: int, *, include_leader: bool = True) -> bool:
    """Signal `leader`'s process group and any live session children in other groups."""
    if os.name != "posix" or leader <= 0:
        return False
    alive = False
    signaled_groups: set[int] = set()
    if include_leader:
        signaled_groups.add(leader)
        try:
            os.killpg(leader, signum)
            alive = True
        except ProcessLookupError:
            pass
        except PermissionError:
            alive = True
    for pid in session_pids(leader, include_leader=include_leader):
        alive = True
        try:
            pgid = os.getpgid(pid)
        except ProcessLookupError, PermissionError:
            pgid = -1
        if pgid in signaled_groups:
            continue
        if pgid > 0 and pgid != leader:
            signaled_groups.add(pgid)
            try:
                os.killpg(pgid, signum)
            except ProcessLookupError, PermissionError:
                pass
            continue
        try:
            os.kill(pid, signum)
        except ProcessLookupError, PermissionError:
            pass
    return alive


def _surviving_children(leader: int) -> bool:
    # A detached supervisor leads its own session. SIGKILL can leave the shell
    # or its grandchildren (even in separate process groups) doing real work.
    return bool(session_pids(leader, include_leader=False))


def _alive(row: sqlite3.Row) -> bool:
    try:
        owner = psutil.Process(row["pid"])
        if abs(owner.create_time() - row["process_started"]) > _CREATE_TIME_TOLERANCE:
            return False
        if owner.status() != psutil.STATUS_ZOMBIE:
            return True
    except psutil.NoSuchProcess:
        pass
    except psutil.AccessDenied:
        # Never grant a second lease on inconclusive evidence.
        return True
    return row["status"] == "running" and _surviving_children(row["pid"])


def _queue(
    db: sqlite3.Connection, workspace: str, resource: str | None = None
) -> Iterator[sqlite3.Row]:
    sql = "SELECT * FROM resource_jobs WHERE workspace=? AND status IN ('waiting','running')"
    params = [workspace]
    if resource is not None:
        sql += " AND resource=?"
        params.append(resource)
    rows = db.execute(sql + " ORDER BY seq", params).fetchall()
    for row in rows:
        if _alive(row):
            yield row
        else:
            db.execute(
                "UPDATE resource_jobs SET status='cancelled', finished_at=? WHERE id=?",
                (_now(), row["id"]),
            )


def _job(db: sqlite3.Connection, ticket: str) -> sqlite3.Row:
    row = db.execute("SELECT * FROM resource_jobs WHERE id=?", (ticket,)).fetchone()
    if row is None:
        raise KeyError(ticket)
    return row


def try_acquire(ticket: str) -> bool:
    """Only the runner owning the oldest unfinished ticket can claim the lease."""
    with _transaction() as db:
        job = _job(db, ticket)
        if job["pid"] != os.getpid() or job["status"] not in ("waiting", "running"):
            return False
        head = next(_queue(db, job["workspace"], job["resource"]), None)
        if head is None or head["id"] != ticket:
            return False
        if job["status"] == "waiting":
            db.execute(
                "UPDATE resource_jobs SET status='running', started_at=? WHERE id=?",
                (_now(), ticket),
            )
        return True


def finish(ticket: str, status: str) -> None:
    if status not in ("succeeded", "failed", "cancelled"):
        raise ValueError(f"Invalid terminal status: {status}")
    with _transaction() as db:
        db.execute(
            """UPDATE resource_jobs SET status=?, finished_at=?
            WHERE id=? AND status IN ('waiting','running')""",
            (status, _now(), ticket),
        )


def active_jobs(workspace: Path) -> list[dict]:
    """List this profile's pending and running jobs in project-wide FIFO order."""
    if not _database().exists():
        return []
    root = resolve_scope(workspace).path
    profile = active_profile_id()
    with _transaction() as db:
        return [dict(row) for row in _queue(db, str(root)) if row["profile_id"] == profile]


def describe(ticket: str) -> dict:
    """Return the job, current holder, and one-based place among waiting jobs."""
    with _transaction() as db:
        job = _job(db, ticket)
        queue = list(_queue(db, job["workspace"], job["resource"]))
        holder = dict(queue.pop(0)) if queue and queue[0]["status"] == "running" else None
        position = next((i for i, row in enumerate(queue, 1) if row["id"] == ticket), None)
        if holder and holder["id"] == ticket:
            position = 0
        profile = active_profile_id()
        if holder and holder["profile_id"] != profile:
            holder = None
        result = dict(_job(db, ticket), holder=holder, position=position, queue_depth=len(queue))
        if result["profile_id"] != profile:
            result.update(purpose="", session_id="", job_id="")
        return result
