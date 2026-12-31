"""Session-scoped registry of shell jobs that outlive the agent run.

One execution mechanism, two ways to wait. Every command is launched the same
way -- a detached supervisor in its own session, writing a combined output log
and an atomic status file -- so "foreground" and "background" differ only in
whether the caller waits for the result, not in how the process runs. That is
what makes the interesting transitions cheap: a wait can be abandoned when the
user interrupts with a follow-up without disturbing the command, and a
backgrounded job can be waited on later without re-running anything.

Ownership is deliberately here rather than in the tool call: the tool call is
the thing that gets cancelled. A registry that outlives it can still say what
is running, deliver exits without the model polling, and clean up logs.

The registry also outlives pcode. Its state lives under the XDG state dir, one
directory per pcode process holding the job logs and a `registry.json`, so a
later pcode can adopt whatever a dead one left running instead of the user
hunting for it with `ps`.
"""

from __future__ import annotations

import contextlib
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
from collections.abc import Callable, Iterable, Mapping
from contextlib import contextmanager
from contextvars import ContextVar
from dataclasses import dataclass, field
from pathlib import Path

from pcode import change_events, session_commits, session_prs
from pcode.session_secrets import STORE, StreamRedactor

# Logs of finished jobs are kept so the model can re-read output it already
# summarized, but not forever: each job owns a directory, and a long session
# runs hundreds. Evicting the oldest finished job bounds the disk cost without
# ever deleting a log while its command is still writing to it.
RETAINED_FINISHED_JOBS = 50

# The model-visible tail of a job's log. Matches the window Harness used, which
# is sized for a tool result rather than for the whole log.
OUTPUT_TAIL_BYTES = 16_000

# A stop is SIGTERM first, so a server can release its port and a migration can
# roll back; only a command that ignores it for this long is killed.
STOP_GRACE_SECONDS = 2.0

_SUPERVISOR = Path(__file__).with_name("_job_supervisor.py")


# Command-preview keys for a watched job (`/jobs watch`), so the preview can
# be shown for it even when the model's own commands are hidden.
WATCHED_PREFIX = "job:"


def _state_home() -> Path:
    return Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local" / "state")


def jobs_root() -> Path:
    """Where every pcode process keeps its job logs and registry record."""
    return _state_home() / "pcode" / "jobs"


def format_duration(seconds: float) -> str:
    if seconds < 1:
        return f"{seconds * 1000:.0f}ms"
    if seconds < 60:
        return f"{seconds:.1f}s"
    minutes, rest = divmod(int(seconds), 60)
    if minutes < 60:
        return f"{minutes}m{rest:02d}s"
    hours, minutes = divmod(minutes, 60)
    return f"{hours}h{minutes:02d}m"


def _clip(text: str, limit: int) -> str:
    text = " ".join(text.split())
    return text if len(text) <= limit else text[: limit - 1] + "…"


def _app_build(cwd: Path, command: str) -> bool:
    # Only the install, which replaces the one app everyone runs. Tests and compile
    # checks queue for build.sh's own build slots, which run more than one at a time.
    return bool(
        re.fullmatch(r"[ \t]*make[ \t]+app[ \t]*", command)
        and (cwd / "app/scripts/build.sh").is_file()
        and (cwd / "app/ghostty.lock").is_file()
    )


