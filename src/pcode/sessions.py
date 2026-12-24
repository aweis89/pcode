"""Private session metadata/journal around Harness's native step persistence."""

import asyncio
import hashlib
import json
import logging
import os
import shutil
import sqlite3
import tempfile
import zlib
from collections.abc import Iterator
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing, contextmanager
from copy import deepcopy
from dataclasses import asdict, dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import BinaryIO, Literal
from uuid import uuid4

from filelock import FileLock, Timeout
from pydantic import BaseModel

from pcode.conversation_tree import ConversationTree, TurnNode, side_record
from pcode.diagnostics import error_report, redact, versions
from pcode.session_ids import is_session_selector


class SessionError(ValueError):
    pass


class SessionBusy(SessionError):
    """Another process holds the session's lock."""


class SessionInfo(BaseModel):
    version: Literal[1] = 1
    id: str
    model: str
    workspace: str
    # Preserve project scope even after a linked worktree has been removed.
    project: str | None = None
    # HEAD when the session began, so /diffs still shows work once it is committed.
    start_commit: str | None = None
    created: str
    updated: str
    status: str = "new"
    # Set with /rename; /resume lists and searches it.
    name: str | None = None
    # Asked of the model beside the first turn (`session_naming`); `name` wins.
    title: str | None = None
    # The session this one was copied from (`--fork`, `/fork`); /resume nests it there.
    forked_from: str | None = None
    # The comparison this session belongs to: sessions with the same ID answer the same
    # prompts on different models, and none may change files (`sandbox.READ_ONLY`).
    comparison: str | None = None
    # The /advisor choice made in this session ("" for off), restored on resume
    # and by a host; None leaves the resuming process's choice (or the default).
    advisor: str | None = None
    # The /effort chosen in this session, for `model` only; None follows the level saved for it.
    effort: str | None = None
    # The model team in use (`Team.as_dict`: name, lead, worker), restored on
    # resume and by a host; None when the session runs on a plain model.
    team: dict[str, str] | None = None
    # What Auto chose and why (`AutoPick.as_dict`: model, reason); None when the
    # user picked the model.
    auto: dict[str, str] | None = None
    turns: int = 0
    # Last settled request context label (e.g. "42k/200k") for instant UI preload.
    context: str | None = None
    # Model this session auto-switched away from after hitting a rate limit; cleared
    # when the user explicitly selects a model.
    rate_limit_fallback_from: str | None = None
    # The model that last answered (`provider:name`) when the provider used
    # another than `model`; None while `model` itself answers.
    served_model: str | None = None
    input_tokens: int = 0
    output_tokens: int = 0
    # Defaulted, so a session written before cache accounting still loads.
    cache_read_tokens: int = 0
    cache_write_tokens: int = 0
    packages: dict[str, str]
    # When the session was archived (`archive_session`); listings and pickers
    # hide it until `unarchive_session` clears it. Pcode.app reads it too.
    archived_at: str | None = None

    @property
    def has_activity(self) -> bool:
        """Whether this session has ever started a turn or been named/titled.

        `turns` only counts completed turns, so a session whose first turn is
        still running or was cancelled/interrupted/failed has `turns == 0` yet
        still holds real history and checkpoints.
        """
        return self.turns > 0 or self.status != "new" or bool(self.name or self.title)


def now() -> str:
    return datetime.now(timezone.utc).isoformat()


def session_root() -> Path:
    if value := os.environ.get("PCODE_SESSION_DIR"):
        return Path(value).expanduser()
    state = Path(os.environ.get("XDG_STATE_HOME", Path.home() / ".local" / "state"))
    return state / "pcode" / "sessions"


def _unsaved_workers(directory: str, names: list[str]) -> list[str]:
    """What a fork leaves out of `workers/`: half-written temporaries and symlinks."""
    return [n for n in names if n.startswith(".") or (Path(directory) / n).is_symlink()]


def private_file(path: Path) -> None:
    fd = os.open(path, os.O_CREAT | os.O_APPEND | os.O_WRONLY | getattr(os, "O_NOFOLLOW", 0), 0o600)
    try:
        os.fchmod(fd, 0o600)
    finally:
        os.close(fd)


def read_info(path: Path) -> SessionInfo:
    try:
        info = SessionInfo.model_validate_json((path / "session.json").read_text())
    except OSError, ValueError:
        raise SessionError(
            "Session metadata is unreadable or uses an unsupported format."
        ) from None
    if info.id != path.name:
        raise SessionError("Session ID does not match its directory.")
    return info


def write_info(directory: Path, info: SessionInfo) -> None:
    """Replace `session.json` atomically: interruption cannot leave half a manifest."""
    temporary = None
    try:
        with tempfile.NamedTemporaryFile(mode="w", dir=directory, delete=False) as file:
            temporary = Path(file.name)
            file.write(info.model_dump_json(indent=2))
            file.flush()
            os.fsync(file.fileno())
        temporary.replace(directory / "session.json")
    finally:
        if temporary is not None:
            temporary.unlink(missing_ok=True)


def list_sessions(
    root: Path | None = None, prefix: str = "", *, include_archived: bool = False
) -> list[SessionInfo]:
    """Saved sessions, newest first; only IDs starting with `prefix` if given.

    A directory is named for its session's ID, so a prefix skips reading the
    others: an app pane resuming one of a thousand sessions read them all.
    Archived sessions are left out unless `include_archived`.
    """
    root = root or session_root()
    result = []
    if root.is_dir():
        for path in root.iterdir():
            if path.name.startswith(prefix) and path.is_dir() and not path.is_symlink():
                try:
                    info = read_info(path)
                except SessionError:
                    continue
                if include_archived or not info.archived_at:
                    result.append(info)
    return sorted(result, key=lambda info: info.updated, reverse=True)


def is_open(directory: Path) -> bool:
    """Whether a process holds this session, probed without keeping the lock."""
    lock = FileLock(directory / ".lock", mode=0o600)
    try:
        lock.acquire(timeout=0)
    except Timeout:
        return True
    except OSError:
        return False  # Deleted since it was listed; nothing can hold it now.
    lock.release()
    return False


def _has_transcript(directory: Path) -> bool:
    """Whether `directory/transcript.jsonl` exists and has any recorded bytes."""
    try:
        return (directory / "transcript.jsonl").stat().st_size > 0
    except OSError:
        return False


