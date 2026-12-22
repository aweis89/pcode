"""Agent tools for managing the project's local Kanban board (`pcode.tasks`).

Project sessions can list/inspect tasks (`task_list`), file follow-up items into
Backlog (`task_create`), update or move tasks across columns (`task_update` — mark
done, reopen, edit title/body/blockers, or link/unlink a session), and delete
obsolete cards (`task_delete`). Delegated workers and unattended remote-profile
hosts keep `task_list` and `task_create`, while `task_update` and `task_delete`
stay on the parent session. Changes write directly to the local task store, which
Pcode.app watches live.
"""

from __future__ import annotations

import asyncio
from typing import Literal

from pydantic_ai import ModelRetry, RunContext, Tool
from pydantic_ai.capabilities import Capability
from pydantic_ai.exceptions import ToolFailed
from pydantic_ai.tools import ToolDefinition

from pcode import remote_profile
from pcode.conversation_ids import base_conversation
from pcode.tasks import TaskClaimedError, TaskError, TaskStore, serialize_task
from pcode.worker_channel import current_worker

TaskStatusFilter = Literal["open", "backlog", "active", "done", "all"]

PARENT_ONLY_TOOLS = frozenset({"task_update", "task_delete"})

PARENT_DESCRIPTION = (
    "Manage this project's local Kanban board (list tasks, file Backlog follow-ups for "
    "unrelated bugs or cleanups, update, or delete tasks)."
)
WORKER_DESCRIPTION = (
    "Inspect this project's local Kanban board (task_list) and file Backlog follow-ups "
    "(task_create) for unrelated bugs or cleanups."
)

PARENT_INSTRUCTIONS = (
    "You can manage this project's local Kanban board directly with task_list, task_create, "
    "task_update, and task_delete (mark done or reopen, edit title/body/blockers, link to "
    "or unlink from a session, or delete obsolete items). When you spot an unrelated bug, "
    "follow-up cleanup, or non-blocking review finding mid-task, file it with task_create "
    "(it lands in Backlog with discovered_from set to this session) instead of ignoring it "
    "or derailing the current diff. Check task_list first so the same problem isn't filed "
    "twice. When your finished work resolves an open task, even one you weren't started from, "
    "mark it done with task_update."
)

WORKER_INSTRUCTIONS = (
    "You can inspect this project's local Kanban board with task_list. When you spot an "
    "unrelated bug, follow-up cleanup, or non-blocking review finding mid-task, file it "
    "with task_create (it lands in Backlog with discovered_from set to this session) "
    "instead of ignoring it or derailing the current diff. Check task_list first so the same "
    "problem isn't filed twice."
)


def _in_worker(ctx: RunContext) -> bool:
    return (
        current_worker() is not None
        or getattr(getattr(ctx, "agent", None), "name", None) == "worker"
    )


class _TasksCapability(Capability):
    """Hides parent-only task mutations when shared with a delegated worker."""

    async def prepare_tools(
        self, ctx: RunContext, tool_defs: list[ToolDefinition]
    ) -> list[ToolDefinition]:
        if _in_worker(ctx):
            return [td for td in tool_defs if td.name not in PARENT_ONLY_TOOLS]
        return tool_defs