@dataclass
class Job:
    """One launched command and everything known about it without re-reading disk."""

    id: str
    command: str
    directory: Path
    supervisor_pid: int
    started_at: float
    background: bool
    # Why the model ran it, in its own words, for jobs it expects to come back
    # to. Empty for ordinary foreground commands, where the command is read
    # next to its own result and a label would only repeat it.
    purpose: str = ""
    pid: int | None = None
    exit_code: int | None = None
    ended_at: float | None = None
    stopped: bool = False
    # Set when a foreground wait was abandoned rather than completed, so the
    # next report can say why the model is holding a handle it did not ask for.
    detached: bool = False
    # Inherited from a pcode process that exited while this command ran. The
    # model of this session never launched it, so it is never woken for it.
    adopted: bool = False
    # The session whose model launched it, when known, so a pcode that picks it
    # up for that same session (a /detach, a restarted host) takes it back as
    # its own rather than as adopted.
    session: str = ""
    # True while a tool call is blocking on this job. The terminal uses it to
    # tell "in the background" from "what the live row already shows".
    waiting: bool = False
    announced: set[str] = field(default_factory=set)
    resource: str = ""
    ticket: str = ""
    position: int | None = None
    holder: str = ""
    submitted_at: float | None = None
    receipt: change_events.CommitReceipt | None = field(default=None, repr=False)
    # The session directory to save a pull request to, for a command that could create one.
    pulls: Path | None = None
    # And to save commits to, for a command that could make or push one.
    commits: Path | None = None
    # The session directory to save worktrees to, for a command that could change the session's.
    worktrees: Path | None = None
    # Names of the secrets in its environment, shared or inherited, never values.
    secrets: tuple[str, ...] = ()
    # Where it was started, when known.
    cwd: Path | None = None

    @property
    def queued(self) -> bool:
        return bool(self.running and self.resource and self.pid is None)

    def resource_status(self) -> str:
        if not self.queued:
            return f"resource: {self.resource}"
        detail = f"waiting for {self.resource}"
        if self.position:
            detail += f" · position {self.position}"
        if self.holder:
            detail += f" · held by {self.holder}"
        return detail

    def update_status(self, status: dict) -> None:
        self.pid = status.get("pid")
        if self.resource:
            self.resource = status.get("resource") or self.resource
            self.ticket = status.get("ticket") or self.ticket
            self.position = status.get("position")
            self.holder = status.get("holder") or ""
            self.started_at = status.get("started_at") or self.started_at

    @property
    def output_path(self) -> Path:
        return self.directory / "output.log"

    @property
    def status_path(self) -> Path:
        return self.directory / "status.json"

    @property
    def running(self) -> bool:
        return self.exit_code is None and not self.stopped

    @property
    def elapsed(self) -> float:
        return (self.ended_at or time.time()) - self.started_at

    def outcome(self) -> str:
        if self.stopped:
            return "stopped"
        if self.queued:
            return self.resource_status()
        if self.exit_code is None:
            return "running"
        return f"exit {self.exit_code}"

    def label(self) -> str:
        """The shortest honest name for this job: its purpose, else its command."""
        return _clip(self.purpose or self.command, 80)

    def summary(self) -> str:
        """One line for the inventory view, where you decide what to stop.

        Unlike `label`, this keeps the command even when a purpose exists: a
        stated intention is not evidence of what is actually running.
        """
        detail = self.label()
        if self.purpose:
            detail += f" · {_clip(self.command, 60)}"
        phase = self.outcome()
        if self.resource and not self.queued:
            phase += f" · {self.resource_status()}"
        line = f"[{self.id}] {detail} → {phase} · {format_duration(self.elapsed)}"
        if self.adopted:
            line += " · adopted from an earlier pcode"
        return line

    def record(self) -> dict:
        """What a later pcode needs to adopt this job: where it is, not what it said."""
        return {
            "command": self.command,
            "directory": str(self.directory),
            "supervisor_pid": self.supervisor_pid,
            "started_at": self.started_at,
            "purpose": self.purpose,
            "session": self.session,
            "resource": self.resource,
            "ticket": self.ticket,
            "submitted_at": self.submitted_at,
            "pulls": str(self.pulls) if self.pulls else "",
            "commits": str(self.commits) if self.commits else "",
            "cwd": str(self.cwd) if self.cwd else "",
        }