def sharing(
    workspace: Path, root: Path | None = None, exclude: str | None = None
) -> list[tuple[str, bool]]:
    """Other sessions still using `workspace`, as (ID, open) pairs, excluding `exclude`.

    A copied session (`--fork`, or one whose original was busy) shares that
    original's directory, so tidying a worktree on the way out has to ask this
    first. One counts while it is open or has activity (a turn, name/title, or
    recorded transcript) to resume.
    """
    root = root or session_root()
    home = str(workspace.resolve())
    found = []
    for info in list_sessions(root, include_archived=True):
        if info.workspace != home or info.id == exclude:
            continue
        directory = root / info.id
        running = is_open(directory)
        if running or info.has_activity or _has_transcript(directory):
            found.append((info.id, running))
    return found


@contextmanager
def _closed_session(identity: str, root: Path | None) -> Iterator[Path]:
    """Hold a saved session's lock, so no process opens it meanwhile.

    Refuses a session open in any process: its owner rewrites `session.json`
    and would undo (or race) whatever is done here.
    """
    root = root or session_root()
    directory = root / identity
    if directory.is_symlink() or not directory.is_dir() or directory.parent != root:
        raise SessionError("No such session.")
    lock = FileLock(directory / ".lock", mode=0o600)
    try:
        lock.acquire(timeout=0)
    except Timeout:
        raise SessionError("This session is open in another process.") from None
    try:
        yield directory
    finally:
        lock.release()


def delete_session(identity: str, root: Path | None = None) -> None:
    """Remove a saved session's directory; refuses one open in any process."""
    with _closed_session(identity, root) as directory:
        try:
            info = read_info(directory)
        except SessionError:
            info = None
        shutil.rmtree(directory)
    _forget_stopped(identity)
    if info is not None:
        # By the directory just removed: its refs are keyed by that id.
        forget_refs(info.model_copy(update={"id": identity}))


def archive_session(identity: str, root: Path | None = None) -> SessionInfo:
    """Hide a saved session from listings and archive the board tasks bound to it.

    Reversible with `unarchive_session`; nothing is removed. Like
    `delete_session` it refuses a session open in any process. `updated` is
    kept, so a restored session sorts where it was.
    """
    return _set_archived(identity, root, now())


def unarchive_session(identity: str, root: Path | None = None) -> SessionInfo:
    """Undo `archive_session`: list the session again and restore its tasks."""
    return _set_archived(identity, root, None)


def _set_archived(identity: str, root: Path | None, stamp: str | None) -> SessionInfo:
    with _closed_session(identity, root) as directory:
        info = read_info(directory)
        if bool(info.archived_at) != bool(stamp):
            info = info.model_copy(update={"archived_at": stamp})
            write_info(directory, info)
    if stamp is not None:
        _forget_stopped(info.id)
    # After the manifest, and even when it was already in this state: a task
    # bound since, or a task store update that failed last time, is caught up.
    _archive_tasks(info, archived=stamp is not None)
    return info


def is_archived(identity: str | None, root: Path | None = None) -> bool:
    """Whether `identity`'s manifest marks it archived (False if absent or unreadable)."""
    if not identity:
        return False
    try:
        return bool(read_info((root or session_root()) / identity).archived_at)
    except SessionError, OSError:
        return False


def _forget_stopped(identity: str) -> None:
    """Drop any remembered `/attach` stopped-host entry for `identity`."""
    from pcode.host_protocol import forget_stopped

    try:
        forget_stopped(identity)
    except OSError:
        pass


def _archive_tasks(info: SessionInfo, *, archived: bool) -> None:
    """Mark (or unmark) the board tasks bound to a session `archived: true`.

    Best effort: the session itself is already archived (or restored), and
    running the same command again catches the tasks up.
    """
    from pcode.tasks import TaskError, TaskStore

    try:
        TaskStore(info.project or info.workspace).set_session_fields(
            info.id, {"archived": "true" if archived else ""}
        )
    except (TaskError, OSError) as error:
        verb = "archive" if archived else "restore"
        logging.getLogger(__name__).warning(
            "Could not %s the tasks of session %s: %s", verb, info.id, error
        )


def forget_refs(info: SessionInfo) -> None:
    """Drop the git refs a session kept (its /diffs review checkpoint).

    Best effort: the repository may be gone, and a leftover ref only holds
    objects git would otherwise collect.
    """
    from pcode.git_diff import GitDiffError, forget_session
    from pcode.worktree import session_scope

    try:
        scope = session_scope(info)
        if scope.is_dir():
            forget_session(scope, info.id)
    except GitDiffError, OSError:
        pass


@dataclass
class ToolCall:
    """One settled tool call, summarized the way scrollback summarized it.

    The transcript's own `result` is deliberately left behind: it is most of a
    transcript's bulk (hundreds of KB where the summaries are tens), and the
    tool inspector is where a full result belongs.
    """

    name: str
    detail: str = ""
    failed: bool = False
    elapsed_seconds: float | None = None
    command: str = ""
    exit_code: int | None = None


@dataclass
class Turn:
    """One prompt and the final response it produced, for browsing and search."""

    prompt: str
    response: str = ""
    status: str = "running"  # "complete", "cancelled", "failed", or still "running".
    # Text blocks and settled tool calls in transcript order, so a browsed turn
    # can be replayed in the order it happened. `response` stays the last text
    # block: the session list and the conversation tree want that one alone.
    blocks: list["str | ToolCall"] = field(default_factory=list)
    # A /btw side question journaled beside the conversation (`side_record`).
    side: bool = False


_TURN_KINDS = (
    "turn_started",
    "Message",
    "ToolSummary",
    "turn_completed",
    "turn_cancelled",
    "turn_failed",
)


def session_records(
    info: SessionInfo,
    root: Path | None = None,
    *,
    kinds: tuple[str, ...] = _TURN_KINDS,
):
    """Yield turn-level records without opening or locking the session.

    Raises ``OSError`` when the transcript cannot be read. Transcripts are
    mostly streaming deltas, so only candidate lines are parsed.
    """
    directory = (root or session_root()) / info.id
    path = directory / "transcript.jsonl"
    if directory.is_symlink() or path.is_symlink():
        raise OSError("symlinked session")
    markers = tuple(f'"{kind}"'.encode() for kind in kinds)
    with path.open("rb") as stream:
        for line in stream:
            if not any(marker in line for marker in markers):
                continue
            try:
                record = json.loads(line.decode("utf-8", errors="replace"))
            except ValueError:
                continue
            if isinstance(record, dict) and record.get("kind") in kinds:
                yield record


