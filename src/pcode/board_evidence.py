"""Project-scoped evidence for board tasks, never transcript text or checkout-wide diffs."""

import re
import shlex
from collections.abc import Iterable
from dataclasses import dataclass
from pathlib import Path

from pcode.conversation_tree import side_record
from pcode.history import project_path
from pcode.notifications import ATTENTION_FILE
from pcode.sessions import read_info, session_records, session_root


@dataclass(frozen=True)
class Evidence:
    workspace: Path
    commits: list[str]
    paths: list[str]
    read_only: bool
    revision: str


_KINDS = (
    "turn_started",
    "turn_completed",
    "turn_cancelled",
    "turn_failed",
    "tree_selected",
    "Message",
    "ToolStarted",
    "ToolSummary",
    "JobFinished",
    "EditCompleted",
    "PlanUpdated",
)
_READ_TOOLS = {
    "read_file",
    "list_files",
    "grep",
    "search_files",
    "find_files",
    "list_directory",
    "file_info",
    "read_tool_result",
    "grep_tool_result",
    "search_sessions",
    "read_session",
    "list_hosts",
    "inspect_host",
    "read_plan",
    "write_plan",
    "add_task",
    "remove_task",
    "update_task_statuses",
    "task_list",
    "list_jobs",
    "load_capability",
}
# A git log, a pasted SHA in an answer, or HEAD moving in a shared checkout is
# not evidence that this session made a commit. Require the committing command.
_COMMIT = re.compile(r"(?:^|&&|;)\s*git\s+commit(?:\s|$)", re.MULTILINE)
_RECEIPT = re.compile(
    r"^\[(?:[^\s\]]+|detached HEAD)(?: \(root-commit\))? ([0-9a-f]{7,40})\](?: |$)",
    re.MULTILINE,
)


def _commits(record: dict) -> list[str]:
    command = record.get("command") or ""
    result = record.get("result") or ""
    if (
        record.get("name") not in {"shell", "run_command", "start_command"}
        or record.get("exit_code") not in (0, None)
        or not isinstance(command, str)
        or not isinstance(result, str)
        or not _COMMIT.search(command)
    ):
        return []
    receipts = _RECEIPT.findall(result)
    if receipts:
        return receipts
    # Quiet commits sometimes chain a single HEAD query in lieu of git's receipt.
    # Tokenize first: quoted commit messages can contain shell punctuation.
    try:
        words = shlex.split(command)
    except ValueError:
        return []
    chain: list[list[str]] = [[]]
    for word in words:
        if word == "&&":
            chain.append([])
        else:
            chain[-1].append(word)
    if (
        record.get("exit_code") == 0
        and len(chain) >= 2
        and chain[-2][:2] == ["git", "commit"]
        and "--dry-run" not in chain[-2]
        and chain[-1]
        in (
            ["git", "log", "-1", "--oneline"],
            ["git", "log", "--oneline", "-1"],
            ["git", "rev-parse", "HEAD"],
            ["git", "rev-parse", "--short", "HEAD"],
        )
    ):
        match = re.match(r"([0-9a-f]{7,40})(?:\s|$)", result)
        if match:
            return [match[1]]
    return []


def _relative_path(workspace: Path, value: object) -> str | None:
    if not isinstance(value, str) or not value.isprintable() or value.endswith("…"):
        return None
    path = Path(value)
    if path.is_absolute():
        if not path.is_relative_to(workspace):
            return None
        path = path.relative_to(workspace)
    if not path.parts or ".." in path.parts or ".git" in path.parts:
        return None
    return str(path)


def evidence(project: Path, session_id: str) -> Evidence | None:
    """Read settled local work in file order. Unknown tools are *not* proof of Q&A.

    Commit IDs may be abbreviated; paths are relative to the saved workspace,
    even when the linked worktree has since been removed.
    """
    if not re.fullmatch(r"[\w-]+", session_id):
        return None
    root = session_root()
    directory = root / session_id
    try:
        if (
            directory.is_symlink()
            or (directory / "session.json").is_symlink()
            or (directory / ATTENTION_FILE).exists()
        ):
            return None
        info = read_info(directory)
        # A fork's copied prefix is not attributable to the new session.
        if info.status != "complete" or info.forked_from:
            return None
        workspace = Path(info.workspace)
        if not workspace.is_absolute():
            return None
        scope = Path(info.project).resolve() if info.project else project_path(workspace)
        if scope != project.resolve():
            return None
        return _extract(workspace, session_records(info, root, kinds=_KINDS))
    except OSError, ValueError:
        return None


def _extract(workspace: Path, records: Iterable[dict]) -> Evidence | None:
    commits: dict[str, None] = {}
    paths: dict[str, None] = {}
    side_runs = set()
    revision = answer = ""
    complete = pending = False
    read_only = True
    for record in records:
        kind = record["kind"]
        run = record.get("run_id") or ""
        if not isinstance(run, str):
            return None
        if side_record(record):
            side_runs.add(run)
            continue
        if run in side_runs:
            continue
        if kind in {"turn_started", "tree_selected"}:
            revision = run if kind == "turn_started" else ""
            answer = ""
            complete = False
        elif kind in {"turn_completed", "turn_failed", "turn_cancelled"}:
            complete = kind == "turn_completed" and run == revision
        elif kind == "Message" and (not run or run == revision):
            text = record.get("markdown")
            answer = (
                text.strip()
                if isinstance(text, str) and record.get("phase") != "commentary"
                else ""
            )
        elif kind == "PlanUpdated":
            items = record.get("items")
            pending = not isinstance(items, list) or any(
                not isinstance(i, dict) or i.get("status") not in {"completed", "cancelled"}
                for i in items
            )
        elif kind == "EditCompleted":
            read_only = False
            if path := _relative_path(workspace, record.get("path")):
                paths[path] = None
        elif kind in {"ToolStarted", "ToolSummary", "JobFinished"}:
            name = record.get("name")
            if not isinstance(name, str):
                return None
            if name not in _READ_TOOLS:
                read_only = False
            if (
                kind == "ToolStarted"
                or record.get("failed")
                or record.get("outcome") not in (None, "", "success")
            ):
                continue
            if name in {"edit_file", "write_file"}:
                detail = record.get("detail")
                if isinstance(detail, str) and " → " in detail:
                    if path := _relative_path(workspace, detail.partition(" → ")[0]):
                        paths[path] = None
            for sha in _commits(record):
                commits[sha] = None
    if (
        not revision
        or not complete
        or pending
        or not answer
        or answer.rstrip("*_`").endswith(("?", "？"))
    ):
        return None
    return Evidence(workspace, list(commits), list(paths), read_only, revision)
