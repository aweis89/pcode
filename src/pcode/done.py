"""What "done" means for a session, the named checks that prove it, and the verdict.

A definition is prose for the model plus named checks for the harness:

    Merged to master and pushed.

    checks:
    - clean-tree
    - merged master
    - pr-merged {pr}

It comes from the repository's `.pcode/done.md`, else the user's
`~/.config/pcode/done.md`. A task's `done_when:` field and the session's `/done`
override add to it (`+`) or replace it (`=`).

A check is an executable found by name in `.pcode/checks/` (trusted
repositories only), `~/.config/pcode/checks/`, or the few built in here. Words
after the name are its arguments. A `{name}` placeholder is filled from the
facts the model reports with its verdict (a PR number, a deploy ID), so a
definition that needs `{pr}` also tells the model what evidence to collect.
Arguments are passed as an argv list and never through a shell string. The
harness adds ground truth as environment variables (`PCODE_SESSION_ID`,
`PCODE_WORKSPACE`, `PCODE_BRANCH`, `PCODE_HEAD`).

Exit 0 is passed, 75 (`EX_TEMPFAIL`) is pending (CI running, deploy rolling
out), anything else failed. The first line of output is the reason shown.
"""

from __future__ import annotations

import asyncio
import contextlib
import json
import os
import re
import shlex
import signal
import subprocess
from dataclasses import asdict, dataclass, field, replace
from pathlib import Path

from pcode.tasks import _atomic_write, utc_now

DEFINITION_FILE = "done.md"
CHECKS_DIR = "checks"
STATE_FILE = "done.json"
PENDING_EXIT = 75
CHECK_TIMEOUT = 120.0
OUTPUT_LIMIT = 2000
STATUSES = ("done", "blocked", "waiting", "stuck")
PLACEHOLDER_RE = re.compile(r"\{([a-z_][a-z0-9_]*)\}")
NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*$")
UNSAFE_FACT = re.compile(r"[\x00\n\r]")

# Built-in checks, run as `sh -c SCRIPT NAME ARGS...`, so they take arguments
# exactly as a script in `.pcode/checks/` does. A script of the same name wins.
BUILTIN_CHECKS = {
    "clean-tree": (
        "out=$(git status --porcelain) || exit 1\n"
        '[ -z "$out" ] && { echo "Working tree clean"; exit 0; }\n'
        'echo "Uncommitted changes"; printf "%s\\n" "$out" | head -20; exit 1'
    ),
    "pushed": (
        'up=$(git rev-parse --abbrev-ref "@{u}" 2>/dev/null) ||'
        ' { echo "No upstream for $(git rev-parse --abbrev-ref HEAD)"; exit 1; }\n'
        "git fetch -q 2>/dev/null\n"
        'git merge-base --is-ancestor HEAD "@{u}" && { echo "HEAD pushed to $up"; exit 0; }\n'
        'echo "HEAD is not on $up"; exit 1'
    ),
    "merged": (
        'b=$1; case "$b" in ""|-*) echo "usage: merged <branch>"; exit 2;; esac\n'
        "ref=$b\n"
        "if git remote get-url origin >/dev/null 2>&1; then\n"
        '  git fetch -q origin "$b" 2>/dev/null; ref=origin/$b\n'
        "fi\n"
        'git merge-base --is-ancestor HEAD "$ref" && { echo "HEAD merged into $ref"; exit 0; }\n'
        'echo "HEAD is not merged into $ref"; exit 1'
    ),
}


class DoneError(ValueError):
    """An invalid definition, check reference, or verdict."""


@dataclass(frozen=True)
class Check:
    """One named check and its argument templates, e.g. `pr-merged {pr}`."""

    name: str
    args: tuple[str, ...] = ()

    @classmethod
    def parse(cls, line: str) -> Check:
        try:
            words = shlex.split(line)
        except ValueError as error:
            raise DoneError(f"Bad check {line!r}: {error}") from None
        if not words or not NAME_RE.match(words[0]):
            raise DoneError(f"Bad check name in {line!r}")
        return cls(words[0], tuple(words[1:]))

    @property
    def facts(self) -> tuple[str, ...]:
        """Placeholders the model must supply, in order of first use."""
        seen: dict[str, None] = {}
        for arg in self.args:
            for name in PLACEHOLDER_RE.findall(arg):
                seen.setdefault(name)
        return tuple(seen)

    def argv(self, facts: dict[str, str]) -> list[str]:
        return [PLACEHOLDER_RE.sub(lambda m: str(facts[m.group(1)]), arg) for arg in self.args]

    def __str__(self) -> str:
        return " ".join([self.name, *self.args])


