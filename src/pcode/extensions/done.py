"""Done verdicts: the model reports whether its work is done, and checks prove it.

`report_status` is the model's last act on a turn that changed something:
done, blocked (needs the user), waiting (on CI, a deploy, a review) or stuck,
with a one-line reason. Reporting done runs the definition's named checks
(`pcode.done`); a failed check sends the model back to work, a pending one
(exit 75) records `waiting` and is re-run here on a timer until it settles,
without the model. The verdict lands in the session's `done.json` and on any
board task bound to the session, so the board can say "done, verified" rather
than "go read the summary".

A turn that edited files or committed but tries to end without a verdict is
nudged once, when a definition of done applies or the session belongs to a
board task. `/done` shows the definition and the last verdict, and adds to
(`/done + ...`) or replaces (`/done = ...`) the definition for this session.
"""

from __future__ import annotations

import asyncio
import contextlib
import re
from dataclasses import asdict, dataclass
from typing import Literal

from pydantic_ai import ModelRetry, Tool
from pydantic_ai.capabilities import Capability
from pydantic_ai.messages import ModelRequest, ToolReturnPart, UserPromptPart

from pcode import done as d
from pcode.conversation_ids import base_conversation
from pcode.steering import run_request

# Report done this many times with failing checks and the verdict is `stuck`.
MAX_FAILED_REPORTS = 3
RECHECK_SECONDS = 60.0
RECHECK_LIMIT_SECONDS = 6 * 3600.0
MUTATING_TOOLS = frozenset({"write_file", "edit_file"})
MUTATING_SHELL = re.compile(r"\bgit\s+(commit|push|merge)\b|\bgh\s+pr\s+(create|merge)\b")
_UNSET = object()

GUIDANCE = """\
When a turn changes files, commits, or otherwise acts on the user's task, end it \
by calling `report_status` with your verdict. Skip it for pure questions and \
discussion.
- `done`: the definition of done below is met. If it lists checks, the harness \
runs them; a failure comes back to you to fix (or report another status).
- `blocked`: you need the user (a decision, credential, approval); say what in `needs`.
- `waiting`: on something external such as CI, a deploy, or a reviewer.
- `stuck`: you cannot make progress; say why.
Keep `reason` to one line. Put identifiers the checks need, and anything worth \
linking (PR number, commit, URL), in `facts`. Check scripts live in \
`.pcode/checks/` or `~/.config/pcode/checks/`; run one yourself first if unsure."""

NUDGE = (
    "Before ending this turn, call `report_status` with your verdict (done, blocked, "
    "waiting, or stuck) and a one-line reason. Don't repeat your summary."
)


def is_side(ctx) -> bool:
    """Side questions and shared workers do not speak for the main conversation."""
    from pcode.aside_guard import AsideGuard

    if getattr(getattr(ctx, "agent", None), "name", None) == "worker":
        return True
    capabilities = getattr(ctx, "capabilities", None) or {}
    return any(isinstance(c, AsideGuard) for c in capabilities.values())


@dataclass
class RunState:
    mutated: bool = False
    reported: bool = False
    nudged: bool = False
    failures: int = 0


