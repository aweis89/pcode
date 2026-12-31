"""The shell tool, expressed as jobs: one way to run, two ways to wait.

Harness's persistent `shell` launches every command detached and differs only
in whether the call blocks, which is the right shape. What it lacks is a name
for the thing that outlives the call. Without one, a command that is still
running can only be handed back as a PID and two paths, so the model's only way
to learn it finished is to poll with `sleep`, an interrupted wait kills the
command, and nothing can list what a session left running.

This toolset keeps the execution model and adds the missing noun. `shell`
returns either a finished result or a job handle; `wait_for_job` blocks on a
handle without re-running anything; completions are delivered by
`pcode.job_notices` at the next model request. Polling from the model is
therefore never the right move, and the instructions say so.
"""

from __future__ import annotations

import codecs
import contextlib
import fnmatch
import os
import re
import time
from collections.abc import Collection, Mapping
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

import anyio
from pydantic_ai import RunContext
from pydantic_ai.exceptions import ModelRetry
from pydantic_ai.tools import AgentDepsT
from pydantic_ai.toolsets import AbstractToolset
from pydantic_ai_harness.shell import (
    CommandFinishedEvent,
    CommandOutputEvent,
    CommandStartedEvent,
    Shell,
    ShellToolset,
)

# Private: pcode's job tools turn errors into retries exactly as Harness's do.
from pydantic_ai_harness.shell._policy import recoverable

from pcode import (
    change_events,
    direnv_env,
    inherited_secrets,
    mac_privacy,
    own_worktrees,
    session_commits,
    session_prs,
)
from pcode.jobs import OUTPUT_TAIL_BYTES, Job, JobRegistry, format_duration, registry
from pcode.review_bot import _TOKEN as BOT_TOKEN
from pcode.review_bot import BotShell
from pcode.review_policy import bot_login, project_policy
from pcode.session_secrets import STORE, StreamRedactor
from pcode.shell import clipped
from pcode.steering import holding_back_results, steering_pending

# Long enough for a real build or test suite, short enough that the tool call
# returns before provider request timeouts and the conversation keeps its
# request/response cadence.
MAX_WAIT_SECONDS = 270.0

_POLL_INTERVAL = 0.05
# Bounds the events one wait emits into the live preview, matching the
# model-visible tail so "capped" means the same thing in both places.
_EVENT_BUDGET_BYTES = OUTPUT_TAIL_BYTES
# When `wait_for_job` attaches to a job that has already printed a lot, or a
# command prints faster than the preview reads, go on from near the tail so the
# live preview shows fresh output rather than working through old lines.
_TAIL_START_BYTES = _EVENT_BUDGET_BYTES // 4
# `until_output` keeps reading past the preview budget, but not without end.
_MATCH_READ_BYTES = 1_048_576
# What it matches against: a readiness banner is a line, not a log.
_MATCH_BUDGET_CHARS = 262_144
# Every preview update carries the whole tail, so a command that never stops
# printing updates it this often at most once it has printed a tail's worth.
_BUSY_EMIT_SECONDS = 0.25

# How long a command runs before `job_output` wonders what holds it up.
_SLOW_SECONDS = 10.0


async def _prompt_note(job: Job) -> str:
    """What to say of a running command that macOS is likely holding up; "" for any other."""
    if job.queued or job.cwd is None:
        return ""
    name = await anyio.to_thread.run_sync(mac_privacy.waiting_on, job.command, job.cwd)
    if name is None:
        return ""
    return (
        f" It may be stuck, not slow: macOS blocks reads of ~/{name} until the user answers a "
        "permission prompt on this Mac. Ask them to look for it, behind other windows too. Once "
        "allowed, the command carries on by itself; starting it again only hangs again."
    )