@dataclass(frozen=True)
class Definition:
    text: str = ""
    checks: tuple[Check, ...] = ()
    sources: tuple[str, ...] = ()

    @property
    def empty(self) -> bool:
        return not self.text and not self.checks

    @property
    def facts(self) -> tuple[str, ...]:
        seen: dict[str, None] = {}
        for check in self.checks:
            for name in check.facts:
                seen.setdefault(name)
        return tuple(seen)

    def plus(self, other: Definition) -> Definition:
        text = "\n\n".join(part for part in (self.text, other.text) if part)
        checks = self.checks + tuple(c for c in other.checks if c not in self.checks)
        return Definition(text, checks, self.sources + other.sources)

    def render(self) -> str:
        """The definition as the model reads it."""
        lines = [self.text] if self.text else []
        if self.checks:
            if lines:
                lines.append("")
            lines.append("Checks the harness runs when you report done:")
            for check in self.checks:
                needs = f" (report fact {', '.join(f'`{n}`' for n in check.facts)})"
                lines.append(f"- `{check}`" + (needs if check.facts else ""))
        return "\n".join(lines)


def parse_definition(text: str, source: str = "") -> Definition:
    """Prose, then an optional `checks:` line followed by `- name args` bullets."""
    prose: list[str] = []
    checks: list[Check] = []
    in_checks = False
    for line in text.replace("\r\n", "\n").splitlines():
        stripped = line.strip()
        if stripped.lower() == "checks:":
            in_checks = True
            continue
        if in_checks:
            if stripped.startswith(("- ", "* ")):
                checks.append(Check.parse(stripped[2:]))
                continue
            if not stripped or stripped.startswith("#"):
                continue
            in_checks = False
        prose.append(line)
    return Definition("\n".join(prose).strip(), tuple(checks), (source,) if source else ())


def parse_inline(text: str, known) -> Definition:
    """`/done` and `done_when:` text: `;`-separated parts, each a check when its
    first word names one (`known(name)`), else prose."""
    if "\n" in text:
        return parse_definition(text)
    prose: list[str] = []
    checks: list[Check] = []
    for part in (p.strip() for p in text.split(";")):
        if not part:
            continue
        first = part.split(maxsplit=1)[0]
        if NAME_RE.match(first) and known(first):
            checks.append(Check.parse(part))
        else:
            prose.append(part)
    return Definition("; ".join(prose), tuple(checks))


def project_definition_path(workspace: Path) -> Path:
    return workspace / ".pcode" / DEFINITION_FILE


def user_dir() -> Path:
    from pcode.preferences import config_dir

    return config_dir()


def default_definition(workspace: Path) -> Definition:
    """The repository's `.pcode/done.md`, else the user's; empty when neither exists.

    An untrusted repository's checks are dropped (its prose is kept): their
    arguments would reach your own checks and the built-ins.
    """
    for path, source in (
        (project_definition_path(workspace), ".pcode/done.md"),
        (user_dir() / DEFINITION_FILE, "~/.config/pcode/done.md"),
    ):
        try:
            text = path.read_text(encoding="utf-8")
        except OSError:
            continue
        definition = parse_definition(text, source)
        if source.startswith(".pcode") and definition.checks and not trusted_checks(workspace):
            definition = replace(definition, checks=())
        return definition
    return Definition()


@dataclass(frozen=True)
class Override:
    """A session's or task's change to the default: add to it or replace it."""

    mode: str  # "+" or "="
    text: str

    def apply(self, base: Definition, known) -> Definition:
        extra = replace(parse_inline(self.text, known), sources=(f"/done {self.mode}",))
        return base.plus(extra) if self.mode == "+" else extra

    @classmethod
    def parse(cls, text: str) -> Override | None:
        """`+ text`, `= text`, or bare text (which adds). None for empty text."""
        text = text.strip()
        mode = "+"
        if text[:1] in "+=" and text:
            mode, text = text[0], text[1:].strip()
        return cls(mode, text) if text else None


# Running checks


def trusted_checks(workspace: Path) -> bool:
    """Repository checks run shell code, so they need the same trust as `.pcode/extensions`."""
    from pcode.project_trust import is_trusted
    from pcode.trust import is_folder_trusted

    return is_trusted(workspace) and is_folder_trusted(workspace)


def check_dirs(workspace: Path) -> list[Path]:
    dirs = [user_dir() / CHECKS_DIR]
    if trusted_checks(workspace):
        dirs.insert(0, workspace / ".pcode" / CHECKS_DIR)
    return dirs


