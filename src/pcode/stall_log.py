"""Log event-loop stalls in the terminal: the moments typed keys wait to be read.

Keystrokes and model output share one asyncio loop. When synchronous work holds
it, keys queue in the tty and land together once it frees, so typing seems to
freeze and then a whole word pops up. A heartbeat task notes when the loop last
ran; a watcher thread samples the loop thread's stack while the heartbeat is
overdue and appends one JSON line per stall to `stalls.jsonl` in the state
directory. A freeze with no stall logged at that time means the loop was free
and the terminal itself held the frame back.

A stall that holds the GIL throughout (garbage collection, one long C call)
leaves the watcher no chance to sample, so it is logged from the late heartbeat
alone, with no stacks; `gc_ms` says how much of it was collection.

Records hold file names, line numbers, and function names, never arguments or
locals, as `pcode.profiling` does.
"""

import asyncio
import contextlib
import gc
import json
import os
import signal
import sys
import threading
import time
from collections import Counter
from pathlib import Path

THRESHOLD = 0.1
"""Seconds late before a heartbeat counts as a stall; ~100 ms is where typing visibly lags."""
BEAT = 0.05
POLL = 0.02
MAX_BYTES = 1_000_000
"""The log is renamed to `stalls.jsonl.1` past this size, replacing the previous one."""
FRAMES_KEPT = 30
STACKS_KEPT = 3
BUSY_SHARE = 0.1
"""Process CPU per wall second above which an unsampled stall was work, not a suspended
process (Ctrl+Z), which stops the watcher thread as well. Low,
because a busy process on a loaded machine is still a stall the user feels yet may
get only a fraction of a core (a quarter was measured); a suspended one gets none."""


def stall_log_path() -> Path:
    state = Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local" / "state")
    return state / "pcode" / "stalls.jsonl"


def _where(frame) -> str:
    path = frame.f_code.co_filename
    for marker in ("site-packages/", "/src/"):
        if marker in path:
            path = path.rsplit(marker, 1)[1]
            break
    else:
        path = os.path.basename(path)
    return f"{path}:{frame.f_lineno} {frame.f_code.co_qualname}"


def _idle(frame) -> bool:
    """The event loop waiting for I/O, so it is late only because the process was
    suspended. A blocking `subprocess.run` also waits in a selector, but not one
    the loop called, and that is a stall."""
    caller = frame.f_back
    if caller is not None and caller.f_code.co_name == "_watched_select":
        caller = caller.f_back
    return (
        frame.f_code.co_filename.endswith("selectors.py")
        and caller is not None
        and caller.f_code.co_name == "_run_once"
    )


def _suspended(before: tuple[float, float], after: tuple[float, float], threshold: float) -> bool:
    """Whether the process was stopped (Ctrl+Z) between two (wall, process CPU) readings.

    The watcher thread is stopped with it, so its wait overran, and nothing ran
    meanwhile. A stall that holds the GIL also delays the watcher, but burns CPU.
    """
    gap = after[0] - before[0]
    return gap >= threshold and after[1] - before[1] < BUSY_SHARE * gap


def _before_stop(samples: Counter, sampled, resampled, overran: bool):
    """The samples and end of a stall cut short by a stop: up to the last sample before it.

    That is the latest sample unless the wait that revealed the stop kept time
    (`overran` false, so the stop was not in it) and that sample followed an
    overrun wait (`resampled`). The SIGCONT handler runs on the loop thread,
    which may not have had the GIL back yet when the watcher woke, and pre-stop
    CPU spent by a stall the watcher waited out can hide the stop from the CPU
    test. That earlier wait held the stop, and that sample came after the resume.
    A wait that overran may itself hold the stop, so the sample before it stands:
    a GIL-held stall overruns waits too.

    Only one post-resume sample is dropped. A loop in native code that releases
    the GIL but keeps the handler from running can allow several before it runs;
    those still count, along with the stop.
    """
    if overran or resampled is None:
        return samples, sampled
    stack, before = resampled
    samples = samples.copy()
    samples[stack] -= 1
    if not samples[stack]:
        del samples[stack]
    return samples, before


def _on_main_thread() -> bool:
    return threading.current_thread() is threading.main_thread()


