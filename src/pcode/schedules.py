"""Per-project scheduled prompts: the store, the rules, and the `pcode schedules` CLI.

A schedule is a prompt that runs on a rule ("every 2h", "daily 09:00",
"weekly mon,fri 09:00", "once 2026-12-07T09:00"). Each run starts a new session
in the project, or sends the prompt to one existing session (`session_id`).

Schedules live beside board tasks, one file each, in the same flat
frontmatter-plus-Markdown format (`pcode.tasks`), keyed by the main checkout:

    $XDG_STATE_HOME/pcode/schedules/<project-key>/<id>.md   (or $PCODE_SCHEDULE_DIR)

Pcode.app reads those files to draw its sidebar with no pcode process running,
but only this module writes them or works out a time: the app changes a
schedule by running `pcode schedules ...`, so the rule grammar and the clock
arithmetic exist once. `tests/data/schedule_cases.json` keeps the Swift parser
reading what this writes.

Nothing in pcode is always running, so something outside has to tick:
Pcode.app runs `pcode schedules run-due` at the next due time, on launch and
on wake. `run-due` starts one detached follower per due schedule
(`pcode.schedule_runner`), which holds the schedule's claim until the run ends.
Times are stored as wall-clock UTC and compared on each tick, so sleep cannot
stretch them; a schedule that missed several slots runs once, not once each.
"""

from __future__ import annotations

import argparse
import fcntl
import json
import os
import re
import subprocess
import sys
import time
from collections.abc import Iterator, Sequence
from contextlib import contextmanager
from dataclasses import dataclass, replace
from datetime import datetime, timedelta, timezone, tzinfo
from pathlib import Path
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

from pcode.tasks import (
    KEY_RE,
    TASK_ID_RE,
    TaskError,
    _atomic_write,
    _clean_single_line,
    _pid_alive,
    _suppress_oserror,
    new_task_id,
    normalize_project_path,
    project_key,
    resolve_project,
    split_frontmatter,
)

# The shortest `every` interval: each run is a session, and usually a worktree.
MIN_INTERVAL_SECONDS = 5 * 60
# A one-shot found this late (the app was closed, the Mac asleep) is not run.
MISSED_ONCE_SECONDS = 6 * 3600
# Minutes a run may take before its turn is stopped; 0 for no limit.
DEFAULT_MAX_MINUTES = 60
# Session IDs of past runs kept on the schedule, newest first.
RUNS_KEPT = 20
# Enabled schedules agents may have created in one project.
MAX_AGENT_SCHEDULES = 10
# Set in the environment of a host a schedule started: it gets no schedule tools.
RUN_ENV = "PCODE_SCHEDULED_RUN"

DAYS = ("mon", "tue", "wed", "thu", "fri", "sat", "sun")
EFFORTS = ("low", "medium", "high", "xhigh", "default")
_UNITS = {"m": 60, "h": 3600, "d": 86400}
_UNIT_NAMES = {
    name: letter
    for letter, names in (
        ("m", "m min mins minute minutes"),
        ("h", "h hr hrs hour hours"),
        ("d", "d day days"),
    )
    for name in names.split()
}
_TIME_RE = re.compile(r"^(\d{1,2})(?::(\d{2}))?\s*(am|pm)?$")
_STAMP = "%Y-%m-%dT%H:%M:%SZ"


class ScheduleError(TaskError):
    """An invalid schedule, rule, or operation."""


class ScheduleNotFoundError(ScheduleError):
    """No schedule matched the given ID or prefix (or the prefix was ambiguous)."""


# Time


def utc_now() -> datetime:
    return datetime.now(timezone.utc).replace(microsecond=0)


def format_stamp(moment: datetime | None) -> str:
    return moment.astimezone(timezone.utc).strftime(_STAMP) if moment else ""


def parse_stamp(text: str) -> datetime | None:
    try:
        return datetime.strptime(text.strip(), _STAMP).replace(tzinfo=timezone.utc)
    except ValueError:
        return None


def local_zone_name() -> str:
    """The system's IANA zone name, so a rule keeps meaning local time across DST."""
    name = os.environ.get("TZ", "").lstrip(":")
    if not name:
        try:
            _, found, name = os.path.realpath("/etc/localtime").partition("zoneinfo/")
        except OSError:
            found = ""
        if not found:
            name = ""
    try:
        ZoneInfo(name)
    except ZoneInfoNotFoundError, ValueError, OSError:
        return "UTC"
    return name


def zone(name: str) -> tzinfo:
    try:
        return ZoneInfo(name or local_zone_name())
    except ZoneInfoNotFoundError, ValueError, OSError:
        raise ScheduleError(f"Unknown time zone: {name!r}") from None


# Rules


