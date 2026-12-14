"""Tests for the read-only Jira Cloud REST API v3 client."""

from __future__ import annotations

import base64
import json
import traceback
from typing import Any

import httpx2
import pytest

from pcode.jira import Issue, JiraClient, JiraError, adf_to_markdown
from pcode.tickets import Issue as TicketsIssue

INSTANCE = "https://acme.atlassian.net"
EMAIL = "dev@acme.example"
TOKEN = "ATATT3xFfGF0secret_jira_token_987654321"
BASIC_B64 = base64.b64encode(f"{EMAIL}:{TOKEN}".encode()).decode("ascii")


def _client(handler, *, url: str = INSTANCE, page_size: int = 50) -> JiraClient:
    env = {"JIRA_URL": url, "JIRA_EMAIL": EMAIL, "JIRA_API_TOKEN": TOKEN}
    return JiraClient(env=env, transport=httpx2.MockTransport(handler), page_size=page_size)


def _issue(issue_id: str = "10042", key: str = "ENG-123", **fields: Any) -> dict[str, Any]:
    base: dict[str, Any] = {
        "summary": "Fix login timeout",
        "description": None,
        "status": {"name": "In Progress"},
        "priority": {"name": "High"},
        "updated": "2026-12-01T14:22:33.000+0000",
    }
    return {"id": issue_id, "key": key, "fields": base | fields}


def _p(text: str) -> dict[str, Any]:
    return {"type": "paragraph", "content": [{"type": "text", "text": text}]}


def _t(text: str, *marks: dict[str, Any]) -> dict[str, Any]:
    return {"type": "text", "text": text, **({"marks": list(marks)} if marks else {})}


def test_env_reexport_and_origin_validation(monkeypatch):
    assert Issue is TicketsIssue
    monkeypatch.setenv("JIRA_URL", "  HTTPS://Acme.Atlassian.NET:443/  ")
    monkeypatch.setenv("JIRA_EMAIL", f" {EMAIL} ")
    monkeypatch.setenv("JIRA_API_TOKEN", f" {TOKEN}\n")
    with JiraClient(transport=httpx2.MockTransport(lambda r: httpx2.Response(200, json={}))) as c:
        assert c.instance == INSTANCE and repr(c) == f"JiraClient(instance={INSTANCE!r})"
        assert TOKEN not in repr(c) and EMAIL not in repr(c)

    for missing in ("JIRA_URL", "JIRA_EMAIL", "JIRA_API_TOKEN"):
        env = {"JIRA_URL": INSTANCE, "JIRA_EMAIL": EMAIL, "JIRA_API_TOKEN": TOKEN, missing: " "}
        with pytest.raises(JiraError, match=missing) as exc:
            JiraClient(env=env)
        assert TOKEN not in str(exc.value)

    for bad in (
        "http://acme.atlassian.net",
        "https://atlassian.net",
        "https://sub.acme.atlassian.net",
        "https://acme.atlassian.net.evil.com",
        "https://acme.atlassian.net:8443",
        "https://acme.atlassian.net/jira",
        f"https://user:{TOKEN}@acme.atlassian.net",
    ):
        with pytest.raises(JiraError) as exc:
            JiraClient(env={"JIRA_URL": bad, "JIRA_EMAIL": EMAIL, "JIRA_API_TOKEN": TOKEN})
        assert TOKEN not in str(exc.value)


@pytest.mark.parametrize(
    ("mode", "query", "expected_jql"),
    [
        (
            "assigned",
            "",
            "assignee = currentUser() AND resolution = Unresolved ORDER BY updated DESC",
        ),
        ("sprint", "", "sprint in openSprints() ORDER BY updated DESC"),
        ("recent", "", "issue in issueHistory() ORDER BY lastViewed DESC"),
        ("recent", "auth", 'issue in issueHistory() AND text ~ "auth" ORDER BY lastViewed DESC'),
        ("jql", "project = ENG ORDER BY priority DESC", "project = ENG ORDER BY priority DESC"),
        ("text", r'a\b "c"', r'text ~ "a\\b \"c\"" ORDER BY updated DESC'),
    ],
)
def test_search_modes_and_auth(mode, query, expected_jql):
    seen: list[httpx2.Request] = []

    def handler(req: httpx2.Request) -> httpx2.Response:
        seen.append(req)
        return httpx2.Response(200, json={"issues": [_issue()], "isLast": True})

    with _client(handler) as client:
        issues, cursor = client.search(mode, query)

    req = seen[0]
    assert req.method == "POST" and str(req.url) == f"{INSTANCE}/rest/api/3/search/jql"
    assert req.headers["Authorization"] == f"Basic {BASIC_B64}"
    body = json.loads(req.content)
    assert body["jql"] == expected_jql and body["expand"] == "names" and "nextPageToken" not in body
    assert cursor == "" and issues[0].url == f"{INSTANCE}/browse/ENG-123"


