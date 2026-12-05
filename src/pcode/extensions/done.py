"""Done verdicts: the model reports whether its work is done, and checks prove it.

`report_status` is the model's last act on a turn that changed something:
done, blocked (needs the user), waiting (on CI, a deploy, a review) or stuck,
with a one-line reason. Reporting done runs the definition's named checks
(`pcode.done`); a failed check sends the model back to work, a pending one
(exit 75) records `waiting` and is re-run here on a timer until it settles,
without the model. The verdict lands in the session's `done.json` and on any
board task bound to the session, so the board can say "done, verified" rather
than "go read the summary".

Verdicts are only asked for where something reads them: when a definition of
done applies (`.pcode/done.md`, the user's, `/done`) or the session works a
board task. Then a turn that edited files or committed but tries to end
without one is nudged once. `/done` shows the definition and the last verdict,
and adds to (`/done + ...`) or replaces (`/done = ...`) it for this session.
"""

from __future__ import annotations

import asyncio
import contextlib
import re
import threading
from dataclasses import asdict, dataclass, field, replace
from typing import Literal

from pydantic_ai import ModelRetry, Tool
from pydantic_ai.capabilities import Capability
from pydantic_ai.exceptions import ToolFailed
from pydantic_ai.messages import ModelRequest, ToolReturnPart, UserPromptPart

from pcode import done as d
from pcode.conversation_ids import base_conversation
from pcode.steering import run_request

# Report done this many times with failing checks and the verdict is `stuck`.
MAX_FAILED_REPORTS = 3
RECHECK_SECONDS = 60.0
RECHECK_LIMIT_SECONDS = 6 * 3600.0
# Runs tracked at once; a failed or interrupted run never reaches `after_run`.
MAX_RUNS = 16
MUTATING_TOOLS = frozenset({"write_file", "edit_file"})
# Tools whose effects only show in git (`sed -i`, a worker): the checkout is compared
# before and after each call, so another session writing meanwhile rarely counts.
ACTING_TOOLS = frozenset({"shell", "run_unsandboxed", "delegate_task", "task_worktree"})
TITLE_LIMIT = 80
# How long a failed or interrupted run waits for pcode's own retry, failover or
# interrupt-resend to pick the turn back up before it is filed as broken off.
FOLLOW_UP_SECONDS = 30.0
MUTATING_SHELL = re.compile(r"\bgit\s+(commit|push|merge)\b|\bgh\s+pr\s+(create|merge)\b")

GUIDANCE = """\
When a turn changes files, commits, or otherwise acts on the user's task, end it \
by calling `report_status` with your verdict; skip it for pure questions and \
discussion. If the definition lists checks, the harness runs them when you report \
done and hands failures back to you. Put identifiers the checks need, and anything \
worth linking (PR number, commit, URL), in `facts`. Check scripts live in \
`.pcode/checks/` or `~/.config/pcode/checks/`; run one yourself first if unsure."""

# With no default definition the instructions stay static (the prompt cache) and
# a one-off `<done-definition>` note tells the model when verdicts start to matter.
DORMANT = (
    "`report_status` records whether your work is done. Call it only once a "
    "<done-definition> note has told you what done means for this session; "
    "until then, don't."
)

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
    # `git status` and HEAD before each running acting tool, by tool call id.
    before: dict[str, tuple[str, str] | None] = field(default_factory=dict)


