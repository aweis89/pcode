"""Agent tools for a project's scheduled prompts (`pcode.schedules`).

`schedule_create`, `schedule_list`, `schedule_update` and `schedule_delete`
work on the session's own project; the Conductor, which has no project, names
one with `project`.

A schedule outlives the session that made it and runs with nobody watching, so
these are kept away from anything that should not leave one behind: workers,
side questions, unattended remote-profile hosts, and sessions a schedule itself
started. One an agent creates records which session made it, tells the user,
and counts against a per-project cap.
"""

from __future__ import annotations

import asyncio
import os
from pathlib import Path

from pydantic_ai import ModelRetry, RunContext, Tool
from pydantic_ai.capabilities import Capability
from pydantic_ai.exceptions import ToolFailed

from pcode import remote_profile, schedules
from pcode.conversation_ids import base_conversation
from pcode.schedules import ScheduleStore
from pcode.tasks import TaskError, normalize_project_path

DESCRIPTION = "Create, list, update, or delete scheduled or recurring prompts for this project."

INSTRUCTIONS = (
    "To run a prompt later or on a repeating schedule, use schedule_create: each run "
    "starts a new session in the project (or, with `session`, sends the prompt to an "
    "existing one). Nobody watches a run, so write a prompt that stands on its own and "
    "says what to do with the result. Runs happen while Pcode.app is open."
)
CONDUCTOR_NOTE = " Here, pass `project` as an absolute path (see get_workspace_context)."


