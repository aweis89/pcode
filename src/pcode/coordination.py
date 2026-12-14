"""Durable outcome requests shared by local sessions and their coordinator."""

import re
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


_NEW_COLUMNS = (
    "requirement",
    "inclusion",
    "claimed_at",
    "started_at",
    "released_at",
    "finished_at",
    "executor_id",
    "job_id",
)


def _target(workspace: str, target: str) -> str:
    if not target:
        return ""
    from pcode.resources import canonical_target

    return canonical_target(Path(workspace), target)


def _now() -> str:
    return datetime.now(UTC).isoformat()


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
                    "SELECT 1 FROM requests WHERE status IN ('pending', 'active', 'cancelling') "
                    "LIMIT 1"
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
            if set(_NEW_COLUMNS) <= {r["name"] for r in db.execute("PRAGMA table_info(requests)")}:
                return
        # Recheck under the writer lock: another opener may have migrated already.
        # The common path must not take this lock (a client may already hold it).
        with self._db(write=True) as db:
            db.execute(_SCHEMA)
            columns = {r["name"] for r in db.execute("PRAGMA table_info(requests)")}
            for name in _NEW_COLUMNS:
                if name not in columns:
                    db.execute(f"ALTER TABLE requests ADD COLUMN {name} TEXT NOT NULL DEFAULT ''")
            if "requirement" not in columns:
                db.execute("""UPDATE requests SET requirement=CASE WHEN revision=''
                              THEN 'independent' ELSE 'pinned' END""")
                for row in db.execute(
                    """SELECT id, workspace, target FROM requests WHERE target!=''
                       AND status IN ('pending', 'active')"""
                ).fetchall():
                    db.execute(
                        "UPDATE requests SET target=? WHERE id=?",
                        (_target(row["workspace"], row["target"]), row["id"]),
                    )

    @contextmanager
    def _db(self, *, write: bool = False):
        with closing(sqlite3.connect(self.path, timeout=30)) as db, db:
            db.row_factory = sqlite3.Row
            if write:
                # Reserve the writer before checking eligibility, even across processes.
                db.execute("BEGIN IMMEDIATE")
            yield db

    def submit(
        self,
        session_id: str,
        workspace: str,
        outcome: str,
        target: str = "",
        revision: str = "",
        requirement: str = "",
    ) -> dict:
        session_id = _text(session_id, "session_id")
        origin = Path(_text(workspace, "workspace")).resolve()
        workspace = str(resolve_scope(origin).path)
        outcome = _text(outcome, "outcome")
        target = _target(workspace, _text(target, "target", optional=True))
        revision = _text(revision, "revision", optional=True)
        if revision and not target:
            raise ValueError("revision requires a target")
        requirement = _text(requirement, "requirement", optional=True)
        if requirement not in ("", "independent", "exact", "includes"):
            raise ValueError("requirement must be independent, exact or includes")
        if requirement in ("exact", "includes") and not revision:
            raise ValueError("exact and includes require a revision")
        requirement = requirement or ("pinned" if revision else "independent")
        key = (session_id, workspace, outcome, target, revision, requirement)
        with self._db(write=True) as db:
            existing = db.execute(
                """SELECT * FROM requests WHERE session_id=? AND workspace=? AND outcome=?
                   AND target=? AND revision=? AND requirement=?
                   AND (requirement!='independent' OR origin=?)
                   AND status IN ('pending', 'active')""",
                (*key, str(origin)),
            ).fetchone()
            if existing:
                return dict(existing)
            return dict(
                db.execute(
                    """INSERT INTO requests (id, session_id, workspace, outcome, target, revision,
                   requirement, created_at, origin)
                   VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?) RETURNING *""",
                    (uuid4().hex, *key, _now(), str(origin)),
                ).fetchone()
            )

    def list_requests(self, session_id: str = "", include_closed: bool = False) -> list[dict]:
        session_id = _text(session_id, "session_id", optional=True)
        if not isinstance(include_closed, bool):
            raise ValueError("include_closed must be boolean")
        with self._db() as db:
            rows = db.execute(
                """SELECT * FROM requests WHERE (?='' OR session_id=?)
                   AND (? OR status IN ('pending', 'active', 'cancelling')) ORDER BY rowid""",
                (session_id, session_id, include_closed),
            )
            return [dict(row) for row in rows]

    def cancel(self, request_id: str, session_id: str) -> dict:
        with self._db(write=True) as db:
            row = db.execute(
                """SELECT * FROM requests WHERE id=? AND session_id=?
                   AND status IN ('pending', 'active')""",
                (_text(request_id, "request_id"), _text(session_id, "session_id")),
            ).fetchone()
            if not row:
                raise ValueError(
                    "only a pending or active request owned by this session can be cancelled"
                )
            # Withdrawing one requester does not stop work needed by others.
            stopping = (
                row["executor_id"]
                and not row["released_at"]
                and not db.execute(
                    "SELECT 1 FROM requests WHERE batch_id=? AND id!=? AND status='active'",
                    (row["batch_id"], row["id"]),
                ).fetchone()
            )
            return dict(
                db.execute(
                    "UPDATE requests SET status=?, finished_at=? WHERE id=? RETURNING *",
                    (
                        "cancelling" if stopping else "cancelled",
                        "" if stopping else _now(),
                        row["id"],
                    ),
                ).fetchone()
            )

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
            # Aliases may have been registered since submission (or migration).
            groups = {
                (r["workspace"], _target(r["workspace"], r["target"]), bool(r["revision"]))
                for r in requests
            }
            if len(groups) != 1:
                raise ValueError("requests must share workspace, target and revision mode")
            workspace, target, revision_work = groups.pop()
            if target and any(
                _target(workspace, row["target"]) == target
                for row in db.execute(
                    """SELECT DISTINCT target FROM requests WHERE workspace=?
                       AND status IN ('active', 'cancelling')""",
                    (workspace,),
                )
            ):
                raise ValueError("target already has an active batch")
            if not revision_work and len(ids) > 1:
                raise ValueError("only revision requests can be combined")
            if len(ids) > 1 and any(r["requirement"] == "independent" for r in requests):
                raise ValueError("independent requests must be claimed separately")
            if any(r["requirement"] == "exact" and r["revision"] != pin for r in requests):
                raise ValueError("pinned_revision must match every exact revision")
            if revision_work or pin:
                if not pin or not approval:
                    raise ValueError("pinned_revision and approval required")
                if coverage.keys() != set(ids):
                    raise ValueError("coverage required for exactly the claimed requests")
            elif approval or coverage:
                raise ValueError("approval and coverage require a pinned_revision")
            batch_id = uuid4().hex
            claimed = _now()
            for i in ids:
                attestation = _text(coverage[i], "coverage") if pin else ""
                db.execute(
                    """UPDATE requests SET status='active', batch_id=?, pinned_revision=?,
                       approval=?, coverage=?, claimed_at=?, target=? WHERE id=?""",
                    (batch_id, pin, approval, attestation, claimed, target, i),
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

    def bind_executor(self, batch_id: str, executor_id: str, job_id: str = "") -> list[dict]:
        """Reserve once before launch. Only that executor may attach the job after launch."""
        batch_id = _text(batch_id, "batch_id")
        executor_id = _text(executor_id, "executor_id")
        job_id = _text(job_id, "job_id", optional=True)
        with self._db(write=True) as db:
            row = self._open_batch(db, batch_id)[0]
            attaching = row["executor_id"] == executor_id and job_id and not row["job_id"]
            # Legacy active batches have no launch record; they may already be running.
            if (
                not row["claimed_at"]
                or row["released_at"]
                or (row["executor_id"] and not attaching)
            ):
                raise ValueError(
                    "batch may already have run; inspect the job, confirm it stopped, "
                    "release any live executor, then finish or cancel; do not rerun"
                )
            db.execute(
                """UPDATE requests SET executor_id=?, job_id=?, started_at=?
                          WHERE batch_id=? AND status IN ('active', 'cancelling')""",
                (executor_id, job_id, row["started_at"] or _now(), batch_id),
            )
            return self._open_batch(db, batch_id)

    @staticmethod
    def _open_batch(db: sqlite3.Connection, batch_id: str) -> list[dict]:
        rows = [
            r for r in Coordination._batch(db, batch_id) if r["status"] in ("active", "cancelling")
        ]
        if not rows:
            raise ValueError("unknown or inactive batch")
        return rows

    def abandon_reservation(self, batch_id: str, executor_id: str) -> None:
        """Only before launch: make an unstarted batch eligible for another reservation."""
        with self._db(write=True) as db:
            row = self._open_batch(db, batch_id)[0]
            if (
                not executor_id
                or executor_id != row["executor_id"]
                or row["job_id"]
                or row["released_at"]
            ):
                raise ValueError("cannot abandon a launched or unowned execution")
            db.execute(
                """UPDATE requests SET executor_id='', started_at='',
                   status=CASE WHEN status='cancelling' THEN 'cancelled' ELSE status END,
                   finished_at=CASE WHEN status='cancelling' THEN ? ELSE finished_at END
                   WHERE batch_id=? AND status IN ('active','cancelling')""",
                (_now(), batch_id),
            )

    def release_executor(self, batch_id: str, executor_id: str) -> list[dict]:
        """Record confirmed executor shutdown. Never infer it from elapsed time."""
        batch_id = _text(batch_id, "batch_id")
        executor_id = _text(executor_id, "executor_id")
        with self._db(write=True) as db:
            row = self._open_batch(db, batch_id)[0]
            if executor_id != row["executor_id"] or row["released_at"]:
                raise ValueError("executor does not own this live batch")
            ended = _now()
            return [
                dict(r)
                for r in db.execute(
                    """UPDATE requests SET released_at=?,
                       status=CASE WHEN status='cancelling' THEN 'cancelled' ELSE status END,
                       finished_at=CASE WHEN status='cancelling' THEN ? ELSE finished_at END
                       WHERE batch_id=? AND status IN ('active', 'cancelling') RETURNING *""",
                    (ended, ended, batch_id),
                )
            ]

    def finish(
        self,
        batch_id: str,
        success: bool,
        evidence: str,
        observed_revision: str = "",
        inclusion: dict[str, str] | None = None,
    ) -> list[dict]:
        batch_id = _text(batch_id, "batch_id")
        if not isinstance(success, bool):
            raise ValueError("success must be boolean")
        evidence = _text(evidence, "evidence")
        observed = _text(observed_revision, "observed_revision", optional=True)
        with self._db(write=True) as db:
            rows = self._open_batch(db, batch_id)
            if any(
                r["status"] != "active" or (r["executor_id"] and not r["released_at"]) for r in rows
            ):
                raise ValueError(
                    "executor still running; confirm shutdown and release before finishing"
                )
            pin = rows[0]["pinned_revision"]
            mismatch = success and pin and observed != pin
            if mismatch and (not observed or any(r["requirement"] != "includes" for r in rows)):
                raise ValueError("observed_revision must match pinned_revision")
            if inclusion is None:
                inclusion = {}
            if not isinstance(inclusion, dict) or (
                (mismatch or inclusion) and inclusion.keys() != {r["id"] for r in rows}
            ):
                raise ValueError("inclusion required for exactly the active requests")
            ended = _now()
            result = []
            for row in rows:
                proof = _text(inclusion[row["id"]], "inclusion") if inclusion else ""
                # Attestations are reviewed by the coordinator, not inferred from Git.
                if proof and (
                    not observed
                    or not re.search(rf"(?<!\w){re.escape(observed)}(?!\w)", proof)
                    or not re.search(r"\w", proof.replace(observed, ""))
                    or re.search(r"\b(ancest\w*|descendant\w*|merge-base)\b", proof, re.I)
                ):
                    raise ValueError(
                        "inclusion must describe evidence for the observed_revision artifact"
                    )
                updated = db.execute(
                    """UPDATE requests SET status=?, evidence=?, observed_revision=?,
                       inclusion=?, finished_at=? WHERE id=? RETURNING *""",
                    (
                        "succeeded" if success else "failed",
                        evidence,
                        observed,
                        proof,
                        ended,
                        row["id"],
                    ),
                ).fetchone()
                result.append(dict(updated))
            return result