class StallWatch:
    """Run `heartbeat()` as a task on the loop to watch; `stop()` when done."""

    def __init__(self, path: Path | None = None, *, threshold: float = THRESHOLD, context=None):
        self.path = path or stall_log_path()
        self.threshold = threshold
        # Called from the watcher thread when a stall begins; must only read.
        self.context = context
        self._due: float | None = None
        # The latest late beat, (due, how late it ran); beats that late are at
        # least `threshold` apart, so the watcher sees every one.
        self._late: tuple[float, float] | None = None
        self._loop_thread: int | None = None
        self._gc_started = 0.0
        self._gc_seconds = 0.0
        self._stop = threading.Event()
        self._watcher: threading.Thread | None = None
        # When the process last resumed from a stop (Ctrl+Z, then `fg`), as seen
        # by a SIGCONT handler. It runs on the loop thread as soon as that thread
        # runs again, so unlike the watcher's CPU test it does not depend on how
        # soon a loaded machine schedules the watcher after the resume.
        self._continued: float | None = None
        self._sigcont_installed = False
        self._previous_sigcont = None

    async def heartbeat(self) -> None:
        """Time the loop from the task running it, until cancelled.

        A selector loop (asyncio's default) is timed from inside: each pass
        that leaves the selector is due back in it, and one that stays out
        for `threshold` or more is a late beat, as a timer task would see.
        That costs no wakeups, where a 50 ms timer woke an idle terminal 20
        times a second (most of its idle CPU). Any other loop gets the timer.
        """
        self._loop_thread = threading.get_ident()
        if self._watcher is None:
            self._catch_sigcont()
            gc.callbacks.append(self._gc)
            self._watcher = threading.Thread(target=self._watch, name="stall-watch", daemon=True)
            self._watcher.start()
        selector = getattr(asyncio.get_running_loop(), "_selector", None)
        select = getattr(selector, "select", None)
        try:
            # Not if already wrapped (another watch on this loop): theirs.
            if select is not None and "select" not in getattr(selector, "__dict__", ("select",)):
                await self._time_selector(selector, select)
                return
            while True:
                now = time.monotonic()
                if self._due is not None and now - self._due >= self.threshold:
                    self._late = (self._due, now - self._due)
                self._due = now + BEAT
                await asyncio.sleep(BEAT)
        finally:
            # Shutdown work after cancellation is not a stall.
            self._due = None

    async def _time_selector(self, selector, select) -> None:
        def _watched_select(timeout=None):
            # Back for input: a pass that kept it waiting `threshold` was late.
            now = time.monotonic()
            due = self._due
            if due is not None and now - due >= self.threshold:
                self._late = (due, now - due)
            self._due = None  # Waiting for I/O is never late.
            try:
                return select(timeout)
            finally:
                self._due = time.monotonic()

        # Assumes the loop keeps this selector: one swapped in later (an input
        # hook's) would leave `_due` frozen and every poll a false stall.
        selector.select = _watched_select
        try:
            await asyncio.get_running_loop().create_future()
        finally:
            if selector.__dict__.get("select") is _watched_select:
                del selector.select

    def stop(self) -> None:
        self._stop.set()
        if self._watcher is not None:
            self._watcher.join(timeout=1)
        if self._gc in gc.callbacks:
            gc.callbacks.remove(self._gc)
        self._release_sigcont()

    def _catch_sigcont(self) -> None:
        # Python only lets the main thread install handlers; elsewhere the
        # watcher falls back to its CPU test alone.
        if not hasattr(signal, "SIGCONT") or not _on_main_thread():
            return
        self._previous_sigcont = signal.getsignal(signal.SIGCONT)
        signal.signal(signal.SIGCONT, self._sigcont)
        # Restart interrupted calls, as with no handler: native threads that do
        # not retry on EINTR must not start failing on every `fg`.
        signal.siginterrupt(signal.SIGCONT, False)
        self._sigcont_installed = True

    def _release_sigcont(self) -> None:
        if not self._sigcont_installed or not _on_main_thread():
            return
        # Left alone if someone has replaced it since: theirs now.
        if signal.getsignal(signal.SIGCONT) == self._sigcont:
            # None: installed outside Python, so it cannot be put back.
            previous = self._previous_sigcont
            signal.signal(signal.SIGCONT, signal.SIG_DFL if previous is None else previous)
        self._sigcont_installed = False

    def _sigcont(self, signum, frame) -> None:
        self._continued = time.monotonic()
        if callable(self._previous_sigcont):
            self._previous_sigcont(signum, frame)

    def _gc(self, phase: str, info: dict) -> None:
        if phase == "start":
            self._gc_started = time.monotonic()
        else:
            self._gc_seconds += time.monotonic() - self._gc_started

    def _watch(self) -> None:
        stalled = None  # When the beat being sampled fell due (or the resume, if later).
        # The clock reading behind the latest sample: a stop can land in the rest
        # of that poll, after the resume marker was read, and is then noticed
        # only on the next poll, whose start is already past it.
        sampled = None
        # (stack, previous `sampled`) when the latest sample followed a wait that
        # overran by `threshold`: a stop may have been in it (see `_before_stop`).
        resampled = None
        samples: Counter[tuple[str, ...]] = Counter()
        context: dict = {}
        settled = None  # The late beat last accounted for.
        # (wall, process CPU, GC seconds) at the last poll before the stall.
        mark = (time.monotonic(), time.process_time(), self._gc_seconds)
        # A beat due before this fell due while the whole process was stopped,
        # so it counts as late only from here.
        resumed = float("-inf")
        seen = self._continued  # The last SIGCONT accounted for.
        timeout = POLL
        while True:
            # Taken just before waiting, so the watcher's own work (a write, a
            # stack walk) is not mistaken for time spent stopped. Only waking
            # later than asked counts toward a stop.
            waited = (time.monotonic() + timeout, time.process_time())
            if self._stop.wait(timeout):
                break
            now = time.monotonic()
            overran = now - waited[0] >= self.threshold
            continued = self._continued
            signalled = continued is not None and continued != seen
            seen = continued
            stopped_here = _suspended(waited, (now, time.process_time()), self.threshold)
            if signalled or stopped_here:
                # The loop may resume mid-callback, so sampling it now would
                # blame that callback for the pause. A stall already under way
                # is written as far as it got.
                kept, ended = _before_stop(samples, sampled, resampled, overran)
                if kept:
                    self._write(ended - stalled, kept, context, mark, ended=ended)
                # The handler's reading is the resume itself; `now` can be well
                # after it when the resumed loop holds the GIL.
                resumed = max(resumed, continued) if signalled else now
                stalled, samples, context, resampled = None, Counter(), {}, None
            late = self._late
            if late is not None and late[0] != settled:
                settled = late[0]
                # From when it ran, how late it was counting from the resume.
                lateness = late[0] + late[1] - max(late[0], resumed)
                wall, cpu, _ = mark
                busy = time.process_time() - cpu >= BUSY_SHARE * (now - wall)
                if lateness >= self.threshold and (samples or busy):
                    self._write(lateness, samples, context or self._context(), mark)
                stalled, samples, context, resampled = None, Counter(), {}, None
            due = self._due
            start = None if due is None else max(due, resumed)
            overdue = start is not None and now >= start + self.threshold
            if overdue:
                frame = sys._current_frames().get(self._loop_thread)
                if frame is not None and not _idle(frame):
                    if stalled is None:
                        stalled, context = start, self._context()
                    stack = []
                    while frame is not None and len(stack) < FRAMES_KEPT:
                        stack.append(_where(frame))
                        frame = frame.f_back
                    key = tuple(stack)
                    samples[key] += 1
                    resampled = (key, sampled) if overran else None
                    sampled = now
            # Hold the mark while overdue: the first poll after a GIL-held stall
            # can run before the heartbeat does, with the loop already idle.
            if stalled is None and not overdue:
                mark = (now, time.process_time(), self._gc_seconds)
            timeout = self._next_wait(overdue or stalled is not None, settled, resumed)
        if samples:
            # Stopped mid-stall: the loop is late by at least this much, up to
            # the last sample if the process was suspended since.
            now = time.monotonic()
            overran = now - waited[0] >= self.threshold
            stopped_here = _suspended(waited, (now, time.process_time()), self.threshold)
            if stopped_here or self._continued != seen:
                samples, ended = _before_stop(samples, sampled, resampled, overran)
            else:
                ended = now
            if samples:
                self._write(ended - stalled, samples, context, mark, ended=ended)

    def _next_wait(self, sampling: bool, settled, resumed: float) -> float:
        """While the next beat is not yet due, sleep until it could first be overdue.

        The loop is keeping time, so nothing can be sampled before then, and a
        beat on time moves that moment on: an idle loop wakes the watcher a few
        times per `BEAT + threshold` instead of every `POLL`. Once a beat is
        due (or mid-stall, or with a late beat to account for) it polls.
        """
        late = self._late
        if sampling or (late is not None and late[0] != settled):
            return POLL
        due = self._due
        if due is None:
            # No heartbeat, or the loop waiting for I/O: nothing is due. Any
            # pass that starts meanwhile is seen before it could be overdue.
            return self.threshold
        # Read afresh: writing a stall can itself take a while. A selector loop's
        # `_due` (when the current pass began) is already past, so it polls.
        now = time.monotonic()
        start = max(due, resumed)
        return start + self.threshold - now if now < start else POLL

    def _context(self) -> dict:
        if self.context is None:
            return {}
        try:
            return dict(self.context())
        except Exception:
            return {}

    def _write(
        self, late: float, samples: Counter, context: dict, mark: tuple, ended: float | None = None
    ) -> None:
        """`ended` is when the stall ended on the monotonic clock, if not just now."""
        began = time.time() - late - (0.0 if ended is None else time.monotonic() - ended)
        record = {
            "at": time.strftime("%Y-%m-%dT%H:%M:%S%z", time.localtime(began)),
            "pid": os.getpid(),
            "stall_ms": round(late * 1000),
            "gc_ms": round((self._gc_seconds - mark[2]) * 1000, 1),
            "samples": sum(samples.values()),
            **context,
            # Innermost frame first: the top line is what was running. Empty
            # when the stall held the GIL throughout.
            "stacks": [
                {"samples": count, "frames": list(stack)}
                for stack, count in samples.most_common(STACKS_KEPT)
            ],
        }
        try:
            self.path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
            if self.path.parent.name == "pcode":
                with contextlib.suppress(OSError):
                    os.chmod(self.path.parent, 0o700)
            if self.path.exists() and self.path.stat().st_size > MAX_BYTES:
                os.replace(self.path, self.path.with_name(self.path.name + ".1"))
            flags = os.O_CREAT | os.O_APPEND | os.O_WRONLY | getattr(os, "O_NOFOLLOW", 0)
            fd = os.open(self.path, flags, 0o600)
            with os.fdopen(fd, "a", encoding="utf-8") as file:
                os.fchmod(file.fileno(), 0o600)
                file.write(json.dumps(record) + "\n")
        except OSError:
            pass  # Diagnostics must never disturb the session.