@dataclass(frozen=True)
class Rule:
    """When a schedule runs. `text()` is the canonical form stored in the file."""

    # "every", "daily", "weekly" or "once"
    kind: str
    seconds: int = 0
    hour: int = 0
    minute: int = 0
    # Monday is 0.
    days: tuple[int, ...] = ()
    # A one-shot's local wall-clock time.
    at: datetime | None = None

    def text(self) -> str:
        clock = f"{self.hour:02d}:{self.minute:02d}"
        if self.kind == "every":
            for unit in ("d", "h", "m"):
                if self.seconds % _UNITS[unit] == 0:
                    return f"every {self.seconds // _UNITS[unit]}{unit}"
        if self.kind == "daily":
            return f"daily {clock}"
        if self.kind == "weekly":
            return f"weekly {','.join(DAYS[day] for day in self.days)} {clock}"
        assert self.at is not None
        return f"once {self.at.strftime('%Y-%m-%dT%H:%M')}"

    def describe(self) -> str:
        clock = f"{self.hour:02d}:{self.minute:02d}"
        if self.kind == "every":
            return self.text()
        if self.kind == "daily":
            return f"daily at {clock}"
        if self.kind == "weekly":
            return f"weekly on {', '.join(DAYS[day] for day in self.days)} at {clock}"
        assert self.at is not None
        return f"once at {self.at.strftime('%Y-%m-%d %H:%M')}"


RULE_HELP = (
    "'every 30m' (or 2h, 1d; at least 5 minutes), 'daily 09:00', "
    "'weekly mon,wed,fri 09:00' (or mon-fri), 'once 2026-12-07T09:00', or 'in 20m'"
)


def _duration(words: list[str]) -> int:
    match = re.fullmatch(r"(\d+)\s*([a-z]+)", "".join(words))
    if not match:
        raise ScheduleError(f"Expected a duration like 30m, 2h or 1d; got {' '.join(words)!r}.")
    count, unit = int(match[1]), match[2]
    if unit not in _UNIT_NAMES:
        raise ScheduleError(f"Unknown time unit {unit!r}; use minutes, hours or days.")
    if count <= 0:
        raise ScheduleError("A duration must be positive.")
    return count * _UNITS[_UNIT_NAMES[unit]]


def _clock(text: str) -> tuple[int, int]:
    match = _TIME_RE.match(text)
    if not match:
        raise ScheduleError(f"Expected a time like 09:00; got {text!r}.")
    hour, minute, half = int(match[1]), int(match[2] or 0), match[3]
    if half:
        if not 1 <= hour <= 12:
            raise ScheduleError(f"Invalid time: {text!r}.")
        hour = hour % 12 + (12 if half == "pm" else 0)
    if hour > 23 or minute > 59:
        raise ScheduleError(f"Invalid time: {text!r}.")
    return hour, minute


def _days(text: str) -> tuple[int, ...]:
    found: set[int] = set()
    for part in text.split(","):
        part = part.strip()
        if part in ("weekdays", "weekday"):
            part = "mon-fri"
        elif part in ("weekends", "weekend"):
            part = "sat-sun"
        first, dash, last = part.partition("-")
        try:
            start = DAYS.index(first[:3])
            end = DAYS.index(last[:3]) if dash else start
        except ValueError:
            raise ScheduleError(f"Unknown day {part!r}; use mon, tue, ... or mon-fri.") from None
        span = (end - start) % 7
        found.update((start + step) % 7 for step in range(span + 1))
    return tuple(sorted(found))


def parse_rule(text: str, *, now: datetime | None = None, tz: tzinfo | None = None) -> Rule:
    """Parse a rule as a person or a model writes it; `Rule.text()` is what gets stored.

    `now` and `tz` are only needed for the relative form ("in 20m").
    """
    cleaned = re.sub(r"\s*,\s*", ",", text.strip().lower())
    words = [word for word in cleaned.split() if word not in ("at", "on")]
    if not words:
        raise ScheduleError(f"Provide a rule: {RULE_HELP}.")
    kind, rest = words[0], words[1:]
    if (
        kind == "every"
        and rest
        and rest[0] in ("day", "weekday", "weekdays", "weekend", "weekends")
    ):
        # "every day at 9", "every weekday at 9", "every weekend at 9"
        kind, rest = ("daily", rest[1:]) if rest[0] == "day" else ("weekly", rest)
    if kind == "every":
        seconds = _duration(rest)
        if seconds < MIN_INTERVAL_SECONDS:
            raise ScheduleError(
                f"The shortest interval is {MIN_INTERVAL_SECONDS // 60} minutes: "
                "every run is its own session."
            )
        return Rule("every", seconds=seconds)
    if kind == "daily" and len(rest) >= 1:
        hour, minute = _clock("".join(rest))
        return Rule("daily", hour=hour, minute=minute)
    if kind == "weekly" and len(rest) >= 2:
        hour, minute = _clock("".join(rest[1:]))
        return Rule("weekly", hour=hour, minute=minute, days=_days(rest[0]))
    if kind == "in":
        # Rounded up in UTC before converting to local wall clock, so "in 1m" never
        # lands in the past and crossing a DST boundary keeps the real instant.
        moment = (now or utc_now()) + timedelta(seconds=_duration(rest))
        rounded = moment.replace(second=0, microsecond=0) + timedelta(minutes=1)
        local = rounded.astimezone(tz or zone("")).replace(tzinfo=None)
        return Rule("once", at=local)
    stamp = "T".join(rest) if kind == "once" else "T".join(words)
    try:
        at = datetime.fromisoformat(stamp.upper())
    except ValueError:
        raise ScheduleError(f"Could not read the rule {text!r}. Use {RULE_HELP}.") from None
    if at.tzinfo is not None:
        at = at.astimezone(tz or zone("")).replace(tzinfo=None)
    return Rule("once", at=at.replace(second=0, microsecond=0))


