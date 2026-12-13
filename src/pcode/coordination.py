"""Durable outcome requests shared by local sessions and their coordinator."""

import sqlite3
from contextlib import closing, contextmanager
from datetime import UTC, datetime
from pathlib import Path
from uuid import uuid4

from pcode.trust import resolve_scope

_SCHEMA = """
CREATE TABLE IF NOT EXISTS requests (
    id TEXT PRIMARY KEY,
    session_id TEXT NOT NULL,
    workspace TEXT NOT NULL,
    origin TEXT NOT NULL,
    outcome TEXT NOT NULL,
    target TEXT NOT NULL,
    revision TEXT NOT NULL,
    created_at TEXT NOT NULL,
    status TEXT NOT NULL DEFAULT 'pending',
    batch_id TEXT NOT NULL DEFAULT '',
    pinned_revision TEXT NOT NULL DEFAULT '',
    approval TEXT NOT NULL DEFAULT '',
    coverage TEXT NOT NULL DEFAULT '',
    evidence TEXT NOT NULL DEFAULT '',
    observed_revision TEXT NOT NULL DEFAULT ''
)
"""


def _text(value: str, name: str, *, optional: bool = False) -> str:
    if not isinstance(value, str) or (not optional and not value.strip()):
        raise ValueError(f"{name} must be {'a string' if optional else 'a nonempty string'}")
    return value.strip()


def has_open_requests(profile_id: str) -> bool:
    """Check a detached Conductor before idle shutdown, without creating an inbox."""
    from pcode.conductor_tools import conductor_state_dir

    path = conductor_state_dir(profile_id, create=False).absolute() / "coordination.sqlite3"
    if path.is_symlink() or not path.is_file():
        return False
    try:
        with closing(sqlite3.connect(path.as_uri() + "?mode=ro", uri=True, timeout=0.2)) as db:
            return (
                db.execute(
                    "SELECT 1 FROM requests WHERE status IN ('pending', 'active') LIMIT 1"
                ).fetchone()
                is not None
            )
    except sqlite3.Error as exc:
        # Retry contention, but don't keep a host alive forever for a broken database.
        return getattr(exc, "sqlite_errorcode", None) in (
            sqlite3.SQLITE_BUSY,
            sqlite3.SQLITE_LOCKED,
        )


