"""Pcode.app's sidebar session search helper."""

import io
import json

import pytest
from test_session_history import save, turn

from pcode.history import match_expression
from pcode.history_serve import TURNS_PER_SESSION, Searcher, SessionListing, serve
from pcode.sessions import list_sessions


@pytest.fixture(autouse=True)
def no_embeddings(monkeypatch):
    monkeypatch.delenv("PCODE_HISTORY_EMBEDDING_MODEL", raising=False)


@pytest.fixture
def root(tmp_path):
    return tmp_path / "sessions"


def ask(root, *requests) -> list[dict]:
    stdin = io.StringIO("".join(json.dumps(request) + "\n" for request in requests) + "\n")
    stdout = io.StringIO()
    assert serve(stdin, stdout, root) == 0
    return [json.loads(line) for line in stdout.getvalue().splitlines()]


def test_last_word_matches_as_a_prefix_only_while_typing():
    assert match_expression("ghostty loc", prefix=True) == '"ghostty" OR "loc"*'
    assert match_expression("ghostty loc ", prefix=True) == '"ghostty" OR "loc"'
    assert match_expression("ghostty loc") == '"ghostty" OR "loc"'
    # Too short a last token stays exact, however long the word it came from.
    assert match_expression("foo-ab", prefix=True) == '"foo" OR "ab"'


def test_search_groups_turns_by_session_with_a_snippet_at_the_match(tmp_path, root):
    filler = "unrelated words " * 40
    records = turn(prompt="Bump the lock", response=f"{filler}then run make app-lock after pushing")
    records += turn(prompt="Again", response="make app-lock once more", identity="run-b")
    save(root, tmp_path, name="Ghostty fork", records=records)
    save(root, tmp_path, "session-b", records=turn(prompt="Nothing relevant"))

    [reply] = ask(root, {"id": 7, "query": "app-lo", "workspace": str(tmp_path)})

    assert reply["id"] == 7 and reply["pending"] == 0
    [session] = reply["sessions"]
    assert session["session_id"] == "session-a" and session["title"] == "Ghostty fork"
    assert {t["turn_id"] for t in session["turns"]} == {"run-a", "run-b"}
    long = next(t for t in session["turns"] if t["turn_id"] == "run-a")
    # Starts shortly before the match, at a word, not at the top of the turn.
    assert long["snippet"].startswith("…") and "make app-lock" in long["snippet"]
    assert not long["snippet"].startswith("…User")


def test_snippet_skips_tool_summaries_after_the_match(tmp_path, root):
    records = [
        {"kind": "turn_started", "run_id": "run-a", "prompt": "Fix the discount math"},
        {"kind": "ToolSummary", "name": "write_plan", "detail": "4 steps · 0 complete"},
        {"kind": "ToolSummary", "name": "read_file", "detail": "orders.py"},
        {"kind": "Message", "markdown": "total() treated the percentage as dollars."},
        {"kind": "turn_completed"},
    ]
    save(root, tmp_path, records=records)

    [reply] = ask(root, {"id": 1, "query": "discount", "workspace": str(tmp_path)})

    [turn_hit] = reply["sessions"][0]["turns"]
    assert "discount math" in turn_hit["snippet"]
    assert "Tool:" not in turn_hit["snippet"]
    assert "treated the percentage" in turn_hit["snippet"]
    # The answer after the prompt reads as one, without the index's label.
    assert turn_hit["snippet"].startswith("Fix the discount math ↳ total()")
    assert turn_hit["role"] == "user"


def test_snippet_names_the_speaker_and_drops_markdown_marks(tmp_path, root):
    records = [
        {"kind": "turn_started", "run_id": "run-a", "prompt": "Why is it slow?"},
        {"kind": "ToolSummary", "name": "shell", "command": "make zebra"},
        {"kind": "Message", "markdown": "## Cause\n\nThe **quokka lock** in `store.py`."},
        {"kind": "turn_completed"},
    ]
    save(root, tmp_path, records=records)

    answer, tool = ask(
        root,
        {"id": 1, "query": "quokka", "workspace": str(tmp_path)},
        {"id": 2, "query": "zebra", "workspace": str(tmp_path)},
    )

    [hit] = answer["sessions"][0]["turns"]
    assert (hit["role"], hit["snippet"]) == ("assistant", "Cause The quokka lock in store.py.")
    [hit] = tool["sessions"][0]["turns"]
    assert hit["role"] == "tool" and "make zebra" in hit["snippet"]