class JobRegistry:
    """Launches jobs, tracks their exits, and owns their log directories."""

    def __init__(
        self,
        *,
        retain: int = RETAINED_FINISHED_JOBS,
        state: Callable[[], Path] | None = None,
    ) -> None:
        self.jobs: dict[str, Job] = {}
        self._retain = retain
        # Resolved lazily: the state dir comes from the environment, which
        # tests change after the process-wide registry has been created.
        self._state = state
        self._home: Path | None = None
        # Directories this process has handed to others (`release`): the next
        # one gets a new name, so it never republishes jobs adopted elsewhere.
        self._released = 0
        self._counter = 0
        self._waited: set[str] = set()
        # Still reading a finished job's log for a pull request.
        self._recording: list[threading.Thread] = []
        # Jobs sent SIGTERM, by (deadline, children_killed) for SIGKILL escalation.
        self._terminating: dict[str, tuple[float, bool]] = {}
        # Ctrl+C means "stop what you are doing"; a typed follow-up means "stop
        # waiting, keep working". Only an abandoned wait consults this, so a
        # job the model explicitly backgrounded is never caught by either.
        self.cancel_policy = "detach"
        # Bumped by `release_waits`. A wait that sees it change hands back a
        # handle instead of blocking on to its timeout.
        self.release_generation = 0
        # The one session this process runs, set by a session host; "" where a
        # terminal may switch conversations. Stamped on each job it launches.
        self.session = ""

    def launch(
        self,
        command: str,
        *,
        cwd: Path,
        env: Mapping[str, str] | None = None,
        background: bool = False,
        purpose: str = "",
        resource: str = "",
        owner_pid: int | None = None,
        pulls: Path | None = None,
        commits: Path | None = None,
        secrets: Mapping[str, str] | None = None,
    ) -> Job:
        """Launch a detached job, or bind its lifetime to this process for operations.

        `secrets` joins this command's environment only. Its log is scrubbed of them, and
        of the inherited variables that look like secrets.
        """
        if owner_pid is not None and owner_pid != os.getpid():
            raise ValueError("Job owner must be the launching process")
        if resource and (not resource.strip() or not resource.isprintable()):
            raise ValueError("Resource name must be nonblank and printable")
        resource = resource.strip()
        purpose = " ".join(purpose.split())
        if _app_build(cwd, command):
            resource = resource or "app-build"
            env = dict(os.environ if env is None else env)
            path = env.get("PATH", os.defpath)
            if "/usr/sbin" not in path.split(os.pathsep):
                env["PATH"] = path + os.pathsep + "/usr/sbin"
        if secrets:
            env = {**(os.environ if env is None else env), **secrets}
        # Lazy: see `pcode.inherited_secrets`. A command prints what it inherits as
        # easily as what it was given, so its log is cleaned of both.
        from pcode import inherited_secrets

        inherited = inherited_secrets.find(os.environ if env is None else env)
        hidden = sorted({*(secrets or ()), *inherited})
        self._counter += 1
        home = self._directory()
        if home is None:
            directory = Path(tempfile.mkdtemp(prefix="pcode-job-"))
        else:
            directory = home / f"j{self._counter}"
            directory.mkdir(parents=True, exist_ok=True, mode=0o700)
            with contextlib.suppress(OSError):
                os.chmod(directory, 0o700)
        try:
            sandbox = COMMAND_SANDBOX.get()
            unsandboxed_supervisor = bool(resource or owner_pid is not None)
            prefix = (
                [] if sandbox is None else sandbox(None if unsandboxed_supervisor else directory)
            )
            argv = [sys.executable, str(_SUPERVISOR), str(directory), command]
            if unsandboxed_supervisor:
                argv.insert(1, "-I")
                # Only the runner needs queue access. Sandbox the command as usual,
                # without making the shared database or job directory writable by the command.
                argv.append(
                    json.dumps(
                        {
                            "resource": resource,
                            "owner_pid": owner_pid,
                            "session": self.session,
                            "job": f"j{self._counter}",
                            "purpose": purpose,
                            "prefix": prefix,
                            "state": str(_state_home().absolute()),
                            "profile": os.environ.get("PCODE_PROFILE_ID", ""),
                            "secrets": hidden,
                        }
                    )
                )
            else:
                if hidden:
                    argv.append(json.dumps({"secrets": hidden}))
                argv = [*prefix, *argv]
            submitted = time.time()
            process = subprocess.Popen(
                argv,
                cwd=cwd,
                env=None if env is None else dict(env),
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                start_new_session=True,
            )
        except BaseException:
            shutil.rmtree(directory, ignore_errors=True)
            raise
        # Reap the supervisor without tying the command's lifetime to this
        # event loop: the thread is a daemon and only calls wait().
        threading.Thread(target=process.wait, daemon=True).start()
        job = Job(
            id=f"j{self._counter}",
            command=command,
            directory=directory,
            supervisor_pid=process.pid,
            started_at=submitted,
            submitted_at=submitted if resource else None,
            resource=resource,
            background=background,
            purpose=purpose,
            session=self.session,
            pulls=pulls,
            commits=commits,
            secrets=tuple(hidden),
            cwd=Path(cwd),
        )
        self.jobs[job.id] = job
        self._save()
        return job

    def _directory(self) -> Path | None:
        """This process's own directory under the state root, or None when ephemeral."""
        if self._state is None:
            return None
        root = self._state()
        if self._home is None:
            name = str(os.getpid())
            self._home = root / (f"{name}-{self._released}" if self._released else name)
        if root.parent.name == "pcode":
            root.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
            with contextlib.suppress(OSError):
                os.chmod(root.parent, 0o700)
        root.mkdir(parents=True, exist_ok=True, mode=0o700)
        with contextlib.suppress(OSError):
            os.chmod(root, 0o700)
        self._home.mkdir(parents=True, exist_ok=True, mode=0o700)
        with contextlib.suppress(OSError):
            os.chmod(self._home, 0o700)
        return self._home

    def home(self) -> Path | None:
        """Where this registry publishes its jobs (`registry.json`), or None when ephemeral."""
        return self._directory()

    def _save(self) -> None:
        home = self._directory()
        if home is not None:
            _publish(home, os.getpid(), self.jobs)

    def release(self, session: str = "") -> "Released | None":
        """Let the next pcode to start adopt the running jobs, though this process lives on.

        For a session moving into a session host: a living owner's jobs are
        never adopted, so they would otherwise stay with this terminal, out of
        the session's sight. Jobs not yet tagged are tagged `session`, so that
        session's host takes them back as its own. None when nothing is running.
        """
        self.shutdown()
        if self._home is None or not self.jobs:
            return None
        for job in self.jobs.values():
            # Not one this terminal adopted itself: that stays a stranger's.
            if not job.adopted:
                job.session = job.session or session
        released = Released(self._home, self.jobs)
        _publish(self._home, None, self.jobs)
        self.jobs, self._home = {}, None
        self._released += 1
        return released

    def reclaim(self, released: "Released") -> bool:
        """Take back what `release` let go, unless another pcode adopted it meanwhile.

        A record claimed by a process that has since died (a host killed while
        it started) is taken back too. False if nothing was.
        """
        if self.jobs or self._home is not None:
            return False  # This process has moved on to a directory of its own.
        source = _claimable(released.home)
        if source is None or _claim(released.home, source) is None:
            return False
        _unclaim(released.home, delete=True)
        self.jobs, self._home = released.jobs, released.home
        self._released -= 1
        self._save()
        return True

    def adopt_orphans(self) -> list[Job]:
        """Take over the running jobs of pcode processes that are gone.

        Finished orphans are only logs nobody will read; their directories go
        with the dead process's record. A running one gets a fresh id here and
        keeps its directory, because its supervisor is still writing there.
        """
        if self._state is None:
            return []
        root = self._state()
        if not root.is_dir():
            return []
        adopted = []
        for home in sorted(root.iterdir()):
            # This process's own, and any it released for another to adopt.
            if home.name.split("-")[0] == str(os.getpid()) or not home.is_dir():
                continue
            if (source := _claimable(home)) is None:
                continue
            try:
                record = json.loads(source.read_text(encoding="utf-8"))
            except OSError, ValueError:
                continue
            owner = record.get("owner_pid") if isinstance(record, dict) else None
            if isinstance(owner, int) and _alive(owner):
                continue
            if (record := _claim(home, source)) is None:
                continue  # Another pcode took them first.
            owner = record.get("owner_pid")
            if isinstance(owner, int) and _alive(owner):
                # Republished by a living owner since it was read: put it back.
                _unclaim(home)
                continue
            entries = record.get("jobs", {})
            kept = set()
            for identity, entry in entries.items() if isinstance(entries, dict) else ():
                job = self._adopt(entry, identity)
                if job is not None:
                    adopted.append(job)
                    kept.add(job.directory.resolve())
                else:
                    self._record_missed(entry)
            for child in home.iterdir():
                if child.is_dir() and child.resolve() not in kept:
                    shutil.rmtree(child, ignore_errors=True)
                elif child.is_file():
                    child.unlink(missing_ok=True)
            _remove_if_empty(home)
        if adopted:
            self._save()
        return adopted

    def _record_missed(self, entry: object) -> None:
        """Save the pull request and commits of a job that finished with no pcode there to see."""
        with contextlib.suppress(OSError, KeyError, TypeError, ValueError):
            if not isinstance(entry, dict) or not (entry.get("pulls") or entry.get("commits")):
                return
            job = Job(
                id="",
                command=str(entry["command"]),
                directory=Path(entry["directory"]),
                supervisor_pid=0,
                started_at=float(entry["started_at"]),
                background=True,
                pulls=Path(entry["pulls"]) if entry.get("pulls") else None,
                commits=Path(entry["commits"]) if entry.get("commits") else None,
                cwd=Path(entry["cwd"]) if entry.get("cwd") else None,
            )
            if status := self._read_status(job):
                job.exit_code = status.get("exit_code")
                job.ended_at = status.get("ended_at")
                session_prs.record(job)
                session_commits.record(job)

    def finish_recording(self) -> None:
        """Let what is being read from finished jobs' logs land before those go."""
        for thread in self._recording:
            thread.join(5)
        self._recording.clear()

    def _adopt(self, entry: object, identity: str = "") -> Job | None:
        """A running job from another pcode's record, under its old id if that is free.

        The old id is what the conversation that started it knows it by.
        """
        if not isinstance(entry, dict):
            return None
        try:
            directory = Path(entry["directory"])
            supervisor_pid = int(entry["supervisor_pid"])
            command = str(entry["command"])
            started_at = float(entry["started_at"])
        except KeyError, TypeError, ValueError:
            return None
        if not directory.is_dir() or not _alive(supervisor_pid):
            return None
        session = str(entry.get("session") or "")
        counter = self._counter
        number = identity[1:] if identity.startswith("j") else ""
        if number.isdigit() and identity not in self.jobs:
            # Later launches count on from it, so never reuse it.
            self._counter = max(self._counter, int(number))
        else:
            self._counter += 1
            identity = f"j{self._counter}"
        job = Job(
            id=identity,
            command=command,
            directory=directory,
            supervisor_pid=supervisor_pid,
            started_at=started_at,
            # Nothing here is waiting on it, which is what background means.
            background=True,
            purpose=str(entry.get("purpose") or ""),
            resource=str(entry.get("resource") or ""),
            ticket=str(entry.get("ticket") or ""),
            submitted_at=entry.get("submitted_at"),
            # This session's own, handed over by a /detach or a host that stopped.
            adopted=not session or session != self.session,
            session=session,
            pulls=Path(entry["pulls"]) if entry.get("pulls") else None,
            commits=Path(entry["commits"]) if entry.get("commits") else None,
            cwd=Path(entry["cwd"]) if entry.get("cwd") else None,
        )
        status = self._read_status(job)
        if status is not None:
            if status.get("exit_code") is not None:
                self._counter = counter
                return None
            job.update_status(status)
        self.jobs[job.id] = job
        return job

    def get(self, job_id: str) -> Job | None:
        return self.jobs.get(job_id)

    def running(self) -> list[Job]:
        self.refresh()
        return [job for job in self.jobs.values() if job.running]

    def refresh(self) -> list[Job]:
        """Read published statuses; return the jobs that finished since last time.

        Cheap enough to call on a UI tick: one small read per still-running job.
        """
        self._escalate()
        new_ticket = False
        finished = []
        for job in list(self.jobs.values()):
            if not job.running:
                continue
            status = self._read_status(job)
            if job.supervisor_pid > 0 and not _alive(job.supervisor_pid):
                # Re-read after observing death to avoid missing a final rename.
                status = self._read_status(job) or {}
                if status.get("exit_code") is None:
                    status["exit_code"] = -signal.SIGKILL
                    if job.secrets:
                        # Killed before its supervisor could clean the log.
                        with contextlib.suppress(OSError, ValueError):
                            STORE.redactor.scrub_file(job.output_path)
            if status is None:
                continue
            if job.resource and not job.ticket and status.get("ticket"):
                new_ticket = True
            job.update_status(status)
            if status.get("exit_code") is None:
                continue
            job.exit_code = status["exit_code"]
            job.ended_at = status.get("ended_at") or time.time()
            if job.receipt is not None:
                job.receipt.finish(job.exit_code)
            if job.pulls is not None:
                self._recording = [t for t in self._recording if t.is_alive()]
                self._recording.append(session_prs.record_in_background(job))
            # Not for one that was killed: when it ended is only a guess.
            if job.commits is not None and status.get("ended_at"):
                self._recording = [t for t in self._recording if t.is_alive()]
                self._recording.append(session_commits.record_in_background(job))
            if job.worktrees is not None:
                from pcode import session_changes  # Not at startup: it needs the session store.

                self._recording = [t for t in self._recording if t.is_alive()]
                self._recording.append(session_changes.record_made_in_background(job.worktrees))
            finished.append(job)
        if new_ticket:
            self._save()
        if finished:
            self._evict()
        return finished

    def _escalate(self) -> None:
        """SIGKILL a stopped job that outlived its SIGTERM grace period."""
        now = time.time()
        for job_id, (deadline, killed_children) in list(self._terminating.items()):
            job = self.jobs.get(job_id)
            if job is None or not _session_alive(job.supervisor_pid):
                del self._terminating[job_id]
            elif now >= deadline:
                if not killed_children:
                    # Kill descendants first so the supervisor can release any
                    # resource ticket and publish status before exiting.
                    _kill_session_children(job.supervisor_pid)
                    self._terminating[job_id] = (now + STOP_GRACE_SECONDS, True)
                else:
                    _kill_session(job.supervisor_pid)
                    del self._terminating[job_id]

    def _read_status(self, job: Job) -> dict | None:
        try:
            status = json.loads(job.status_path.read_text(encoding="utf-8"))
        except OSError, ValueError:
            # Absent until the supervisor's first publication, and never
            # partially readable: it is written to a temp file and renamed.
            return None
        return status if isinstance(status, dict) else None

    def take_announcements(self, channel: str, job_id: str | None = None) -> list[Job]:
        """Finished jobs this channel has not reported yet, or just `job_id`.

        Separate channels so the terminal and the model can each be told once.
        Only jobs the model was handed a handle for are worth announcing to it;
        a foreground command that completed inside its own tool call already
        reported itself.
        """
        self.refresh()
        pending = [
            job
            for job in self.jobs.values()
            if not job.running
            and channel not in job.announced
            and self.announceable(job)
            and job_id in (None, job.id)
        ]
        for job in pending:
            job.announced.add(channel)
        return pending

    def announceable(self, job: Job) -> bool:
        """Whether anyone was left holding a handle, so its exit is news."""
        return job.background or job.detached or job.stopped or job.id in self._waited

    def mark_waited(self, job: Job) -> None:
        """Record that a wait returned a handle instead of a result."""
        self._waited.add(job.id)

    def release_waits(self) -> None:
        """End every in-flight wait now, without touching the commands.

        A steering message is for the next model request, and a foreground
        wait would otherwise hold that request back until its timeout. The
        wait returns a handle, the job keeps running, and its exit is still
        delivered; the model just hears from the user first.
        """
        self.release_generation += 1

    def read_output(self, job: Job, *, max_bytes: int = OUTPUT_TAIL_BYTES) -> tuple[str, bool]:
        """The tail of the job's log, and whether anything was dropped before it."""
        try:
            size = job.output_path.stat().st_size
            with job.output_path.open("rb") as source:
                source.seek(max(0, size - max_bytes))
                data = source.read(max_bytes)
        except OSError:
            return "", False
        truncated = size > len(data)
        text = data.decode("utf-8", errors="replace")
        if job.running and STORE.active:
            # It may have been read halfway through printing a value.
            redactor = StreamRedactor(STORE.redactor, cut=truncated)
            return redactor.feed(text) + redactor.finish(), truncated
        return STORE.redact(text, cut=truncated), truncated

    def stop(self, job: Job) -> bool:
        """Stop the job's whole process group. Returns whether it was running.

        The group gets SIGTERM now and SIGKILL from a later `refresh` if it is
        still there after the grace period. Nothing blocks on it: the caller
        may be a cancellation handler on the event loop.
        """
        return bool(self.stop_all([job]))

    def stop_all(self, jobs: Iterable[Job] | None = None) -> list[Job]:
        self.refresh()
        stopped = []
        for job in list(jobs if jobs is not None else self.jobs.values()):
            if not job.running:
                continue
            _terminate_session(job.supervisor_pid)
            job.stopped = True
            job.ended_at = time.time()
            self._terminating[job.id] = (time.time() + STOP_GRACE_SECONDS, False)
            stopped.append(job)
        if stopped:
            self._save()
        return stopped

    def _evict(self) -> None:
        finished = [job for job in self.jobs.values() if not job.running]
        evicted = sorted(finished, key=lambda job: job.ended_at or 0)[: -self._retain or None]
        for job in evicted:
            shutil.rmtree(job.directory, ignore_errors=True)
            _remove_if_empty(job.directory.parent)
            del self.jobs[job.id]
        if evicted:
            self._save()

    def reset(self) -> None:
        """Stop everything and forget it. For tests, which share the registry.

        Deliberately harsher than `shutdown`: a test that leaked a process
        should not leave it running for the next one.
        """
        for job in self.jobs.values():
            _kill_session(job.supervisor_pid)
            shutil.rmtree(job.directory, ignore_errors=True)
        self.jobs.clear()
        self._waited.clear()
        self._terminating.clear()
        self._counter = 0
        self.cancel_policy = "detach"
        self.release_generation = 0
        if self._home is not None:
            shutil.rmtree(self._home, ignore_errors=True)
            self._home = None

    def shutdown(self) -> None:
        """Drop the logs of finished jobs; leave running ones and their logs alone.

        A job that outlives the session is the point of the design, so this
        must not kill anything. Its directory and the registry record stay so
        the next pcode can adopt it; both go once nothing is left running.
        """
        self.finish_recording()
        for job in list(self.jobs.values()):
            if not job.running:
                shutil.rmtree(job.directory, ignore_errors=True)
                del self.jobs[job.id]
        if self._home is None:
            return
        if self.jobs:
            self._save()
        else:
            shutil.rmtree(self._home, ignore_errors=True)
            self._home = None