class JobShellToolset(ShellToolset[AgentDepsT]):
    """Harness's shell toolset with its persistent tool replaced by job tools."""

    def __init__(
        self, *, jobs: JobRegistry, workdir: Path, direnv: bool = False, **kwargs: Any
    ) -> None:
        super().__init__(**kwargs)
        self._direnv = direnv
        self._jobs = jobs
        self._bot = BotShell()
        # Jobs run on this host through `pcode.jobs`, not `ctx.workspace`, so
        # the toolset keeps its own start directory (upstream's is deprecated).
        self._workdir = workdir
        # Harness registered its own persistent `shell` from the tool list.
        # Drop it and register ours under the same name, so the model sees one
        # shell tool and the UI wiring keyed on that name still matches.
        self.tools.pop("shell", None)
        command_metadata = {"code_arg_name": "command", "code_arg_language": "shell"}
        self.add_function(self.shell, name="shell", metadata=command_metadata)
        self.add_function(self.wait_for_job, name="wait_for_job")
        self.add_function(self.job_output, name="job_output")
        self.add_function(self.stop_job, name="stop_job")
        self.add_function(self.list_jobs, name="list_jobs")

    async def for_run(self, ctx: RunContext[AgentDepsT]) -> AbstractToolset[AgentDepsT]:
        """Per-run instance, but the registry is shared: jobs outlive the run."""
        return JobShellToolset[AgentDepsT](
            jobs=self._jobs,
            workdir=self._workdir,
            direnv=self._direnv,
            allowed_commands=self._allowed_commands,
            denied_commands=self._denied_commands,
            denied_operators=self._denied_operators,
            default_timeout=self._default_timeout,
            max_output_chars=self._max_output_chars,
            max_file_bytes=self._max_file_bytes,
            persist_cwd=self._persist_cwd,
            allow_interactive=self._allow_interactive,
            env=self._env,
            denied_env_patterns=self._denied_env_patterns,
            tools=self._tools,
            id=self.id,
        )

    async def __aexit__(self, *args: Any) -> None:
        """Leave jobs alone on run teardown; the registry owns their lifetime."""
        await super().__aexit__(*args)

    # -- tools ---------------------------------------------------------------

    @recoverable
    async def shell(
        self,
        ctx: RunContext[AgentDepsT],
        command: str,
        *,
        background: bool = False,
        timeout: float | None = None,
        purpose: str = "",
        resource: str = "",
        secrets: list[str] | None = None,
        cwd: str | None = None,
    ) -> str:
        """Run a shell command and wait for its output and exit status.

        Commands run under `/bin/sh -c`, not the user's login shell, so write
        POSIX sh: no fish or zsh syntax, and no bash-only features such as
        `<(...)` or `[[ ]]`. Wrap a command that needs bash in
        `bash -c '...'`.

        If you have independent work to do while it runs, pass
        `background=True` and you get a job handle immediately instead.

        The command outlives this call either way. When a wait ends before the
        command does -- it exceeded `timeout`, or the user sent a follow-up --
        you get a job handle rather than a result, and it keeps running.

        You are told when a job finishes: its exit status reaches you
        automatically before your next model request. Don't `sleep` in a
        separate call to pass time, and don't re-run a command to learn how the
        first one went. To watch a long job, call `wait_for_job` with
        `until_output` matching the line you care about (an early failure, a
        readiness message). When the source only gives snapshots, a
        `while ...; do ...; sleep N; done` loop inside one background command
        is fine; the rule is about your own turns, not the script.

        The reported exit status is the pipeline's last command, so
        `make test | tail` exits 0 even when make fails; read the output.

        Args:
            command: The shell command to run.
            background: True to get a job handle at once instead of waiting.
            timeout: Seconds to wait before handing back a job handle (max 270).
            purpose: Why you are running this, at most 8 words, present tense
                (e.g. "running the end-to-end suite"). Give it for background
                or long-running commands; leave it empty for quick ones.
            resource: Shared project resource to hold while it runs. If busy, returns a
                queued job handle. A simple Pcode make app uses app-build automatically
                (app tests queue by themselves); name it for compound commands.
            secrets: Names from `request_secret`, or of withheld variables, to set.
            cwd: Directory to run in (default: the workspace). For another project use it,
                not `cd`: it loads that project's direnv.
        """
        self._check_command(command)
        wait = self._wait_seconds(timeout)
        directory = self._directory(cwd)
        adding = None
        try:
            env, values, note = await self.environment(directory, secrets or ())
            receipt = change_events.prepare_commit(command, directory, env, ctx.tool_call_id or "")
            if receipt and receipt.marker:
                env = dict(os.environ if env is None else env, GIT_REFLOG_ACTION=receipt.marker)
            prepared = await anyio.to_thread.run_sync(own_worktrees.prepare, command, directory)
            adding = own_worktrees.watch(prepared)
            job = self._jobs.launch(
                command,
                cwd=directory,
                env=env,
                background=background,
                purpose=purpose,
                resource=resource,
                pulls=session_prs.owner(command),
                commits=session_commits.owner(command),
                secrets=values,
            )
            job.receipt = receipt
            job.worktrees = own_worktrees.session_directory(adding)
            if adding:
                adding.job = job
        except ValueError as exc:
            own_worktrees.cancel(adding)
            raise ModelRetry(str(exc)) from exc
        except BaseException:
            own_worktrees.cancel(adding)
            raise
        if not background:
            job.waiting = True
        try:
            await ctx.emit(
                CommandStartedEvent(
                    tool_call_id=ctx.tool_call_id, command=command, pid=job.supervisor_pid
                )
            )
            if background:
                await self._emit_finished(ctx, job, truncated=False)
                return note + self._handle(job, reason="Started in the background.")
            return note + await self._wait(ctx, job, timeout=wait, detach_if_queued=True)
        except BaseException:
            if not background:
                job.waiting = False
            raise

    @recoverable
    async def wait_for_job(
        self,
        ctx: RunContext[AgentDepsT],
        job_id: str,
        *,
        timeout: float | None = None,
        until_output: str | None = None,
    ) -> str:
        """Wait for a job started by `shell`. It is not re-run.

        Returns the job's output and exit status once it finishes, or a job
        handle again if the wait ends first. Use this when you need a
        background job's result before you can continue. Results of tools called
        together arrive together, so call it on its own if you need another
        tool's result sooner.

        Pass `until_output` to wait for readiness instead of exit: a server
        that never exits is ready when its log says so.

        Args:
            job_id: The job to wait for, e.g. "j3".
            timeout: Seconds to wait before handing back a job handle (max 270).
            until_output: Regular expression; stop waiting at the first match.
        """
        job = self._require(job_id)
        pattern = self._compile(until_output)
        if not job.running:
            return self._result(job)
        await ctx.emit(
            CommandStartedEvent(
                tool_call_id=ctx.tool_call_id, command=job.command, pid=job.supervisor_pid
            )
        )
        return await self._wait(
            ctx,
            job,
            timeout=self._wait_seconds(timeout),
            match=pattern,
            from_tail=pattern is None,
        )

    @recoverable
    async def job_output(self, job_id: str) -> str:
        """Read a job's output so far without waiting for it.

        Use this to inspect progress. It is not a way to find out whether a job
        finished: that is reported to you automatically.

        Args:
            job_id: The job to read, e.g. "j3".
        """
        job = self._require(job_id)
        self._jobs.refresh()
        if not job.running:
            return self._result(job)
        if job.queued:
            return self._handle(job, reason="Queued.")
        note = await _prompt_note(job) if job.elapsed >= _SLOW_SECONDS else ""
        return self._running(job, reason=f"Still running.{note}")

    @recoverable
    async def stop_job(self, job_id: str) -> str:
        """Stop a running job and everything it started.

        Args:
            job_id: The job to stop, e.g. "j3".
        """
        job = self._require(job_id)
        stopped = self._jobs.stop(job)
        # This call is the report; a notice at the next request would only tell
        # the model what it just did.
        job.announced.add("model")
        elapsed = format_duration(job.elapsed)
        if not stopped:
            return f"[{job.id} · {job.outcome()} · {elapsed}] Already finished."
        return f"[{job.id} · stopped · {elapsed}] {job.label()}"

    @recoverable
    async def list_jobs(self) -> str:
        """List this session's jobs, running first, with their status."""
        self._jobs.refresh()
        jobs = sorted(self._jobs.jobs.values(), key=lambda job: (not job.running, job.started_at))
        if not jobs:
            return "No jobs have been started."
        return "\n".join(job.summary() for job in jobs)

    # -- waiting -------------------------------------------------------------

    async def _wait(
        self,
        ctx: RunContext[AgentDepsT],
        job: Job,
        *,
        timeout: float,
        match: re.Pattern[str] | None = None,
        from_tail: bool = False,
        detach_if_queued: bool = False,
    ) -> str:
        """Stream the job's log until it exits, matches, times out, or is abandoned.

        Cancellation is the interesting case. The command is not ours to kill
        just because the caller stopped listening: a follow-up means "stop
        waiting", and only an explicit interrupt means "stop working". The
        policy lives on the registry because the app knows which one happened
        and this coroutine does not.
        """
        stream = _OutputStream(job, ctx, matching=match is not None, from_tail=from_tail)
        matched = False
        released = False
        holding_back = False
        hint = ""
        generation = self._jobs.release_generation
        job.waiting = True
        try:
            with anyio.move_on_after(timeout):
                while True:
                    self._jobs.refresh()
                    if not job.running or (detach_if_queued and job.queued and job.ticket):
                        break
                    await stream.emit()
                    if match is not None and match.search(stream.matchable):
                        matched = True
                        break
                    # The release signal handles existing waits. Input may
                    # also arrive after tool admission but before this wait, or
                    # become deliverable once MCP activation finishes.
                    if self._jobs.release_generation != generation or steering_pending(ctx):
                        released = True
                        break
                    if holding_back_results(ctx):
                        holding_back = True
                        break
                    await anyio.sleep(_POLL_INTERVAL)
            await stream.drain()
            # Still inside the wait: an interrupt here has to reach the command too.
            if job.running and not (matched or released or holding_back):
                hint = await _prompt_note(job)
        except BaseException:
            if self._jobs.cancel_policy == "stop":
                self._jobs.stop(job)
            else:
                job.detached = True
                self._jobs.mark_waited(job)
            raise
        finally:
            job.waiting = False
        await self._emit_finished(ctx, job, truncated=stream.truncated)
        if matched:
            self._jobs.mark_waited(job)
            return self._handle(job, reason="Matched until_output; the command is still running.")
        if job.running:
            self._jobs.mark_waited(job)
            if detach_if_queued and job.queued and job.ticket:
                return self._handle(job, reason="Queued in the background.")
            if released:
                reason = "The user sent a follow-up, so the wait ended; the command did not."
            elif holding_back:
                reason = (
                    "The user sent a message recently and this wait was holding back your "
                    "other results, so the wait ended; the command did not. Finish what the "
                    f'user asked first. To wait again after that, call wait_for_job("{job.id}") '
                    "with no other tool beside it"
                    + (", passing the same until_output." if match is not None else ".")
                )
            else:
                reason = f"The wait ended after {format_duration(timeout)}, not the command."
            return self._running(job, reason=f"{reason} It was not killed.{hint}")
        return self._result(job)

    async def _emit_finished(
        self, ctx: RunContext[AgentDepsT], job: Job, *, truncated: bool
    ) -> None:
        await ctx.emit(
            CommandFinishedEvent(
                tool_call_id=ctx.tool_call_id,
                pid=job.supervisor_pid,
                output_path=str(job.output_path),
                status_path=str(job.status_path),
                exit_code=job.exit_code,
                truncated=truncated,
                line_count=None,
            )
        )

    # -- result rendering ----------------------------------------------------

    def _result(self, job: Job) -> str:
        """A finished job: its output and one status line, with no handles.

        Handles are what you need to come back to a command later. A command
        that is over has nothing to come back to, and repeating a PID and two
        paths on every `ls` both wastes context and teaches the model that
        every command is something to be managed.

        Handing over the result is the model's report of the exit, so it gets
        no second notice at its next request and no wake-up turn for it.
        """
        job.announced.add("model")
        output, truncated = self._jobs.read_output(job)
        lines = [output.rstrip("\n")] if output.strip() else []
        status = f"[{job.id} · {job.outcome()} · {format_duration(job.elapsed)}]"
        if truncated:
            status += f"\nEarlier output was dropped; the full log is at {job.output_path}"
        lines.append(status)
        return "\n".join(lines)

    def _running(self, job: Job, *, reason: str) -> str:
        """Its handle, or its result if it ended while working out the reason."""
        self._jobs.refresh()
        return self._handle(job, reason=reason) if job.running else self._result(job)

    def _handle(self, job: Job, *, reason: str) -> str:
        """A running job: what it has printed, plus how to get back to it."""
        output, truncated = self._jobs.read_output(job, max_bytes=OUTPUT_TAIL_BYTES // 2)
        lines = []
        if output.strip():
            lines.append(output.rstrip("\n"))
            if truncated:
                lines.append(f"[earlier output is in {job.output_path}]")
        if job.resource:
            reason = f"{job.resource_status()}. {reason}"
        lines.append(
            f"[{job.id} · running · pid {job.pid or job.supervisor_pid} · "
            f"{format_duration(job.elapsed)}] {reason}\n"
            f"Command: {job.command}\n"
            f"Its exit status will reach you automatically; do not sleep or poll for it. "
            f'Use wait_for_job("{job.id}") to block on it, job_output("{job.id}") to see '
            f'progress, stop_job("{job.id}") to stop it.'
        )
        return "\n".join(lines)

    # -- helpers -------------------------------------------------------------

    def _directory(self, cwd: str | None) -> Path:
        directory = self._workdir / Path(cwd).expanduser() if cwd else self._workdir
        if cwd and not directory.is_dir():
            raise ModelRetry(f"Working directory does not exist: {directory}")
        return directory

    async def environment(
        self, directory: Path, secrets: Collection[str] = ()
    ) -> tuple[dict[str, str] | None, dict[str, str], str]:
        """What a command in `directory` runs with: its environment, the secrets it
        asked for, and a line to put above its result."""
        env, note = self._resolve_env(), ""
        session = env  # Where this project's bot login is, if it has one.
        if self._direnv:
            base = dict(os.environ) if env is None else env
            env, note = await self._loaded(directory, base)
            if directory != self._workdir and await anyio.to_thread.run_sync(self._has_bot):
                session, other = await self._loaded(self._workdir, base)
                note = "\n".join(filter(None, [note, other]))
        found: Mapping[str, str] = {}
        withheld: Mapping[str, str] = {}
        if env is not None:
            found = await anyio.to_thread.run_sync(inherited_secrets.find, env)
            withheld = await anyio.to_thread.run_sync(inherited_secrets.withheld, env)
        try:
            chosen = await anyio.to_thread.run_sync(self._with_bot, directory, env, session)
        except ValueError as error:
            # A refused reload may be why the bot's login is missing.
            raise ValueError(f"{note} {error}".strip()) from error
        # The project's bot login is there for every command, in place of the user's own.
        bot = {"GH_TOKEN", "GITHUB_TOKEN"} if chosen is not env else set()
        values: dict[str, str] = {}
        for name in secrets:
            shared = STORE.get(name)
            if (shared is not None and shared.commands) or env is None or name not in env:
                values |= STORE.command_values([name])
            elif name in found and name not in bot and name != BOT_TOKEN:
                values[name] = env[name]
        if withheld and chosen is not None:
            chosen = {n: v for n, v in chosen.items() if n not in withheld or n in bot}
        return chosen, values, f"{note}\n" if note else ""

    async def _loaded(self, directory: Path, env: dict[str, str]) -> tuple[dict[str, str], str]:
        """`env` with `directory`'s direnv, less what commands may never have."""
        env, note = await direnv_env.command_env(directory, env, root=self._workdir)
        return self._permitted(env), note

    def _has_bot(self) -> bool:
        try:
            return bool(bot_login(project_policy(self._workdir)))
        except ValueError:
            return True  # A damaged policy may name one; `BotShell` decides.

    def _with_bot(
        self, directory: Path, env: dict[str, str] | None, session: dict[str, str] | None
    ) -> dict[str, str] | None:
        """`env` signed in as the project's bot, if it has one.

        A command in another repository uses that one's bot. If it has none, this
        session's still holds, so a `cwd` is no way around it.
        """
        if directory != self._workdir:
            from pcode.worktree import repo_scope

            if repo_scope(directory) != repo_scope(self._workdir):
                chosen = self._bot.environment(directory, env)
                if chosen is not env:
                    return chosen
        source = env
        if env is not None and session is not env and (token := (session or {}).get(BOT_TOKEN)):
            source = {**env, BOT_TOKEN: token}
        chosen = self._bot.environment(self._workdir, source)
        return env if chosen is source else chosen

    def _permitted(self, env: dict[str, str]) -> dict[str, str]:
        """`env` without the names commands may never have, whoever set them."""
        return {
            name: value
            for name, value in env.items()
            if not any(fnmatch.fnmatchcase(name, p) for p in self._denied_env_patterns)
        }

    def _require(self, job_id: str) -> Job:
        job = self._jobs.get(job_id)
        if job is None:
            known = ", ".join(sorted(self._jobs.jobs)) or "none"
            raise ModelRetry(f"No job {job_id!r}. Known jobs: {known}.")
        return job

    def _wait_seconds(self, timeout: float | None) -> float:
        if timeout is None:
            return min(self._default_timeout, MAX_WAIT_SECONDS)
        if timeout <= 0:
            raise ModelRetry("timeout must be greater than zero.")
        return min(timeout, MAX_WAIT_SECONDS)

    def _compile(self, pattern: str | None) -> re.Pattern[str] | None:
        if pattern is None:
            return None
        try:
            return re.compile(pattern)
        except re.error as error:
            raise ModelRetry(f"until_output is not a valid regular expression: {error}") from error


class _OutputStream:
    """Incremental reader that turns a job's log into bounded UI events.

    Showing and matching treat a flood differently on purpose. The preview is a
    transient view of the end, so it skips ahead when it falls behind;
    `until_output` has to read what it would skip, because a chatty server
    could print its readiness banner in there.
    """

    def __init__(
        self,
        job: Job,
        ctx: RunContext[Any],
        *,
        matching: bool = False,
        from_tail: bool = False,
    ) -> None:
        self.job = job
        self.ctx = ctx
        self.matching = matching
        self.start_offset = self._tail_offset(job) if (from_tail and not matching) else 0
        self.offset = self.start_offset
        self.matchable = ""
        self.truncated = False
        self._pending = ""
        self._emitted_at = 0.0
        self._restart(cut=self.start_offset > 0)

    def _restart(self, *, cut: bool) -> None:
        """Read on from a place that doesn't follow what was read before."""
        self.decoder = codecs.getincrementaldecoder("utf-8")(errors="replace")
        self.redactor = StreamRedactor(STORE.redactor, cut=cut) if STORE.active else None

    @staticmethod
    def _tail_offset(job: Job) -> int:
        try:
            size = job.output_path.stat().st_size
            if size <= _TAIL_START_BYTES:
                return 0
            start = size - _TAIL_START_BYTES
            with job.output_path.open("rb") as source:
                source.seek(start)
                head = source.read(_TAIL_START_BYTES)
        except OSError:
            return 0
        # Advance past the first line break, or the first redraw of a progress bar,
        # so we never split a line. One endless line can only start on a character.
        if (ending := re.search(rb"[\r\n](?=.)", head, re.DOTALL)) is not None:
            return start + ending.end()
        return start + len(head) - len(head.lstrip(bytes(range(0x80, 0xC0))))

    def _skip_to_tail(self) -> None:
        self.offset = max(self.offset, self._tail_offset(self.job))
        self._restart(cut=True)
        with self.job.output_path.open("rb") as source:
            source.seek(max(0, self.offset - 1))
            # The next frame of a progress bar goes over the last one shown.
            self._pending = "\r" if source.read(1) == b"\r" else "\n"
        self.truncated = True

    async def emit(self) -> bool:
        """Read what is new and show it when due. Returns whether there was anything."""
        try:
            behind = self.job.output_path.stat().st_size - self.offset
            if behind > _EVENT_BUDGET_BYTES and not (
                self.matching and self.offset < _MATCH_READ_BYTES
            ):
                self._skip_to_tail()
            with self.job.output_path.open("rb") as source:
                source.seek(self.offset)
                chunk = source.read(_MATCH_READ_BYTES if self.matching else _EVENT_BUDGET_BYTES)
        except OSError:
            return False
        self.offset += len(chunk)
        if text := self.decoder.decode(chunk):
            # Matched as printed: the pattern came from the model, the text never reaches it.
            self.matchable = (self.matchable + text)[-_MATCH_BUDGET_CHARS:]
            self._pending += text if self.redactor is None else self.redactor.feed(text)
            if len(self._pending) > _EVENT_BUDGET_BYTES:
                self._pending = clipped(self._pending, _EVENT_BUDGET_BYTES)
                self.truncated = True
        busy = self.offset - self.start_offset > _EVENT_BUDGET_BYTES
        if not busy or time.monotonic() - self._emitted_at >= _BUSY_EMIT_SECONDS:
            await self._show()
        return bool(chunk)

    async def _show(self) -> None:
        if self._pending:
            shown, self._pending = self._pending, ""
            self._emitted_at = time.monotonic()
            await self.ctx.emit(CommandOutputEvent(text=shown))

    async def drain(self) -> None:
        # Only what is there now: a command left running may never stop printing.
        with contextlib.suppress(OSError):
            size = self.job.output_path.stat().st_size
            while self.offset < size and await self.emit():
                pass
        if self.redactor is not None:
            self._pending += self.redactor.finish()
        await self._show()


@dataclass
class JobShell(Shell[AgentDepsT]):
    """`Shell`, but its commands are jobs this session can name and come back to.

    Commands start in `workdir` with `env` as their whole environment: they
    run through `pcode.jobs` on this host, not through `ctx.workspace`, whose
    local backend passes on only `PATH` and `HOME`.
    """

    workdir: Path = field(default_factory=Path.cwd, kw_only=True)
    # Load the `.envrc` of the directory each command runs in (`pcode.direnv_env`).
    direnv: bool = field(default=False, kw_only=True)

    def _make_toolset(self) -> JobShellToolset[AgentDepsT]:
        return JobShellToolset[AgentDepsT](
            jobs=registry(),
            workdir=Path(self.workdir),
            direnv=self.direnv,
            allowed_commands=self.allowed_commands,
            denied_commands=self.denied_commands,
            denied_operators=self.denied_operators,
            default_timeout=self.default_timeout,
            max_output_chars=self.max_output_chars,
            max_file_bytes=self.max_file_bytes,
            persist_cwd=self.persist_cwd,
            allow_interactive=self.allow_interactive,
            env=self.env,
            denied_env_patterns=self.denied_env_patterns,
            tools=self.tools,
            id=self.id or "shell",
        )