def _local(tz: tzinfo, day, hour: int, minute: int, *, fold: int = 0) -> datetime:
    # Default fold=0: a repeating time that happens twice runs at its first occurrence only;
    # one that does not exist (spring forward) lands just after the gap.
    naive = datetime(day.year, day.month, day.day, hour, minute, tzinfo=tz, fold=fold)
    return naive.astimezone(timezone.utc)


def next_run(
    rule: Rule, tz: tzinfo, after: datetime, anchor: datetime | None = None
) -> datetime | None:
    """The first run strictly after `after` (UTC), or None when there is none.

    `anchor` is an `every` rule's previous due time: the next one stays on that
    grid, so a late run does not drift, and many missed slots yield one run.
    """
    if rule.kind == "every":
        step = timedelta(seconds=rule.seconds)
        if anchor is None:
            return after + step
        return anchor + step * ((after - anchor) // step + 1)
    if rule.kind == "once":
        assert rule.at is not None
        for fold in (0, 1):
            moment = _local(tz, rule.at, rule.at.hour, rule.at.minute, fold=fold)
            if moment > after:
                return moment
        return None
    today = after.astimezone(tz).date()
    for offset in range(9):
        day = today + timedelta(days=offset)
        if rule.kind == "weekly" and day.weekday() not in rule.days:
            continue
        moment = _local(tz, day, rule.hour, rule.minute)
        if moment > after:
            return moment
    return None


# The record


@dataclass(frozen=True)
class Schedule:
    id: str
    title: str
    # The prompt each run sends: the file's Markdown body.
    prompt: str = ""
    # Canonical rule text (`Rule.text()`), in `timezone`.
    rule: str = ""
    timezone: str = ""
    enabled: bool = True
    model: str = ""
    effort: str = ""
    worktree: bool = True
    sandbox: bool = False
    max_minutes: int = DEFAULT_MAX_MINUTES
    # Set: each run sends the prompt to this session instead of starting one.
    session_id: str = ""
    next_run: str = ""
    last_run: str = ""
    last_status: str = ""
    last_error: str = ""
    last_session_id: str = ""
    runs: tuple[str, ...] = ()
    run_count: int = 0
    max_runs: int = 0
    expires_at: str = ""
    # "user", or the session that created it.
    created_by: str = "user"
    created_at: str = ""
    updated_at: str = ""
    extra: tuple[tuple[str, str], ...] = ()

    @property
    def is_work_wake(self) -> bool:
        # Reserved IDs cannot become ordinary prompts by editing the file's fields.
        return self.id.startswith("wake-")

    def parsed_rule(self) -> Rule:
        return parse_rule(self.rule)

    def to_dict(self) -> dict:
        data = {name: getattr(self, name) for name in self.__dataclass_fields__ if name != "extra"}
        data["runs"] = list(self.runs)
        moment = parse_stamp(self.next_run)
        try:
            local = moment.astimezone(zone(self.timezone)) if moment else None
            data["rule_description"] = self.parsed_rule().describe()
        except ScheduleError:  # A hand-edited file: still listed, as it is written.
            local = moment
            data["rule_description"] = self.rule
        data["next_run_local"] = local.strftime("%a %Y-%m-%d %H:%M %Z") if local else ""
        return data


_BOOLS = {"enabled": True, "worktree": True, "sandbox": False}
_INTS = ("max_minutes", "run_count", "max_runs")
_TEXTS = (
    "rule", "timezone", "model", "effort", "session_id", "next_run", "last_run",
    "last_status", "last_error", "last_session_id", "expires_at", "created_by",
    "created_at", "updated_at",
)  # fmt: skip
KNOWN_KEYS = frozenset({"id", "title", "runs", *_BOOLS, *_INTS, *_TEXTS})


def _int(value: str, default: int) -> int:
    try:
        return max(0, int(value.strip()))
    except ValueError:
        return default


def parse_schedule(text: str, *, fallback_id: str = "") -> Schedule:
    pairs, body = split_frontmatter(text, "Schedule")
    fields: dict[str, str] = {}
    extra: list[tuple[str, str]] = []
    for key, value in pairs:
        if key in KNOWN_KEYS:
            fields[key] = value
        else:
            extra.append((key, value))
    schedule_id = fields.get("id", "") or fallback_id.strip()
    if not schedule_id or not TASK_ID_RE.match(schedule_id):
        raise ScheduleError(f"Invalid or missing schedule id: {schedule_id!r}")
    title = fields.get("title", "")
    if not title:
        raise ScheduleError(f"Schedule {schedule_id!r} is missing a title.")
    values: dict = {name: fields.get(name, "") for name in _TEXTS}
    for name, default in _BOOLS.items():
        values[name] = fields.get(name, str(default)).lower() == "true"
    defaults = {"max_minutes": DEFAULT_MAX_MINUTES}
    for name in _INTS:
        values[name] = _int(fields.get(name, ""), defaults.get(name, 0))
    values["created_by"] = values["created_by"] or "user"
    runs = tuple(item.strip() for item in fields.get("runs", "").split(",") if item.strip())
    return Schedule(
        id=schedule_id, title=title, prompt=body, runs=runs, extra=tuple(extra), **values
    )


def format_schedule(schedule: Schedule) -> str:
    if not TASK_ID_RE.match(schedule.id):
        raise ScheduleError(f"Invalid schedule id: {schedule.id!r}")
    title = _clean_single_line(schedule.title)
    if not title:
        raise ScheduleError("Schedule title must not be empty.")
    lines = ["---", f"id: {schedule.id}", f"title: {title}"]
    for name in ("rule", "timezone"):
        if value := _clean_single_line(getattr(schedule, name)):
            lines.append(f"{name}: {value}")
    for name in _BOOLS:
        lines.append(f"{name}: {'true' if getattr(schedule, name) else 'false'}")
    lines.append(f"max_minutes: {schedule.max_minutes}")
    for name in ("run_count", "max_runs"):
        if value := getattr(schedule, name):
            lines.append(f"{name}: {value}")
    for name in _TEXTS[2:]:
        if value := _clean_single_line(getattr(schedule, name)):
            lines.append(f"{name}: {value}")
    if schedule.runs:
        lines.append(f"runs: {', '.join(schedule.runs)}")
    for key, value in schedule.extra:
        key = key.strip().lower()
        if key not in KNOWN_KEYS and KEY_RE.match(key):
            lines.append(f"{key}: {_clean_single_line(value)}")
    lines.append("---")
    body = schedule.prompt.replace("\r\n", "\n").replace("\r", "\n").strip("\n")
    return "\n".join(lines) + ("\n\n" + body if body else "") + "\n"


# What a tick does with one schedule


def advance(schedule: Schedule, now: datetime) -> Schedule:
    """`schedule` with its next due time after `now`; disabled when there is none."""
    rule = schedule.parsed_rule()
    if rule.kind == "once" and schedule.run_count > 0:
        moment = None
    else:
        moment = next_run(rule, zone(schedule.timezone), now, parse_stamp(schedule.next_run))
    expires = parse_stamp(schedule.expires_at)
    if moment and expires and moment > expires:
        moment = None
    if schedule.max_runs and schedule.run_count >= schedule.max_runs:
        moment = None
    return replace(schedule, next_run=format_stamp(moment), enabled=moment is not None)


def is_due(schedule: Schedule, now: datetime) -> bool:
    moment = parse_stamp(schedule.next_run)
    return schedule.enabled and moment is not None and moment <= now


def begin(schedule: Schedule, now: datetime, *, manual: bool = False) -> tuple[Schedule, bool]:
    """What to save before a run, and whether to run at all.

    A due schedule is moved on to its next time first, so a crash loses a run
    and never repeats one. A manual run ("Run now") leaves the timetable alone.
    """
    stamp = format_stamp(now)
    started = replace(schedule, last_run=stamp, last_status="running", last_error="")
    if manual:
        return started, True
    due = parse_stamp(schedule.next_run)
    assert due is not None
    expires = parse_stamp(schedule.expires_at)
    if expires and now > expires:
        return replace(schedule, enabled=False, next_run="", last_status="expired"), False
    late = (now - due).total_seconds()
    if schedule.parsed_rule().kind == "once" and late > MISSED_ONCE_SECONDS:
        missed = replace(
            schedule,
            enabled=False,
            next_run="",
            last_status="missed",
            last_error=f"Not run: it was due {schedule.next_run} and nothing was running then.",
        )
        return missed, False
    return advance(replace(started, run_count=schedule.run_count + 1), now), True


# The store


def schedule_root() -> Path:
    if value := os.environ.get("PCODE_SCHEDULE_DIR"):
        return Path(value).expanduser()
    state = Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local" / "state")
    return state / "pcode" / "schedules"


def known_projects(root: Path | None = None) -> list[Path]:
    """Every project that has (or had) schedules, from each directory's `.project` marker."""
    root = root or schedule_root()
    found = []
    if root.is_dir():
        for marker in sorted(root.glob("*/.project")):
            try:
                text = marker.read_text(encoding="utf-8").strip()
            except OSError, UnicodeDecodeError:
                continue
            if text:
                found.append(Path(text))
    return found


class ScheduleStore:
    """File-backed schedules for one project (resolved to its main checkout)."""

    def __init__(self, project: Path | str, *, root: Path | None = None) -> None:
        self.project = resolve_project(project)
        self.project_str = normalize_project_path(self.project)
        self.root = (root or schedule_root()).expanduser()
        self.directory = self.root / project_key(self.project_str)
        self.claims_dir = self.directory / ".claims"
        self.logs_dir = self.directory / ".logs"

    def path(self, schedule_id: str) -> Path:
        if not TASK_ID_RE.match(schedule_id):
            raise ScheduleError(f"Invalid schedule id: {schedule_id!r}")
        return self.directory / f"{schedule_id}.md"

    def list(self) -> list[Schedule]:
        if not self.directory.is_dir():
            return []
        found = []
        for entry in self.directory.iterdir():
            if entry.name.startswith(".") or entry.suffix != ".md":
                continue
            if entry.is_symlink() or not entry.is_file():
                continue
            try:
                found.append(
                    parse_schedule(entry.read_text(encoding="utf-8"), fallback_id=entry.stem)
                )
            except OSError, UnicodeDecodeError, TaskError:
                continue
        return sorted(found, key=lambda item: (item.created_at, item.id))

    def get(self, selector: str) -> Schedule:
        needle = selector.strip().lower()
        if not needle:
            raise ScheduleNotFoundError("Provide a schedule ID.")
        matches = [item for item in self.list() if item.id.startswith(needle)]
        exact = [item for item in matches if item.id == needle]
        if exact or len(matches) == 1:
            return (exact or matches)[0]
        if matches:
            ids = ", ".join(item.id for item in matches[:5])
            raise ScheduleNotFoundError(f"Schedule prefix {selector!r} is ambiguous ({ids}).")
        raise ScheduleNotFoundError(f"Schedule {selector!r} not found in {self.project_str}.")

    @contextmanager
    def _lock(self, schedule_id: str) -> Iterator[None]:
        """Short exclusive lock serializing read-modify-write and claim ops for one schedule."""
        if not TASK_ID_RE.match(schedule_id):
            raise ScheduleError(f"Invalid schedule id: {schedule_id!r}")
        self.claims_dir.mkdir(parents=True, exist_ok=True)
        fd = os.open(self.claims_dir / f".{schedule_id}.lock", os.O_CREAT | os.O_RDWR, 0o600)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX)
            try:
                yield
            finally:
                fcntl.flock(fd, fcntl.LOCK_UN)
        finally:
            os.close(fd)

    def _read_exact(self, schedule_id: str) -> Schedule:
        path = self.path(schedule_id)
        try:
            text = path.read_text(encoding="utf-8")
        except FileNotFoundError:
            raise ScheduleNotFoundError(
                f"Schedule {schedule_id!r} not found in {self.project_str}."
            ) from None
        except OSError, UnicodeDecodeError:
            raise ScheduleError(f"Could not read schedule {schedule_id!r}.") from None
        return parse_schedule(text, fallback_id=schedule_id)

    def _save_locked(self, schedule: Schedule) -> Schedule:
        schedule = replace(schedule, updated_at=format_stamp(utc_now()))
        marker = self.directory / ".project"
        _atomic_write(self.path(schedule.id), format_schedule(schedule))
        if not marker.exists():
            with _suppress_oserror():
                _atomic_write(marker, self.project_str + "\n")
        return schedule

    def save(self, schedule: Schedule) -> Schedule:
        with self._lock(schedule.id):
            return self._save_locked(schedule)

    def create(
        self,
        title: str,
        prompt: str,
        rule: str,
        *,
        now: datetime | None = None,
        timezone_name: str = "",
        **fields,
    ) -> Schedule:
        now = now or utc_now()
        if not prompt.strip():
            raise ScheduleError("A schedule needs a prompt.")
        name = timezone_name or local_zone_name()
        existing = {item.id for item in self.list()}
        draft = Schedule(
            id=new_task_id(existing),
            title=_clean_single_line(title) or _clean_single_line(prompt)[:60],
            prompt=prompt,
            timezone=name,
            created_at=format_stamp(now),
        )
        return self.save(_revise(draft, {"rule": rule, **fields}, now))

    def update(self, selector: str, *, now: datetime | None = None, **changes) -> Schedule:
        """Change fields; a new rule, or re-enabling, works out the next run afresh."""
        schedule_id = self.get(selector).id
        with self._lock(schedule_id):
            current = self._read_exact(schedule_id)
            if current.is_work_wake:
                raise ScheduleError("Replace the wait on its work item, or delete it to cancel.")
            return self._save_locked(_revise(current, changes, now or utc_now()))

    def record(self, schedule_id: str, **changes) -> Schedule | None:
        """Write run bookkeeping onto the file as it is now; None once it is deleted."""
        with self._lock(schedule_id):
            try:
                current = self._read_exact(schedule_id)
            except ScheduleError:
                return None
            if session := changes.pop("ran_session", ""):
                runs = (session, *(run for run in current.runs if run != session))
                changes.update(last_session_id=session, runs=runs[:RUNS_KEPT])
            return self._save_locked(replace(current, **changes))

    def skip_due(self, schedule_id: str, now: datetime) -> Schedule | None:
        """Advance an overdue schedule whose slot was skipped by an active run, under lock."""
        with self._lock(schedule_id):
            try:
                current = self._read_exact(schedule_id)
            except ScheduleError:
                return None
            if not is_due(current, now):
                return None
            try:
                moved = advance(current, now)
            except ScheduleError as error:
                return self._save_locked(
                    replace(
                        current,
                        enabled=False,
                        next_run="",
                        last_status="failed",
                        last_error=str(error),
                    )
                )
            return self._save_locked(
                replace(current, next_run=moved.next_run, enabled=moved.enabled)
            )

    def delete(self, selector: str) -> Schedule:
        schedule = self.get(selector)
        with self._lock(schedule.id):
            with _suppress_oserror():
                self.path(schedule.id).unlink()
        if schedule.is_work_wake:
            from pcode.work_wake import finish

            finish(self, schedule, "cancelled")
        return schedule

    # A claim is held for a whole run, so an overlapping run sees it and skips.

    def _claim_path(self, schedule_id: str) -> Path:
        return self.claims_dir / f"{schedule_id}.json"

    def claim_holder(self, schedule_id: str) -> int:
        """The live process running this schedule now, or 0."""
        try:
            pid = json.loads(self._claim_path(schedule_id).read_text(encoding="utf-8"))["pid"]
        except OSError, ValueError, KeyError, TypeError:
            return 0
        return pid if isinstance(pid, int) and _pid_alive(pid) else 0

    def claim(self, schedule_id: str) -> bool:
        """Take the run claim; False when a live process holds it."""
        payload = json.dumps({"pid": os.getpid(), "created": time.time()})
        with self._lock(schedule_id):
            if self.claim_holder(schedule_id):
                return False
            # Published whole via temp file + rename so readers never see an empty file.
            _atomic_write(self._claim_path(schedule_id), payload)
            return True

    def release_claim(self, schedule_id: str) -> None:
        path = self._claim_path(schedule_id)
        with self._lock(schedule_id):
            try:
                data = json.loads(path.read_text(encoding="utf-8"))
            except OSError, ValueError, TypeError:
                return
            if isinstance(data, dict) and data.get("pid") == os.getpid():
                with _suppress_oserror():
                    path.unlink()


