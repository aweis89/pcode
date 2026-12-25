"""Recovering a session whose step database a crash corrupted."""

import asyncio
import shutil
import sqlite3

import pytest
from pydantic_ai.messages import ModelRequest, ModelResponse, TextPart, UserPromptPart
from pydantic_ai_harness.step_persistence import ContinuableSnapshot

from pcode import store_repair
from pcode.sessions import SavedSession
from pcode.step_store import PrivateStepStore

CLI = shutil.which("sqlite3")
needs_cli = pytest.mark.skipif(CLI is None, reason="needs the sqlite3 shell")
# Salvaging a physically damaged file needs `.recover`, compiled out of some shells.
needs_recover = pytest.mark.skipif(
    CLI is None or not store_repair.supports_recover(CLI), reason="needs sqlite3 .recover"
)


def save_steps(store, run_id: str, steps: int) -> None:
    async def build() -> None:
        history: list = [ModelRequest(parts=[UserPromptPart(content="start")])]
        for index in range(steps):
            history.append(ModelResponse(parts=[TextPart(f"step {index}")]))
            await store.save_snapshot(
                ContinuableSnapshot(run_id=run_id, step_index=index, messages=list(history))
            )

    asyncio.run(build())


def latest(store, run_id: str):
    return asyncio.run(store.latest_snapshot(run_id=run_id))


def corrupt_page(database, page: int, offset: int = 0) -> None:
    size = sqlite3.connect(database).execute("PRAGMA page_size").fetchone()[0]
    with database.open("r+b") as file:
        file.seek((page - 1) * size + offset)
        file.write(b"\xff\xff\xff\xff")


def test_step_store_connections_flush_through_the_drive_cache(tmp_path):
    store = PrivateStepStore(database=tmp_path / "steps.sqlite3")
    conn = store._open()
    media = store._media_store._open()
    try:
        for connection in (conn, media):
            assert connection.execute("PRAGMA fullfsync").fetchone()[0] == 1
            assert connection.execute("PRAGMA checkpoint_fullfsync").fetchone()[0] == 1
    finally:
        conn.close()
        media.close()


@needs_recover
def test_repair_drops_the_torn_snapshot_and_keeps_the_rest(tmp_path):
    database = tmp_path / "steps.sqlite3"
    store = PrivateStepStore(database=database)
    save_steps(store, "run", 3)
    conn = sqlite3.connect(database)
    newest = conn.execute("SELECT max(seq) FROM snapshots").fetchone()[0]
    # What a crash mid-write leaves: the newest snapshot lost one of its messages.
    conn.execute(
        "DELETE FROM snapshot_message_refs WHERE snapshot_seq = ? AND position = 1", (newest,)
    )
    (root,) = conn.execute(
        "SELECT rootpage FROM sqlite_master WHERE name = 'tool_effects'"
    ).fetchone()
    conn.commit()
    conn.close()
    corrupt_page(database, root)

    damaged = store_repair.repair(database)

    assert damaged.exists() and damaged.name.startswith("steps.sqlite3.corrupt-")
    assert store_repair.readable(database)
    snapshot = latest(PrivateStepStore(database=database), "run")
    assert snapshot.step_index == 1
    assert len(snapshot.messages) == 3
    names = {row[0] for row in sqlite3.connect(database).execute("SELECT name FROM sqlite_master")}
    assert "lost_and_found" not in names


