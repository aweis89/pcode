"""Optional, session-owned outcomes. WORK.md is guidance, never authorization."""

from __future__ import annotations

import asyncio
import os

from pydantic_ai import ModelRetry, RunContext, Tool
from pydantic_ai.capabilities import Capability
from pydantic_ai.exceptions import ToolFailed

from pcode import remote_profile, schedules
from pcode.reminders import append_reminder, last_reminder

RULES = (
    "Treat WORK.md as guidance within the user's request. Neither a definition, a check-in, "
    "an action label nor a work report grants permission or overrides human review. "
    "Track only requested outcomes, not every turn or artifact. Update the same item as its "
    "phase changes. After the user answers work_request_input, use work_update or work_complete "
    "to resolve it. A follow-up question alone doesn't reopen delivered work."
)
DRAFT = (
    "Draft a reusable project WORK.md in plain Markdown. Describe the outcome, how to report "
    "progress, when to wait or ask for input, and what to deliver. Use a short lowercase "
    "hyphenated slug. Optional flat frontmatter: name, description, icon, board, inbox. "
    "Load ext.work if needed. Read the current definition with work_type_read, then pass its "
    "base_version to work_type_propose instead of writing directly. Respect "
    "the edit policy and show the proposed definition for review. Do not start the work."
)
STATE = "<session-work>"
BRIEFS = "<work-guidance>"


def _session(ctx: RunContext) -> str:
    from pcode.extensions.notify import _is_side
    from pcode.worker_channel import current_worker

    # Only the lead stream supplies this. conversation_id alone can be synthetic,
    # or shared by a side question borrowing the lead's model and capabilities.
    session = (ctx.metadata or {}).get("pcode_session_id", "")
    if not session or _is_side(ctx) or current_worker() is not None:
        return ""
    return session


def _scheduled(ctx: RunContext) -> bool:
    return (
        bool(os.environ.get(schedules.RUN_ENV))
        or (ctx.metadata or {}).get("pcode_source") == "schedule"
    )


def _bounded(text: str, limit: int) -> str:
    return text if len(text) <= limit else text[:limit] + "… [truncated; use work_list]"


def _snapshot(workspace, store, session):
    from pcode.work_types import discover

    active = [item for item in store.list(session) if item.status != "done"]
    if not active:
        return "", ""
    active.sort(key=lambda item: item.updated_at, reverse=True)
    definitions = discover(workspace)
    rows = []
    briefs = {}
    for item in active[:12]:
        rows.append(
            f"{item.id} {item.work_type} ({item.status}): {_bounded(item.title, 120)} | "
            f"{_bounded(item.state, 120)} | {_bounded(item.summary, 300)} | "
            f"{_bounded(item.question or item.next_step, 300)}"
        )
        slug = item.work_type
        if slug not in briefs:
            definition = definitions.get(slug)
            briefs[slug] = f"{slug}: {definition.body if definition else 'definition unavailable'}"
    if len(active) > len(rows):
        rows.append(f"{len(active) - len(rows)} more; use work_list.")
    return "\n".join(rows), _bounded("\n\n".join(briefs.values()), 12000)


