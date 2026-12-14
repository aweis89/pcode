"""Read-only Jira Cloud REST API v3 client."""

import os
import re
from collections.abc import Mapping
from typing import Any
from urllib.parse import SplitResult, parse_qs, urlsplit

import httpx2

from pcode.tickets import Issue as Issue

DEFAULT_TIMEOUT = httpx2.Timeout(15.0, connect=5.0)
DEFAULT_PAGE_SIZE = 50
SEARCH_MODES = frozenset({"assigned", "sprint", "jql", "recent", "text", "keys"})

_ISSUE_FIELDS = ("*all", "-comment", "-attachment", "-worklog")
_MAX_ADF_DEPTH = 64
_SUBDOMAIN_RE = re.compile(r"^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.atlassian\.net$")
_KEY_RE = re.compile(r"^[A-Za-z][A-Za-z0-9_]*-[1-9][0-9]*$")
_ID_RE = re.compile(r"^[0-9]+$")
_URL_KEY_RE = re.compile(
    r"^(?:/browse|(?:(?:/[^/]+)*/issues))/([A-Za-z][A-Za-z0-9_]*-[1-9][0-9]*)(?:/.*)?$"
)
_CONTROL_RE = re.compile(r"[\x00-\x1f\x7f]")
_AC_NAMES = frozenset({"acceptance criteria", "acceptance criterion"})
_MARKS = {"strong": "**", "em": "*", "strike": "~~"}
_STATUS_ERRORS = {
    400: "Jira rejected the request (HTTP 400). Check the query.",
    401: "Jira authentication failed (HTTP 401). Check JIRA_EMAIL and JIRA_API_TOKEN.",
    403: "Jira access denied (HTTP 403). Check permissions for this Jira instance.",
    429: "Jira rate limit exceeded (HTTP 429). Try again later.",
}


class JiraError(Exception):
    """Safe, user-facing Jira configuration, validation, or API error."""


def valid_selection(issue: Issue, instance: str) -> bool:
    return bool(
        issue.instance == instance
        and _ID_RE.fullmatch(issue.id)
        and _KEY_RE.fullmatch(issue.key)
        and issue.url == f"{instance}/browse/{issue.key}"
        and issue.title.strip()
    )


def _parse_https_url(raw: str, label: str) -> tuple[SplitResult, str]:
    if _CONTROL_RE.search(raw) or any(ch.isspace() for ch in raw) or "\\" in raw:
        raise JiraError(f"{label} is not a valid https URL.")
    try:
        parsed = urlsplit(raw)
        port = parsed.port
    except ValueError:
        raise JiraError(f"{label} is not a valid https URL.") from None
    host = (parsed.hostname or "").lower()
    if parsed.scheme != "https" or parsed.username is not None or parsed.password is not None:
        raise JiraError(f"{label} must be an https URL without credentials.")
    if port not in (None, 443) or not host or parsed.netloc.lower() not in (host, f"{host}:443"):
        raise JiraError(f"{label} is not a valid https URL.")
    return parsed, host


def _validate_origin(raw_url: str) -> tuple[str, str]:
    if not (cleaned := raw_url.strip()):
        raise JiraError("JIRA_URL is not set.")
    parsed, host = _parse_https_url(cleaned, "JIRA_URL")
    if (
        parsed.path not in ("", "/")
        or parsed.query
        or parsed.fragment
        or not _SUBDOMAIN_RE.fullmatch(host)
    ):
        raise JiraError("JIRA_URL must be a bare https://<site>.atlassian.net origin.")
    return f"https://{host}", host


def _jql_quote(value: str) -> str:
    cleaned = re.sub(r"\s+", " ", _CONTROL_RE.sub(" ", value)).strip()
    return '"' + cleaned.replace("\\", "\\\\").replace('"', '\\"') + '"'