class Coordination:
    """One database per coordination domain. No long-lived connection or process lock."""

    def __init__(self, path: Path):
        self.path = path
        path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        # Never open and close an existing DB outside SQLite: on POSIX that can
        # release another connection's transaction locks in the same process.
        try:
            path.touch(mode=0o600, exist_ok=False)
        except FileExistsError:
            if path.is_symlink() or not path.is_file():
                raise ValueError("expected a regular coordination database") from None
        with self._db() as db:
            db.execute(_SCHEMA)

    @contextmanager
    def _db(self, *, write: bool = False):
        with closing(sqlite3.connect(self.path, timeout=30)) as db, db:
            db.row_factory = sqlite3.Row
            if write:
                # Reserve the writer before checking eligibility, even across processes.
                db.execute("BEGIN IMMEDIATE")
            yield db

    def submit(
        self, session_id: str, workspace: str, outcome: str, target: str = "", revision: str = ""
    ) -> dict:
        session_id = _text(session_id, "session_id")
        origin = Path(_text(workspace, "workspace")).resolve()
        workspace = str(resolve_scope(origin).path)
        outcome = _text(outcome, "outcome")
        target = _text(target, "target", optional=True)
        revision = _text(revision, "revision", optional=True)
        if revision and not target:
            raise ValueError("revision requires a target")
        key = (session_id, workspace, outcome, target, revision)
        with self._db(write=True) as db:
            existing = db.execute(
                """SELECT * FROM requests WHERE session_id=? AND workspace=? AND outcome=?
                   AND target=? AND revision=? AND status IN ('pending', 'active')""",
                key,
            ).fetchone()
            if existing:
                return dict(existing)
            return dict(
                db.execute(
                    """INSERT INTO requests (id, session_id, workspace, outcome, target, revision,
                   created_at, origin) VALUES (?, ?, ?, ?, ?, ?, ?, ?) RETURNING *""",
                    (uuid4().hex, *key, datetime.now(UTC).isoformat(), str(origin)),
                ).fetchone()
            )

    def list_requests(self, session_id: str = "", include_closed: bool = False) -> list[dict]:
        session_id = _text(session_id, "session_id", optional=True)
        if not isinstance(include_closed, bool):
            raise ValueError("include_closed must be boolean")
        with self._db() as db:
            rows = db.execute(
                """SELECT * FROM requests WHERE (?='' OR session_id=?)
                   AND (? OR status IN ('pending', 'active')) ORDER BY rowid""",
                (session_id, session_id, include_closed),
            )
            return [dict(row) for row in rows]

    def cancel(self, request_id: str, session_id: str) -> dict:
        with self._db(write=True) as db:
            row = db.execute(
                """UPDATE requests SET status='cancelled' WHERE id=? AND session_id=?
                   AND status='pending' RETURNING *""",
                (_text(request_id, "request_id"), _text(session_id, "session_id")),
            ).fetchone()
            if not row:
                raise ValueError("only a pending request owned by this session can be cancelled")
            return dict(row)

    def claim(
        self,
        request_ids: list[str],
        pinned_revision: str = "",
        approval: str = "",
        coverage: dict[str, str] | None = None,
    ) -> list[dict]:
        """Claim a fixed set. Coverage attests that the pin includes each requested outcome."""
        if not isinstance(request_ids, list) or not request_ids:
            raise ValueError("request_ids must be a nonempty list")
        ids = [_text(i, "request_id") for i in request_ids]
        if len(set(ids)) != len(ids):
            raise ValueError("duplicate request IDs")
        pin = _text(pinned_revision, "pinned_revision", optional=True)
        approval = _text(approval, "approval", optional=True)
        if coverage is None:
            coverage = {}
        if not isinstance(coverage, dict):
            raise ValueError("coverage must map request IDs to attestations")
        with self._db(write=True) as db:
            requests = []
            for i in ids:
                row = db.execute("SELECT * FROM requests WHERE id=?", (i,)).fetchone()
                if not row or row["status"] != "pending":
                    raise ValueError(f"unknown or non-pending request: {i}")
                requests.append(row)
            groups = {(r["workspace"], r["target"], bool(r["revision"])) for r in requests}
            if len(groups) != 1:
                raise ValueError("requests must share workspace, target and revision mode")
            workspace, target, revision_work = groups.pop()
            if (
                target
                and db.execute(
                    "SELECT 1 FROM requests WHERE workspace=? AND target=? AND status='active'",
                    (workspace, target),
                ).fetchone()
            ):
                raise ValueError("target already has an active batch")
            if not revision_work and len(ids) > 1:
                raise ValueError("only revision requests can be combined")
            if revision_work or pin:
                if not pin or not approval:
                    raise ValueError("pinned_revision and approval required")
                if coverage.keys() != set(ids):
                    raise ValueError("coverage required for exactly the claimed requests")
            elif approval or coverage:
                raise ValueError("approval and coverage require a pinned_revision")
            batch_id = uuid4().hex
            for i in ids:
                attestation = _text(coverage[i], "coverage") if pin else ""
                db.execute(
                    """UPDATE requests SET status='active', batch_id=?, pinned_revision=?,
                       approval=?, coverage=? WHERE id=?""",
                    (batch_id, pin, approval, attestation, i),
                )
            return self._batch(db, batch_id)

    @staticmethod
    def _batch(db: sqlite3.Connection, batch_id: str) -> list[dict]:
        return [
            dict(r)
            for r in db.execute(
                "SELECT * FROM requests WHERE batch_id=? ORDER BY rowid", (batch_id,)
            )
        ]

    def finish(
        self, batch_id: str, success: bool, evidence: str, observed_revision: str = ""
    ) -> list[dict]:
        batch_id = _text(batch_id, "batch_id")
        if not isinstance(success, bool):
            raise ValueError("success must be boolean")
        evidence = _text(evidence, "evidence")
        observed = _text(observed_revision, "observed_revision", optional=True)
        with self._db(write=True) as db:
            rows = self._batch(db, batch_id)
            if not rows or rows[0]["status"] != "active":
                raise ValueError("unknown or inactive batch")
            pin = rows[0]["pinned_revision"]
            if success and pin and observed != pin:
                raise ValueError("observed_revision must match pinned_revision")
            db.execute(
                "UPDATE requests SET status=?, evidence=?, observed_revision=? WHERE batch_id=?",
                ("succeeded" if success else "failed", evidence, observed, batch_id),
            )
            return self._batch(db, batch_id)