def _revise(schedule: Schedule, changes: dict, now: datetime) -> Schedule:
    changes = {key: value for key, value in changes.items() if value is not None}
    for key in ("title", "model", "effort", "session_id", "created_by"):
        if key in changes:
            changes[key] = _clean_single_line(str(changes[key]))
    for key in ("max_runs", "max_minutes"):
        if key in changes:
            changes[key] = max(0, int(changes[key]))
    if "title" in changes and not changes["title"]:
        raise ScheduleError("Schedule title must not be empty.")
    if changes.get("effort") and changes["effort"] not in EFFORTS:
        raise ScheduleError(f"effort must be one of {', '.join(EFFORTS)}.")
    if "prompt" in changes and not str(changes["prompt"]).strip():
        raise ScheduleError("A schedule needs a prompt.")
    tz = zone(schedule.timezone)
    if "expires_at" in changes:
        text = str(changes["expires_at"]).strip()
        if not text:
            changes["expires_at"] = ""
        else:
            moment = parse_stamp(text)
            if moment is None:
                try:
                    local = datetime.fromisoformat(text)
                except ValueError:
                    raise ScheduleError(f"Could not read the end date {text!r}.") from None
                if local.tzinfo is None:
                    if len(text) <= 10:  # A bare date ends with its day.
                        local = local.replace(hour=23, minute=59, second=59)
                    local = local.replace(tzinfo=tz)
                moment = local.astimezone(timezone.utc)
            changes["expires_at"] = format_stamp(moment)
    retime = "rule" in changes or (changes.get("enabled") and not schedule.enabled)
    if "rule" in changes:
        changes["rule"] = parse_rule(str(changes["rule"]), now=now, tz=tz).text()
    revised = replace(schedule, **changes)
    if retime or (revised.enabled and ("expires_at" in changes or "max_runs" in changes)):
        rule = revised.parsed_rule()
        existing_next = None if retime else parse_stamp(revised.next_run)
        if existing_next is not None:
            moment = max(existing_next, now)
        else:
            moment = next_run(rule, tz, now)
        expires = parse_stamp(revised.expires_at)
        if moment is None or (expires and moment > expires):
            raise ScheduleError(
                "That time is already past."
                if moment is None
                else "The end date is before the first run."
            )
        if revised.max_runs and revised.run_count >= revised.max_runs:
            raise ScheduleError(
                f"It has already run {revised.run_count} time(s); raise max_runs to run again."
            )
        if retime or not parse_stamp(revised.next_run):
            revised = replace(revised, next_run=format_stamp(moment))
    if not revised.enabled:
        revised = replace(revised, next_run="")
    return revised


