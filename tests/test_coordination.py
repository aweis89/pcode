import sqlite3
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from threading import Barrier

import pytest

from pcode.coordination import Coordination


@pytest.fixture
def store(tmp_path: Path, monkeypatch) -> Coordination:
    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path / "state"))
    return Coordination(tmp_path / "state" / "requests.sqlite3")


def test_opening_another_client_preserves_process_locks(store):
    # Only a different process can tell whether POSIX dropped our SQLite lock.
    with store._db(write=True):
        Coordination(store.path)
        subprocess.run(
            [
                sys.executable,
                "-c",
                """
import sqlite3, sys
with sqlite3.connect(sys.argv[1], timeout=0) as db:
    try:
        db.execute('BEGIN IMMEDIATE')
    except sqlite3.OperationalError as exc:
        assert exc.sqlite_errorcode == sqlite3.SQLITE_BUSY
    else:
        raise AssertionError('lost transaction lock')
""",
                str(store.path),
            ],
            check=True,
            timeout=10,
        )


def test_open_deduplication_ownership_and_history(store, tmp_path):
    args = ("one", str(tmp_path), "run checks")
    first = store.submit(*args)
    other = Coordination(store.path)
    assert first["status"] == "pending" and first["created_at"] and not first["batch_id"]
    assert other.submit(*args) == first
    second = other.submit("two", *args[1:])
    assert store.list_requests() == [first, second]
    assert store.list_requests("two") == [second]
    with pytest.raises(ValueError):
        other.cancel(first["id"], "two")
    cancelled = store.cancel(first["id"], "one")
    assert cancelled["status"] == "cancelled"
    assert other.list_requests("one") == []
    assert other.list_requests("one", include_closed=True) == [cancelled]
    replacement = store.submit(*args)
    assert replacement["id"] != first["id"]
    with pytest.raises(ValueError):
        store.claim([first["id"]])
    (active,) = other.claim([replacement["id"]])
    assert store.submit(*args) == active
    with pytest.raises(ValueError):
        store.cancel(active["id"], "two")
    with pytest.raises(ValueError):
        store.finish(active["batch_id"], False, "  ")
    (failed,) = store.finish(active["batch_id"], False, "tests failed")
    assert failed["status"] == "failed" and failed["evidence"] == "tests failed"
    assert other.list_requests() == [second]
    assert other.submit(*args)["id"] != failed["id"]


def test_revision_batch_is_atomic_and_pin_is_immutable(store, tmp_path):
    a = store.submit("a", str(tmp_path), "publish", "site", "rev1")
    b = store.submit("b", str(tmp_path), "publish", "site", "rev2")
    ids = [a["id"], b["id"]]
    coverage = {a["id"]: "includes rev1", b["id"]: "includes rev2"}
    for pin, approval, attestations in [
        ("", "ticket", coverage),
        ("rev3", "  ", coverage),
        ("rev3", "ticket", {a["id"]: "yes"}),
        ("rev3", "ticket", {**coverage, "unknown": "yes"}),
        ("rev3", "ticket", {**coverage, b["id"]: " "}),
    ]:
        with pytest.raises(ValueError):
            store.claim(ids, pin, approval, attestations)
        assert store.list_requests() == [a, b]
    with pytest.raises(ValueError):
        store.claim([a["id"]])
    active = store.claim(ids, "rev3", "ticket", coverage)
    batch = active[0]["batch_id"]
    assert batch and all(r["batch_id"] == batch and r["status"] == "active" for r in active)
    assert all(r["approval"] == "ticket" and r["pinned_revision"] == "rev3" for r in active)
    assert {r["id"]: r["coverage"] for r in active} == coverage
    with pytest.raises(ValueError):
        store.claim(ids, "rev4", "ticket", coverage)
    for evidence, observed in [(" ", "rev3"), ("log", ""), ("log", "rev4")]:
        with pytest.raises(ValueError):
            store.finish(batch, True, evidence, observed)
    assert Coordination(store.path).list_requests() == active
    closed = store.finish(batch, True, "log", "rev3")
    assert all(r["status"] == "succeeded" and r["observed_revision"] == "rev3" for r in closed)
    assert store.list_requests() == []
    assert store.list_requests(include_closed=True) == closed
    with pytest.raises(ValueError):
        store.finish(batch, False, "late")