def session_turns(info: SessionInfo, root: Path | None = None) -> list[Turn] | None:
    """Read every turn in file order; ``None`` when the transcript is unreadable.

    Forked branches are included: reconstructing the active path needs the
    session lock, which the live session holds, and abandoned prompts are
    still worth finding.
    """
    turns: list[Turn] = []
    # By run id: a side question's records land in the middle of a running
    # turn's. Records without one belong to the last ordinary turn started.
    by_run: dict[str, Turn] = {}
    current: Turn | None = None
    try:
        for record in session_records(info, root):
            kind = record["kind"]
            run_id = record.get("run_id")
            if kind == "turn_started":
                prompt = record.get("prompt")
                if not isinstance(prompt, str):
                    continue
                # A /continue retry or provider continuation belongs to the same turn.
                if (
                    current is not None
                    and not side_record(record)
                    and (
                        record.get("continue_kind")
                        or record.get("request")
                        or (record.get("continuation") and (not prompt or current.prompt == prompt))
                    )
                ):
                    current.status = "running"
                    if isinstance(run_id, str):
                        by_run[run_id] = current
                    continue
                turn = Turn(prompt, side=side_record(record))
                turns.append(turn)
                if isinstance(run_id, str):
                    by_run[run_id] = turn
                if not side_record(record):
                    current = turn
                continue
            turn = by_run.get(run_id) if isinstance(run_id, str) else None
            turn = turn or current
            if turn is None:
                continue
            if kind == "Message":
                markdown = record.get("markdown")
                if isinstance(markdown, str):
                    turn.response = markdown
                    turn.blocks.append(markdown)
            elif kind == "ToolSummary":
                elapsed = record.get("elapsed_seconds")
                code = record.get("exit_code")
                turn.blocks.append(
                    ToolCall(
                        str(record.get("name") or ""),
                        str(record.get("detail") or ""),
                        bool(record.get("failed")),
                        elapsed if isinstance(elapsed, (int, float)) else None,
                        str(record.get("command") or ""),
                        code if type(code) is int else None,
                    )
                )
            elif kind == "turn_completed":
                turn.status = "complete"
            elif kind == "turn_cancelled":
                turn.status = "cancelled"
            elif kind == "turn_failed":
                turn.status = "failed"
    except OSError:
        return None
    return turns


def first_prompt(info: SessionInfo, root: Path | None = None) -> str:
    """The first submitted prompt, stopping at the first record so listing stays cheap."""
    try:
        for record in session_records(info, root):
            # A side question is not what the conversation was about.
            if (
                record["kind"] == "turn_started"
                and isinstance(record.get("prompt"), str)
                and record["prompt"]
                and not side_record(record)
            ):
                return record["prompt"]
    except OSError:
        return "(Prompt unavailable)"
    return "(No prompt yet)"


SNAPSHOTS_PER_RUN = 2
"""How many step checkpoints a turn keeps.

Harness saves the whole message history again at every settled step, so a turn
with 300 tool calls stores 300 copies of itself and a session reaches gigabytes.
Nothing here reads them: `history_at` and `recover` both take the newest
snapshot of a run, and a compaction node restores from the conversation tree
instead. The bound keeps the newest two, and Harness widens that retain set to
cover the newest `complete` one when the newest is interrupted, so a crash mid
turn still continues from its last settled step.

What it gives up is rewinding *inside* a turn, which no command offers, and
pre-compaction history for a run, which `history_at` takes from the tree.
"""


def _store_bytes(database: Path) -> int:
    """The store's size including its write-ahead log, where recent writes still live."""
    names = (database.name, database.name + "-wal", database.name + "-shm")
    return sum(
        (database.parent / name).stat().st_size
        for name in names
        if (database.parent / name).is_file()
    )


def compact_snapshots(directory: Path, keep: int = SNAPSHOTS_PER_RUN) -> tuple[int, int]:
    """Shrink one existing session's store, returning its size before and after.

    Sessions written before the retain bound existed keep every step
    checkpoint, and ones written before messages were stored once hold a whole
    history in every row, so this applies the bound and then stores each
    message once, in Harness's form (see `LEGACY_MESSAGE_REFS`).
    Deleting rows alone frees pages for reuse without returning them to the
    filesystem, so it vacuums as well. A gigabyte session takes seconds.

    A session open elsewhere is skipped (its size reported unchanged) rather
    than compacted underneath the process still writing to it.
    """
    database = directory / "steps.sqlite3"
    if not database.is_file():
        return 0, 0
    before = _store_bytes(database)
    lock = FileLock(directory / ".lock", mode=0o600)
    try:
        lock.acquire(timeout=0)
    except Timeout:
        return before, before
    try:
        # Its triggers release the messages of the rows deleted below.
        _ensure_harness_schema(database)
        connection = sqlite3.connect(database)
        try:
            # Mirrors Harness's retain set: the newest `keep` of each run, plus
            # each run's newest settled snapshot, which is the one every read
            # here takes. A row predating the state column counts as complete.
            connection.execute(
                "DELETE FROM snapshots WHERE seq NOT IN ("
                "  SELECT seq FROM ("
                "    SELECT seq, row_number() OVER ("
                "      PARTITION BY run_id ORDER BY seq DESC) AS rank FROM snapshots"
                "  ) WHERE rank <= ?"
                "  UNION SELECT max(seq) FROM snapshots"
                "  WHERE coalesce(state, 'complete') = 'complete' GROUP BY run_id)",
                (keep,),
            )
            _store_rows_once(connection, whole_histories=True)
            connection.commit()
            connection.execute("VACUUM")
            connection.commit()
            # A vacuum in WAL mode rewrites the store into the log; the file on
            # disk only shrinks once that log is folded back and truncated.
            connection.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        finally:
            connection.close()
    except sqlite3.Error, ValueError:
        # A session whose store cannot be rewritten is left exactly as it was.
        return before, _store_bytes(database)
    finally:
        lock.release()
    return before, _store_bytes(database)