def test_pagination_and_keys_mode():
    bodies: list[dict[str, Any]] = []

    def handler(req: httpx2.Request) -> httpx2.Response:
        body = json.loads(req.content)
        bodies.append(body)
        if "key in" in body["jql"]:
            rows = [_issue("3", "OPS-3"), _issue("1", "ENG-1"), _issue("2", "ENG-2")]
            return httpx2.Response(200, json={"issues": rows, "isLast": True})
        if "nextPageToken" not in body:
            return httpx2.Response(
                200, json={"issues": [_issue("1", "ENG-1")], "nextPageToken": "p2"}
            )
        return httpx2.Response(200, json={"issues": [_issue("2", "ENG-2")], "isLast": True})

    board = "https://acme.atlassian.net/jira/software/projects/OPS/boards/1?selectedIssue=OPS-3"
    with _client(handler, page_size=25) as client:
        p1, cur1 = client.search("assigned", "")
        p2, cur2 = client.search("assigned", "", cursor=cur1)
        keys, cur3 = client.search(
            "keys", f"eng-1, https://ACME.ATLASSIAN.NET/browse/ENG-2?x=1\n{board} ENG-1"
        )
        for bad in (
            "",
            "https://other.atlassian.net/browse/ENG-1",
            "http://acme.atlassian.net/browse/ENG-1",
            f"https://user:{TOKEN}@acme.atlassian.net/browse/ENG-1",
            'ENG-1" OR 1=1',
        ):
            with pytest.raises(JiraError) as exc:
                client.search("keys", bad)
            assert TOKEN not in str(exc.value)

    assert ([i.key for i in p1], cur1, [i.key for i in p2], cur2) == (
        ["ENG-1"],
        "p2",
        ["ENG-2"],
        "",
    )
    assert bodies[1]["nextPageToken"] == "p2"
    assert ([i.key for i in keys], cur3) == (["ENG-1", "ENG-2", "OPS-3"], "")
    assert bodies[2]["jql"] == 'key in ("ENG-1", "ENG-2", "OPS-3")'


def test_fetch_numeric_id_and_acceptance_criteria():
    ac = {"type": "bulletList", "content": [{"type": "listItem", "content": [_p("Passes CI")]}]}

    def handler(req: httpx2.Request) -> httpx2.Response:
        assert req.method == "GET" and req.url.path == "/rest/api/3/issue/10042"
        payload = _issue(
            description={"type": "doc", "content": [_p("Context.")]},
            priority=None,
            customfield_10050={"type": "doc", "content": [ac]},
        )
        payload["names"] = {"customfield_10050": "Acceptance Criteria"}
        return httpx2.Response(200, json=payload)

    with _client(handler) as client:
        issue = client.fetch("10042")
        for bad_id in ("ENG-123", "../10042", ""):
            with pytest.raises(JiraError, match="numeric"):
                client.fetch(bad_id)
    assert issue.priority == ""
    assert issue.description == "Context.\n\n## Acceptance Criteria\n\n- Passes CI"


def test_adf_to_markdown_core_and_fallback():
    link = {"type": "link", "attrs": {"href": "https://example.com"}}
    doc = {
        "type": "doc",
        "content": [
            {"type": "heading", "attrs": {"level": 2}, "content": [_t("Plan")]},
            {
                "type": "paragraph",
                "content": [
                    _t("Bold", {"type": "strong"}),
                    _t(" "),
                    _t("code", {"type": "code"}),
                    _t(" "),
                    _t("link", link),
                ],
            },
            {"type": "orderedList", "content": [{"type": "listItem", "content": [_p("Step")]}]},
            {"type": "codeBlock", "attrs": {"language": "py"}, "content": [_t("x = 1")]},
            {"type": "panel", "content": [_p("Fallback")]},
        ],
    }
    assert adf_to_markdown(doc) == (
        "## Plan\n\n**Bold** `code` [link](https://example.com)\n\n"
        "1. Step\n\n```py\nx = 1\n```\n\nFallback"
    )
    assert adf_to_markdown(None) == "" and adf_to_markdown("plain") == "plain"


def test_errors_are_generic_and_strip_secrets():
    for status, expected in (
        (302, "redirect (HTTP 302)"),
        (400, "rejected the request (HTTP 400)"),
        (401, "authentication failed (HTTP 401)"),
        (403, "access denied (HTTP 403)"),
        (404, "not found (HTTP 404)"),
        (429, "rate limit exceeded (HTTP 429)"),
        (500, "server error (HTTP 500)"),
    ):
        resp = httpx2.Response(
            status,
            headers={"Location": "https://evil.example"},
            json={"errorMessages": [f"raw internal detail {TOKEN} {BASIC_B64}"]},
        )
        with _client(lambda req, r=resp: r) as client:
            with pytest.raises(JiraError) as exc:
                client.fetch("10042")
        msg = str(exc.value)
        assert expected in msg and "raw internal detail" not in msg
        assert TOKEN not in msg and BASIC_B64 not in msg

    def boom(req: httpx2.Request) -> httpx2.Response:
        raise httpx2.ConnectError(f"failed {TOKEN}", request=req)

    with _client(boom) as client:
        with pytest.raises(JiraError, match="Could not reach Jira") as exc:
            client.search("assigned", "")
    assert exc.value.__cause__ is None and exc.value.__context__ is None
    assert TOKEN not in "".join(traceback.format_exception(exc.value))