def test_invalid_requests_and_incompatible_batches(store, tmp_path):
    workspace = str(tmp_path)
    with pytest.raises(ValueError):
        store.submit("a", workspace, "publish", revision="rev1")
    with pytest.raises(ValueError):
        store.submit("a", workspace, " ")
    a = store.submit("a", workspace, "publish", "site")["id"]
    b = store.submit("b", workspace, "publish", "site")["id"]
    with pytest.raises(ValueError):
        store.claim([a, b])
    with pytest.raises(ValueError, match="only revision"):
        store.claim([a, b], "pin", "ticket", {a: "tested", b: "tested"})
    for ids in [
        [],
        [a, a],
        [a, "unknown"],
        [a, store.submit("c", workspace, "publish", "other")["id"]],
        [a, store.submit("d", str(tmp_path / "other"), "publish", "site")["id"]],
        [a, store.submit("e", workspace, "publish", "site", "rev1")["id"]],
    ]:
        with pytest.raises(ValueError):
            store.claim(ids, "pin", "ticket", dict.fromkeys(ids, "covered"))
    assert all(r["status"] == "pending" for r in store.list_requests())
    with pytest.raises(ValueError):
        store.finish("", True, "log")


@pytest.mark.parametrize("same_request", [False, True])
def test_concurrent_claims_serialize_per_target(store, tmp_path, same_request):
    a = store.submit("a", str(tmp_path), "publish", "site")
    b = a if same_request else store.submit("b", str(tmp_path), "publish", "site")
    barrier = Barrier(2)

    def claim(request):
        client = Coordination(store.path)
        barrier.wait(timeout=10)
        try:
            return client.claim([request["id"]])[0]
        except ValueError:
            return None

    with ThreadPoolExecutor(max_workers=2) as pool:
        (winner,) = filter(None, pool.map(claim, [a, b]))
    assert winner["status"] == "active"
    (done,) = store.finish(winner["batch_id"], True, "published")
    assert done["status"] == "succeeded"
    if not same_request:
        (pending,) = store.list_requests()
        assert store.claim([pending["id"]])[0]["status"] == "active"


def test_linked_worktrees_share_project(store, tmp_path):
    main = tmp_path / "main"
    linked = tmp_path / "linked"
    subprocess.run(["git", "init", "-q", main], check=True)
    subprocess.run(
        [
            "git",
            "-C",
            main,
            "-c",
            "user.name=Test",
            "-c",
            "user.email=test@example.org",
            "-c",
            "commit.gpgSign=false",
            "commit",
            "--allow-empty",
            "-qm",
            "init",
        ],
        check=True,
    )
    subprocess.run(["git", "-C", main, "worktree", "add", "-q", "--detach", linked], check=True)
    a = store.submit("a", str(main), "publish", "site")
    b = store.submit("b", str(linked), "publish", "site")
    assert a["workspace"] == b["workspace"] == str(main.resolve())
    assert b["origin"] == str(linked.resolve())
    assert store.submit("a", str(linked), "publish", "site")["id"] != a["id"]
    store.claim([a["id"]])
    with pytest.raises(ValueError):
        store.claim([b["id"]])


def test_concurrent_migration_preserves_legacy_claims(tmp_path, monkeypatch):
    from pcode.coordination import _SCHEMA

    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path))
    path = tmp_path / "legacy.sqlite3"
    db = sqlite3.connect(path)
    with db:
        db.execute(_SCHEMA)
        db.execute(
            """INSERT INTO requests
            (id, session_id, workspace, origin, outcome, target, revision, created_at,
             status, batch_id, pinned_revision, approval, coverage)
            VALUES ('old','a',?,?,'publish','./build.lock','v1','then',
                    'active','batch','v2','ticket','proof')""",
            (str(tmp_path), str(tmp_path)),
        )
    db.close()
    with ThreadPoolExecutor(max_workers=2) as pool:
        store, other = pool.map(Coordination, [path, path])
    (legacy,) = store.list_requests()
    assert legacy["requirement"] == "pinned" and legacy["approval"] == "ticket"
    assert legacy["target"] == str(tmp_path / "build.lock")
    with pytest.raises(ValueError, match="do not rerun"):
        other.bind_executor("batch", "new")
    pending = other.submit("b", str(tmp_path), "check", "build.lock")
    with pytest.raises(ValueError, match="active batch"):
        store.claim([pending["id"]])
    assert store.finish("batch", True, "log", "v2")[0]["coverage"] == "proof"
    store.claim([pending["id"]])
    assert other.cancel(pending["id"], "b")["status"] == "cancelled"