def setup(pcode) -> None:
    if pcode.is_worker or remote_profile.active() is not None or os.environ.get(schedules.RUN_ENV):
        return
    from pcode.conductor_tools import conductor_state_dir

    own = pcode.workspace.resolve()
    state = conductor_state_dir(create=False).resolve()
    in_conductor = pcode.is_conductor or own == state or state in own.parents
    session_dir = pcode.session_dir

    def guard(ctx: RunContext) -> None:
        from pcode.extensions.notify import _is_side

        if _is_side(ctx):
            raise ToolFailed("Only the main conversation can manage schedules.")
        # An existing interactive host has these tools even during a scheduled turn.
        if (getattr(ctx, "metadata", None) or {}).get("pcode_source") == "schedule":
            raise ToolFailed("Scheduled turns cannot manage schedules.")

    def store_for(project: str, *, allow_missing: bool = False) -> ScheduleStore:
        raw = project.strip()
        if not in_conductor:
            own_store = ScheduleStore(own)
            if not raw:
                return own_store
            path = Path(raw).expanduser()
            if path.is_absolute() and ScheduleStore(path).project_str == own_store.project_str:
                return own_store
            raise ModelRetry("Only the Conductor can manage schedules for another project.")
        if not raw:
            raise ModelRetry("Pass `project` as an absolute path to the project.")
        path = Path(raw).expanduser()
        if not path.is_absolute():
            raise ModelRetry(f"`project` must be an existing absolute directory, not {raw!r}.")
        if not path.is_dir():
            if allow_missing:
                wanted = normalize_project_path(path)
                known = {normalize_project_path(p) for p in schedules.known_projects()}
                if wanted in known:
                    return ScheduleStore(path)
            raise ModelRetry(f"`project` must be an existing absolute directory, not {raw!r}.")
        return ScheduleStore(path)

    async def call(function, *args, **kwargs):
        try:
            return await asyncio.to_thread(function, *args, **kwargs)
        except TaskError as error:
            raise ModelRetry(str(error)) from None
        except OSError as error:
            raise ToolFailed(f"Could not update schedules: {error}") from None

    def summary(schedule, store: ScheduleStore) -> dict:
        data = schedule.to_dict()
        keep = (
            "id", "title", "rule", "timezone", "enabled", "next_run_local", "session_id",
            "model", "effort", "worktree", "sandbox", "max_minutes", "max_runs", "run_count",
            "expires_at", "last_run", "last_status", "last_error", "last_session_id",
            "created_by",
        )  # fmt: skip
        return {
            **{key: data[key] for key in keep if data[key] not in ("", 0)},
            "enabled": schedule.enabled,
            "project": store.project_str,
        }

    def split_model(model: str | None) -> dict:
        if model is None:
            return {}
        raw = model.strip()
        if not raw:
            return {"model": "", "effort": ""}
        from pcode.conductor_tools import _parse_model_and_effort

        name, effort = _parse_model_and_effort(raw, None)
        if not name:
            return {"effort": effort}
        return {"model": name, "effort": effort}

    async def notify_event(me: str, line: str, toast: str = "") -> None:
        pcode.ui.notify(toast or line, "info")
        if not me:
            return
        from pcode import notifications

        def publish():
            notifications.publish(
                session_dir=session_dir,
                session_id=me,
                kind="info",
                message=line,
                workspace=str(own),
            )

        try:
            await asyncio.to_thread(publish)
        except OSError, ValueError:
            pass  # The schedule change is already on disk either way.

    def check_agent_cap(store: ScheduleStore) -> None:
        mine = [s for s in store.list() if s.enabled and s.created_by != "user"]
        if len(mine) >= schedules.MAX_AGENT_SCHEDULES:
            raise schedules.ScheduleError(
                f"This project already has {len(mine)} agent-created schedules, the "
                "most allowed. Delete one, or ask the user to add this one."
            )

    async def schedule_create(
        ctx: RunContext,
        prompt: str,
        rule: str,
        title: str = "",
        session: str = "",
        model: str = "",
        worktree: bool = True,
        sandbox: bool = False,
        max_runs: int = 0,
        expires_at: str = "",
        max_minutes: int = schedules.DEFAULT_MAX_MINUTES,
        project: str = "",
    ) -> dict:
        """Schedule a prompt to run later or repeatedly in this project.

        Each run starts a new session with `prompt` (or sends it to `session`).
        Check `next_run_local` in the result against what the user asked for.

        Args:
            prompt: What the run's session is asked to do; it sees nothing of this conversation.
            rule: When to run: 'every 30m' (or 2h, 1d; at least 5 minutes), 'daily 09:00',
                'weekly mon,wed,fri 09:00' (or mon-fri), 'once 2026-12-07T09:00', or
                'in 20m' for a single run after a delay. Times are local, 24-hour.
            title: Short name shown in the sidebar (defaults to the prompt's start).
            session: Send to this existing session instead of starting a new one each
                run: a session ID, or 'self' for this session. Best kept for one-off
                follow-ups, since each run re-sends that session's whole context.
            model: Model for new sessions (`provider:model`, optionally `+effort`);
                defaults to the project's.
            worktree: Give each new session its own git worktree (default True).
            sandbox: Force the shell sandbox on for each run.
            max_runs: Stop after this many runs; 0 for no limit.
            expires_at: Last local date or time it may run (2026-12-31 or 2026-12-31T18:00).
            max_minutes: Stop a run's turn after this many minutes; 0 for no limit.
            project: Absolute path of another project; omit for this one.
        """
        guard(ctx)
        me = base_conversation(getattr(ctx, "conversation_id", None)) or ""
        target = session.strip()
        if target == "self":
            if not me or in_conductor:
                raise ModelRetry("This session cannot be a schedule's target.")
            target = me
        store = store_for(project)

        def create():
            check_agent_cap(store)
            return store.create(
                title,
                prompt,
                rule,
                session_id=target,
                worktree=worktree,
                sandbox=sandbox,
                max_runs=max(0, max_runs),
                expires_at=expires_at,
                max_minutes=max(0, max_minutes),
                created_by=me or "agent",
                **split_model(model or None),
            )

        schedule = await call(create)
        result = summary(schedule, store)
        line = f"Scheduled “{schedule.title}”: {schedule.parsed_rule().describe()}"
        await notify_event(me, line, f"{line} (next {result.get('next_run_local', '')})")
        return result

    async def schedule_list(ctx: RunContext, project: str = "") -> dict:
        """List scheduled prompts: this project's, or (from Conductor, with no `project`)
        every project's.

        Args:
            project: Absolute path of another project (Conductor only); omit for this one.
        """

        def collect():
            if in_conductor and not project.strip():
                stores = [ScheduleStore(path) for path in schedules.known_projects()]
            else:
                stores = [store_for(project, allow_missing=True)]
            return [summary(item, store) for store in stores for item in store.list()]

        return {"schedules": await call(collect)}

    async def schedule_update(
        ctx: RunContext,
        id: str,
        title: str | None = None,
        prompt: str | None = None,
        rule: str | None = None,
        enabled: bool | None = None,
        model: str | None = None,
        worktree: bool | None = None,
        sandbox: bool | None = None,
        max_runs: int | None = None,
        expires_at: str | None = None,
        max_minutes: int | None = None,
        project: str = "",
    ) -> dict:
        """Change a scheduled prompt; only the arguments given change.

        Args:
            id: Schedule ID or unique prefix.
            title: New name.
            prompt: New prompt.
            rule: New rule, as in schedule_create; the next run is worked out afresh.
            enabled: False pauses it; True resumes it from now.
            model: New model ('' for the project default, '+effort' for effort only).
            worktree: Whether each new session gets its own worktree.
            sandbox: Whether the shell sandbox is forced on.
            max_runs: New run limit (0 for none).
            expires_at: New last date or time ('' clears it).
            max_minutes: New per-run limit in minutes (0 for none).
            project: Absolute path of another project (Conductor only); omit for this one.
        """
        guard(ctx)
        me = base_conversation(getattr(ctx, "conversation_id", None)) or ""
        store = store_for(project, allow_missing=True)

        def update():
            existing = store.get(id)
            if enabled is True and not existing.enabled and existing.created_by != "user":
                check_agent_cap(store)
            if existing.created_by == "user" and existing.sandbox and sandbox is False:
                raise schedules.ScheduleError(
                    "Cannot turn off the shell sandbox on a user-created schedule."
                )
            updated = store.update(
                existing.id,
                title=title,
                prompt=prompt,
                rule=rule,
                enabled=enabled,
                worktree=worktree,
                sandbox=sandbox,
                max_runs=max_runs,
                expires_at=expires_at,
                max_minutes=max_minutes,
                **split_model(model),
            )
            return existing, updated

        existing, schedule = await call(update)
        if existing.created_by == "user":
            await notify_event(me, f"Updated user schedule “{schedule.title}”")
        return summary(schedule, store)

    async def schedule_delete(ctx: RunContext, id: str, project: str = "") -> dict:
        """Delete a scheduled prompt. A run already in progress carries on.

        Args:
            id: Schedule ID or unique prefix.
            project: Absolute path of another project (Conductor only); omit for this one.
        """
        guard(ctx)
        me = base_conversation(getattr(ctx, "conversation_id", None)) or ""
        store = store_for(project, allow_missing=True)
        schedule = await call(store.delete, id)
        if schedule.created_by == "user":
            await notify_event(me, f"Deleted user schedule “{schedule.title}”")
        return {"deleted": schedule.id, "title": schedule.title}

    pcode.bridge_to_acp = True
    pcode.add_capability(
        Capability(
            id=pcode.id,
            tools=[
                Tool(schedule_create, takes_ctx=True),
                Tool(schedule_list, takes_ctx=True),
                Tool(schedule_update, takes_ctx=True),
                Tool(schedule_delete, takes_ctx=True),
            ],
            instructions=INSTRUCTIONS + (CONDUCTOR_NOTE if in_conductor else ""),
            description=DESCRIPTION,
            defer_loading=not in_conductor,
        )
    )
