"""Rebuild a session's step database that a crash left unreadable.

A hard reboot mid-write can corrupt `steps.sqlite3` so badly that SQLite
refuses to open it ("database disk image is malformed"), and with it every
attempt to resume the session. SQLite's own `.recover` salvages what is still
readable. A crash also loses rows that several snapshots share, so every
snapshot with a missing or unreadable message is dropped; `SavedSession`
then resumes from the newest turn that still has one.

Uses the `sqlite3` command-line shell, which ships with macOS and most Linux
distributions; Python's module has no recover API.
"""

import fcntl
import json
import logging
import os
import shutil
import sqlite3
import subprocess
import tempfile
from datetime import datetime, timezone
from pathlib import Path

log = logging.getLogger(__name__)

SIDECARS = ("-wal", "-shm")
# SQLITE_CORRUPT and SQLITE_NOTADB: the file is damaged, not busy or locked.
_CORRUPT_CODES = (11, 26)


class StoreRepairError(RuntimeError):
    pass


def is_corruption(error: BaseException) -> bool:
    """Whether `error` says the store's contents are damaged.

    Includes the `ValueError` Harness raises for a snapshot whose messages a
    crash left incomplete: the file is valid SQLite but the history isn't.
    """
    if isinstance(error, sqlite3.DatabaseError):
        code = getattr(error, "sqlite_errorcode", None)
        if code is not None:
            return code & 0xFF in _CORRUPT_CODES
        text = str(error).lower()
        return "malformed" in text or "not a database" in text
    return isinstance(error, ValueError) and "snapshot is missing" in str(error)


def readable(database: Path) -> bool:
    """A cheap, read-only probe of the pages every store operation touches first.

    Not a full integrity check (that reads the whole file, ~0.3 s for a large
    session); damage deeper in surfaces on the first full read, where
    `SavedSession.recover` repairs and retries. Read-only, so closing it
    never checkpoints a damaged WAL into the file.
    """
    try:
        conn = sqlite3.connect(f"{database.absolute().as_uri()}?mode=ro", uri=True)
    except sqlite3.DatabaseError as error:
        if is_corruption(error):
            return False
        raise
    try:
        conn.execute("SELECT count(*) FROM sqlite_master").fetchone()
        if conn.execute("SELECT 1 FROM sqlite_master WHERE name = 'snapshots'").fetchone():
            conn.execute("SELECT max(seq) FROM snapshots").fetchone()
        return True
    except sqlite3.DatabaseError as error:
        if is_corruption(error):
            return False
        raise
    finally:
        conn.close()


def repair(database: Path) -> Path:
    """Replace `database` with what can be salvaged; return where the damaged file went.

    The caller must hold the session lock and nothing may be writing the store.
    The damaged file and its WAL are copied aside untouched first; recovery
    reads a scratch copy, since the sqlite3 shell checkpoints on close.
    """
    cli = shutil.which("sqlite3")
    if cli is None:
        raise StoreRepairError(f"{database} is damaged; recovering it needs the sqlite3 shell.")
    # `.recover` needs a shell built with SQLite's page access; `.dump` salvages
    # less from a damaged file but works everywhere.
    method = ".recover" if supports_recover(cli) else ".dump"
    stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    damaged = database.with_name(f"{database.name}.corrupt-{stamp}")
    scratch = database.with_name(database.name + ".recover-source")
    rebuilt = database.with_name(database.name + ".recovering")
    try:
        for target in (damaged, scratch):
            _copy_with_sidecars(database, target)
        _remove(rebuilt)
        detail = _rebuild(cli, method, scratch, rebuilt)
        try:
            dropped = _clean(rebuilt)
        except sqlite3.Error as error:
            raise StoreRepairError(
                f"Could not recover {database} with {method}: {error}. {detail}".strip()
            ) from error
        _full_sync(rebuilt)
    except BaseException:
        # Nothing was replaced: the damaged file is still where it was.
        _remove(rebuilt)
        _remove(damaged)
        raise
    finally:
        _remove(scratch)
    rebuilt.chmod(0o600)
    # The old WAL (copied aside above) must never pair with the rebuilt file.
    for suffix in SIDECARS:
        database.with_name(database.name + suffix).unlink(missing_ok=True)
    os.replace(rebuilt, database)
    _full_sync(database.parent)
    log.warning(
        "Recovered damaged %s (dropped %d snapshot(s)); original kept at %s",
        database,
        dropped,
        damaged,
    )
    return damaged


