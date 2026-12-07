"""Rows and actions for `/todo`, the terminal's view of Pcode.app's task board."""

from __future__ import annotations

from collections.abc import Sequence

from pcode.pick_ui import PickItem
from pcode.tasks import NEEDS_YOU, Task

# Done tasks listed under the rest, newest first; `pcode task ls --done` has them all.
DONE_SHOWN = 10


def _rank(task: Task, status: str) -> int:
    if status in NEEDS_YOU:
        return 0
    if status == "blocked":
        return 2 if task.ready else 3
    return {"running": 1, "ready": 2, "backlog": 3}.get(status, 4)


def order(tasks: Sequence[Task], statuses: dict[str, str]) -> list[Task]:
    """Inbox, Running, Ready, Backlog, then the newest `DONE_SHOWN` Done.

    `tasks` come newest first (`TaskStore.list`); the sort is stable, so each
    column keeps that order.
    """
    done = sorted(
        (task for task in tasks if task.done),
        key=lambda task: task.updated_at or task.created_at,
        reverse=True,
    )
    shown = [task for task in tasks if not task.done] + done[:DONE_SHOWN]
    return sorted(shown, key=lambda task: _rank(task, statuses[task.id]))


def item(task: Task, status: str, blockers: Sequence[Task]) -> PickItem:
    """One picker row: the title, with the task's board status as its marker."""
    parts = [task.id]
    if blockers and not task.done:
        parts.append(f"blocked by {', '.join(blocker.id for blocker in blockers)}")
    if task.session_id and not task.done:
        parts.append(f"session {task.session_id[:8]}")
    first_line = next((line.strip() for line in task.body.splitlines() if line.strip()), "")
    if first_line:
        parts.append(first_line[:60])
    return PickItem(id=task.id, label=task.title, detail=" · ".join(parts), marker=status)


def actions(task: Task, *, blocked: bool) -> list[PickItem]:
    """What can be done with `task` where it sits on the board, likeliest first."""
    rows: list[PickItem] = []
    if task.done:
        rows.append(PickItem("reopen", "Reopen", "Move back to Backlog or Ready"))
    elif task.session_id:
        rows.append(PickItem("open", "Open session", "Show the task's session in this terminal"))
    else:
        if not blocked:
            rows.append(
                PickItem(
                    "start",
                    "Start in new worktree session",
                    "Spawns a background host in its own worktree",
                )
            )
            rows.append(
                PickItem(
                    "take",
                    "Take in this session",
                    "Binds this session and sends the task as the next prompt",
                )
            )
        rows.append(
            PickItem("toggle_ready", "Move to Backlog", "Return to Backlog")
            if task.ready
            else PickItem("toggle_ready", "Mark Ready", "Approve for pickup")
        )
    rows.append(PickItem("details", "Show details", "Print the full task here"))
    rows.append(PickItem("edit", "Edit", "Open the task file in $EDITOR"))
    if not task.done:
        rows.append(PickItem("done", "Mark Done", "Archive as completed"))
    rows.append(PickItem("delete", "Delete", "Remove the task file"))
    return rows


def details(task: Task, status: str) -> str:
    """The whole task as a transcript note."""
    lines = [f"{task.title}", f"{task.id} · {status}"]
    if task.blocked_by:
        lines.append(f"Blocked by: {', '.join(task.blocked_by)}")
    if task.session_id:
        lines.append(f"Session: {task.session_id}")
    if task.discovered_from:
        lines.append(f"Filed from session: {task.discovered_from}")
    if task.body.strip():
        lines.extend(["", task.body.strip()])
    return "\n".join(lines)
