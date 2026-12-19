import json
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import pytest

from pcode.tasks import TaskStore
from pcode.work_items import WorkStore

FIXTURE = Path(__file__).parent / "data" / "work_items.json"


def test_shared_swift_fixture(tmp_path):
    store = WorkStore(tmp_path)
    assert store.list() == []
    assert not store.path.exists()
    store.path.parent.mkdir(parents=True)
    store.path.write_bytes(FIXTURE.read_bytes())
    items = store.list()
    assert [item.to_dict() for item in items] == json.loads(FIXTURE.read_text())
    assert store.list("session1") == items[:2]
    assert store.list("session2") == items[2:]
    assert TaskStore(tmp_path).list() == []


def test_separate_outcomes_and_receipts(tmp_path):
    store = WorkStore(tmp_path)
    question = store.create("s", "investigation", "Storage", board=False)
    assert question == store.create("s", "investigation", "Storage")
    delivery = store.create("s", "pull-request", "Schema")
    assert delivery != question
    assert store.create("other", "investigation", "Storage").id != question.id
    store.update("s", question.id, "Assessing tradeoffs", "Two candidates", "Benchmark both")
    store.request_input("s", question.id, "Which?", ["A", "B"])
    key = ("s", question.id, "document", "report.md")
    store.attach(*key)
    current = store.attach(*key, "Results")
    assert current == store.attach(*key, "Results")
    assert current.question == "Which?" and current.actions == ("A", "B")
    assert current.status == "needs_input" and not current.board
    assert current.summary == "Two candidates" and len(current.artifacts) == 1
    assert current.artifacts[0].label == "Results"
    with pytest.raises(ValueError, match="this session"):
        store.complete("other", current.id, "Done")
    resumed = WorkStore(tmp_path)
    assert resumed.get("s", question.id) == current
    finished = resumed.complete("s", question.id, "Use B")
    assert finished.status == "done" and finished.summary == "Use B"
    assert not finished.actions and not finished.question and not finished.next_step
    assert finished.artifacts == current.artifacts
    assert store.get("s", delivery.id) == delivery
    assert WorkStore(tmp_path / "other").list("s") == []


def test_concurrent_work_and_single_wake_claim(tmp_path):
    def create(n):
        return WorkStore(tmp_path).create("s", "investigation", f"Job {n}")

    store = WorkStore(tmp_path)
    with ThreadPoolExecutor(max_workers=4) as pool:
        items = list(pool.map(create, range(8)))
        assert {i.id for i in items} == {i.id for i in store.list()}
        key = ("s", items[0].id)
        item = store.set_wait(*key, "CI", "receipt", "completed")
        assert item.status == "waiting" and item.wake_event == "completed"
        assert store.claim_wake(*key, "wrong") is None
        claims = list(pool.map(lambda _: WorkStore(tmp_path).claim_wake(*key, "receipt"), range(4)))
        assert sum(c is not None for c in claims) == 1
    claimed = store.get(*key)
    assert claimed.status == "active" and not claimed.wake_token and not claimed.wake_event
    assert claimed.revision == item.revision + 1


def test_corrupt_state_and_invalid_input_do_not_overwrite(tmp_path):
    store = WorkStore(tmp_path)
    item = store.create("s", "investigation", "Storage")
    with pytest.raises(ValueError):
        store.create("s", "../type", "No")
    with pytest.raises(ValueError):
        store.request_input("s", item.id, "  ")
    with pytest.raises(ValueError):
        store.complete("s", item.id, "  ")
    with pytest.raises(ValueError):
        store.attach("s", item.id, "document", "  ")
    assert store.list() == [item]
    store.path.write_text("[damaged]")
    with pytest.raises(ValueError, match="Invalid work items"):
        store.create("s", "investigation", "No")
    assert store.path.read_text() == "[damaged]"