def resolve_check(name: str, workspace: Path) -> list[str] | None:
    """The argv prefix that runs check `name`, or None when no such check exists."""
    if not NAME_RE.match(name):
        return None
    for directory in check_dirs(workspace):
        path = directory / name
        if path.is_file() and os.access(path, os.X_OK):
            return [str(path)]
    if script := BUILTIN_CHECKS.get(name):
        return ["sh", "-c", script, name]
    return None


def available_checks(workspace: Path) -> list[str]:
    names = set(BUILTIN_CHECKS)
    for directory in check_dirs(workspace):
        if directory.is_dir():
            names.update(
                p.name for p in directory.iterdir() if p.is_file() and os.access(p, os.X_OK)
            )
    return sorted(names)


@dataclass(frozen=True)
class CheckResult:
    check: str
    status: str  # "passed", "pending", or "failed"
    message: str
    output: str = ""


def _git(workspace: Path, *args: str) -> str:
    try:
        done = subprocess.run(
            ["git", *args], cwd=workspace, capture_output=True, text=True, timeout=10
        )
    except OSError, subprocess.SubprocessError:
        return ""
    return done.stdout.strip() if done.returncode == 0 else ""


def git_snapshot(workspace: Path) -> tuple[str, str] | None:
    """HEAD and `git status`, to tell whether a turn changed the checkout; None outside git."""
    head = _git(workspace, "rev-parse", "HEAD")
    if not head:
        return None
    # No optional locks: a plain `git status` takes `index.lock` to refresh the index,
    # failing another session's `git commit` on the same checkout.
    try:
        status = subprocess.run(
            ["git", "--no-optional-locks", "status", "--porcelain"],
            cwd=workspace,
            capture_output=True,
            text=True,
            timeout=10,
        )
    except OSError, subprocess.SubprocessError:
        return None
    return (head, status.stdout.strip()) if status.returncode == 0 else None


def check_env(workspace: Path, session_id: str) -> dict[str, str]:
    env = dict(os.environ)
    env.update(
        PCODE_SESSION_ID=session_id,
        PCODE_WORKSPACE=str(workspace),
        PCODE_BRANCH=_git(workspace, "rev-parse", "--abbrev-ref", "HEAD"),
        PCODE_HEAD=_git(workspace, "rev-parse", "HEAD"),
    )
    return env


async def run_check(
    check: Check, facts: dict[str, str], workspace: Path, env: dict[str, str]
) -> CheckResult:
    label = str(check)
    prefix = resolve_check(check.name, workspace)
    if prefix is None:
        return CheckResult(label, "failed", f"No check named {check.name!r}")
    missing = [name for name in check.facts if not str(facts.get(name, "")).strip()]
    if missing:
        return CheckResult(label, "failed", f"Missing fact {', '.join(missing)}")
    # Facts come from the model: one must not turn into an option (`--upload-pack=...`).
    bad = [n for n in check.facts if str(facts[n]).startswith("-") or UNSAFE_FACT.search(facts[n])]
    if bad:
        return CheckResult(label, "failed", f"Fact {', '.join(bad)} must not start with '-'")
    try:
        process = await asyncio.create_subprocess_exec(
            *prefix,
            *check.argv(facts),
            cwd=workspace,
            env=env,
            stdin=asyncio.subprocess.DEVNULL,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.STDOUT,
            start_new_session=True,
        )
    except OSError as error:
        return CheckResult(label, "failed", f"Could not run: {error}")
    try:
        raw, _ = await asyncio.wait_for(process.communicate(), CHECK_TIMEOUT)
    except TimeoutError:
        _kill_group(process)
        await process.wait()
        return CheckResult(label, "failed", f"Timed out after {CHECK_TIMEOUT:.0f}s")
    except asyncio.CancelledError:
        _kill_group(process)
        with contextlib.suppress(BaseException):
            await asyncio.shield(process.wait())
        raise
    output = raw.decode(errors="replace").strip()[:OUTPUT_LIMIT]
    first = next((line.strip() for line in output.splitlines() if line.strip()), "")
    code = process.returncode
    if code == 0:
        return CheckResult(label, "passed", first or "passed", output)
    if code == PENDING_EXIT:
        return CheckResult(label, "pending", first or "pending", output)
    return CheckResult(label, "failed", first or f"exit {code}", output)


async def run_checks(
    definition: Definition, facts: dict[str, str], workspace: Path, session_id: str
) -> list[CheckResult]:
    env = await asyncio.to_thread(check_env, workspace, session_id)
    return list(
        await asyncio.gather(
            *(run_check(check, facts, workspace, env) for check in definition.checks)
        )
    )


