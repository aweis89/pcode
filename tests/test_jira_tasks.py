import io
import json
from contextlib import nullcontext
from dataclasses import replace
from unittest.mock import Mock

import pytest

from pcode import jira_tasks, tasks
from pcode.jira import Issue


@pytest.fixture
def board(tmp_path, monkeypatch):
    monkeypatch.setenv("PCODE_TASK_DIR", str(tmp_path / "tasks"))
    store = tasks.TaskStore(tmp_path)
    site = "https://example.atlassian.net"
    issue = Issue(
        instance=site,
        id="42",
        key="EX-2",
        title="Fix paging",
        description="First\n---\nSecond 🐞",
        status="Open",
        priority="High",
        updated="today",
        url=f"{site}/browse/EX-2",
    )
    client = Mock(instance=site)
    client.search.return_value = ([issue], "")
    monkeypatch.setattr(jira_tasks, "JiraClient", lambda: nullcontext(client))
    return store, client, issue, ["-C", str(tmp_path), "import", "jira"]


def test_picker_roundtrip(board, monkeypatch, capsys):
    store, client, issue, command = board

    def picker(request):
        monkeypatch.setattr("sys.stdin", io.StringIO(json.dumps(request)))
        assert tasks.main([*command, "--picker"]) == 0
        return capsys.readouterr().out

    search = {"mode": "assigned", "query": "", "cursor": ""}
    page = json.loads(picker(search))
    assert not page["issues"][0]["imported"]
    assert not store.list()
    assert "Added 1" in picker(page)
    assert "Added 0" in picker(page)
    assert json.loads(picker(search))["issues"][0]["imported"]
    (task,) = store.list()
    assert task.body == "" and not task.session_id and not task.done
    assert issue.description in task.prompt_text()
    assert issue.url in task.prompt_text()
    client.fetch.assert_not_called()
    assert tasks.serialize_task(task, include_body=True)["jira"]["description"] == issue.description


def test_reject_repeated_page_before_writing(board):
    store, client, issue, command = board
    client.search.side_effect = [([issue], "next"), ([issue], "next")]
    assert tasks.main([*command, issue.key]) == 1
    assert not store.list()


def test_reject_altered_picker_link(board, monkeypatch):
    store, _, issue, command = board
    fields = json.loads(issue.snapshot())
    fields["url"] = "https://other.example/browse/EX-2"
    monkeypatch.setattr("sys.stdin", io.StringIO(json.dumps({"issues": [fields]})))
    assert tasks.main([*command, "--picker"]) == 1
    assert not store.list()


def test_bulk_cli_pages_before_writing(board):
    store, client, issue, command = board
    second = replace(issue, id="43", key="EX-3", title="Another ticket")
    client.search.side_effect = [([issue], "next"), ([second, issue], "")]
    assert tasks.main([*command, issue.key, second.key]) == 0
    assert {t.title for t in store.list()} == {issue.title, second.title}
    client.search.assert_called_with("keys", "EX-2 EX-3", "next")


def test_refresh_preserves_local_changes_and_deduplicates_by_id(board):
    store, client, issue, command = board
    assert tasks.main([*command, issue.key]) == 0
    (task,) = store.list()
    updated = replace(issue, key="EX-3", title="Renamed", description="New context")

    def fetch(issue_id):
        assert issue_id == issue.id
        store.update(task.id, body="My notes", title="Local title", done=True)
        return updated

    client.fetch.side_effect = fetch
    assert tasks.main([*command, "--refresh", task.id]) == 0
    client.search.return_value = ([updated], "")
    assert tasks.main([*command, updated.key]) == 0
    (current,) = store.list()
    assert current.done and current.title == "Local title"
    assert current.prompt_text().endswith("My notes")
    assert (
        updated.description in current.prompt_text()
        and issue.description not in current.prompt_text()
    )
    client.instance = "https://other.atlassian.net"
    assert tasks.main([*command, "--refresh", task.id]) == 1
    client.fetch.assert_called_once()