def _kill_session(pid: int) -> None:
    _signal_session(pid, signal.SIGKILL)


def _kill_session_children(pid: int) -> None:
    _signal_session(pid, signal.SIGKILL, include_leader=False)


def _terminate_session(pid: int) -> None:
    _signal_session(pid, signal.SIGTERM)


def _signal_session(pid: int, signum: int, *, include_leader: bool = True) -> None:
    if pid <= 0:
        return
    if os.name == "nt":  # pragma: no cover -- no Windows CI.
        subprocess.run(["taskkill", "/PID", str(pid), "/T", "/F"], check=False, capture_output=True)
        return
    from pcode.resources import signal_session

    signal_session(pid, signum, include_leader=include_leader)


def _session_alive(pid: int) -> bool:
    if pid <= 0:
        return False
    if _alive(pid):
        return True
    if os.name != "posix":  # pragma: no cover -- no Windows CI.
        return False
    from pcode.resources import session_pids

    return bool(session_pids(pid, include_leader=True))


def _alive(pid: int) -> bool:
    if pid <= 0:
        return False
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


@dataclass
class Released:
    """Jobs `JobRegistry.release` handed over, should they need taking back."""

    home: Path
    jobs: dict[str, Job]


def _claimable(home: Path) -> Path | None:
    """The record in `home` another pcode may claim: published, or claimed by one now dead."""
    published = home / "registry.json"
    if published.exists():
        return published
    for claimed in home.glob("registry.claimed-*.json"):
        pid = claimed.name.removeprefix("registry.claimed-").removesuffix(".json")
        if pid.isdigit() and not _alive(int(pid)):
            return claimed
    return None


