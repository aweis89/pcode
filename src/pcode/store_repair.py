"""Rebuild a session's step database that a crash left unreadable.

A hard reboot mid-write can corrupt `steps.sqlite3` so badly that SQLite
refuses to open it ("database disk image is malformed"), and with it every
attempt to resume the session. SQLite's own `.recover` salvages what is still
readable; the snapshot a crash was writing usually lost some messages, so
snapshots with holes are dropped and each run resumes from its last whole one.

Uses the `sqlite3` command-line shell, which ships with macOS and most Linux
distributions; Python's module has no recover API.
"""

import logging
import shutil
import sqlite3
import subprocess
from datetime import datetime, timezone
from pathlib import Path

log = logging.getLogger(__name__)

SIDECARS = ("-wal", "-shm")


class StoreRepairError(RuntimeError):
    pass


def is_corruption(error: BaseException) -> bool:
    """Whether `error` says the file itself is damaged, not merely busy or locked."""
    if not isinstance(error, sqlite3.DatabaseError) or isinstance(error, sqlite3.OperationalError):
        return False
    text = str(error).lower()
    return "malformed" in text or "not a database" in text


def readable(database: Path) -> bool:
    """A cheap probe of the pages every store operation touches first.

    Not a full integrity check (that reads the whole file, ~0.3 s for a large
    session); damage deeper in surfaces on the read that hits it, where
    `SavedSession.recover` repairs and retries.
    """
    try:
        conn = sqlite3.connect(database)
    except sqlite3.DatabaseError as error:
        if is_corruption(error):
            return False
        raise
    try:
        conn.execute("PRAGMA journal_mode=WAL").close()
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

    The caller must hold the session lock: nothing else may have the file open.
    The damaged file and its WAL are kept beside the new one for diagnosis.
    """
    cli = shutil.which("sqlite3")
    if cli is None:
        raise StoreRepairError(
            f"{database} is damaged; recovering it needs the sqlite3 command-line tool."
        )
    rebuilt = database.with_name(database.name + ".recovering")
    _remove(rebuilt)
    with subprocess.Popen(
        [cli, str(database), ".recover"], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL
    ) as dump:
        load = subprocess.run(
            [cli, str(rebuilt)], stdin=dump.stdout, capture_output=True, check=False
        )
        assert dump.stdout is not None
        dump.stdout.close()
    if dump.returncode != 0 or load.returncode != 0:
        _remove(rebuilt)
        raise StoreRepairError(
            f"Could not recover {database}: {load.stderr.decode(errors='replace').strip()}"
        )
    try:
        dropped = _drop_partial_snapshots(rebuilt)
    except sqlite3.Error as error:
        _remove(rebuilt)
        raise StoreRepairError(f"Could not recover {database}: {error}") from error
    stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    damaged = database.with_name(f"{database.name}.corrupt-{stamp}")
    database.rename(damaged)
    for suffix in SIDECARS:
        sidecar = database.with_name(database.name + suffix)
        if sidecar.exists():
            sidecar.rename(damaged.with_name(damaged.name + suffix))
    rebuilt.chmod(0o600)
    rebuilt.rename(database)
    log.warning(
        "Recovered damaged %s (dropped %d partial snapshot(s)); original kept at %s",
        database,
        dropped,
        damaged,
    )
    return damaged


def _drop_partial_snapshots(database: Path) -> int:
    """Delete snapshots whose message list lost entries, plus `.recover`'s orphan table.

    A snapshot with a hole would fail to load, and it is the newest one of its
    run that a crash damages, so dropping it falls back to the previous step.
    """
    conn = sqlite3.connect(database)
    try:
        conn.execute("DROP TABLE IF EXISTS lost_and_found")
        tables = {
            row[0] for row in conn.execute("SELECT name FROM sqlite_master WHERE type = 'table'")
        }
        if not {"snapshots", "snapshot_message_refs", "snapshot_messages"} <= tables:
            conn.commit()
            _check(conn)
            return 0
        partial = [
            seq
            for (seq,) in conn.execute(
                """
                SELECT s.seq FROM snapshots s
                WHERE NOT json_valid(s.messages)
                OR (
                    json_type(s.messages, '$.stored_messages') = 'integer'
                    AND json_extract(s.messages, '$.stored_messages') != (
                        SELECT count(*) FROM snapshot_message_refs r
                        JOIN snapshot_messages m ON m.sha256 = r.sha256
                        WHERE r.snapshot_seq = s.seq
                    )
                )
                """
            )
        ]
        for seq in partial:
            conn.execute("DELETE FROM snapshot_message_refs WHERE snapshot_seq = ?", (seq,))
            conn.execute("DELETE FROM snapshots WHERE seq = ?", (seq,))
        conn.commit()
        _check(conn)
        return len(partial)
    finally:
        conn.close()


def _check(conn: sqlite3.Connection) -> None:
    result = conn.execute("PRAGMA integrity_check").fetchone()
    if result is None or result[0] != "ok":
        raise sqlite3.DatabaseError(f"recovered database fails its integrity check: {result}")


def _remove(path: Path) -> None:
    for candidate in (path, *(path.with_name(path.name + s) for s in SIDECARS)):
        candidate.unlink(missing_ok=True)