# CLI


def spawn_run(store: ScheduleStore, schedule_id: str, *, due: bool) -> subprocess.Popen:
    """Start the detached follower for one run; its output goes to the schedule's log."""
    store.logs_dir.mkdir(parents=True, exist_ok=True)
    argv = [sys.executable, "-P", "-m", "pcode.schedules", "run", schedule_id]
    argv += ["-C", store.project_str]
    if due:
        argv.append("--due")
    cwd = store.project if store.project.is_dir() else store.directory
    fd = os.open(
        store.logs_dir / f"{schedule_id}.log", os.O_CREAT | os.O_APPEND | os.O_WRONLY, 0o600
    )
    with os.fdopen(fd, "ab") as output:
        return subprocess.Popen(
            argv,
            stdin=subprocess.DEVNULL,
            stdout=output,
            stderr=output,
            cwd=cwd,
            env={**os.environ, "PCODE_SCHEDULE_DIR": str(store.root)},
            # Its own session: it outlives the app or shell that ticked.
            start_new_session=True,
        )


def run_due(stores: Sequence[ScheduleStore], now: datetime | None = None) -> list[dict]:
    """Start a follower for every due schedule; each claims and re-checks for itself."""
    now = now or utc_now()
    started = []
    for store in stores:
        for schedule in store.list():
            if schedule.last_status == "running" and not store.claim_holder(schedule.id):
                # Claim and re-read before marking interrupted, so a run that finished
                # between list() and claim_holder() is never overwritten.
                if store.claim(schedule.id):
                    try:
                        current = store._read_exact(schedule.id)
                    except ScheduleError:
                        current = None
                    else:
                        if current.last_status == "running":
                            updated = store.record(
                                schedule.id,
                                last_status="failed",
                                last_error="The run was interrupted before it finished.",
                            )
                            if updated is not None:
                                current = updated
                                if current.is_work_wake:
                                    from pcode.work_wake import finish

                                    finish(store, current, "failed")
                    finally:
                        store.release_claim(schedule.id)
                    if current is None:
                        continue
                    schedule = current
            if is_due(schedule, now):
                spawn_run(store, schedule.id, due=True)
                started.append(
                    {"id": schedule.id, "title": schedule.title, "project": store.project_str}
                )
    return started