def supports_recover(cli: str) -> bool:
    """Whether this sqlite3 shell has `.recover` (it is compiled out of some builds)."""
    try:
        probe = subprocess.run(
            [cli, ":memory:", ".recover"], capture_output=True, check=False, timeout=10
        )
    except OSError, subprocess.TimeoutExpired:
        return False
    return probe.returncode == 0 and not probe.stderr.strip()


def _rebuild(cli: str, method: str, source: Path, rebuilt: Path) -> str:
    """Pipe `method`'s SQL from `source` into a new `rebuilt`; return what the shell said."""
    with tempfile.TemporaryFile() as errors:
        with subprocess.Popen(
            [cli, str(source), method], stdout=subprocess.PIPE, stderr=errors
        ) as dump:
            # One failing statement (say, a damaged schema row) makes the shell
            # exit 1 though the rest loaded: `_clean` judges the result instead.
            subprocess.run(
                [cli, str(rebuilt)],
                stdin=dump.stdout,
                stdout=subprocess.DEVNULL,
                stderr=errors,
                check=False,
            )
            assert dump.stdout is not None
            dump.stdout.close()
        errors.seek(0)
        return errors.read().decode(errors="replace").strip()[:2000]


def _clean(database: Path) -> int:
    """Drop what can't load: `.recover`'s orphan table and incomplete snapshots."""
    conn = sqlite3.connect(database)
    try:
        tables = {r[0] for r in conn.execute("SELECT name FROM sqlite_master WHERE type='table'")}
        if not tables:
            # The shell produced nothing at all (a failed tool, not a verdict on
            # the data): never swap that in for a file that may still hold history.
            raise sqlite3.DatabaseError("nothing could be salvaged")
        # Rows `.recover` could not place (`lost_and_found` alone when the schema
        # itself was lost) can't be loaded. The session still opens with what is
        # left, even nothing, and `SavedSession` says how much history survived;
        # the original stays beside it for manual recovery.
        conn.execute("DROP TABLE IF EXISTS lost_and_found")
        # A table whose schema row was lost comes back empty: the store
        # recreates it, and the original stays beside it for diagnosis.
        dropped = 0
        if {"snapshots", "snapshot_message_refs", "snapshot_messages"} <= tables:
            dropped = _drop_incomplete_snapshots(conn)
        conn.commit()
        result = conn.execute("PRAGMA integrity_check").fetchone()
        if result is None or result[0] != "ok":
            raise sqlite3.DatabaseError(f"rebuilt store fails its integrity check: {result}")
        return dropped
    finally:
        conn.close()


def _drop_incomplete_snapshots(conn: sqlite3.Connection) -> int:
    """Delete every snapshot a crash left with a missing or unreadable message.

    A message row is shared by every snapshot that includes it, so one lost
    row can empty a whole run of its snapshots, not just its newest.
    """
    from pcode.sessions import snapshot_messages

    checked: set[str] = set()  # Snapshots share most of their messages.

    def complete(seq: int) -> bool:
        try:
            for message in snapshot_messages(conn, seq):
                if message not in checked:
                    json.loads(message)
                    checked.add(message)
        except ValueError:
            return False
        return True

    seqs = [seq for (seq,) in conn.execute("SELECT seq FROM snapshots")]
    incomplete = [seq for seq in seqs if not complete(seq)]
    for seq in incomplete:
        # The row first: Harness's trigger then hands an older snapshot the messages it
        # shared with this one.
        conn.execute("DELETE FROM snapshots WHERE seq = ?", (seq,))
        conn.execute("DELETE FROM snapshot_message_refs WHERE snapshot_seq = ?", (seq,))
    return len(incomplete)


def _copy_with_sidecars(source: Path, target: Path) -> None:
    shutil.copy2(source, target)
    for suffix in SIDECARS:
        sidecar = source.with_name(source.name + suffix)
        if sidecar.exists():
            shutil.copy2(sidecar, target.with_name(target.name + suffix))
    target.chmod(0o600)


def _full_sync(path: Path) -> None:
    """Flush `path` past the drive cache (F_FULLFSYNC on macOS), as the store does."""
    fd = os.open(path, os.O_RDONLY)
    try:
        if hasattr(fcntl, "F_FULLFSYNC"):
            try:
                fcntl.fcntl(fd, fcntl.F_FULLFSYNC)
                return
            except OSError:
                pass
        os.fsync(fd)
    finally:
        os.close(fd)


def _remove(path: Path) -> None:
    for suffix in ("", *SIDECARS, "-journal"):
        path.with_name(path.name + suffix).unlink(missing_ok=True)