def setup(pcode) -> None:
    if pcode.is_worker:
        return
    workspace = pcode.workspace
    session_dir = pcode.session_dir
    default = d.default_definition(workspace)
    runs: dict[str, RunState] = {}
    current = {"session": "", "override": _UNSET, "note": False}
    recheck: dict[str, asyncio.Task] = {}

    def known(name: str) -> bool:
        return d.resolve_check(name, workspace) is not None

    def override(session_id: str) -> d.Override | None:
        if current["override"] is _UNSET:
            current["override"] = d.load_override(session_dir, session_id) if session_id else None
        return current["override"]

    def tasks(session_id: str) -> list:
        from pcode.tasks import TaskError, TaskStore

        try:
            return TaskStore(workspace).tasks_for_session(session_id)
        except OSError, TaskError:
            return []

    def definition(session_id: str) -> d.Definition:
        result = d.default_definition(workspace)
        for task in tasks(session_id):
            when = next((v for k, v in task.extra if k == "done_when"), "")
            if task_override := d.Override.parse(when):
                result = task_override.apply(result, known)
        if session_override := override(session_id):
            result = session_override.apply(result, known)
        return result

    def run_state(ctx) -> RunState:
        return runs.setdefault(ctx.run_id or "", RunState())

    def remember_session(ctx) -> str:
        session_id = base_conversation(getattr(ctx, "conversation_id", None)) or ""
        if session_id and session_id != current["session"]:
            if current["session"] and current["override"] is not _UNSET:
                current["override"] = _UNSET  # A different conversation: reload its own.
            current["session"] = session_id
        return session_id

    def record(session_id: str, verdict: d.Verdict | None, *, checked: bool = False) -> None:
        """Persist `verdict` (None clears it) to the session and its board tasks."""
        from pcode.tasks import TaskError, TaskStore

        previous = d.load_verdict(session_dir, session_id)
        d.update_state(session_dir, session_id, verdict=verdict)
        done = None
        if verdict is not None and verdict.status == "done" and (verdict.verified or not checked):
            done = True
        elif previous is not None and previous.status == "done":
            done = False  # Reopen a card this verdict closed.
        try:
            TaskStore(workspace).set_session_fields(session_id, d.task_fields(verdict), done=done)
        except OSError, TaskError:
            pass

    def stop_recheck(session_id: str) -> None:
        if (task := recheck.pop(session_id, None)) is not None:
            task.cancel()

    def start_recheck(session_id: str, definition: d.Definition, verdict: d.Verdict) -> None:
        stop_recheck(session_id)

        async def loop() -> None:
            elapsed = 0.0
            while elapsed < RECHECK_LIMIT_SECONDS:
                await asyncio.sleep(RECHECK_SECONDS)
                elapsed += RECHECK_SECONDS
                results = await d.run_checks(definition, verdict.facts, workspace, session_id)
                statuses = {r.status for r in results}
                if "pending" in statuses and "failed" not in statuses:
                    continue
                if "failed" in statuses:
                    failed = next(r for r in results if r.status == "failed")
                    settled = d.Verdict(
                        "stuck",
                        f"{failed.check}: {failed.message}",
                        facts=verdict.facts,
                        evidence=verdict.evidence,
                        checks=[asdict(r) for r in results],
                    )
                else:
                    settled = d.Verdict(
                        "done",
                        verdict.reason,
                        facts=verdict.facts,
                        evidence=verdict.evidence,
                        checks=[asdict(r) for r in results],
                        verified=True,
                    )
                record(session_id, settled, checked=True)
                pcode.ui.notify(f"Status: {settled.label()}: {settled.reason}")
                return
            pcode.ui.notify("Stopped re-checking: still pending after 6 hours.", "warning")

        recheck[session_id] = asyncio.get_running_loop().create_task(loop())

    async def report_status(
        ctx,
        status: Literal["done", "blocked", "waiting", "stuck"],
        reason: str,
        needs: str = "",
        unmet: list[str] | None = None,
        facts: dict[str, str] | None = None,
        evidence: list[str] | None = None,
    ) -> str:
        """Report whether this turn's work is done, as the last act of a turn that changed things.

        Args:
            status: done, blocked (needs the user), waiting (on CI, a deploy, a review), or stuck.
            reason: One line saying why, shown on the user's task board.
            needs: For blocked: what you need from the user.
            unmet: Criteria of the definition of done that are not met yet.
            facts: Identifiers the checks need and things worth linking, e.g. {"pr": "482"}.
            evidence: Links or references backing the verdict (commit, PR URL, CI run).
        """
        if is_side(ctx):
            raise ModelRetry("Only the main conversation reports status.")
        reason = " ".join(reason.split())
        if not reason:
            raise ModelRetry("Give a one-line reason.")
        session_id = remember_session(ctx)
        state = run_state(ctx)
        state.reported = True
        facts = {str(k): str(v) for k, v in (facts or {}).items()}
        current_definition = definition(session_id)
        common = dict(needs=needs.strip(), unmet=unmet or [], facts=facts, evidence=evidence or [])
        stop_recheck(session_id)
        if status == "done" and current_definition.checks:
            missing = [n for n in current_definition.facts if not facts.get(n, "").strip()]
            if missing:
                return (
                    "Not recorded: done requires facts "
                    + ", ".join(f"`{n}`" for n in missing)
                    + ". Report again with them."
                )
            results = await d.run_checks(current_definition, facts, workspace, session_id)
            summary = d.summarize(results)
            checks = [asdict(r) for r in results]
            failed = [r for r in results if r.status == "failed"]
            if failed:
                state.failures += 1
                if state.failures < MAX_FAILED_REPORTS:
                    details = "\n\n".join(
                        f"{r.check}:\n{r.output}"
                        for r in failed
                        if r.output and r.output != r.message
                    )
                    return (
                        f"Not done; checks failed:\n{summary}"
                        + (f"\n\n{details}" if details else "")
                        + "\n\nFix this and report again, or report blocked or stuck."
                    )
                verdict = d.Verdict(
                    "stuck",
                    f"Checks kept failing: {failed[0].check}: {failed[0].message}",
                    checks=checks,
                    **common,
                )
            elif any(r.status == "pending" for r in results):
                verdict = d.Verdict("waiting", reason, checks=checks, **common)
                record(session_id, verdict, checked=True)
                start_recheck(session_id, current_definition, verdict)
                pcode.ui.notify(f"Status: waiting: {reason}")
                return (
                    f"Recorded as waiting:\n{summary}\nThe harness re-checks every "
                    f"{RECHECK_SECONDS:.0f}s and marks it done when they pass. End the turn."
                )
            else:
                verdict = d.Verdict("done", reason, checks=checks, verified=True, **common)
            record(session_id, verdict, checked=True)
            pcode.ui.notify(f"Status: {verdict.label()}: {verdict.reason}")
            return f"Recorded as {verdict.label()}:\n{summary}"
        verdict = d.Verdict(status, reason, **common)
        record(session_id, verdict)
        pcode.ui.notify(f"Status: {verdict.label()}: {reason}")
        return f"Recorded as {verdict.label()}."

    text = [GUIDANCE]
    if default.empty:
        text.append(
            "No definition of done is configured, so done means the user's request is "
            "fully complete. The user may set one for this session with /done."
        )
    else:
        source = default.sources[0] if default.sources else "config"
        text.append(f"Definition of done (from {source}):\n{default.render()}")
    pcode.add_capability(
        Capability(
            id=pcode.id,
            tools=[Tool(report_status, takes_ctx=True)],
            instructions="\n\n".join(text),
        )
    )

    @pcode.hooks.on.before_model_request
    async def note_override(ctx, request_context):
        if is_side(ctx):
            return request_context
        session_id = remember_session(ctx)
        if not current["note"]:
            return request_context
        request = run_request(ctx, request_context)
        parts = request.parts if isinstance(request, ModelRequest) else ()
        if not any(isinstance(p, UserPromptPart) for p in parts) or any(
            isinstance(p, ToolReturnPart) for p in parts
        ):
            return request_context
        current["note"] = False
        session_override = override(session_id)
        if session_id:
            d.update_state(session_dir, session_id, override=session_override)
        rendered = definition(session_id).render() or "(none: the request is the definition)"
        parts.append(
            UserPromptPart(
                "<done-definition>\nThe user changed what done means for this session. "
                f"It is now:\n{rendered}\n</done-definition>"
            )
        )
        return request_context

    @pcode.hooks.on.after_tool_execute
    async def track_changes(ctx, *, call, tool_def, args, result):
        if is_side(ctx):
            return result
        name = tool_def.name
        mutating = name in MUTATING_TOOLS or (
            name == "shell" and MUTATING_SHELL.search(str(args.get("command", "")))
        )
        state = run_state(ctx)
        if mutating and not state.mutated:
            state.mutated = True
            session_id = remember_session(ctx)
            if session_id and d.load_verdict(session_dir, session_id) is not None:
                stop_recheck(session_id)
                await asyncio.to_thread(record, session_id, None)
        return result

    @pcode.hooks.on.after_model_request
    async def require_verdict(ctx, *, request_context, response):
        if is_side(ctx):
            return response
        state = runs.get(ctx.run_id or "")
        if state is None or not state.mutated or state.reported or state.nudged:
            return response
        if response.tool_calls or response.finish_reason not in (None, "stop"):
            return response
        session_id = remember_session(ctx)
        if definition(session_id).empty and not tasks(session_id):
            return response
        state.nudged = True
        raise ModelRetry(NUDGE)

    @pcode.hooks.on.after_run
    async def forget_run(ctx, *, result):
        runs.pop(ctx.run_id or "", None)
        return result

    def describe(session_id: str) -> str:
        lines = []
        rendered = definition(session_id).render()
        lines.append("Definition of done:\n" + (rendered or "(none configured)"))
        if (session_override := override(session_id)) is not None:
            lines.append(f"Session override: /done {session_override.mode} {session_override.text}")
        verdict = d.load_verdict(session_dir, session_id) if session_id else None
        if verdict is not None:
            line = f"Last verdict: {verdict.label()}: {verdict.reason}"
            if verdict.needs:
                line += f"\nNeeds: {verdict.needs}"
            if verdict.checks:
                line += "\n" + d.summarize([d.CheckResult(**c) for c in verdict.checks])
            lines.append(line)
        return "\n\n".join(lines)

    def done_command(argument: str) -> None:
        argument = argument.strip()
        session_id = current["session"]
        if argument in ("", "show"):
            pcode.ui.notify(describe(session_id))
            return
        if argument == "checks":
            pcode.ui.notify("Checks: " + ", ".join(d.available_checks(workspace)))
            return
        if argument == "reset":
            current["override"] = None
        else:
            parsed = d.Override.parse(argument)
            if parsed is None:
                pcode.ui.notify("Usage: /done [+|=] TEXT or CHECK ARGS (; separated)", "warning")
                return
            current["override"] = parsed
        current["note"] = True
        if session_id:
            d.update_state(session_dir, session_id, override=current["override"])
        pcode.ui.notify(describe(session_id))

    pcode.register_command(
        "/done",
        "Show or change what done means for this session",
        done_command,
        arguments=("show", "checks", "reset"),
        free_arguments=True,  # `+ TEXT` adds to the default, `= TEXT` replaces it
        argument_descriptions={
            "show": "The definition of done and the last verdict",
            "checks": "List the named checks available here",
            "reset": "Drop this session's override",
        },
    )

    @pcode.on_close
    async def stop_rechecks() -> None:
        for task in recheck.values():
            task.cancel()
        for task in list(recheck.values()):
            with contextlib.suppress(asyncio.CancelledError):
                await task
        recheck.clear()