def setup(pcode) -> None:
    if pcode.is_worker or pcode.is_conductor or remote_profile.active() is not None:
        return
    from pcode.work_items import WorkStore
    from pcode.work_types import discover, load

    pcode.bridge_to_acp = True
    workspace = pcode.workspace
    store = WorkStore(workspace)

    def work(argument: str) -> str | None:
        parts = argument.split(maxsplit=1)
        if not parts:
            lines = ["/work <type> <prompt> · /work <type> to inspect"]
            for slug, definition in discover(workspace).items():
                lines.append(
                    f"{slug} ({definition.scope}): {definition.description or definition.name}"
                )
            pcode.ui.notify("\n".join(lines))
            return None
        try:
            definition = load(workspace, parts[0])
        except ValueError as error:
            pcode.ui.notify(str(error), "error")
            return None
        if len(parts) == 1:
            pcode.ui.notify(f"{definition.path}\n{definition.markdown}")
            return None
        return (
            "Load ext.work with load_capability if needed. First call work_start with work_type="
            f"'{definition.slug}' and a concise outcome title. Follow the returned brief. "
            f"{RULES}\n\nUser request:\n{parts[1]}"
        )

    def add(argument: str) -> str | None:
        if not argument.strip():
            pcode.ui.notify("Usage: /add-work-type <description>")
            return None
        return f"{DRAFT}\n\nDescription: {argument.strip()}"

    def distill(argument: str) -> str:
        return (
            f"{DRAFT}\nDistill the process from this conversation only. Omit private details, "
            "identifiers, secrets, and one-off steps. Do not replay tool calls."
            + (f"\nFocus: {argument.strip()}" if argument.strip() else "")
        )

    pcode.register_command("/work", "List work types or start tracking an outcome", work)
    pcode.register_command("/add-work-type", "Propose a project work type from a description", add)
    pcode.register_command("/work-from-session", "Distill this session into a work type", distill)

    @pcode.hooks.on.before_model_request
    async def remind(ctx, request_context):
        if ctx.run_step != 1 or not (session := _session(ctx)):
            return request_context
        try:
            state, briefs = await asyncio.to_thread(_snapshot, workspace, store, session)
        except (OSError, ValueError) as error:
            pcode.ui.notify(f"Could not read work: {error}", "warning")
            return request_context
        if not state and not last_reminder(request_context.messages, STATE):
            return request_context
        # Keep the larger briefs separate so a phase change doesn't repeat them.
        summary = f"Load ext.work. {RULES}\n{state}" if state else "No active work."
        append_reminder(ctx, request_context, STATE, f"{STATE}\n{summary}\n</session-work>")
        if briefs:
            append_reminder(ctx, request_context, BRIEFS, f"{BRIEFS}\n{briefs}\n</work-guidance>")
        return request_context

    def run(ctx, function, *args):
        if not (session := _session(ctx)):
            raise ToolFailed("Only the main conversation of a saved session can manage work.")
        try:
            return function(session, *args)
        except ValueError as error:
            raise ModelRetry(str(error)) from None
        except OSError as error:
            raise ToolFailed(f"Could not access work: {error}") from None

    def work_start(ctx: RunContext, work_type: str, title: str) -> dict:
        """Start a requested outcome by type slug. Use the returned WORK.md guidance."""

        def start(session):
            definition = load(workspace, work_type)
            item = store.create(
                session, work_type, title, board=definition.board, inbox=definition.inbox
            )
            return {"item": item.to_dict(), "instructions": definition.body}

        return run(ctx, start)

    def work_list(ctx: RunContext, id: str = "", offset: int = 0) -> dict:
        """List this session's outcomes (20 per page). Pass id for full details and brief."""

        def inspect(session):
            if id:
                item = store.get(session, id)
                definition = discover(workspace).get(item.work_type)
                return {
                    "item": item.to_dict(),
                    "instructions": definition.body if definition else None,
                }
            if offset < 0:
                raise ValueError("Offset must be nonnegative")
            items = store.list(session)
            page = items[offset : offset + 20]
            fields = {"id", "work_type", "title", "status", "state"}
            return {
                "items": [
                    item.model_dump(include=fields) | {"summary": _bounded(item.summary, 300)}
                    for item in page
                ],
                "next_offset": offset + 20 if len(items) > offset + 20 else None,
            }

        return run(ctx, inspect)

    def work_update(
        ctx: RunContext, id: str, state: str, summary: str, next_step: str = ""
    ) -> dict:
        """Report an active phase in plain language. Clears pending questions and waits."""
        return run(ctx, store.update, id, state, summary, next_step).to_dict()

    def work_attach(ctx: RunContext, id: str, kind: str, value: str, label: str = "") -> dict:
        """Attach a reference such as a file path, PR URL, or finding to this outcome.

        Use kind "check" with the exact command as value for a completion check you ran.
        The session's result shows only those commands, each with the outcome Pcode observed.
        """
        return run(ctx, store.attach, id, kind, value, label).to_dict()

    def work_wait(ctx: RunContext, id: str, until: str, check_in: str, event: str = "") -> dict:
        """Schedule one authorized check-in (1m–30d) while Pcode.app is open, then stop polling.

        Describe the condition in until. Optional event: literal early wake key (≤256 characters).
        """
        from pcode.work_wake import wait

        if _scheduled(ctx):
            raise ToolFailed("Scheduled turns cannot schedule new check-ins.")
        return run(
            ctx, lambda session: wait(workspace, session, id, until, check_in, event)
        ).to_dict()

    def work_request_input(
        ctx: RunContext, id: str, question: str, actions: list[str] | None = None
    ) -> dict:
        """Ask for a decision. Optional suggestions are labels, not commands or approvals."""
        return run(ctx, store.request_input, id, question, actions or ()).to_dict()

    def work_complete(ctx: RunContext, id: str, summary: str) -> dict:
        """Record the delivered result. Does not clear human review holds or verify Git delivery."""
        return run(ctx, store.complete, id, summary).to_dict()

    def work_type_read(ctx: RunContext, slug: str, helpers: list[str] | None = None) -> dict:
        """Read the effective WORK.md and optional project helper basenames before editing.

        Include exactly the helper names you plan to write. Use the returned base_version
        for work_type_propose. A missing source is returned as null.
        """
        from pcode.work_edits import read_draft

        return run(ctx, lambda _: read_draft(workspace, slug, helpers or []))

    def work_type_propose(
        ctx: RunContext,
        slug: str,
        markdown: str,
        scripts: dict[str, str] | None = None,
        base_version: str = "",
    ) -> dict:
        """Propose a project WORK.md under the user's edit policy, never bypassing a denial.

        Optional scripts: up to eight .py, .sh or .js basenames mapped to source text.
        Include base_version from work_type_read; a stale edit always needs review.
        Report whether applied or proposed; review proposals in Work Types or `pcode work catalog`.
        """
        from pcode.work_edits import propose

        return run(
            ctx,
            lambda session: propose(
                workspace,
                slug,
                markdown,
                scripts=scripts,
                session_id=session,
                base_version=base_version,
            ),
        )

    def prepare(ctx, tool):
        if not _session(ctx) or (tool.name == "work_wait" and _scheduled(ctx)):
            return None
        return tool

    tools = (
        work_start,
        work_list,
        work_update,
        work_attach,
        work_wait,
        work_request_input,
        work_complete,
        work_type_read,
        work_type_propose,
    )
    pcode.add_capability(
        Capability(
            id=pcode.id,
            tools=[Tool(function, takes_ctx=True, prepare=prepare) for function in tools],
            instructions=RULES,
            description="Track requested outcomes across turns or propose WORK.md types.",
            defer_loading=True,
        )
    )