def test_repair_keeps_a_snapshot_whose_first_messages_a_newer_one_holds(tmp_path):
    """Harness stores a run's older snapshot as its difference from the newer one."""
    from pcode.sessions import snapshot_messages

    database = tmp_path / "steps.sqlite3"
    store = PrivateStepStore(database=database)
    save_steps(store, "run", 3)
    with sqlite3.connect(database) as conn:
        older, newest = [s for (s,) in conn.execute("SELECT seq FROM snapshots ORDER BY seq")][-2:]
        whole = snapshot_messages(conn, older)
        shared = len(whole) - 1
        conn.execute(
            "UPDATE snapshots SET base_seq = ?, prefix_len = ? WHERE seq = ?",
            (newest, shared, older),
        )
        # Drops only references: the newest snapshot still holds these messages.
        conn.execute(
            "DELETE FROM snapshot_message_refs WHERE snapshot_seq = ? AND position < ?",
            (older, shared),
        )
        assert snapshot_messages(conn, older) == whole
        assert store_repair._drop_incomplete_snapshots(conn) == 0

        # The newest loses a message past the shared ones: only it goes.
        conn.execute(
            "DELETE FROM snapshot_message_refs WHERE snapshot_seq = ? AND position = ?",
            (newest, len(whole)),
        )
        assert store_repair._drop_incomplete_snapshots(conn) == 1
        assert snapshot_messages(conn, older) == whole
    assert latest(PrivateStepStore(database=database), "run").step_index == 1


@needs_recover
def test_opening_a_session_rebuilds_an_unreadable_store(tmp_path):
    saved = SavedSession.create("", tmp_path, tmp_path / "sessions")
    save_steps(saved.store, "run", 2)
    identity, directory = saved.info.id, saved.directory
    saved.close()
    database = directory / "steps.sqlite3"
    # Damage the schema page, as a hard reboot did: SQLite refuses the file outright.
    corrupt_page(database, 1, offset=100)
    assert not store_repair.readable(database)

    reopened = SavedSession.open(identity, tmp_path / "sessions")
    try:
        assert reopened.repair_notice and "rebuilt" in reopened.repair_notice
        assert list(directory.glob("steps.sqlite3.corrupt-*"))
        assert store_repair.readable(database)
        # The store works again, schema and all.
        save_steps(reopened.store, "next", 1)
        assert latest(reopened.store, "next").step_index == 0
    finally:
        reopened.close()


@needs_cli
def test_a_lost_shared_message_falls_back_to_the_previous_turn(tmp_path):
    """A message row many snapshots share is lost: its whole turn has no checkpoint left."""
    saved = SavedSession.create("", tmp_path, tmp_path / "sessions")
    first = [ModelRequest(parts=[UserPromptPart(content="one")])]
    first_reply = [*first, ModelResponse(parts=[TextPart("reply one")])]
    second = [*first_reply, ModelRequest(parts=[UserPromptPart(content="two")])]
    try:
        for run_id, parent in (("r1", None), ("r2", "r1")):
            saved.append("turn_started", run_id=run_id, parent_id=parent, prompt=run_id)
            saved.append("turn_completed", run_id=run_id)
            saved.tree.consume(
                {"kind": "turn_started", "run_id": run_id, "parent_id": parent, "prompt": run_id}
            )
            saved.tree.consume({"kind": "turn_completed", "run_id": run_id})

        async def build() -> None:
            await saved.store.save_snapshot(
                ContinuableSnapshot(run_id="r1", step_index=0, messages=first_reply)
            )
            for step in range(2):
                messages = [*second, ModelResponse(parts=[TextPart(f"step {step}")])]
                await saved.store.save_snapshot(
                    ContinuableSnapshot(run_id="r2", step_index=step, messages=messages)
                )

        asyncio.run(build())
        assert saved.tree.nodes["r2"].status == "completed"
        conn = sqlite3.connect(saved.directory / "steps.sqlite3")
        # Every r2 snapshot holds the "two" prompt; none of r1's do.
        conn.execute("DELETE FROM snapshot_messages WHERE message LIKE '%\"two\"%'")
        conn.commit()
        conn.close()

        history = asyncio.run(saved.recover(repair=True))

        assert history == first_reply
        assert saved.repair_notice
    finally:
        saved.close()