def resolve_session(selector: str, root: Path | None = None, workspace: Path | None = None) -> Path:
    """Resolve an ID/prefix, or the newest session, optionally scoped to a workspace."""
    root = root or session_root()
    if not is_session_selector(selector):
        raise SessionError("Use a session ID from --sessions, or omit it for the latest.")
    if selector != "latest":
        # An ID names an archived session as well; "latest" never picks one.
        sessions = list_sessions(root, selector, include_archived=True)
        matches = [s for s in sessions if s.id.startswith(selector)]
    elif workspace is None:
        matches = list_sessions(root)[:1]
    else:
        # "Latest" means this checkout's newest session, never another repo's.
        home = str(workspace.resolve())
        sessions = list_sessions(root)
        matches = [s for s in sessions if s.workspace == home][:1]
        if not matches:
            raise SessionError(f"No saved session for {home}; use --sessions to pick one.")
    if len(matches) != 1:
        raise SessionError("Session not found or prefix is ambiguous; use --sessions.")
    return root / matches[0].id


LEGACY_MESSAGE_REFS = "pcode_message_refs"
"""Key of a snapshot row pcode wrote while it stored messages once by itself.

Such a row lists its messages by hash, with their compressed bodies in
`pcode_messages`. Harness now stores each message once itself
(`snapshot_messages` and `snapshot_message_refs`), so `adopt_legacy_messages`
moves those rows into Harness's form the first time a session is opened.
"""

# Hashes per lookup, under SQLite's lowest default host-parameter limit.
_LOOKUP_CHUNK = 500


def _legacy_refs(text: str) -> list[str] | None:
    """The hashes a legacy pcode row lists, or None for any other row."""
    if not text.lstrip().startswith("{"):
        return None
    try:
        data = json.loads(text)
    except ValueError:
        return None
    if not isinstance(data, dict) or LEGACY_MESSAGE_REFS not in data:
        return None
    refs = data[LEGACY_MESSAGE_REFS]
    if not isinstance(refs, list) or not all(isinstance(key, str) for key in refs):
        raise ValueError("snapshot row has malformed message references")
    return refs


def _legacy_messages(connection: sqlite3.Connection, hashes: list[str]) -> list:
    """The messages a legacy row lists, from `pcode_messages`, None for one lost or corrupt."""
    distinct = list(set(hashes))
    bodies: dict[str, bytes] = {}
    for start in range(0, len(distinct), _LOOKUP_CHUNK):
        chunk = distinct[start : start + _LOOKUP_CHUNK]
        marks = ",".join("?" * len(chunk))
        bodies.update(
            connection.execute(
                f"SELECT hash, body FROM pcode_messages WHERE hash IN ({marks})", chunk
            ).fetchall()
        )
    messages = []
    for key in hashes:
        try:
            messages.append(json.loads(zlib.decompress(bodies[key])))
        except KeyError, zlib.error, ValueError:
            messages.append(None)
    return messages


def snapshot_messages_json(connection: sqlite3.Connection, seq: int, text: str) -> str:
    """Snapshot row `seq`'s messages as a JSON list, whichever form the row is in.

    For read-only tools that query `snapshots` directly; the store's own reads
    already do this. Raises ValueError for a row missing a stored message.
    """
    if not text.lstrip().startswith("{"):
        return text
    refs = _legacy_refs(text)
    if refs is not None:
        messages = _legacy_messages(connection, refs)
        if None in messages:
            raise ValueError("snapshot references messages the store does not hold")
        return json.dumps(messages)
    expected = json.loads(text).get("stored_messages")
    if not isinstance(expected, int):
        raise ValueError("snapshot row holds neither messages nor references")
    found = [
        message
        for (message,) in connection.execute(
            "SELECT m.message FROM snapshot_message_refs r"
            " LEFT JOIN snapshot_messages m ON m.sha256 = r.sha256"
            " WHERE r.snapshot_seq = ? ORDER BY r.position",
            (seq,),
        )
        if message is not None
    ]
    if len(found) != expected:
        raise ValueError(f"snapshot is missing {expected - len(found)} stored messages")
    return "[" + ",".join(found) + "]"


def _store_once(connection: sqlite3.Connection, seq: int, messages: list) -> None:
    """Rewrite snapshot `seq` to reference its messages, as Harness writes a row.

    Harness's on-disk form, which it keeps reading: each message's compact JSON
    once in `snapshot_messages` under its SHA-256, the row's order in
    `snapshot_message_refs`, and only a count in the row itself. A None (a
    message a legacy row lost) is counted but not stored, so Harness reports
    that row as missing messages and reads every other row as usual.

    Legacy bodies were written with sorted keys, so they hash differently from
    the same message as Harness writes it: a migrated session stores its
    history once more when it continues, then never again.
    """
    keyed = []
    for message in messages:
        if message is None:
            continue
        text = json.dumps(message, separators=(",", ":"))
        keyed.append((hashlib.sha256(text.encode()).hexdigest(), text))
    # Refs first: Harness's trigger drops a message once nothing references it.
    connection.execute("DELETE FROM snapshot_message_refs WHERE snapshot_seq = ?", (seq,))
    connection.executemany(
        "INSERT OR IGNORE INTO snapshot_messages (sha256, message) VALUES (?, ?)", keyed
    )
    connection.executemany(
        "INSERT INTO snapshot_message_refs (snapshot_seq, position, sha256) VALUES (?, ?, ?)",
        [(seq, position, sha256) for position, (sha256, _) in enumerate(keyed)],
    )
    connection.execute(
        "UPDATE snapshots SET messages = ? WHERE seq = ?",
        (json.dumps({"stored_messages": len(messages)}), seq),
    )


def _has_table(connection: sqlite3.Connection, name: str) -> bool:
    query = "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?"
    return connection.execute(query, (name,)).fetchone() is not None


def _ensure_harness_schema(database: Path) -> None:
    """Have Harness create or migrate its tables, through a read that needs them.

    Runs on its own loop in a worker thread, so it works whether or not the
    caller is already inside one.
    """
    from pydantic_ai_harness.step_persistence import SqliteStepStore

    store = SqliteStepStore(database=database, media_store=None)
    with ThreadPoolExecutor(max_workers=1) as pool:
        pool.submit(asyncio.run, store.get_run(run_id="")).result()


