"""Agent tools for managing the project's local Kanban board (`pcode.tasks`).

Project sessions and workers can list/inspect tasks (`task_list`), file follow-up
items into Backlog (`task_create`), update or move tasks across columns
(`task_update` — mark done, reopen, edit title/body/blockers, or link/unlink a
session), and delete obsolete cards (`task_delete`). Changes write directly to the
local task store, which Pcode.app watches live.
"""

from __future__ import annotations

import asyncio
from typing import Literal

from pydantic_ai import ModelRetry, RunContext, Tool
from pydantic_ai.capabilities import Capability
from pydantic_ai.exceptions import ToolFailed

from pcode.conversation_ids import base_conversation
from pcode.tasks import TaskError, TaskStore, serialize_task

TaskStatusFilter = Literal["open", "backlog", "done", "all"]

INSTRUCTIONS = (
    "You can manage this project's local Kanban board directly with task_list, task_create, "
    "task_update, and task_delete (mark done or reopen, edit title/body/blockers, link to "
    "or unlink from a session, or delete obsolete items). When you spot an unrelated bug, "
    "follow-up cleanup, or non-blocking review finding mid-task, file it with task_create "
    "(it lands in Backlog with discovered_from set to this session) instead of ignoring it "
    "or derailing the current diff."
)


def setup(pcode) -> None:
    pcode.bridge_to_acp = True

    async def _run_store(fn, *args, **kwargs):
        try:
            return await asyncio.to_thread(fn, *args, **kwargs)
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
                tasks), `'backlog'` (unclaimed Backlog tasks only), `'done'` (completed
                tasks), or `'all'` (all non-archived tasks). Ignored when `id` is set.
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
                resolved_session_id = raw_sid

        def _update():
            store = TaskStore(pcode.workspace)
            updated = store.update(
                id,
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

        def _delete():
            store = TaskStore(pcode.workspace)
            return store.delete(id)

        task = await _run_store(_delete)
        return {"deleted": task.id, "title": task.title}

    pcode.add_capability(
        Capability(
            id=pcode.id,
            tools=[
                Tool(task_create, takes_ctx=True),
                Tool(task_list, takes_ctx=True),
                Tool(task_update, takes_ctx=True),
                Tool(task_delete, takes_ctx=True),
            ],
            instructions=INSTRUCTIONS,
        )
    )