def _line(schedule: Schedule) -> str:
    info = schedule.to_dict()
    state = "paused" if not schedule.enabled else f"next {info['next_run_local']}"
    last = f"  last: {schedule.last_status}" if schedule.last_status else ""
    return f"{schedule.id}  {info['rule_description']:<28}  {state}{last}  {schedule.title}"


def _build_parser() -> argparse.ArgumentParser:
    common = argparse.ArgumentParser(add_help=False)
    common.add_argument(
        "-C",
        "--workspace",
        type=Path,
        default=argparse.SUPPRESS,
        help="Project directory (defaults to the current directory)",
    )
    parser = argparse.ArgumentParser(
        prog="pcode schedules",
        description="Run prompts on a schedule, in new sessions or an existing one.",
        parents=[common],
    )
    sub = parser.add_subparsers(dest="command", required=True)

    def fields(command: argparse.ArgumentParser, *, new: bool) -> None:
        command.add_argument("--rule", required=new, default=None, help=f"When to run: {RULE_HELP}")
        command.add_argument(
            "-p", "--prompt", required=new, default=None, help="The prompt ('-' reads stdin)"
        )
        command.add_argument("--model", default=None, help="Model for new sessions")
        command.add_argument("--effort", default=None, choices=("", *EFFORTS))
        command.add_argument(
            "--worktree",
            action=argparse.BooleanOptionalAction,
            default=None,
            help="Give each run its own git worktree (default on)",
        )
        command.add_argument(
            "--sandbox",
            action=argparse.BooleanOptionalAction,
            default=None,
            help="Force the shell sandbox on for each run",
        )
        command.add_argument(
            "--session", default=None, help="Send to this session instead of starting one"
        )
        command.add_argument(
            "--max-runs", type=int, default=None, help="Stop after N runs (0: no limit)"
        )
        command.add_argument(
            "--max-minutes", type=int, default=None, help="Stop a run after N minutes (0: no limit)"
        )
        command.add_argument(
            "--expires", default=None, help="Last date or time it may run ('' clears)"
        )
        command.add_argument("--json", action="store_true")

    add = sub.add_parser("add", parents=[common], help="Add a schedule")
    add.add_argument("title", nargs="*", help="Short name (defaults to the prompt's start)")
    add.add_argument("--created-by", default="user", help=argparse.SUPPRESS)
    fields(add, new=True)

    update = sub.add_parser("update", parents=[common], help="Change a schedule")
    update.add_argument("id")
    update.add_argument("--title", default=None)
    fields(update, new=False)

    ls = sub.add_parser("list", aliases=["ls"], parents=[common], help="List schedules")
    ls.add_argument("--all", action="store_true", help="Every project with schedules")
    ls.add_argument("--json", action="store_true")

    for name, text in (
        ("show", "Show one schedule in full"),
        ("pause", "Stop running a schedule until resumed"),
        ("resume", "Run a paused schedule again, from now"),
        ("delete", "Delete a schedule"),
    ):
        command = sub.add_parser(name, parents=[common], help=text)
        command.add_argument("id")
        command.add_argument("--json", action="store_true")

    run = sub.add_parser("run", parents=[common], help="Run a schedule now and wait for it")
    run.add_argument("id")
    run.add_argument("--detach", action="store_true", help="Start it and return at once")
    run.add_argument("--due", action="store_true", help=argparse.SUPPRESS)

    due = sub.add_parser(
        "run-due", parents=[common], help="Start every schedule that is due (what a ticker runs)"
    )
    due.add_argument("--all", action="store_true", help="Every project with schedules")
    due.add_argument("--json", action="store_true")
    return parser


