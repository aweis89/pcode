"""Agent tool for filing follow-up tasks into the project's local Backlog.

Workers and main sessions can call `task_create` when they notice an unrelated
bug, follow-up cleanup, or non-blocking review finding. Cards filed by agents
always land in Backlog (never Ready) with `discovered_from` set to the filing
session, keeping the user as the gate on what gets picked up next.
"""

from __future__ import annotations

import asyncio

from pydantic_ai import ModelRetry, RunContext, Tool
from pydantic_ai.capabilities import Capability

from pcode.conversation_ids import base_conversation
from pcode.tasks import TaskError, TaskStore

INSTRUCTIONS = (
    "When you spot an unrelated bug, follow-up cleanup, or non-blocking review finding "
    "mid-task, file it with task_create (it lands in Backlog with discovered_from set "
    "to this session) instead of ignoring it or derailing the current diff."
)


def setup(pcode) -> None:
    pcode.bridge_to_acp = True

    async def task_create(
        ctx: RunContext,
        title: str,
        body: str = "",
        blocked_by: list[str] | None = None,
    ) -> dict:
        """File a new task into this project's local Backlog for the user to review later.

        Always creates the task in Backlog (not Ready) and records this session as
        `discovered_from`.

        Args:
            title: Short, imperative summary of the follow-up task.
            body: Optional Markdown context (file paths, repro steps, or why it matters).
            blocked_by: Optional list of existing task IDs that must finish before this task.
        """
        clean_title = title.strip()
        if not clean_title:
            raise ModelRetry("Provide a non-empty task title.")
        discovered_from = base_conversation(ctx.conversation_id) or ""

        def _create():
            store = TaskStore(pcode.workspace)
            return store.create(
                clean_title,
                body=body,
                ready=False,
                blocked_by=blocked_by or (),
                discovered_from=discovered_from,
            )

        try:
            task = await asyncio.to_thread(_create)
        except (TaskError, OSError) as error:
            raise ModelRetry(f"Could not create task: {error}") from None

        return {
            "id": task.id,
            "title": task.title,
            "column": "backlog",
            "discovered_from": task.discovered_from,
            "blocked_by": list(task.blocked_by),
        }

    pcode.add_capability(
        Capability(
            id=pcode.id,
            tools=[Tool(task_create, takes_ctx=True)],
            instructions=INSTRUCTIONS,
        )
    )
