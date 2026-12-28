"""Project-scoped evidence for board tasks, never transcript text or checkout-wide diffs."""

import math
import re
import shlex
from collections.abc import Iterable
from dataclasses import dataclass
from datetime import datetime
from pathlib import Path

from pcode.change_events import ChangeEvent, read_events
from pcode.conversation_tree import side_record
from pcode.history import project_path
from pcode.notifications import ATTENTION_FILE
from pcode.sessions import read_info, session_records, session_root
from pcode.worktree import WORKTREES_DIR


@dataclass(frozen=True)
class Evidence:
    workspace: Path
    commits: list[str]
    paths: list[str]
    read_only: bool
    revision: str
    unscoped: bool = False
    merge_candidates: tuple[str, ...] = ()
    withdrawn: tuple[str, ...] = ()
    start_commit: str | None = None
    # Isolated worker results merged by this session: (base, head) receipts.
    integrations: tuple[tuple[str, str], ...] = ()
    # Edits in sibling worktrees: (worktree root, repository paths). Their own
    # checkouts must be clean too; the session checkout says nothing about them.
    others: tuple[tuple[str, tuple[str, ...]], ...] = ()
    # When this change's turns ran, in Unix time: (start, end).
    turns: tuple[tuple[float, float], ...] = ()
    # When it last edited a file or began a `git commit`, in Unix time; None if
    # it did neither, infinity when that time wasn't recorded.
    changed_at: float | None = None


_KINDS = (
    "turn_started",
    "turn_completed",
    "turn_cancelled",
    "turn_failed",
    "tree_selected",
    "forked",
    "Message",
    "ToolStarted",
    "ToolSummary",
    "JobFinished",
    "EditCompleted",
    "PlanUpdated",
)
_READ_TOOLS = {
    "read_file",
    "skill",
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
        or not isinstance(command, str)
        or not isinstance(result, str)
        or not (commit := _COMMIT.search(command))
    ):
        return []
    tail = command[commit.end() :]
    receipts = _RECEIPT.findall(result)
    if receipts:
        # A later push or check may have failed after git printed the receipt.
        if record.get("exit_code") not in (0, None) and "&&" not in tail:
            return []
        return receipts
    # Quiet commits often print HEAD separately, alongside tests or status checks.
    # Don't guess between multiple hashes, or follow a change of branch/workspace.
    if record.get("exit_code") != 0 or "--dry-run" in command:
        return []
    query = re.search(
        r"(?:&&|;|\n)\s*git (?:log (?:-1 --oneline|--oneline -1)|rev-parse (?:--short )?HEAD)"
        r"\s*(?:&&|;|\n|$)",
        tail,
    )
    if not query:
        return []
    # A semicolon or newline can mask a failed commit with a successful HEAD query.
    # Accept only an uninterrupted success chain, with optional status checks.
    try:
        # Treat unquoted newlines as command separators; multiline commit
        # messages keep their punctuation inside the same quoted token.
        lexer = shlex.shlex(
            tail[: query.start()].replace("\n", ";"), posix=True, punctuation_chars=True
        )
        lexer.whitespace_split = True
        prefix = list(lexer)
    except ValueError:
        return []
    if not query.group().startswith("&&"):
        return []
    if any(word != "&&" and re.fullmatch(r"[;&|()]+", word) for word in prefix):
        return []
    if any(
        word == "&&" and prefix[i + 1 : i + 3] != ["git", "status"] for i, word in enumerate(prefix)
    ):
        return []
    hashes = re.findall(r"^([0-9a-f]{7,40})(?: |$)", result, re.MULTILINE)
    return hashes if len(hashes) == 1 else []


def _time(record: dict) -> float | None:
    try:
        return datetime.fromisoformat(record["time"]).timestamp()
    except KeyError, TypeError, ValueError:
        return None