def _parse_keys(query: str, expected_host: str) -> list[str]:
    tokens = [t for t in re.split(r"[\s,;]+", query.strip()) if t]
    if not tokens:
        raise JiraError("At least one Jira issue key or URL is required.")
    keys: list[str] = []
    for token in tokens:
        if "://" in token or token.lower().startswith(("http:", "https:")):
            parsed, host = _parse_https_url(token, "Jira issue URL")
            if host != expected_host:
                raise JiraError(f"Jira issue URL host must match {expected_host}.")
            match = _URL_KEY_RE.match(parsed.path)
            vals = parse_qs(parsed.query).get("selectedIssue", ())
            key = (
                match.group(1).upper()
                if match
                else next((v.strip().upper() for v in vals if _KEY_RE.fullmatch(v.strip())), "")
            )
            if not key:
                raise JiraError("Could not find a Jira issue key in the provided URL.")
        elif _KEY_RE.fullmatch(token):
            key = token.upper()
        else:
            raise JiraError("Invalid Jira issue key or URL.")
        if key not in keys:
            keys.append(key)
    return keys


def _status_error(status: int, not_found: str = "Jira resource") -> str:
    if msg := _STATUS_ERRORS.get(status):
        return msg
    if status == 404:
        return f"{not_found} not found (HTTP 404)."
    if 300 <= status < 400:
        return f"Jira returned an unexpected redirect (HTTP {status})."
    if 500 <= status < 600:
        return f"Jira server error (HTTP {status})."
    return f"Jira request failed (HTTP {status})."


def _apply_marks(text: str, marks: Any) -> str:
    if not isinstance(marks, list) or not marks:
        return text
    valid = [m for m in marks if isinstance(m, dict)]
    res = f"`{text}`" if any(m.get("type") == "code" for m in valid) else text
    href = ""
    for mark in valid:
        kind = mark.get("type")
        if kind == "link" and isinstance(mark.get("attrs"), dict):
            raw = mark["attrs"].get("href")
            href = raw.strip() if isinstance(raw, str) else href
        elif kind in _MARKS and res.strip():
            res = f"{_MARKS[kind]}{res}{_MARKS[kind]}"
    return f"[{res.strip() or href}]({href})" if href else res


def _adf_inline(nodes: Any, depth: int, *, raw: bool = False) -> str:
    if depth > _MAX_ADF_DEPTH or not isinstance(nodes, list):
        return ""
    out: list[str] = []
    for n in nodes:
        if not isinstance(n, dict):
            continue
        if n.get("type") == "text" and isinstance(n.get("text"), str):
            out.append(n["text"] if raw else _apply_marks(n["text"], n.get("marks")))
        elif n.get("type") == "hardBreak":
            out.append("\n")
        elif isinstance(n.get("content"), list):
            out.append(_adf_inline(n["content"], depth + 1, raw=raw))
        elif isinstance(n.get("text"), str):
            out.append(n["text"])
    return "".join(out)


def _adf_block(node: Any, depth: int = 0) -> str:
    if depth > _MAX_ADF_DEPTH or not isinstance(node, dict):
        return ""
    kind = node.get("type")
    attrs = node.get("attrs") if isinstance(node.get("attrs"), dict) else {}
    content = node.get("content")
    if kind == "paragraph":
        return _adf_inline(content, depth + 1).strip()
    if kind == "heading":
        lvl = attrs.get("level")
        level = lvl if isinstance(lvl, int) and 1 <= lvl <= 6 else 1
        text = _adf_inline(content, depth + 1).strip()
        return f"{'#' * level} {text}" if text else ""
    if kind in ("bulletList", "orderedList") and isinstance(content, list):
        idx = attrs["order"] if isinstance(attrs.get("order"), int) and attrs["order"] >= 0 else 1
        lines: list[str] = []
        for item in content:
            if not isinstance(item, dict) or not isinstance(item.get("content"), list):
                continue
            parts = [r for child in item["content"] if (r := _adf_block(child, depth + 1))]
            if not parts:
                continue
            prefix = f"{idx}. " if kind == "orderedList" else "- "
            idx += 1
            item_lines = "\n".join(parts).splitlines()
            lines.append(f"{prefix}{item_lines[0]}")
            lines.extend(f"{' ' * len(prefix)}{ln}" if ln else "" for ln in item_lines[1:])
        return "\n".join(lines)
    if kind == "taskList" and isinstance(content, list):
        lines = []
        for item in content:
            if isinstance(item, dict) and (
                t := _adf_inline(item.get("content"), depth + 1).strip()
            ):
                ia = item.get("attrs") if isinstance(item.get("attrs"), dict) else {}
                lines.append(f"- [{'x' if ia.get('state') == 'DONE' else ' '}] {t}")
        return "\n".join(lines)
    if kind == "blockquote" and isinstance(content, list):
        inner = "\n\n".join(r for child in content if (r := _adf_block(child, depth + 1)))
        return "\n".join(f"> {ln}" if ln else ">" for ln in inner.splitlines()) if inner else ""
    if kind == "codeBlock":
        lang = attrs["language"].strip() if isinstance(attrs.get("language"), str) else ""
        code = _adf_inline(content, depth + 1, raw=True).rstrip("\n")
        return f"```{lang}\n{code}\n```" if code else f"```{lang}\n```"
    if kind == "rule":
        return "---"
    if isinstance(content, list):
        return "\n\n".join(r for child in content if (r := _adf_block(child, depth + 1)))
    return node["text"].strip() if isinstance(node.get("text"), str) else ""