def _claim(home: Path, source: Path) -> dict | None:
    """Take the record at `source` for this process, or None if another got there first.

    A rename is atomic, so of two processes reading the same record only one
    goes on to own its jobs.
    """
    claimed = home / f"registry.claimed-{os.getpid()}.json"
    try:
        os.rename(source, claimed)
        record = json.loads(claimed.read_text(encoding="utf-8"))
    except OSError, ValueError:
        return None
    return record if isinstance(record, dict) else None


def _unclaim(home: Path, *, delete: bool = False) -> None:
    """Undo `_claim`: publish the record again, or drop it once its jobs are saved elsewhere."""
    claimed = home / f"registry.claimed-{os.getpid()}.json"
    try:
        if delete:
            claimed.unlink()
        else:
            os.rename(claimed, home / "registry.json")
    except OSError:
        pass


def _publish(home: Path, owner: int | None, jobs: dict[str, Job]) -> None:
    """Write `registry.json`; with no `owner` any other pcode may adopt the jobs."""
    record = {"owner_pid": owner, "jobs": {job.id: job.record() for job in jobs.values()}}
    pending = home / "registry.tmp"
    flags = os.O_CREAT | os.O_TRUNC | os.O_WRONLY | getattr(os, "O_NOFOLLOW", 0)
    fd = os.open(pending, flags, 0o600)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            os.fchmod(handle.fileno(), 0o600)
            handle.write(json.dumps(record))
    except BaseException:
        with contextlib.suppress(OSError):
            pending.unlink()
        raise
    pending.replace(home / "registry.json")