def _cleanup(command: str, result: str) -> str | None:
    # A successful compound command need not have run the cleanup. Allow only
    # standalone operations, an unconditional final rm after a test command,
    # or checkout with Git's explicit path (not branch switch) receipt.
    path = r"(?!-)([\w./-]+)"
    if match := re.fullmatch(r"git (?:restore (?:-- )?|checkout -- )" + path, command):
        return match[1]
    if match := re.match(r"git checkout " + path + r"(?: && |$)", command):
        if result.startswith("Updated 1 path from the index"):
            return match[1]
    if match := re.fullmatch(
        r"(?:(?:uv|[\w./-]*pytest) [\w./= :|>-]*; )?rm (?:-f )?(?:-- )?" + path,
        command.replace("2>&1", ""),
    ):
        return match[1]
    return None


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
    # Sessions recorded before structured receipts: an edit through a sibling
    # Pcode worktree is that worktree's file, the same repository path in Git.
    if path.parts[0] == WORKTREES_DIR:
        return str(Path(*path.parts[2:])) if len(path.parts) > 2 else None
    return str(path)


def _sibling_root(workspace: Path, value: object) -> Path | None:
    """The Pcode worktree a legacy edit path went through, if any."""
    if not isinstance(value, str):
        return None
    path = Path(value)
    if path.is_absolute():
        if not path.is_relative_to(workspace):
            return None
        path = path.relative_to(workspace)
    if len(path.parts) > 2 and path.parts[0] == WORKTREES_DIR and ".." not in path.parts[:2]:
        return workspace / path.parts[0] / path.parts[1]
    return None