def adf_to_markdown(value: Any) -> str:
    """Convert an Atlassian Document Format (ADF) dict or plain string to Markdown."""
    if isinstance(value, str):
        return value.strip()
    if not isinstance(value, dict) or "type" not in value:
        return ""
    lines = [line.rstrip() for line in _adf_block(value, 0).splitlines()]
    return re.sub(r"\n{3,}", "\n\n", "\n".join(lines)).strip()


class JiraClient:
    """Read-only Jira Cloud REST API v3 client configured from environment variables."""

    def __init__(
        self,
        *,
        env: Mapping[str, str] | None = None,
        transport: httpx2.BaseTransport | None = None,
        timeout: float | httpx2.Timeout = DEFAULT_TIMEOUT,
        page_size: int = DEFAULT_PAGE_SIZE,
    ) -> None:
        source = os.environ if env is None else env
        self.instance, self._host = _validate_origin(source.get("JIRA_URL", ""))
        email = source.get("JIRA_EMAIL", "").strip()
        token = source.get("JIRA_API_TOKEN", "").strip()
        if not email or _CONTROL_RE.search(email) or ":" in email:
            raise JiraError("JIRA_EMAIL is not set or invalid.")
        if not token or _CONTROL_RE.search(token):
            raise JiraError("JIRA_API_TOKEN is not set or invalid.")
        self._page_size = page_size
        self._client = httpx2.Client(
            auth=httpx2.BasicAuth(email, token),
            headers={"Accept": "application/json"},
            timeout=timeout,
            follow_redirects=False,
            transport=transport,
        )

    def __repr__(self) -> str:
        return f"JiraClient(instance={self.instance!r})"

    def close(self) -> None:
        self._client.close()

    def __enter__(self) -> "JiraClient":
        return self

    def __exit__(self, *args: object) -> None:
        self.close()

    def search(self, mode: str, query: str = "", cursor: str = "") -> tuple[list[Issue], str]:
        """Search Jira Cloud issues using one of the supported read-only modes."""
        if not isinstance(mode, str) or mode not in SEARCH_MODES:
            raise JiraError(f"Unsupported Jira search mode: {', '.join(sorted(SEARCH_MODES))}.")
        if not isinstance(query, str) or not isinstance(cursor, str):
            raise JiraError("Search query and cursor must be strings.")
        q, cur = query.strip(), cursor.strip()
        requested_keys: list[str] | None = None
        filt = f" AND text ~ {_jql_quote(q)}" if q else ""
        if mode == "assigned":
            jql = (
                f"assignee = currentUser() AND resolution = Unresolved{filt} ORDER BY updated DESC"
            )
        elif mode == "sprint":
            jql = f"sprint in openSprints(){filt} ORDER BY updated DESC"
        elif mode == "recent":
            jql = f"issue in issueHistory(){filt} ORDER BY lastViewed DESC"
        elif mode in ("jql", "text"):
            if not q:
                raise JiraError(f"Search {mode} is required.")
            jql = q if mode == "jql" else f"text ~ {_jql_quote(q)} ORDER BY updated DESC"
        else:
            requested_keys = _parse_keys(q, self._host)
            jql = "key in (" + ", ".join(_jql_quote(k) for k in requested_keys) + ")"

        body: dict[str, Any] = {
            "jql": jql,
            "maxResults": self._page_size,
            "fields": list(_ISSUE_FIELDS),
            "expand": "names",
            **({"nextPageToken": cur} if cur else {}),
        }
        data = self._request("POST", f"{self.instance}/rest/api/3/search/jql", json_body=body)
        if not isinstance(raw_issues := data.get("issues"), list):
            raise JiraError("Jira returned an unexpected search response.")
        names = data.get("names") if isinstance(data.get("names"), dict) else {}
        issues = [self._parse_issue(item, names) for item in raw_issues]
        token = data.get("nextPageToken")
        next_cursor = "" if data.get("isLast") is True or not isinstance(token, str) else token
        if requested_keys is not None and not cur and not next_cursor:
            order = {key: idx for idx, key in enumerate(requested_keys)}
            issues.sort(key=lambda issue: order.get(issue.key, len(order)))
        return issues, next_cursor

    def fetch(self, id: str) -> Issue:
        """Fetch a single Jira Cloud issue by its numeric ID."""
        if not isinstance(id, str) or not _ID_RE.fullmatch(cleaned := id.strip()):
            raise JiraError("Jira issue id must be a numeric string.")
        data = self._request(
            "GET",
            f"{self.instance}/rest/api/3/issue/{cleaned}",
            params={"fields": ",".join(_ISSUE_FIELDS), "expand": "names"},
            not_found="Jira issue",
        )
        names = data.get("names") if isinstance(data.get("names"), dict) else {}
        return self._parse_issue(data, names)

    def _request(
        self,
        method: str,
        url: str,
        *,
        params: dict[str, str] | None = None,
        json_body: dict[str, Any] | None = None,
        not_found: str = "Jira resource",
    ) -> dict[str, Any]:
        # Avoid chaining httpx2 exceptions whose request objects retain auth headers.
        err, response = None, None
        try:
            response = self._client.request(method, url, params=params, json=json_body)
        except httpx2.TimeoutException:
            err = "Jira request timed out."
        except httpx2.HTTPError:
            err = f"Could not reach Jira at {self.instance}."
        if err is not None or response is None:
            raise JiraError(err or f"Could not reach Jira at {self.instance}.")
        if response.status_code != 200:
            raise JiraError(_status_error(response.status_code, not_found))
        try:
            payload = response.json()
        except ValueError:
            payload = None
        if not isinstance(payload, dict):
            raise JiraError("Jira returned an unexpected response.")
        return payload

    def _parse_issue(self, raw: Any, names: Mapping[str, Any]) -> Issue:
        if not isinstance(raw, dict):
            raise JiraError("Jira returned an unexpected issue payload.")
        issue_id = str(raw["id"]) if type(raw.get("id")) is int else raw.get("id")
        key = raw.get("key")
        if not isinstance(issue_id, str) or not _ID_RE.fullmatch(issue_id.strip()):
            raise JiraError("Jira returned an invalid issue ID.")
        if not isinstance(key, str) or not _KEY_RE.fullmatch(key.strip()):
            raise JiraError("Jira returned an invalid issue key.")
        fields = raw.get("fields") if isinstance(raw.get("fields"), dict) else {}
        summary = fields.get("summary")
        if not isinstance(summary, str) or not summary.strip():
            raise JiraError("Jira returned an issue without a summary.")
        if isinstance(raw.get("names"), dict):
            names = raw["names"]
        desc = adf_to_markdown(fields.get("description"))
        ac_keys = [
            fid
            for fid in sorted(names)
            if isinstance(fid, str)
            and isinstance(names[fid], str)
            and re.sub(r"[\s_-]+", " ", names[fid].strip().lower()) in _AC_NAMES
        ]
        ac_keys.extend(
            k
            for k in ("acceptanceCriteria", "acceptance_criteria")
            if k in fields and k not in ac_keys
        )
        if ac := [r for k in ac_keys if (r := adf_to_markdown(fields.get(k)))]:
            ac_block = "## Acceptance Criteria\n\n" + "\n\n".join(ac)
            desc = f"{desc}\n\n{ac_block}" if desc else ac_block
        status, priority = fields.get("status"), fields.get("priority")
        cleaned_key = key.strip()
        return Issue(
            instance=self.instance,
            id=issue_id.strip(),
            key=cleaned_key,
            title=" ".join(summary.splitlines()).strip(),
            description=desc,
            status=status["name"]
            if isinstance(status, dict) and isinstance(status.get("name"), str)
            else "",
            priority=priority["name"]
            if isinstance(priority, dict) and isinstance(priority.get("name"), str)
            else "",
            updated=fields["updated"] if isinstance(fields.get("updated"), str) else "",
            url=f"{self.instance}/browse/{cleaned_key}",
        )