def _remove_if_empty(directory: Path) -> None:
    try:
        directory.rmdir()
    except OSError:
        pass


# Set around one tool call by a sandboxing extension (the bundled `sandbox`):
# given a job's directory (or None when the supervisor runs outside the sandbox
# and only the child command is wrapped), the argv that runs inside a sandbox.
# For a resource or owned job the prefix wraps just the command; the supervisor
# needs access to the queue and owns the job directory. A stop signals the whole
# group in either case.
COMMAND_SANDBOX: ContextVar[Callable[[Path | None], list[str]] | None] = ContextVar(
    "command_sandbox", default=None
)

_REGISTRY = JobRegistry(state=jobs_root)
_WORKER_REGISTRY: ContextVar[JobRegistry | None] = ContextVar("worker_job_registry", default=None)


@contextmanager
def isolated_registry():
    """Own an isolated worker's jobs; no process may outlive its task snapshot.

    Shared workers retain the session registry. Isolated workers cannot inspect
    or stop a parent's jobs, and are torn down before their Git result is recorded.
    """
    jobs = JobRegistry()
    with _WORKER_REGISTRY.set(jobs), change_events.capture(None, ""):
        try:
            yield jobs
        finally:
            jobs.refresh()  # One can have finished since anything last looked.
            jobs.finish_recording()
            jobs.reset()


def registry() -> JobRegistry:
    """The process-wide registry.

    Shared rather than per-run on purpose: a run is exactly the scope a job is
    supposed to escape, and the worker sub-agent should see -- and be able to
    stop -- the same jobs the parent started.
    """
    return _WORKER_REGISTRY.get() or _REGISTRY