def evidence(
    project: Path, session_id: str, since: str = "", start: str | None = None
) -> Evidence | None:
    """Read settled local work in file order. Unknown tools are *not* proof of Q&A.

    Commit IDs may be abbreviated; paths are relative to the saved workspace,
    even when the linked worktree has since been removed. `since` names the
    last turn of an already delivered change: only work after it counts, from
    `start` (the baseline that delivery landed on).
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
        if info.status != "complete":
            return None
        workspace = Path(info.workspace)
        if not workspace.is_absolute():
            return None
        scope = Path(info.project).resolve() if info.project else project_path(workspace)
        if scope != project.resolve():
            return None
        records = list(session_records(info, root, kinds=_KINDS))
        if info.forked_from:
            # Nested forks copy earlier markers too. Only the last boundary can
            # separate this session's work from its parent's tools and commits.
            for i in reversed(range(len(records))):
                if records[i]["kind"] == "forked":
                    if records[i].get("source") != info.forked_from:
                        return None
                    records = records[i + 1 :]
                    break
            else:
                return None
        runs = {r["run_id"] for r in records if isinstance(r.get("run_id"), str) and r["run_id"]}
        events = read_events(project, session_id, runs) if runs else []
        return _extract(workspace, records, start or info.start_commit, events=events, since=since)
    except OSError, ValueError:
        return None


def _extract(
    workspace: Path,
    records: Iterable[dict],
    start_commit: str | None,
    *,
    events: Iterable[ChangeEvent] = (),
    since: str = "",
) -> Evidence | None:
    # Structured receipts recorded while the tools ran. Edits in another worktree
    # of the same repository map to repository paths, not the session checkout's.
    edited: dict[tuple[str, str], tuple[str, Path]] = {}
    receipts: dict[str, list[ChangeEvent]] = {}
    for event in events:
        if event.kind == "edit" and event.call_id and len(event.paths) == 1:
            edited[(event.run_id, event.call_id)] = (event.paths[0], event.workspace)
        elif event.kind in ("commit", "integration", "unscoped"):
            receipts.setdefault(event.run_id, []).append(event)
    integrations: dict[tuple[str, str], None] = {}
    others: dict[str, set[str]] = {}
    seen_since = not since
    commits: dict[str, None] = {}
    paths: dict[str, None] = {}
    merge_candidates: dict[str, None] = {}
    withdrawn: set[str] = set()
    side_runs = set()
    revision = answer = ""
    complete = pending = False
    read_only = True
    unscoped = False
    changed_at: float | None = None
    turns: list[tuple[float, float]] = []
    started: float | None = None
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
            if kind == "turn_started" and not (started and record.get("continuation")):
                started = _time(record)
        elif kind in {"turn_completed", "turn_failed", "turn_cancelled"}:
            complete = kind == "turn_completed" and run == revision
            ended = _time(record)
            if started and ended:
                turns.append((started, ended))
            started = None
            for event in receipts.pop(run, ()):
                read_only = False
                if event.kind == "unscoped":
                    unscoped = True  # A commit whose transition couldn't be read.
                elif event.kind == "commit" and event.head:
                    commits[event.head] = None
                elif event.base and event.head:
                    integrations[(event.base, event.head)] = None
            if since and run == since:
                seen_since = True
                # Delivered: later turns start a new change in the same session.
                commits.clear()
                paths.clear()
                merge_candidates.clear()
                withdrawn.clear()
                integrations.clear()
                others.clear()
                turns.clear()
                read_only, unscoped = True, False
                changed_at = None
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
            call = record.get("call_id")
            mapped = edited.get((run, call)) if isinstance(call, str) else None
            root = mapped[1] if mapped else _sibling_root(workspace, record.get("path"))
            path = mapped[0] if mapped else _relative_path(workspace, record.get("path"))
            if path and root is not None and root != workspace:
                others.setdefault(str(root), set()).add(path)
            if path:
                merge_candidates.clear()
                paths[path] = None
                withdrawn.discard(path)
                changed_at = max(changed_at or 0.0, _time(record) or math.inf)
        elif kind in {"ToolStarted", "ToolSummary", "JobFinished"}:
            name = record.get("name")
            if not isinstance(name, str):
                return None
            if name not in _READ_TOOLS:
                read_only = False
            # After committing, an arbitrary shell command may introduce new edits
            # without EditCompleted events. Check the whole checkout, not just recorded
            # edits. For merged work, verify_workspace can exclude unrelated changes.
            command = record.get("command")
            if (
                kind == "ToolStarted"
                and name in {"shell", "run_command", "start_command"}
                and isinstance(command, str)
                and _COMMIT.search(command)
            ):
                # The start: one command may commit and then merge.
                changed_at = max(changed_at or 0.0, _time(record) or math.inf)
            if (commits or merge_candidates) and name in {"shell", "run_command", "start_command"}:
                command = record.get("command")
                if not isinstance(command, str) or not re.fullmatch(
                    r"\s*git (?:status|log|rev-parse|push)(?: [\w ./=-]+)?\s*", command
                ):
                    unscoped = True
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
                        merge_candidates.clear()
                        paths[path] = None
                        withdrawn.discard(path)
                        changed_at = max(changed_at or 0.0, _time(record) or math.inf)
            if name in {"shell", "run_command", "start_command"} and record.get("exit_code") == 0:
                command = record.get("command") or ""
                result = record.get("result") or ""
                if not isinstance(command, str) or not isinstance(result, str):
                    return None
                # A quiet commit followed by a merge may only print mainline's
                # new HEAD. These are candidates, never proof without Git.
                if re.search(r"(?:^|&&|;)\s*git (?:-C \S+ )?merge\s", command, re.MULTILINE):
                    for oid in re.findall(r"^([0-9a-f]{7,40})(?: |$)", result, re.MULTILINE)[:8]:
                        merge_candidates[oid] = None
                if (path := _cleanup(command, result)) and path in paths:
                    withdrawn.add(path)
            for sha in _commits(record):
                commits[sha] = None
                # Redirections and compound commands can also write after commit.
                tail = record["command"].split("git commit", 1)[-1]
                if re.search(r"[>\n;|]|&&\s*(?!\s*git (?:status|log|rev-parse|push)\b)", tail):
                    unscoped = True
    if (
        not revision
        or not seen_since
        or not complete
        or pending
        or not answer
        or answer.rstrip("*_`").endswith(("?", "？"))
    ):
        return None
    return Evidence(
        workspace,
        list(commits),
        list(paths),
        read_only,
        revision,
        unscoped,
        tuple(merge_candidates),
        tuple(sorted(withdrawn)),
        start_commit,
        tuple(integrations),
        tuple((root, tuple(sorted(found))) for root, found in sorted(others.items())),
        tuple(turns),
        changed_at,
    )