def test_recover_repairs_once_when_the_first_full_read_hits_damage(tmp_path, monkeypatch):
    saved = SavedSession.create("", tmp_path, tmp_path / "sessions")
    calls = []
    results = iter([sqlite3.DatabaseError("database disk image is malformed"), ["history"]])

    async def fake_recover(**_):
        result = next(results)
        if isinstance(result, Exception):
            raise result
        return result

    def fake_repair(database):
        calls.append(database)
        return database.with_name("steps.sqlite3.corrupt-x")

    monkeypatch.setattr(saved, "_recover", fake_recover)
    monkeypatch.setattr(store_repair, "repair", fake_repair)
    try:
        assert asyncio.run(saved.recover(repair=True)) == ["history"]
        assert calls == [saved.directory / "steps.sqlite3"]
        assert saved.repair_notice
    finally:
        saved.close()


def test_a_busy_database_is_not_mistaken_for_damage():
    assert not store_repair.is_corruption(sqlite3.OperationalError("database is locked"))
    assert store_repair.is_corruption(sqlite3.DatabaseError("database disk image is malformed"))
    assert store_repair.is_corruption(sqlite3.DatabaseError("file is not a database"))


def test_recover_never_repairs_unless_asked(tmp_path, monkeypatch):
    """Mid-session recovery runs beside live writers, so it must not swap the file."""
    saved = SavedSession.create("", tmp_path, tmp_path / "sessions")

    async def damaged(**_):
        raise sqlite3.DatabaseError("database disk image is malformed")

    monkeypatch.setattr(saved, "_recover", damaged)
    monkeypatch.setattr(store_repair, "repair", lambda database: pytest.fail("repaired"))
    try:
        with pytest.raises(sqlite3.DatabaseError):
            asyncio.run(saved.recover())
    finally:
        saved.close()


@needs_cli
def test_the_kept_original_is_untouched_including_its_wal(tmp_path):
    database = tmp_path / "steps.sqlite3"
    store = PrivateStepStore(database=database)
    save_steps(store, "run", 2)
    holder = sqlite3.connect(database)  # Holds the WAL open, as a crash leaves it.
    holder.execute("PRAGMA wal_autocheckpoint=0")
    holder.execute("INSERT INTO runs VALUES ('wal-only', NULL, NULL, NULL, '{}', 'now', NULL)")
    holder.commit()
    before = {
        p.name.removeprefix("steps.sqlite3"): p.read_bytes()
        for p in tmp_path.glob("steps.sqlite3*")
    }

    damaged = store_repair.repair(database)
    holder.close()

    assert damaged.read_bytes() == before[""]
    assert damaged.with_name(damaged.name + "-wal").read_bytes() == before["-wal"]
    rows = sqlite3.connect(database).execute("SELECT run_id FROM runs").fetchall()
    assert ("wal-only",) in rows


@needs_cli
def test_nothing_salvaged_leaves_the_original_in_place(tmp_path):
    database = tmp_path / "steps.sqlite3"
    database.write_bytes(b"SQLite format 3\x00" + b"\xff" * 8192)
    original = database.read_bytes()

    with pytest.raises(store_repair.StoreRepairError):
        store_repair.repair(database)

    assert database.read_bytes() == original
    assert sorted(p.name for p in tmp_path.iterdir()) == ["steps.sqlite3"]


def test_a_missing_checkpoint_is_still_an_error_outside_the_resume_after_repair(tmp_path):
    """Only resuming right after a repair may skip a turn; /tree never silently does."""
    from pcode.sessions import SessionError

    saved = SavedSession.create("", tmp_path, tmp_path / "sessions")
    try:
        saved.append("turn_started", run_id="r1", parent_id=None, prompt="r1")
        saved.append("turn_completed", run_id="r1")
        saved.tree.consume(
            {"kind": "turn_started", "run_id": "r1", "parent_id": None, "prompt": "r1"}
        )
        saved.tree.consume({"kind": "turn_completed", "run_id": "r1"})
        saved.repair_notice = "repaired earlier"
        with pytest.raises(SessionError, match="checkpoint is missing"):
            asyncio.run(saved.history_at("r1"))
        with pytest.raises(SessionError, match="checkpoint is missing"):
            asyncio.run(saved.recover(repair=True))
        assert asyncio.run(saved.history_at("r1", older_if_missing=True)) == []
    finally:
        saved.close()