def _store_rows_once(connection: sqlite3.Connection, *, whole_histories: bool) -> None:
    """Move legacy pcode rows (and, if asked, whole-history rows) into Harness's form.

    Needs Harness's tables (`_ensure_harness_schema`). Only safe while no store
    has the session open. A row it cannot read stays as it was, and only that
    row fails to load.
    """
    legacy = _has_table(connection, "pcode_messages")
    for (seq,) in connection.execute("SELECT seq FROM snapshots").fetchall():
        # One row at a time: a single whole-history row can hold tens of megabytes.
        (text,) = connection.execute(
            "SELECT messages FROM snapshots WHERE seq = ?", (seq,)
        ).fetchone()
        if not isinstance(text, str):
            continue
        if text.lstrip().startswith("{"):
            try:
                refs = _legacy_refs(text) if legacy else None
            except ValueError:
                continue  # Malformed references: left for Harness to refuse.
            if refs is None:
                continue  # Already Harness's form.
            messages = _legacy_messages(connection, refs)
        elif whole_histories:
            try:
                messages = json.loads(text)
            except ValueError:
                continue
            if not isinstance(messages, list):
                continue  # Not a shape Harness writes; left for its reader to judge.
        else:
            continue
        _store_once(connection, seq, messages)
    if legacy:
        connection.execute("DROP TABLE pcode_messages")


def _snapshot_count(database: Path) -> int:
    try:
        with closing(sqlite3.connect(database)) as connection:
            if not _has_table(connection, "snapshots"):
                return 0
            return connection.execute("SELECT count(*) FROM snapshots").fetchone()[0]
    except sqlite3.Error:
        return 0


def adopt_legacy_messages(database: Path) -> None:
    """Move a session's own message store into Harness's, once. Call under the session lock.

    A row that lost a message moves too, marked as missing it, so only that
    snapshot fails to load, as before. A store SQLite cannot rewrite is left as
    it was, and the session still opens.
    """
    if not database.is_file():
        return
    connection = sqlite3.connect(database)
    try:
        if not _has_table(connection, "pcode_messages"):
            return
        _ensure_harness_schema(database)
        _store_rows_once(connection, whole_histories=False)
        connection.commit()
    except sqlite3.Error:
        connection.rollback()
    finally:
        connection.close()


def _parse(line: bytes) -> dict | None:
    """One journal line as a record; anything else (torn, foreign) is skipped."""
    try:
        record = json.loads(line.decode("utf-8", errors="replace"))
    except ValueError:
        return None
    return record if isinstance(record, dict) else None


class SessionJournal:
    """A session's conversation, readable without owning it.

    `read` never locks or writes, so a terminal can display a session that a
    host process holds open and keeps appending to; `refresh` follows it.
    """

    def __init__(self, directory: Path, info: SessionInfo) -> None:
        if directory.is_symlink():
            raise SessionError("Refusing a symlinked session directory.")
        self.directory = directory
        self.info = info
        # The session this one was copied from because that one was open.
        self.forked_from: str | None = None
        # True when the copy was asked for (`--fork`) rather than forced by a lock.
        self.fork_requested = False
        # The prompt of the turn the original was still running when a fork made
        # without a prompt was copied from it. The copy rests before that turn, so
        # whoever shows it offers this back to edit and send. Cleared once the
        # copy starts a turn or moves in its tree.
        self.fork_draft = ""
        self.tree = ConversationTree(journaled=True)
        # End of the last complete journal line fed to `tree`, and which file it
        # was in, so a replaced journal is rebuilt rather than read mid-record.
        self._offset = 0
        self._journal_id: tuple[int, int] | None = None

    @classmethod
    def read(cls, directory: Path) -> "SessionJournal":
        """Open a session read-only, even while another process holds and writes it."""
        if directory.is_symlink():
            raise SessionError("Refusing a symlinked session directory.")
        journal = cls(directory, read_info(directory))
        journal._follow()
        return journal

    def refresh(self) -> bool:
        """Catch up with what the owner has written since; whether anything changed."""
        changed = self._follow()
        info = read_info(self.directory)
        if info != self.info:
            self.info = info
            changed = True
        return changed

    def _follow(self) -> bool:
        """Feed `tree` the complete lines appended since the last call.

        A final line without its newline may still be being written, so it is
        left for the next call to read whole.
        """
        path = self.directory / "transcript.jsonl"
        try:
            file = path.open("rb")
        except FileNotFoundError:
            return False
        with file:
            stat = os.fstat(file.fileno())
            identity = (stat.st_dev, stat.st_ino)
            changed = False
            if identity != self._journal_id or stat.st_size < self._offset:
                changed = self._offset > 0 or self._journal_id is not None
                self.tree = ConversationTree(journaled=True)
                self._offset = 0
                self._journal_id = identity
            file.seek(self._offset)
            for line in file:
                if not line.endswith(b"\n"):
                    break
                self._offset += len(line)
                changed = True
                if (record := _parse(line)) is not None:
                    self.tree.consume(record)
        return changed

    def journal_size(self) -> int:
        """Where the next record will start; `end` for records written before now."""
        return (self.directory / "transcript.jsonl").stat().st_size

    def records(self, end: int | None = None):
        """Read intact records; a hard kill may leave a torn final append.

        `end` stops at a `journal_size()` taken earlier, so a turn still being
        written can be left out of what is read.
        """
        with (self.directory / "transcript.jsonl").open("rb") as file:
            consumed = 0
            for line in file:
                consumed += len(line)
                if end is not None and consumed > end:
                    return
                if (record := _parse(line)) is not None:
                    yield record

    def checkpoint_history(self, identity: str) -> list:
        """The history compaction checkpoint `identity` saved, read from the journal.

        The tree keeps none of them (`ConversationTree.journaled`); /tree and
        resume read the one they land on. Only lines that could be it are parsed.
        """
        from pydantic_ai.messages import ModelMessagesTypeAdapter

        kind, needle = b'"compaction_checkpoint"', json.dumps(identity).encode()
        found = None
        with (self.directory / "transcript.jsonl").open("rb") as file:
            for line in file:
                if kind not in line or needle not in line:
                    continue
                record = _parse(line)
                if (
                    record is not None
                    and record.get("kind") == "compaction_checkpoint"
                    and record.get("node_id") == identity
                ):
                    # The last one wins, as it does in the tree.
                    found = record["messages"]
        if found is None:
            raise SessionError("The compaction checkpoint is missing; branch unchanged.")
        return ModelMessagesTypeAdapter.validate_python(found)

    def active_records(self, end: int | None = None):
        """Records on the selected branch, by the turn each one names.

        `recording` is the pre-run-id fallback: in an older journal a record
        belongs to the last turn started before it, which is only true because
        those sessions could never have two turns open at once.
        """
        selected = set(self.tree.path(self.tree.active))
        recording = None
        for record in self.records(end):
            if record.get("kind") == "turn_started" and not side_record(record):
                recording = record.get("run_id")
            if not self.tree.nodes or (record.get("run_id") or recording) in selected:
                yield record

    def latest_plan(self) -> list[dict]:
        """Recover UI/tool state even when the last update predates replay's limit."""
        if self.tree.nodes:
            return deepcopy(self.tree.nodes[self.tree.active].plan) if self.tree.active else []
        items = []
        for record in self.active_records():
            if record.get("kind") == "PlanUpdated":
                items = record["items"]
        return items

    def tool_events(self):
        """Stream tool lifecycle records independently of the transcript replay limit."""
        for record in self.active_records():
            if record.get("kind") in {
                "ToolStarted",
                "ToolSummary",
                "turn_started",
                "turn_completed",
                "turn_cancelled",
                "turn_failed",
            }:
                yield record

    def transcript_records(self, end: int | None = None):
        """Stream active-path display records; Transcript owns the retention budget.

        Only unfinished text is buffered. Flush thinking before interleaved display
        records, as live output does, and don't repeat it at the completion marker.
        A sub-agent's call is not one: it is written beneath its delegate, and a
        background worker's calls arrive in the middle of a thought.
        """
        partial = ""
        thinking = ""
        thinking_streamed = False
        for record in self.active_records(end):
            kind = record.get("kind")
            if kind == "ThinkingDelta":
                thinking += record["text"]
                thinking_streamed = True
                continue
            if kind not in {
                "Thinking",
                "TextDelta",
                "Message",
                "ToolSummary",
                "JobFinished",
                "EditCompleted",
                "CacheBust",
                "RunWarning",
                "steering",
                "turn_started",
                "turn_completed",
                "turn_failed",
                "turn_cancelled",
            }:
                continue
            # Rows that land whenever a sub-agent or background job reports,
            # not where the model is: live, they never split a thought.
            if (kind in {"ToolSummary", "EditCompleted"} and record.get("parent_call_id")) or (
                kind in {"ToolSummary", "JobFinished"} and record.get("execution") == "background"
            ):
                yield record
                continue
            if thinking:
                yield {"kind": "thinking_partial", "text": thinking}
                thinking = ""
            if kind == "Thinking":
                if not thinking_streamed:
                    yield record
                thinking_streamed = False
            elif kind == "TextDelta":
                thinking_streamed = False
                partial += record["text"]
            elif kind == "Message":
                thinking_streamed = False
                partial = ""
                yield record
            elif kind.startswith("turn_"):
                thinking_streamed = False
                if partial:
                    yield {"kind": "partial", "markdown": partial}
                    partial = ""
                yield record
            else:
                yield record
        if thinking:
            yield {"kind": "thinking_partial", "text": thinking}
        if partial:
            yield {"kind": "partial", "markdown": partial}