def _kill_group(process) -> None:
    """Kill the check and what it started (`gh`, `git fetch`): it leads its own group."""
    with contextlib.suppress(ProcessLookupError, PermissionError):
        os.killpg(process.pid, signal.SIGKILL)


def summarize(results: list[CheckResult]) -> str:
    """One line per check, for the model and the card."""
    icon = {"passed": "✔", "pending": "…", "failed": "✘"}
    return "\n".join(f"{icon[r.status]} {r.check}: {r.message}" for r in results)


# The verdict and per-session state


@dataclass
class Verdict:
    status: str
    reason: str
    needs: str = ""
    unmet: list[str] = field(default_factory=list)
    facts: dict[str, str] = field(default_factory=dict)
    evidence: list[str] = field(default_factory=list)
    checks: list[dict] = field(default_factory=list)
    # Done and every check passed (there was at least one).
    verified: bool = False
    at: str = ""

    def __post_init__(self) -> None:
        if self.status not in STATUSES:
            raise DoneError(f"status must be one of {', '.join(STATUSES)}")
        self.at = self.at or utc_now()

    @classmethod
    def from_dict(cls, data: dict) -> Verdict:
        known = {k: v for k, v in data.items() if k in cls.__dataclass_fields__}
        return cls(**known)

    def label(self) -> str:
        if self.status == "done":
            return "done (verified)" if self.verified else "done (claimed)"
        return self.status


def state_path(session_dir: Path, session_id: str) -> Path:
    return session_dir / session_id / STATE_FILE


def load_state(session_dir: Path, session_id: str) -> dict:
    try:
        data = json.loads(state_path(session_dir, session_id).read_text(encoding="utf-8"))
    except OSError, ValueError:
        return {}
    return data if isinstance(data, dict) else {}


def save_state(session_dir: Path, session_id: str, state: dict) -> None:
    path = state_path(session_dir, session_id)
    if not path.parent.is_dir():
        return  # Not a saved session (yet); nothing to attach state to.
    _atomic_write(path, json.dumps(state, indent=2) + "\n")


def load_override(session_dir: Path, session_id: str) -> Override | None:
    raw = load_state(session_dir, session_id).get("override")
    if isinstance(raw, dict) and raw.get("mode") in ("+", "=") and raw.get("text"):
        return Override(raw["mode"], str(raw["text"]))
    return None


def load_verdict(session_dir: Path, session_id: str) -> Verdict | None:
    raw = load_state(session_dir, session_id).get("verdict")
    if not isinstance(raw, dict):
        return None
    try:
        return Verdict.from_dict(raw)
    except DoneError, TypeError:
        return None


def update_state(session_dir: Path, session_id: str, **changes) -> None:
    """Set (or, with None, remove) top-level keys of the session's `done.json`."""
    state = load_state(session_dir, session_id)
    for key, value in changes.items():
        if value is None:
            state.pop(key, None)
        elif isinstance(value, Verdict):
            state[key] = asdict(value)
        elif isinstance(value, Override):
            state[key] = {"mode": value.mode, "text": value.text}
        else:
            state[key] = value
    save_state(session_dir, session_id, state)


# Task-file fields the board reads (flat, single-line, so Swift round-trips them).
TASK_VERDICT_KEYS = (
    "verdict",
    "verdict_verified",
    "verdict_reason",
    "verdict_needs",
    "verdict_at",
)


# What the harness writes in `verdict:` when a turn changed things but filed no
# verdict, or never finished. The board files these under Unfinished too.
OUTCOMES = {
    "unreported": "The turn made changes but ended without a verdict",
    "failed": "The turn failed",
    "interrupted": "The turn was interrupted",
}


def outcome_fields(outcome: str, reason: str = "") -> dict[str, str]:
    return {
        "verdict": outcome,
        "verdict_verified": "",
        "verdict_reason": reason or OUTCOMES[outcome],
        "verdict_needs": "",
        "verdict_at": utc_now(),
    }


def task_fields(verdict: Verdict | None) -> dict[str, str]:
    """The verdict as task-file fields; all empty (removed) for None."""
    if verdict is None:
        return dict.fromkeys(TASK_VERDICT_KEYS, "")
    return {
        "verdict": verdict.status,
        "verdict_verified": "true" if verdict.verified else "",
        "verdict_reason": verdict.reason,
        "verdict_needs": verdict.needs,
        "verdict_at": verdict.at,
    }