def setup(pcode) -> None:
    if pcode.is_worker:
        return
    workspace = pcode.workspace
    session_dir = pcode.session_dir
    default = d.default_definition(workspace)
    runs: dict[str, RunState] = {}
    # Session overrides by id; "" holds one set with /done before the first request.
    overrides: dict[str, d.Override | None] = {}
    current = {"session": ""}
    # Sessions whose next user turn carries a `<done-definition>` note, and those told.
    announce: set[str] = set()
    announced: set[str] = set()
    recheck: dict[str, asyncio.Task] = {}
    # `/done track` from the terminal can race a turn's end on a worker thread.
    track_lock = threading.Lock()

    def known(name: str) -> bool:
        return d.resolve_check(name, workspace) is not None

    def override(session_id: str) -> d.Override | None:
        if session_id not in overrides:
            if not session_id:
                return None
            overrides[session_id] = d.load_override(session_dir, session_id)
        return overrides[session_id]

    def tasks(session_id: str) -> list:
        from pcode.tasks import TaskError, TaskStore

        try:
            return TaskStore(workspace).tasks_for_session(session_id)
        except OSError, TaskError:
            return []

    def definition(session_id: str, bound: list | None = None) -> d.Definition:
        result = d.default_definition(workspace)
        for task in tasks(session_id) if bound is None else bound:
            when = next((v for k, v in task.extra if k == "done_when"), "")
            if task_override := d.Override.parse(when):
                result = task_override.apply(result, known)
        if session_override := override(session_id):
            result = session_override.apply(result, known)
        return result

    def run_state(ctx) -> RunState:
        key = ctx.run_id or ""
        if key not in runs:
            while len(runs) >= MAX_RUNS:
                runs.pop(next(iter(runs)))
            runs[key] = RunState()
        return runs[key]

    def remember_session(ctx) -> str:
        session_id = base_conversation(getattr(ctx, "conversation_id", None)) or ""
        if session_id and session_id != current["session"]:
            current["session"] = session_id
            if "" in overrides:  # /done before the session had an id.
                overrides[session_id] = overrides.pop("")
                d.update_state(session_dir, session_id, override=overrides[session_id])
                announce.add(session_id)
            # A resumed session left waiting on checks: pick the re-check back up.
            verdict = d.load_verdict(session_dir, session_id)
            if verdict is not None and verdict.status == "waiting" and session_id not in recheck:
                with contextlib.suppress(RuntimeError):
                    start_recheck(session_id, verdict)
        return session_id

    def record(session_id: str, verdict: d.Verdict | None, *, checked: bool = False) -> None:
        """Persist `verdict` (None clears it) to the session and its board tasks."""
        from pcode.tasks import TaskError, TaskStore

        previous = d.load_verdict(session_dir, session_id)
        d.update_state(session_dir, session_id, verdict=verdict, outcome=None)
        done = None
        if verdict is not None and verdict.status == "done" and (verdict.verified or not checked):
            done = True
        elif previous is not None and previous.status == "done":
            done = False  # Reopen a card this verdict closed.
        try:
            TaskStore(workspace).set_session_fields(session_id, d.task_fields(verdict), done=done)
        except OSError, TaskError:
            pass

    async def save(session_id: str, verdict: d.Verdict | None, *, checked: bool = False) -> None:
        await asyncio.to_thread(record, session_id, verdict, checked=checked)

    def stop_recheck(session_id: str) -> None:
        if (task := recheck.pop(session_id, None)) is not None:
            task.cancel()

    def start_recheck(session_id: str, verdict: d.Verdict) -> None:
        stop_recheck(session_id)

        async def settle() -> d.Verdict | None:
            # Re-read the definition each time, so a /done change while waiting counts.
            current_definition = await asyncio.to_thread(definition, session_id)
            results = await d.run_checks(current_definition, verdict.facts, workspace, session_id)
            statuses = {r.status for r in results}
            checks = [asdict(r) for r in results]
            if "failed" in statuses:
                failed = next(r for r in results if r.status == "failed")
                reason = f"{failed.check}: {failed.message}"
                return d.Verdict("stuck", reason, facts=verdict.facts, checks=checks)
            if "pending" in statuses:
                return None
            return d.Verdict(
                "done",
                verdict.reason,
                facts=verdict.facts,
                evidence=verdict.evidence,
                checks=checks,
                verified=bool(results),
            )

        async def loop() -> None:
            elapsed = 0.0
            try:
                while elapsed < RECHECK_LIMIT_SECONDS:
                    await asyncio.sleep(RECHECK_SECONDS)
                    elapsed += RECHECK_SECONDS
                    if (settled := await settle()) is not None:
                        await save(session_id, settled, checked=True)
                        pcode.ui.notify(f"Status: {settled.label()}: {settled.reason}")
                        return
                pcode.ui.notify("Stopped re-checking: still pending after 6 hours.", "warning")
            except asyncio.CancelledError:
                raise
            except Exception as error:  # noqa: BLE001 - report, don't die silently
                pcode.ui.notify(f"Stopped re-checking done: {error}", "warning")
            finally:
                if recheck.get(session_id) is asyncio.current_task():
                    del recheck[session_id]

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
            status: `done` (the definition of done is met), `blocked` (you need the user: a
                decision, credential, approval), `waiting` (on CI, a deploy, a reviewer), or
                `stuck` (you cannot make progress).
            reason: One line saying why, shown on the user's task board.
            needs: For blocked: what you need from the user.
            unmet: Criteria of the definition of done that are not met yet.
            facts: Identifiers the checks need and things worth linking, e.g. {"pr": "482"}.
            evidence: Links or references backing the verdict (commit, PR URL, CI run).
        """
        if is_side(ctx):
            raise ToolFailed("Only the main conversation reports status.")
        reason = " ".join(reason.split())
        if not reason:
            raise ModelRetry("Give a one-line reason.")
        session_id = remember_session(ctx)
        state = run_state(ctx)
        facts = {str(k): str(v) for k, v in (facts or {}).items()}
        current_definition = await asyncio.to_thread(definition, session_id)
        common = dict(needs=needs.strip(), unmet=unmet or [], facts=facts, evidence=evidence or [])
        if status == "done" and current_definition.checks:
            missing = [n for n in current_definition.facts if not facts.get(n, "").strip()]
            if missing:
                return (
                    "Not recorded: done requires facts "
                    + ", ".join(f"`{n}`" for n in missing)
                    + ". Report again with them."
                )
            stop_recheck(session_id)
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
                await save(session_id, verdict, checked=True)
                state.reported = True
                start_recheck(session_id, verdict)
                pcode.ui.notify(f"Status: waiting: {reason}")
                return (
                    f"Recorded as waiting:\n{summary}\nThe harness re-checks every "
                    f"{RECHECK_SECONDS:.0f}s and marks it done when they pass. End the turn."
                )
            else:
                verdict = d.Verdict("done", reason, checks=checks, verified=True, **common)
            await save(session_id, verdict, checked=True)
            state.reported = True
            pcode.ui.notify(f"Status: {verdict.label()}: {verdict.reason}")
            return f"Recorded as {verdict.label()}:\n{summary}"
        stop_recheck(session_id)
        verdict = d.Verdict(status, reason, **common)
        await save(session_id, verdict)
        state.reported = True
        pcode.ui.notify(f"Status: {verdict.label()}: {reason}")
        return f"Recorded as {verdict.label()}."

    if default.empty:
        instructions = DORMANT
    else:
        source = default.sources[0] if default.sources else "config"
        instructions = f"{GUIDANCE}\n\nDefinition of done (from {source}):\n{default.render()}"
    pcode.add_capability(
        Capability(
            id=pcode.id,
            tools=[Tool(report_status, takes_ctx=True)],
            instructions=instructions,
        )
    )

    def note_text(session_id: str, bound: list, changed: bool) -> str:
        rendered = definition(session_id, bound).render()
        lead = (
            "The user changed what done means for this session."
            if changed
            else "This session works a task on the user's board."
        )
        body = rendered or "The user's request itself; nothing more is defined."
        return (
            f"<done-definition>\n{lead} Done now means:\n{body}\n\n"
            + (GUIDANCE if default.empty else "End such turns with `report_status` as before.")
            + "\n</done-definition>"
        )

    @pcode.hooks.on.before_model_request
    async def note_definition(ctx, request_context):
        if is_side(ctx):
            return request_context
        session_id = remember_session(ctx)
        if not session_id:
            return request_context
        changed = session_id in announce
        if not changed and session_id in announced:
            return request_context
        request = run_request(ctx, request_context)
        parts = request.parts if isinstance(request, ModelRequest) else ()
        if not any(isinstance(p, UserPromptPart) for p in parts) or any(
            isinstance(p, ToolReturnPart) for p in parts
        ):
            return request_context
        bound = await asyncio.to_thread(tasks, session_id)
        announced.add(session_id)
        announce.discard(session_id)
        has_when = any(k == "done_when" for t in bound for k, _ in t.extra)
        # A board task matters when nothing else told the model about verdicts.
        if changed or (bound and (default.empty or has_when)):
            note = await asyncio.to_thread(note_text, session_id, bound, changed)
            parts.append(UserPromptPart(note))
        return request_context

    @pcode.hooks.on.before_tool_execute
    async def snapshot_before(ctx, *, call, tool_def, args):
        if tool_def.name in ACTING_TOOLS and not is_side(ctx):
            state = run_state(ctx)
            if not state.mutated:
                snapshot = await asyncio.to_thread(d.git_snapshot, workspace)
                state.before[call.tool_call_id] = snapshot
        return args

    @pcode.hooks.on.after_tool_execute
    async def track_changes(ctx, *, call, tool_def, args, result):
        if is_side(ctx):
            return result
        name = tool_def.name
        state = run_state(ctx)
        mutating = name in MUTATING_TOOLS or (
            name == "shell" and bool(MUTATING_SHELL.search(str(args.get("command", ""))))
        )
        before = state.before.pop(getattr(call, "tool_call_id", None), None)
        if not mutating and before is not None and not state.mutated:
            mutating = await asyncio.to_thread(d.git_snapshot, workspace) not in (None, before)
        if mutating and not state.mutated:
            state.mutated = True
            session_id = remember_session(ctx)
            if session_id and d.load_verdict(session_dir, session_id) is not None:
                stop_recheck(session_id)
                await save(session_id, None)
        return result

    def changed(state: RunState) -> bool:
        return state.mutated

    @pcode.hooks.on.after_model_request
    async def require_verdict(ctx, *, request_context, response):
        if is_side(ctx):
            return response
        state = runs.get(ctx.run_id or "")
        if state is None or state.reported or state.nudged:
            return response
        if response.tool_calls or response.finish_reason not in (None, "stop"):
            return response
        # A nudge spends an output retry, and running out ends the turn with its work
        # done: only nudge with the whole budget still there, leaving one spare.
        if ctx.retry > 0 or ctx.max_retries < 2:
            return response
        if not changed(state):
            return response
        session_id = remember_session(ctx)
        bound = await asyncio.to_thread(tasks, session_id)
        if not bound and (await asyncio.to_thread(definition, session_id, bound)).empty:
            return response
        state.nudged = True
        raise ModelRetry(NUDGE)

    def session_title(session_id: str, prompt: str) -> str:
        from pcode.sessions import SessionError, first_prompt, read_info

        title = ""
        try:
            info = read_info(session_dir / session_id)
            title = info.name or info.title or first_prompt(info, session_dir)
        except SessionError, OSError, ValueError:
            pass
        title = " ".join((title or prompt or "Unfinished session").split())
        return title if len(title) <= TITLE_LIMIT else title[: TITLE_LIMIT - 1].rstrip() + "…"

    def track(session_id: str, fields: dict[str, str], *, prompt: str = "", force: bool = False):
        """Bind one auto-created task to the session, or update the one it has.

        Never a second card: any task already bound (open, done, or archived) is
        reused, and a card the user dropped to Backlog (`unbound_from`) or a
        `/done untrack` stops new ones unless `force` (`/done track`).
        """
        from pcode.tasks import TaskError, TaskStore

        store = TaskStore(workspace)
        try:
            with track_lock:
                return _track(store, session_id, fields, prompt, force)
        except OSError, TaskError:
            return None

    def _track(store, session_id: str, fields: dict[str, str], prompt: str, force: bool):
        if store.tasks_for_session(session_id):
            updated = store.set_session_fields(session_id, fields, done=False)
            return updated[0] if updated else None
        dropped = [
            t
            for t in store.list(include_done=True)
            if dict(t.extra).get("unbound_from") == session_id
        ]
        if not force:
            if dropped or d.load_state(session_dir, session_id).get("untracked"):
                return None
        elif dropped:  # `/done track` after a drop to Backlog: rebind that card.
            task = dropped[0]
            extra = tuple((k, v) for k, v in task.extra if k != "unbound_from")
            store.save(replace(task, extra=extra, session_id=session_id, done=False))
            return store.set_session_fields(session_id, fields)[0]
        task = store.create(
            session_title(session_id, prompt), body=fields.get("verdict_reason", "")
        )
        store.bind_session(task.id, session_id)
        return store.set_session_fields(session_id, {"auto": "true", **fields})[0]

    def finish_turn(ctx, state: RunState, outcome: str | None, error: BaseException | None):
        """At the end of a turn: file one that changed things but isn't done."""
        session_id = remember_session(ctx)
        if not session_id or not changed(state):
            return
        prompt = ctx.prompt if isinstance(getattr(ctx, "prompt", None), str) else ""
        verdict = d.load_verdict(session_dir, session_id) if state.reported else None
        if verdict is not None and verdict.status == "done":
            return  # Done closed its card in `record`; a late failure doesn't undo that.
        bound = tasks(session_id)
        # Only where verdicts are asked for: a definition of done or a board task.
        if not bound and definition(session_id, bound).empty:
            return
        if verdict is not None and outcome is None:
            track(session_id, d.task_fields(verdict), prompt=prompt)
            return
        if verdict is not None:
            return  # A verdict filed this turn stands over a later failure.
        outcome = outcome or "unreported"
        reason = d.OUTCOMES[outcome]
        if error is not None:
            reason = " ".join(f"{reason}: {type(error).__name__}: {error}".split())[:200]
        fields = d.outcome_fields(outcome, reason)
        d.update_state(session_dir, session_id, outcome=fields)
        track(session_id, fields, prompt=prompt)

    # A run that failed or was cancelled, waiting to see whether pcode re-runs the turn.
    broken: dict[str, tuple[RunState, asyncio.Task, tuple]] = {}

    def file_later(ctx, state: RunState, outcome: str, error: BaseException | None) -> None:
        session_id = remember_session(ctx)
        if not session_id:
            return

        async def later() -> None:
            await asyncio.sleep(FOLLOW_UP_SECONDS)
            broken.pop(session_id, None)
            try:
                await asyncio.to_thread(finish_turn, ctx, state, outcome, error)
            except Exception as failure:  # noqa: BLE001 - never surface from a timer
                pcode.ui.notify(f"Could not file the turn on the board: {failure}", "warning")

        if session_id in broken:
            broken.pop(session_id)[1].cancel()
        timer = asyncio.get_running_loop().create_task(later())
        broken[session_id] = (state, timer, (ctx, state, outcome, error))

    def resume_broken(ctx, state: RunState) -> None:
        """A retry, failover or resend of a broken run: carry its changes into this one."""
        session_id = base_conversation(getattr(ctx, "conversation_id", None)) or ""
        if (entry := broken.pop(session_id, None)) is None:
            return
        previous, timer, _ = entry
        timer.cancel()
        state.mutated = state.mutated or previous.mutated
        state.reported = state.reported or previous.reported
        state.failures = max(state.failures, previous.failures)

    @pcode.hooks.on.run
    async def track_turn(ctx, *, handler):
        if is_side(ctx):
            return await handler()
        state = run_state(ctx)
        resume_broken(ctx, state)
        try:
            result = await handler()
        except BaseException as error:
            # No I/O here (the task may be cancelled): file it later unless pcode re-runs.
            with contextlib.suppress(Exception):
                if isinstance(error, asyncio.CancelledError):
                    file_later(ctx, state, "interrupted", None)
                elif isinstance(error, Exception):
                    file_later(ctx, state, "failed", error)
            raise
        finally:
            runs.pop(ctx.run_id or "", None)
        try:
            await asyncio.to_thread(finish_turn, ctx, state, None, None)
        except Exception as error:  # noqa: BLE001 - never fail a finished turn over this
            pcode.ui.notify(f"Could not file the turn on the board: {error}", "warning")
        return result

    def describe(session_id: str) -> str:
        lines = []
        session_override = override(session_id)
        result = definition(session_id)
        lines.append("Definition of done:\n" + (result.render() or "(none configured)"))
        if session_override is not None:
            lines.append(f"Session override: /done {session_override.mode} {session_override.text}")
        verdict = d.load_verdict(session_dir, session_id) if session_id else None
        if verdict is not None:
            line = f"Last verdict: {verdict.label()}: {verdict.reason}"
            if verdict.needs:
                line += f"\nNeeds: {verdict.needs}"
            if verdict.checks:
                line += "\n" + d.summarize([d.CheckResult(**c) for c in verdict.checks])
            lines.append(line)
        elif session_id and (outcome := d.load_state(session_dir, session_id).get("outcome")):
            lines.append(f"Last turn: {outcome.get('verdict')}: {outcome.get('verdict_reason')}")
        if session_id:
            bound = tasks(session_id)
            if bound:
                lines.append("Board task: " + ", ".join(f"{t.id} {t.title}" for t in bound))
            elif d.load_state(session_dir, session_id).get("untracked"):
                lines.append("Not tracked on the board (/done track to add it).")
        return "\n\n".join(lines)

    def track_command(session_id: str, on: bool) -> None:
        from pcode.tasks import TaskError, TaskStore

        if not session_id:
            pcode.ui.notify("Send a message first: this session has no id yet.", "warning")
            return
        if on:
            d.update_state(session_dir, session_id, untracked=None)
            state = d.load_state(session_dir, session_id)
            verdict = d.load_verdict(session_dir, session_id)
            if verdict is not None:
                fields = d.task_fields(verdict)
            else:
                fields = state.get("outcome") or d.outcome_fields(
                    "unreported", "Tracked with /done track"
                )
            task = track(session_id, fields, force=True)
            if task is not None and verdict is not None and verdict.status == "done":
                TaskStore(workspace).set_session_fields(session_id, {}, done=True)
            pcode.ui.notify(f"Tracked on the board as {task.id}." if task else "Could not add it.")
            return
        d.update_state(session_dir, session_id, untracked=True)
        store = TaskStore(workspace)
        kept = []
        for task in store.tasks_for_session(session_id):
            if dict(task.extra).get("auto") == "true":
                with contextlib.suppress(OSError, TaskError):
                    store.delete(task.id)
            else:
                kept.append(task.id)
        note = "No longer tracked: unfinished turns won't add a card."
        if kept:
            note += f" Your own card {', '.join(kept)} stays; move or archive it on the board."
        pcode.ui.notify(note)

    def done_command(argument: str) -> None:
        argument = argument.strip()
        session_id = current["session"]
        if argument in ("", "show"):
            pcode.ui.notify(describe(session_id))
            return
        if argument == "checks":
            pcode.ui.notify("Checks: " + ", ".join(d.available_checks(workspace)))
            return
        if argument in ("track", "untrack"):
            track_command(session_id, argument == "track")
            return
        if argument == "reset":
            parsed = None
        else:
            parsed = d.Override.parse(argument)
            if parsed is None:
                pcode.ui.notify("Usage: /done [+|=] TEXT or CHECK ARGS (; separated)", "warning")
                return
        overrides[session_id] = parsed
        if session_id:
            d.update_state(session_dir, session_id, override=parsed)
            announce.add(session_id)
        pcode.ui.notify(describe(session_id))

    pcode.register_command(
        "/done",
        "Show or change what done means for this session",
        done_command,
        arguments=("show", "checks", "reset", "track", "untrack"),
        free_arguments=True,  # `+ TEXT` adds to the default, `= TEXT` replaces it
        argument_descriptions={
            "show": "The definition of done and the last verdict",
            "checks": "List the named checks available here",
            "reset": "Drop this session's override",
            "track": "Keep this session on the board as a task until it's done",
            "untrack": "Stop filing this session's unfinished turns as a task",
        },
    )

    @pcode.on_close
    async def stop_rechecks() -> None:
        # Closing before a broken turn's timer fires: file it now rather than lose it.
        for _, timer, filing in list(broken.values()):
            timer.cancel()
            with contextlib.suppress(Exception):
                await asyncio.to_thread(finish_turn, *filing)
        broken.clear()
        tasks_ = list(recheck.values())
        for task in tasks_:
            task.cancel()
        for task in tasks_:
            with contextlib.suppress(asyncio.CancelledError):
                await task
        recheck.clear()