def test_revision_modes(store, tmp_path):
    args = ("a", str(tmp_path), "publish", "site")
    for rev, requirement in [("", "includes"), ("", "exact"), ("v1", "typo")]:
        with pytest.raises(ValueError):
            store.submit(*args, rev, requirement)
    exact = store.submit(*args, "v1", "exact")["id"]
    test = store.submit(*args, "v1", "independent")["id"]
    with pytest.raises(ValueError, match="independent"):
        store.claim([exact, test], "v1", "ticket", {exact: "proof", test: "proof"})
    with pytest.raises(ValueError, match="exact"):
        store.claim([exact], "v2", "ticket", {exact: "proof"})
    for request in [exact, test]:
        with pytest.raises(ValueError, match="approval"):
            store.claim([request], "v1", "", {request: "proof"})
        (row,) = store.claim([request], "v1", "ticket", {request: "proof"})
        with pytest.raises(ValueError, match="match pinned"):
            store.finish(row["batch_id"], True, "log", "v2", {request: "manifest v2"})
        store.finish(row["batch_id"], True, "log", "v1")


def test_includes_requires_observed_artifact_proof_for_every_request(store, tmp_path):
    a, b = [
        store.submit(i, str(tmp_path), "publish", "site", i, "includes")["id"] for i in ("v1", "v2")
    ]
    rows = store.claim([a, b], "v3", "ticket", {a: "v3 covers v1", b: "v3 covers v2"})
    batch = rows[0]["batch_id"]
    proof = {a: "v4 manifest: v1", b: "v4 manifest: v2"}
    for invalid in [
        None,
        {a: proof[a]},
        {**proof, "extra": "v4 manifest"},
        *[{**proof, b: text} for text in ["", "v4", "manifest v40", "ancestor of v4"]],
    ]:
        with pytest.raises(ValueError, match="inclusion"):
            store.finish(batch, True, "log", "v4", invalid)
        assert store.list_requests() == rows
    done = store.finish(batch, True, "log", "v4", proof)
    assert {r["id"]: r["inclusion"] for r in done} == proof
    assert all(r["observed_revision"] == "v4" and r["pinned_revision"] == "v3" for r in done)


def test_live_cancellation_holds_target_until_release(store, tmp_path):
    a, b = [store.submit(i, str(tmp_path), "test", "build")["id"] for i in ("a", "b")]
    (claimed,) = store.claim([a])
    batch = claimed["batch_id"]
    (running,) = store.bind_executor(batch, "one")
    other = Coordination(store.path)
    for executor in ["one", "two"]:
        with pytest.raises(ValueError, match="do not rerun"):
            other.bind_executor(batch, executor)
    with pytest.raises(ValueError, match="running"):
        store.finish(batch, False, "error")
    assert other.cancel(a, "a")["status"] == "cancelling"
    (stopping,) = store.bind_executor(batch, "one", "job")
    assert stopping["started_at"] == running["started_at"]
    assert other.list_requests("a") == [stopping]
    with pytest.raises(ValueError):
        other.release_executor(batch, "two")
    with pytest.raises(ValueError, match="active batch"):
        other.claim([b])
    (cancelled,) = store.release_executor(batch, "one")
    assert cancelled["status"] == "cancelled" and cancelled["job_id"] == "job"
    assert (
        cancelled["created_at"]
        <= cancelled["claimed_at"]
        <= cancelled["started_at"]
        <= cancelled["finished_at"]
    )
    with pytest.raises(ValueError):
        other.finish(batch, True, "late")
    other.claim([b])


def test_shared_executor_survives_withdrawal_without_replay(store, tmp_path):
    a, b = [
        store.submit(i, str(tmp_path), "publish", "site", "v1", "exact")["id"] for i in ("a", "b")
    ]
    batch = store.claim([a, b], "v1", "ticket", {a: "proof", b: "proof"})[0]["batch_id"]
    store.bind_executor(batch, "worker", "job")
    withdrawn = store.cancel(a, "a")
    assert withdrawn["status"] == "cancelled"
    (remaining,) = store.release_executor(batch, "worker")
    assert remaining["id"] == b and remaining["released_at"] and remaining["job_id"] == "job"
    with pytest.raises(ValueError, match="do not rerun"):
        store.bind_executor(batch, "worker")
    (done,) = store.finish(batch, True, "log", "v1")
    assert done["id"] == b and done["status"] == "succeeded"
    assert store.list_requests(include_closed=True) == [withdrawn, done]