def setup(pcode) -> None:
    pcode.bridge_to_acp = True
    restricted = pcode.is_worker or remote_profile.active() is not None

    async def _run_store(fn, *args, **kwargs):
        try:
            return await asyncio.to_thread(fn, *args, **kwargs)
        except TaskClaimedError as error:
            raise ToolFailed(str(error)) from None
        except TaskError as error:
            raise ModelRetry(str(error)) from None
        except OSError as error:
            raise ToolFailed(f"Could not access task store: {error}") from None

    async def task_create(
        ctx: RunContext,
        title: str,
        body: str = "",
        blocked_by: list[str] | None = None,
    ) -> dict:
        """File a new task into this project's local Backlog for the user to review later.

        Creates the task in Backlog and records this session as `discovered_from`.

        Args:
            title: Short, imperative summary of the follow-up task.
            body: Optional Markdown context (file paths, repro steps, or why it matters).
            blocked_by: Optional list of existing task IDs that must finish before this task.
        """
        clean_title = title.strip()
        if not clean_title:
            raise ModelRetry("Provide a non-empty task title.")
        discovered_from = base_conversation(getattr(ctx, "conversation_id", None)) or ""

        def _create():
            store = TaskStore(pcode.workspace)
            return store.create(
                clean_title,
                body=body,
                blocked_by=blocked_by or (),
                discovered_from=discovered_from,
            )

        task = await _run_store(_create)
        return {
            "id": task.id,
            "title": task.title,
            "column": "backlog",
            "discovered_from": task.discovered_from,
            "blocked_by": list(task.blocked_by),
        }

    async def task_list(
        ctx: RunContext,
        id: str = "",
        status: TaskStatusFilter = "open",
        include_body: bool = False,
    ) -> dict:
        """List tasks on this project's Kanban board, or read one task in full.

        Args:
            id: Optional task ID or unique prefix. When set, returns that single task
                with its full Markdown `body` (even if done or archived).
            status: Filter when listing: `'open'` (default: Backlog and active session
                tasks), `'backlog'` (unclaimed Backlog tasks only), `'active'` (open tasks
                linked to a session), `'done'` (completed tasks), or `'all'` (all
                non-archived tasks). Ignored when `id` is set.
            include_body: Include each task's full Markdown `body` when listing instead
                of a one-line `body_preview` (default False).
        """
        selector = id.strip()

        def _list():
            store = TaskStore(pcode.workspace)
            all_tasks = store.list(include_done=True, include_archived=True)
            if selector:
                task = store.get(selector)
                return [serialize_task(task, all_tasks, include_body=True)]
            visible = [t for t in all_tasks if not t.archived]
            if status == "done":
                selected = [t for t in visible if t.done]
            elif status == "backlog":
                selected = [t for t in visible if not t.done and not t.session_id]
            elif status == "active":
                selected = [t for t in visible if not t.done and bool(t.session_id)]
            elif status == "open":
                selected = [t for t in visible if not t.done]
            else:
                selected = visible
            return [serialize_task(t, all_tasks, include_body=include_body) for t in selected]

        items = await _run_store(_list)
        return {"count": len(items), "tasks": items}

    async def task_update(
        ctx: RunContext,
        id: str,
        title: str | None = None,
        body: str | None = None,
        done: bool | None = None,
        blocked_by: list[str] | None = None,
        session_id: str | None = None,
    ) -> dict:
        """Update or move a task on this project's Kanban board; only given fields change.

        Use `done=True` to move a task to Done, `done=False` to reopen it, and
        `session_id` to bind it to this session (`'self'`) or unlink it back to Backlog
        (`''`).

        Args:
            id: Task ID or unique prefix.
            title: New short title.
            body: New Markdown body (`''` clears it).
            done: `True` to mark Done, `False` to reopen (moves to Backlog when
                unlinked, or stays linked to its session if `session_id` is set).
            blocked_by: Replace blocking task IDs (`[]` clears all blockers).
            session_id: Link or unlink a session: `'self'` binds this session, `''`
                unlinks any session (moving an open task back to Backlog), or pass a
                session ID.
        """
        if _in_worker(ctx):
            raise ToolFailed("task_update is only available to the main session, not workers.")
        if remote_profile.active() is not None:
            raise ToolFailed("task_update is disabled in unattended remote-profile sessions.")
        if (
            title is None
            and body is None
            and done is None
            and blocked_by is None
            and session_id is None
        ):
            raise ModelRetry(
                "Provide at least one field to update "
                "(title, body, done, blocked_by, or session_id)."
            )

        resolved_session_id: str | None = None
        if session_id is not None:
            raw_sid = session_id.strip()
            if raw_sid.lower() == "self":
                me = base_conversation(getattr(ctx, "conversation_id", None)) or ""
                if not me:
                    raise ModelRetry("This session has no saved session ID to link.")
                resolved_session_id = me
            else:
                resolved_session_id = base_conversation(raw_sid) or ""

        def _update():
            store = TaskStore(pcode.workspace)
            existing = store.get(id)
            if (done is True or bool(resolved_session_id)) and store.has_live_claim(existing.id):
                raise TaskClaimedError(
                    f"Task {existing.id} is currently being started by another process."
                )
            updated = store.update(
                existing.id,
                title=title,
                body=body,
                done=done,
                blocked_by=blocked_by,
                session_id=resolved_session_id,
            )
            all_tasks = store.list(include_done=True, include_archived=True)
            return serialize_task(updated, all_tasks, include_body=True)

        return await _run_store(_update)

    async def task_delete(ctx: RunContext, id: str) -> dict:
        """Permanently delete a task from this project's Kanban board.

        Args:
            id: Task ID or unique prefix.
        """
        if _in_worker(ctx):
            raise ToolFailed("task_delete is only available to the main session, not workers.")
        if remote_profile.active() is not None:
            raise ToolFailed("task_delete is disabled in unattended remote-profile sessions.")

        def _delete():
            store = TaskStore(pcode.workspace)
            existing = store.get(id)
            if store.has_live_claim(existing.id):
                raise TaskClaimedError(
                    f"Task {existing.id} is currently being started by another process."
                )
            return store.delete(existing.id)

        task = await _run_store(_delete)
        return {"deleted": task.id, "title": task.title}

    tools = [
        Tool(task_create, takes_ctx=True),
        Tool(task_list, takes_ctx=True),
    ]
    if not restricted:
        tools.extend(
            [
                Tool(task_update, takes_ctx=True),
                Tool(task_delete, takes_ctx=True),
            ]
        )

    def _instructions(ctx: RunContext) -> str:
        return WORKER_INSTRUCTIONS if (restricted or _in_worker(ctx)) else PARENT_INSTRUCTIONS

    pcode.add_capability(
        _TasksCapability(
            id=pcode.id,
            tools=tools,
            instructions=_instructions,
            description=WORKER_DESCRIPTION if restricted else PARENT_DESCRIPTION,
            defer_loading=not pcode.is_conductor,
        )
    )