def _changes(args: argparse.Namespace) -> dict:
    prompt = args.prompt
    if prompt == "-":
        prompt = sys.stdin.read()
    return {
        "rule": args.rule,
        "prompt": prompt,
        "model": args.model,
        "effort": args.effort,
        "worktree": args.worktree,
        "sandbox": args.sandbox,
        "session_id": args.session,
        "max_runs": None if args.max_runs is None else max(0, args.max_runs),
        "max_minutes": None if args.max_minutes is None else max(0, args.max_minutes),
        "expires_at": args.expires,
    }


def main(argv: Sequence[str] | None = None) -> int:
    args = _build_parser().parse_args(list(sys.argv[1:] if argv is None else argv))
    workspace = getattr(args, "workspace", None) or Path.cwd()
    try:
        return _main(args, ScheduleStore(workspace))
    except TaskError as error:
        print(f"pcode schedules: {error}", file=sys.stderr)
        return 1


def _main(args: argparse.Namespace, store: ScheduleStore) -> int:
    def show(schedule: Schedule, text: str = "") -> int:
        if args.json:
            print(json.dumps({**schedule.to_dict(), "project": store.project_str}))
        else:
            print(text or _line(schedule))
        return 0

    stores = [store]
    if getattr(args, "all", False):
        stores = [ScheduleStore(path, root=store.root) for path in known_projects(store.root)]

    if args.command == "add":
        changes = _changes(args)
        prompt, rule = changes.pop("prompt"), changes.pop("rule")
        title = " ".join(args.title)
        return show(store.create(title, prompt, rule, created_by=args.created_by, **changes))
    if args.command == "update":
        return show(store.update(args.id, title=args.title, **_changes(args)))
    if args.command in ("list", "ls"):
        found = [(each, item) for each in stores for item in each.list()]
        if args.json:
            print(
                json.dumps(
                    [{**item.to_dict(), "project": each.project_str} for each, item in found]
                )
            )
        elif not found:
            print("No schedules.")
        else:
            for each, item in found:
                print(_line(item) + (f"  ({each.project_str})" if args.all else ""))
        return 0
    if args.command == "show":
        schedule = store.get(args.id)
        return show(schedule, format_schedule(schedule).rstrip("\n"))
    if args.command == "pause":
        return show(store.update(args.id, enabled=False))
    if args.command == "resume":
        return show(store.update(args.id, enabled=True))
    if args.command == "delete":
        schedule = store.delete(args.id)
        return show(schedule, f"Deleted {schedule.id} ({schedule.title})")
    if args.command == "run":
        schedule = store.get(args.id)
        if args.detach:
            if schedule.is_work_wake:
                raise ScheduleError("Work check-ins only run on their timer or event.")
            spawn_run(store, schedule.id, due=False)
            print(f"Started {schedule.id} ({schedule.title})")
            return 0
        from pcode.schedule_runner import run_blocking

        status = run_blocking(store, schedule.id, due=args.due)
        print(f"{schedule.id}  {status or 'not due'}  {schedule.title}")
        return 0 if status in ("", "completed", "skipped") else 1
    if args.command == "run-due":
        started = run_due(stores)
        if args.json:
            print(json.dumps(started))
        else:
            for item in started:
                print(f"Started {item['id']} ({item['title']})")
        return 0
    return 0


if __name__ == "__main__":
    sys.exit(main())
