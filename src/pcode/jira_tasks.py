"""Read-only Jira import commands shared by the CLI and the app's picker."""

import argparse
import fcntl
import json
import sys
from dataclasses import asdict, replace

from pcode.jira import JiraClient, JiraError, valid_selection
from pcode.tasks import TaskError, TaskStore
from pcode.tickets import Issue, TicketProvider


def _existing(store: TaskStore) -> set[tuple[str, str]]:
    return {issue.identity for task in store.list(include_archived=True) if (issue := task.jira)}


def _add(store: TaskStore, issues: list[Issue]) -> str:
    # The picker can be stale, and two windows can import the same selection.
    store.directory.mkdir(parents=True, exist_ok=True)
    added = 0
    with (store.directory / ".import.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        known = _existing(store)
        for issue in issues:
            if issue.identity in known:
                continue
            store.create(issue.title, extra=(("jira", issue.snapshot()),))
            known.add(issue.identity)
            added += 1
    return f"Added {added} to Backlog. Skipped {len(issues) - added} already imported."


def _refresh(store: TaskStore, client: TicketProvider, selector: str) -> Issue:
    task = store.get(selector)
    previous = task.jira
    if not previous or previous.instance != client.instance:
        raise TaskError("No Jira ticket from this site is linked to that task.")
    issue = client.fetch(previous.id)
    # Re-read after network I/O so local edits and session links survive.
    current = store.get(task.id)
    if current.jira != previous or issue.identity != previous.identity:
        raise TaskError("Jira source changed. Reopen the task and try again.")
    extra = tuple(pair for pair in current.extra if pair[0] != "jira")
    title = issue.title if current.title == previous.title else current.title
    store.save(replace(current, title=title, extra=(*extra, ("jira", issue.snapshot()))))
    return issue


def _picker(store: TaskStore, client: TicketProvider) -> str:
    request = json.load(sys.stdin)
    if "issues" in request:
        # Import precisely what the user previewed, without a second round trip.
        selected = []
        for fields in request["issues"]:
            if isinstance(fields, dict):
                fields.pop("imported", None)
            issue = Issue.from_fields(fields)
            if not issue or not valid_selection(issue, client.instance):
                raise TaskError("Invalid Jira selection. Search again.")
            selected.append(issue)
        return _add(store, selected)
    issues, cursor = client.search(request["mode"], request["query"], request["cursor"])
    known = _existing(store)
    rows = [dict(asdict(i), imported=i.identity in known) for i in issues]
    return json.dumps({"issues": rows, "cursor": cursor})


def run_import(store: TaskStore, args: argparse.Namespace) -> str:
    if bool(args.tickets) == bool(args.picker or args.refresh):
        raise TaskError("Specify Jira keys or URLs, or --refresh TASK_ID.")
    try:
        with JiraClient() as client:
            if args.picker:
                return _picker(store, client)
            if args.refresh:
                return _refresh(store, client, args.refresh).snapshot()
            query = " ".join(args.tickets)
            issues, cursor = client.search("keys", query)
            seen = set()
            while cursor:
                if cursor in seen:
                    raise TaskError("Jira returned a repeated page token. Try again.")
                seen.add(cursor)
                page, cursor = client.search("keys", query, cursor)
                issues.extend(page)
        if not issues:
            raise TaskError("No matching Jira tickets visible to this account.")
        return _add(store, issues)
    except JiraError as exc:
        raise TaskError(str(exc)) from exc
    except (KeyError, TypeError, json.JSONDecodeError) as exc:
        raise TaskError("Invalid Jira picker request or response.") from exc