class SavedSession(SessionJournal):
    """The one process that owns a session: holds its lock and writes it."""

    def __init__(self, directory: Path, info: SessionInfo) -> None:
        super().__init__(directory, info)
        directory.chmod(0o700)
        self._journal_path = directory / "transcript.jsonl"
        self._journal: BinaryIO | None = None
        self._journal_stat: os.stat_result
        # Each append re-checks the journal's identity by name. On macOS, looking
        # up a name in an open directory costs ~1 us; a full path costs ~20 us.
        self._dir_fd: int | None = None
        # Set by a repair: shown once on resume, which may then skip turns it emptied.
        self.repair_notice: str | None = None
        self._repaired = False
        # Not thread-local: `is_locked` must say this process holds it from any
        # thread (`worktree._reopened_elsewhere`).
        self.lock = FileLock(directory / ".lock", mode=0o600, thread_local=False)
        try:
            self.lock.acquire(timeout=0)
        except Timeout:
            raise SessionBusy("This session is already open in another process.") from None
        try:
            if os.stat in os.supports_dir_fd:
                self._dir_fd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY)
            for name in ("steps.sqlite3", "transcript.jsonl", "session.json"):
                private_file(directory / name)
            self._repair_store_if_damaged()
            adopt_legacy_messages(directory / "steps.sqlite3")
            from pcode.step_store import PrivateStepStore

            self.store = PrivateStepStore(
                database=directory / "steps.sqlite3",
                max_snapshots_per_run=SNAPSHOTS_PER_RUN,
            )
            for record in self.records():
                self.tree.consume(record)
        except BaseException:
            self._close_dir()
            self.lock.release()
            raise

    @classmethod
    def create(
        cls, model: str, workspace: Path, root: Path | None = None, identity: str | None = None
    ):
        """Create a session; `identity` lets a worktree named before the session share its ID."""
        root = root or session_root()
        root.mkdir(mode=0o700, parents=True, exist_ok=True)
        identity = identity or str(uuid4())
        directory = root / identity
        directory.mkdir(mode=0o700)
        from pcode.worktree import head_commit, project_checkout

        project = project_checkout(workspace)
        info = SessionInfo(
            id=identity,
            project=str(project) if project else None,
            start_commit=head_commit(workspace) if project else None,
            model=model,
            workspace=str(workspace.resolve()),
            created=now(),
            updated=now(),
            packages=versions(),
        )
        session = cls(directory, info)
        try:
            session.save_info()
        except BaseException:
            session.close()
            raise
        return session

    @classmethod
    def open(
        cls,
        selector: str,
        root: Path | None = None,
        workspace: Path | None = None,
        *,
        fork_if_open: bool = False,
        fork: bool = False,
        fork_turn: str | None = None,
        fork_keep_turn: bool = False,
    ):
        """Open a session; `fork_if_open` continues a copy of one open elsewhere.

        `fork` always continues a copy, leaving the original as it was.
        With `fork_turn`, the copy selects that turn ID as its active branch tip.
        Otherwise a turn the original is still running is handed back as a draft
        (`SavedSession.fork`), unless `fork_keep_turn` says a prompt follows.
        """
        path = resolve_session(selector, root, workspace)
        if fork:
            session = cls.fork(path, turn_id=fork_turn, edit_running=not fork_keep_turn)
            if session.info.comparison:
                # Forking an answer is how work on it starts: a session of its own.
                session.info.comparison = None
                session.save_info(touch=False)
            session.fork_requested = True
            return session
        try:
            return cls(path, read_info(path))
        except SessionBusy:
            if not fork_if_open:
                raise
        return cls.fork(path)

    @classmethod
    def fork(cls, source: Path, *, turn_id: str | None = None, edit_running: bool = False):
        """Copy a session, which another process may be writing, to continue it separately.

        Nothing here takes the source's lock or writes to its directory. The
        journal is copied before the step store, so every turn the copied
        journal calls finished already has its checkpoint in the copied store,
        and the store may be a step ahead of the journal but never behind it. A
        torn final journal line is skipped on read, as after a crash.

        A turn still running in the source is copied the way a crash leaves
        one: recovery continues from its last settled step, or from the turn
        before it when it has settled none, and `/continue` carries it on.

        With `edit_running` the copy rests before that turn instead, as `/tree`
        does for a prompt picked to edit, and `fork_draft` holds its prompt. The
        turn's steps so far stay in the copy's tree, off the active branch. Only
        a source some process holds open counts as running: a turn a crash left
        unfinished stays the copy's tip for `/continue`, as it always has.

        Either way the copy is not running anything, so it never keeps the
        source's `running` status.
        """
        for name in ("session.json", "transcript.jsonl", "steps.sqlite3"):
            if (source / name).is_symlink() or not (source / name).is_file():
                raise SessionError("The session to copy is missing or symlinked.")
        info = read_info(source)
        live = edit_running and is_open(source)
        identity = str(uuid4())
        directory = source.parent / identity
        directory.mkdir(mode=0o700)
        try:
            for name in ("transcript.jsonl", "steps.sqlite3"):
                private_file(directory / name)
            shutil.copyfile(source / "transcript.jsonl", directory / "transcript.jsonl")
            # The backup API reads one consistent snapshot of a WAL store that
            # its owner keeps writing; a file copy could tear it.
            origin = sqlite3.connect(source / "steps.sqlite3")
            try:
                copy = sqlite3.connect(directory / "steps.sqlite3")
                try:
                    origin.backup(copy)
                finally:
                    copy.close()
            finally:
                origin.close()
            # Saved workers, so the copy can follow up on them too. Each file is
            # replaced whole when written, so a copy never sees one torn.
            workers = source / "workers"
            if workers.is_dir() and not workers.is_symlink():
                shutil.copytree(workers, directory / "workers", ignore=_unsaved_workers)
            # Its sub-agent choices. A source without any follows the default until
            # the copy is opened, which pins it.
            policy = source / "agents.json"
            if policy.is_file() and not policy.is_symlink():
                private_file(directory / policy.name)
                shutil.copyfile(policy, directory / policy.name)
            stamp = now()
            updates: dict[str, object] = {
                "id": identity,
                "created": stamp,
                "updated": stamp,
                "packages": versions(),
                "forked_from": source.name,
                # A copy is a new session in use, not part of the archive.
                "archived_at": None,
            }
            if turn_id is not None:
                updates["context"] = None
            info = info.model_copy(update=updates)
            session = cls(directory, info)
        except BaseException:
            shutil.rmtree(directory, ignore_errors=True)
            raise
        session.forked_from = source.name
        try:
            if turn_id is not None:
                try:
                    session.tree.path(turn_id)
                except ValueError as error:
                    raise SessionError(
                        f"Unknown turn {turn_id!r} in session {source.name}."
                    ) from error
                session.append("tree_selected", node_id=turn_id, sync=True)
            elif live and (running := session._unanswered_prompt()) is not None:
                session.append("tree_selected", node_id=running.parent, sync=True)
                session.fork_draft = running.prompt
                session.info.context = None  # The source's label counted that turn.
            if session.info.status == "running":
                session.info.status = session._resting_status()
            # Written last: until the manifest exists, listings skip the copy.
            session.save_info()
        except BaseException:
            session.abandon()
            raise
        return session

    def _unanswered_prompt(self) -> TurnNode | None:
        """The active turn, when it is a prompt of the user's with no ending recorded.

        Not a `/continue`: that turn's parent is the turn it carries on, which
        sending its request again would leave unanswered above the new one.
        """
        node = self.tree.nodes.get(self.tree.active) if self.tree.active else None
        if node is None or node.kind != "turn" or node.status != "interrupted":
            return None
        if node.continuation or node.request or not node.prompt:
            return None
        return node

    def _resting_status(self) -> str:
        """The manifest status of a session that is running nothing: its active turn's."""
        node = self.tree.nodes.get(self.tree.active) if self.tree.active else None
        if node is None:
            return "new"
        # A turn the copy cut short did not fail here, so it rests as a cancelled
        # one does: lists that mark `interrupted` as failed stay quiet about it.
        return {"completed": "complete", "interrupted": "cancelled"}.get(node.status, node.status)

    def abandon(self) -> None:
        """Close after a resume that did not go ahead; a copy made for it is removed."""
        try:
            if self.forked_from:
                shutil.rmtree(self.directory, ignore_errors=True)
        finally:
            self.close()

    def save_info(self, *, touch: bool = True) -> None:
        """Write the manifest; `touch=False` keeps `updated`, the /resume sort and date."""
        if touch:
            self.info.updated = now()
        write_info(self.directory, self.info)

    def append(self, kind: str, *, sync: bool = False, **data) -> None:
        record = {"version": 1, "time": now(), "kind": kind, **data}
        # Conversation content is intentionally retained losslessly. The directory
        # is private; credentials/transport headers are never passed to this API.
        line = (json.dumps(record, ensure_ascii=False) + "\n").encode("utf-8")
        try:
            file = self._journal_writer()
            file.write(line)
            file.flush()  # Mirrors and mid-turn readers must see each complete line.
            if sync:
                os.fsync(file.fileno())
        except BaseException:
            self._close_journal()  # Check for a partial write on the next append.
            raise

        self.tree.consume(record)

    def _journal_writer(self) -> BinaryIO:
        """Reuse the locked owner's writer, but always check the actual last byte."""
        file = self._journal
        try:
            if self._dir_fd is None:
                stat = self._journal_path.stat()
            else:
                stat = os.stat(self._journal_path.name, dir_fd=self._dir_fd)
        except FileNotFoundError:
            stat = None  # Recreate it below, just as on first append.
        if file is None or stat is None or not os.path.samestat(stat, self._journal_stat):
            self._close_journal()
            self._journal = file = self._journal_path.open("ab+")
            self._journal_stat = stat = os.fstat(file.fileno())

        # A rewrite can preserve size and timestamps. Read through the descriptor
        # without moving the writer's cursor or relying on its buffered reads.
        if stat.st_size and os.pread(file.fileno(), 1, stat.st_size - 1) != b"\n":
            file.write(b"\n")
        return file

    def _close_journal(self) -> None:
        if self._journal is not None:
            file, self._journal = self._journal, None
            file.close()

    def _close_dir(self) -> None:
        if self._dir_fd is not None:
            fd, self._dir_fd = self._dir_fd, None
            os.close(fd)

    def record_error(
        self,
        error: BaseException,
        *,
        run_id: str,
        provider_context: dict[str, str] | None = None,
        detail: str = "",
    ) -> Path | None:
        """Append the traceback the transcript's bounded `error` summary cannot carry.

        A type and a message name the symptom; only frames name the line. This
        is a separate append-only file rather than a transcript record so a
        crash loop cannot push conversation history out of a replay window, and
        so nothing that renders the transcript has to filter it out.

        Diagnostics must never replace the failure being diagnosed: a directory
        that has gone away or read-only is silently accepted.
        """
        path = self.directory / "errors.log"
        try:
            private_file(path)
            with path.open("a", encoding="utf-8") as file:
                file.write(f"--- {now()} run {run_id} ---\n")
                if detail:
                    file.write(redact(detail) + "\n")
                if provider_context:
                    file.write(
                        "Configured provider: " + redact(json.dumps(provider_context)) + "\n"
                    )
                file.write(f"{error_report(error)}\n")
        except OSError:
            return None
        return path

    def event(self, event, *, run_id: str = "") -> None:
        """Record a display event, named with the turn that produced it.

        Turn membership used to be inferred from file order, which only holds
        while one turn runs at a time. An event that names its own run (tool
        events already do) keeps that name; everything else takes the caller's.
        """
        data = asdict(event)
        data["run_id"] = data.get("run_id") or run_id
        self.append(type(event).__name__, **data)

    def refresh(self) -> bool:
        """The owner's tree and manifest are already current, and hold unsaved state
        (navigation, unsaved turns' history) that re-reading the files would drop."""
        return False

    async def history_at(self, identity: str | None, *, older_if_missing: bool = False):
        """The history to continue `identity` from.

        `older_if_missing` is only for resuming right after a repair, which can
        drop every checkpoint of a turn (`store_repair`): continue from the
        newest earlier one rather than not at all. Anywhere else a missing
        checkpoint is an error, never a silent jump to another turn.
        """
        path = self.tree.path(identity)
        for run_id in reversed(path):
            node = self.tree.nodes[run_id]
            if node.kind == "compaction":
                if node.history is None:
                    # Scans the journal; keep a long session's host responsive.
                    return await asyncio.to_thread(self.checkpoint_history, run_id)
                return deepcopy(node.history)
            # Never opt into interrupted snapshots with pending tool calls.
            snapshot = await self.store.latest_snapshot(run_id=run_id)
            if snapshot is not None:
                return snapshot.messages
            if self.tree.nodes[run_id].status == "completed" and not older_if_missing:
                raise SessionError("The selected turn's checkpoint is missing; branch unchanged.")
        return []

    async def recover(self, *, repair: bool = False):
        """Restore settled history without replaying tools or resolving their effects.

        Interrupted tools may have changed the workspace. Keep their ledger entries
        intact for diagnostics, but do not require review to continue the session.

        With `repair` (only at startup, while nothing else writes the store),
        damage the open-time probe missed and that surfaces here, on the first
        full read, is repaired once and the read retried (see `pcode.store_repair`).
        """
        from pcode.store_repair import is_corruption

        try:
            try:
                return await self._recover(older_if_missing=repair and self._repaired)
            except (sqlite3.DatabaseError, ValueError) as error:
                if not (repair and is_corruption(error)):
                    raise
                await asyncio.to_thread(self._repair_store)
            return await self._recover(older_if_missing=True)
        finally:
            if repair:
                self._repaired = False

    def _repair_store_if_damaged(self) -> None:
        from pcode.store_repair import readable

        database = self.directory / "steps.sqlite3"
        if database.is_file() and not readable(database):
            self._repair_store()

    def _repair_store(self) -> None:
        """Rebuild the damaged store under this owner's lock, or explain why it can't be."""
        from pcode.store_repair import StoreRepairError, repair

        try:
            damaged = repair(self.directory / "steps.sqlite3")
        except StoreRepairError as error:
            raise SessionError(str(error)) from error
        store = getattr(self, "store", None)
        if store is not None:
            # Tables `.recover` could not place come back missing: recreate them.
            store._schema_ready = False
            if store._media_store is not None:
                store._media_store._schema_ready = False
        self._repaired = True
        outcome = (
            "it resumes from its last complete step"
            if _snapshot_count(self.directory / "steps.sqlite3")
            else "none of its earlier context could be saved, so the model starts without it"
        )
        self.repair_notice = (
            "This session's history store was damaged (likely by a crash) and has been rebuilt; "
            f"{outcome}. The original is kept at {damaged}."
        )

    async def _recover(self, *, older_if_missing: bool = False):
        if self.tree.nodes:
            return await self.history_at(self.tree.active, older_if_missing=older_if_missing)
        # Compatibility with sessions whose journal predates run IDs. Delegated
        # runs are stored too, and a sub-agent's history is not this conversation.
        runs = [
            run
            for run in await self.store.list_runs(conversation_id=self.info.id)
            if run.parent_run_id is None
        ]
        for run in reversed(runs):
            snapshot = await self.store.latest_snapshot(run_id=run.run_id)
            if snapshot is not None:
                return snapshot.messages
        return []

    def is_empty(self) -> bool:
        """Whether this session has never had a turn, title, or transcript event."""
        return (
            not self.info.has_activity
            and not self.tree.nodes
            and not _has_transcript(self.directory)
        )

    def close(self) -> None:
        try:
            self._close_journal()
        finally:
            try:
                self._close_dir()
            finally:
                self.lock.release()