def test_space_search_filters_project_roots_before_limit(tmp_path, root, monkeypatch):
    here, other = tmp_path / "repo", tmp_path / "other"
    here.mkdir()
    alias = tmp_path / "link"
    alias.symlink_to(here, target_is_directory=True)
    save(root, tmp_path / "worktree", project=str(here), records=turn(prompt="needle"))
    save(root, other, "session-b", project=str(other), records=turn(prompt="needle needle"))
    query = {"scope": "all", "query": "needle"}
    monkeypatch.setattr("pcode.history_serve.SESSION_LIMIT", 1)
    empty, local, remote = ask(
        root,
        dict(query, projects=[]),
        dict(query, projects=[str(alias)]),
        dict(query, projects=[str(other)]),
    )
    assert empty["sessions"] == [] and empty["pending"] == 0
    assert [hit["session_id"] for hit in local["sessions"]] == ["session-a"]
    assert [hit["session_id"] for hit in remote["sessions"]] == ["session-b"]


def test_scope_and_turn_cap(tmp_path, root):
    here, elsewhere = tmp_path / "here", tmp_path / "elsewhere"
    here.mkdir()
    elsewhere.mkdir()
    records = [
        record
        for index in range(TURNS_PER_SESSION + 2)
        for record in turn(prompt=f"needle {index}", identity=f"run-{index}")
    ]
    save(root, here, records=records)
    save(root, elsewhere, "session-b", records=turn(prompt="needle elsewhere"))

    project, everywhere = ask(
        root,
        {"id": 1, "query": "needle", "workspace": str(here)},
        {"id": 2, "query": "needle", "workspace": str(here), "scope": "all"},
    )

    assert [s["session_id"] for s in project["sessions"]] == ["session-a"]
    assert len(project["sessions"][0]["turns"]) == TURNS_PER_SESSION
    assert project["sessions"][0]["matches"] == TURNS_PER_SESSION + 2
    assert {s["session_id"] for s in everywhere["sessions"]} == {"session-a", "session-b"}


def test_listing_matches_list_sessions_and_rereads_only_changed_metadata(tmp_path, root):
    save(root, tmp_path, created="2026-01-01T00:00:00Z")
    save(root, tmp_path, "session-b", created="2026-02-01T00:00:00Z")
    listing = SessionListing()
    first = listing(root)
    assert [info.id for info in first] == [info.id for info in list_sessions(root)]
    assert listing(root)[0] is first[0]  # Unchanged: the cached copy.
    path = root / "session-a" / "session.json"
    path.write_text(path.read_text().replace('"model":"test"', '"model":"other"'))
    assert next(i for i in listing(root) if i.id == "session-a").model == "other"
    (root / "session-b" / "session.json").unlink()
    assert [info.id for info in listing(root)] == ["session-a"]


def test_index_refreshes_at_most_every_interval(tmp_path, root, monkeypatch):
    clock = [100.0]
    monkeypatch.setattr("pcode.history_serve.time.monotonic", lambda: clock[0])
    save(root, tmp_path)
    searcher = Searcher(root)
    request = {"query": "redraws", "workspace": str(tmp_path)}
    assert searcher.search(request)["sessions"]
    save(root, tmp_path, "session-b", records=turn(response="more redraws"))
    clock[0] += 1
    # Too soon: the new session waits for the next refresh, and is not "pending".
    reply = searcher.search(request)
    assert len(reply["sessions"]) == 1 and reply["pending"] == 0
    clock[0] += 10
    assert len(searcher.search(request)["sessions"]) == 2


def test_empty_query_and_bad_lines_still_answer(tmp_path, root):
    save(root, tmp_path)
    stdout = io.StringIO()
    serve(io.StringIO('{"id": 1, "query": "  "}\nnot json\n'), stdout, root)
    empty, bad = (json.loads(line) for line in stdout.getvalue().splitlines())
    assert empty == {"id": 1, "sessions": [], "pending": 0}
    assert bad["id"] is None and "JSONDecodeError" in bad["error"]
